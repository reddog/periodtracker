import * as cdk from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import { ApplicationStack } from '../lib/stacks/application-stack';
import { CertificateStack } from '../lib/stacks/certificate-stack';
import { DatabaseStack } from '../lib/stacks/database-stack';
import { NetworkStack } from '../lib/stacks/network-stack';
import { RepositoryStack } from '../lib/stacks/repository-stack';

const env = {
  account: '123456789012',
  region: 'eu-west-2',
};

describe('Oky CDK stacks', () => {
  test('network stack creates one public and private subnet in each of two AZs for development', () => {
    const app = new cdk.App();
    const stack = new NetworkStack(app, 'TestNetwork', {
      env,
      environmentName: 'development',
      deploymentMode: 'development',
      availabilityZoneCount: 1,
      vpcCidr: '10.10.0.0/16',
    });
    const template = Template.fromStack(stack);

    template.resourceCountIs('AWS::EC2::VPC', 1);
    template.resourceCountIs('AWS::EC2::VPCEndpoint', 4);
    template.resourceCountIs('AWS::EC2::Subnet', 4);
  });

  test('network stack creates two AZs for production', () => {
    const app = new cdk.App();
    const stack = new NetworkStack(app, 'TestNetwork', {
      env,
      environmentName: 'production',
      deploymentMode: 'production',
      availabilityZoneCount: 2,
      vpcCidr: '10.20.0.0/16',
    });
    const template = Template.fromStack(stack);

    template.resourceCountIs('AWS::EC2::VPC', 1);
    template.resourceCountIs('AWS::EC2::VPCEndpoint', 4);
    template.resourceCountIs('AWS::EC2::Subnet', 4);
  });

  test('database stack uses two isolated subnet AZs for a development cluster', () => {
    const app = new cdk.App();
    const stack = new DatabaseStack(app, 'TestDatabase', {
      env,
      environmentName: 'development',
      deploymentMode: 'development',
      availabilityZoneCount: 1,
      vpcCidr: '10.10.0.0/16',
      minCapacity: 0,
      maxCapacity: 1,
      autoPauseDurationSeconds: 300,
      backupRetentionDays: 7,
    });
    const template = Template.fromStack(stack);

    template.resourceCountIs('AWS::RDS::DBCluster', 1);
  });

  test('repository stack creates API and CMS repositories', () => {
    const app = new cdk.App();
    const stack = new RepositoryStack(app, 'TestRepositories', {
      env,
      environmentName: 'development',
      deploymentMode: 'development',
    });
    const template = Template.fromStack(stack);

    template.resourceCountIs('AWS::ECR::Repository', 2);
  });

  test('certificate stack requests DNS validation certificates', () => {
    const app = new cdk.App();
    const stack = new CertificateStack(app, 'TestCertificate', {
      env,
      apiDomainName: 'api.example.com',
      cmsDomainName: 'cms.example.com',
      deploymentMode: 'development',
    });
    const template = Template.fromStack(stack);

    template.hasResourceProperties('AWS::CertificateManager::Certificate', {
      DomainName: 'api.example.com',
      ValidationMethod: 'DNS',
    });
  });

  test('application stack defaults API and CMS images to the latest tag', () => {
    const app = new cdk.App();
    const stack = new ApplicationStack(app, 'TestApplicationDefaults', {
      env,
      environmentName: 'development',
      deploymentMode: 'development',
      apiDomainName: 'api.example.com',
      cmsDomainName: 'cms.example.com',
      vpcCidr: '10.10.0.0/16',
    });
    const template = Template.fromStack(stack);

    template.hasParameter('ApiImageTag', { Default: 'latest' });
    template.hasParameter('CmsImageTag', { Default: 'latest' });
  });

  test('application stack spans the ALB across two AZs but keeps development tasks in one', () => {
    const app = new cdk.App();
    const stack = new ApplicationStack(app, 'TestApplicationSubnets', {
      env,
      environmentName: 'development',
      deploymentMode: 'development',
      apiDomainName: 'api.example.com',
      cmsDomainName: 'cms.example.com',
      vpcCidr: '10.10.0.0/16',
    });
    const template = Template.fromStack(stack);
    const loadBalancers = template.findResources(
      'AWS::ElasticLoadBalancingV2::LoadBalancer',
    );
    const services = template.findResources('AWS::ECS::Service');

    const loadBalancer = Object.values(loadBalancers)[0] as {
      Properties: { Subnets: unknown[] };
    };
    expect(loadBalancer.Properties.Subnets).toHaveLength(2);

    for (const service of Object.values(services) as Array<{
      Properties: { NetworkConfiguration: {
        AwsvpcConfiguration: { Subnets: unknown[] };
      } };
    }>) {
      expect(
        service.Properties.NetworkConfiguration.AwsvpcConfiguration.Subnets,
      ).toHaveLength(1);
    }
  });

  test('application stack accepts independent API and CMS image tags', () => {
    const app = new cdk.App();
    const stack = new ApplicationStack(app, 'TestApplicationImageTags', {
      env,
      environmentName: 'development',
      deploymentMode: 'development',
      apiDomainName: 'api.example.com',
      cmsDomainName: 'cms.example.com',
      apiImageTag: 'api-release-1',
      cmsImageTag: 'cms-release-2',
      vpcCidr: '10.10.0.0/16',
    });
    const template = Template.fromStack(stack);
    const taskDefinitions = JSON.stringify(
      template.findResources('AWS::ECS::TaskDefinition'),
    );

    template.hasParameter('ApiImageTag', { Default: 'api-release-1' });
    template.hasParameter('CmsImageTag', { Default: 'cms-release-2' });
    expect(taskDefinitions).toContain('"Ref":"ApiImageTag"');
    expect(taskDefinitions).toContain('"Ref":"CmsImageTag"');
  });
});
