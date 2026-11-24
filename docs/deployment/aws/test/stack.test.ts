import * as cdk from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import { CertificateStack } from '../lib/stacks/certificate-stack';
import { NetworkStack } from '../lib/stacks/network-stack';
import { RepositoryStack } from '../lib/stacks/repository-stack';

const env = {
  account: '123456789012',
  region: 'eu-west-2',
};

describe('Oky CDK stacks', () => {
  test('network stack creates one AZ for development', () => {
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
});
