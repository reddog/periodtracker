import * as cdk from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import { ApplicationStack } from '../lib/stacks/application-stack';
import { DatabaseBastionStack } from '../lib/stacks/database-bastion-stack';
import { DatabaseStack } from '../lib/stacks/database-stack';
import { NetworkStack } from '../lib/stacks/network-stack';
import { RepositoryStack } from '../lib/stacks/repository-stack';

const env = {
  account: '123456789012',
  region: 'eu-west-2',
};

describe('Oky CDK stacks', () => {
  test('network stack creates one NAT gateway and public/private subnets in two AZs for development', () => {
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
    template.resourceCountIs('AWS::EC2::NatGateway', 1);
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
    template.resourceCountIs('AWS::EC2::NatGateway', 2);
  });

  test('database stack uses two private subnet AZs for a development cluster', () => {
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
    template.hasResourceProperties('AWS::SSM::Parameter', {
      Name: '/oky/database/storage-key-arn',
      Type: 'String',
    });
  });

  test('database stack defaults to PostgreSQL 17.9', () => {
    const app = new cdk.App();
    const stack = new DatabaseStack(app, 'TestDatabaseDefaults', {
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

    template.hasResourceProperties('AWS::RDS::DBCluster', {
      Engine: 'aurora-postgresql',
      EngineVersion: '17.9',
    });
  });

  test('database bastion uses a stopped t4g.nano instance in the private subnet', () => {
    const app = new cdk.App();
    const stack = new DatabaseBastionStack(app, 'TestDatabaseBastion', {
      env,
      environmentName: 'development',
      vpcCidr: '10.10.0.0/16',
    });
    const template = Template.fromStack(stack);

    template.resourceCountIs('AWS::EC2::Instance', 1);
    template.resourceCountIs('AWS::EC2::VPCEndpoint', 3);
    template.hasResourceProperties('AWS::EC2::Instance', {
      InstanceType: 't4g.nano',
      BlockDeviceMappings: [{
        DeviceName: '/dev/xvda',
        Ebs: {
          DeleteOnTermination: true,
          Encrypted: true,
          VolumeSize: 8,
          VolumeType: 'gp3',
        },
      }],
      InstanceInitiatedShutdownBehavior: 'stop',
    });
    const roleResources = template.findResources('AWS::IAM::Role');
    expect(JSON.stringify(roleResources))
      .toContain('CloudWatchAgentServerPolicy');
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

    const taskDefinitions = JSON.stringify(
      template.findResources('AWS::ECS::TaskDefinition'),
    );
    expect(taskDefinitions).toContain('latest');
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
        AwsvpcConfiguration: { AssignPublicIp: string; Subnets: unknown[] };
      } };
    }>) {
      expect(
        service.Properties.NetworkConfiguration.AwsvpcConfiguration.Subnets,
      ).toHaveLength(1);
      expect(
        service.Properties.NetworkConfiguration.AwsvpcConfiguration.AssignPublicIp,
      ).toBe('DISABLED');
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

    expect(taskDefinitions).toContain('api-release-1');
    expect(taskDefinitions).toContain('cms-release-2');

    for (const [family, repositoryParameterName, imageTag] of [
      ['oky-ecs-api-task', 'okyecrapirepositoryuri', 'api-release-1'],
      ['oky-ecs-cms-task', 'okyecrcmsrepositoryuri', 'cms-release-2'],
    ]) {
      const taskDefinition = Object.values(
        template.findResources('AWS::ECS::TaskDefinition'),
      ).find((resource) => (
        resource as { Properties: { Family: string } }
      ).Properties.Family === family) as {
        Properties: {
          ContainerDefinitions: Array<{
            Image: { 'Fn::Join': [string, unknown[]] };
          }>;
        };
      };
      const imageParts = taskDefinition.Properties.ContainerDefinitions[0]
        .Image['Fn::Join'][1];

      expect(imageParts).toEqual([
        expect.objectContaining({
          Ref: expect.stringContaining(repositoryParameterName),
        }),
        `:${imageTag}`,
      ]);
    }
  });

  test('application stack resolves complete secret ARNs and grants access only to each task secret set', () => {
    const app = new cdk.App();
    const stack = new ApplicationStack(app, 'TestApplicationSecretPermissions', {
      env,
      environmentName: 'development',
      deploymentMode: 'development',
      apiDomainName: 'api.example.com',
      cmsDomainName: 'cms.example.com',
      vpcCidr: '10.10.0.0/16',
    });
    const template = Template.fromStack(stack);
    const policies = template.findResources('AWS::IAM::Policy');
    const apiPolicy = JSON.stringify(
      Object.values(policies).find((policy) => (
        policy as { Properties: { PolicyName: string } }
      ).Properties.PolicyName.includes('ApiTaskSecretAccessPolicy')),
    );
    const cmsPolicy = JSON.stringify(
      Object.values(policies).find((policy) => (
        policy as { Properties: { PolicyName: string } }
      ).Properties.PolicyName.includes('CmsTaskSecretAccessPolicy')),
    );
    const taskDefinitions = JSON.stringify(
      template.findResources('AWS::ECS::TaskDefinition'),
    );

    expect(apiPolicy).toContain('okyapiapplicationsecretarn');
    expect(apiPolicy).toContain('okydatabasecredentialssecretarn');
    expect(apiPolicy).not.toContain('okycms');
    expect(apiPolicy).toContain('kms:Decrypt');

    expect(cmsPolicy).toContain('okycmspassportsecretarn');
    expect(cmsPolicy).toContain('okycmsgoogleapplicationcredentialsarn');
    expect(cmsPolicy).toContain('okycmsfirebaseserviceaccountbase64arn');
    expect(cmsPolicy).toContain('okydatabasecredentialssecretarn');
    expect(cmsPolicy).not.toContain('okyapiapplicationsecretarn');
    expect(cmsPolicy).toContain('kms:Decrypt');

    expect(taskDefinitions).toContain('okyapiapplicationsecretarn');
    expect(taskDefinitions).toContain('okycmspassportsecretarn');
    expect(taskDefinitions).not.toContain('/oky/api/application-secret-');
  });
});
