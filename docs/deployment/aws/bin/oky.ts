#!/usr/bin/env node
import * as cdk from 'aws-cdk-lib';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import {
  DEFAULT_API_DOMAIN,
  DEFAULT_CMS_DOMAIN,
  DEFAULT_IMAGE_TAG,
  DEFAULT_REGION,
  DeploymentMode,
  PGSSLMODE,
  API_NODE_OPTIONS,
  CMS_NODE_OPTIONS,
  API_HEALTH_CHECK_PATH,
  CMS_HEALTH_CHECK_PATH,
} from '../lib/config';
import { ApplicationStack } from '../lib/stacks/application-stack';
import { CertificateStack } from '../lib/stacks/certificate-stack';
import { CloudFrontStack } from '../lib/stacks/cloudfront-stack';
import { DatabaseStack } from '../lib/stacks/database-stack';
import { NetworkStack } from '../lib/stacks/network-stack';
import { RepositoryStack } from '../lib/stacks/repository-stack';

const app = new cdk.App();

const account = requiredEnvironment('CDK_DEFAULT_ACCOUNT');
const region = process.env.CDK_DEFAULT_REGION || DEFAULT_REGION;
const environmentName = process.env.DEPLOYMENT_ENVIRONMENT || 'development';
const deploymentMode = environmentMode(process.env.DEPLOYMENT_MODE);
const availabilityZoneCount = 2;
const vpcCidr = process.env.VPC_CIDR || (deploymentMode === 'production'
  ? '10.20.0.0/16'
  : '10.10.0.0/16');
const apiDomainName = process.env.API_SERVICE_DOMAIN || DEFAULT_API_DOMAIN;
const cmsDomainName = process.env.CMS_SERVICE_DOMAIN || DEFAULT_CMS_DOMAIN;
const apiImageTag = process.env.API_IMAGE_TAG || DEFAULT_IMAGE_TAG;
const cmsImageTag = process.env.CMS_IMAGE_TAG || DEFAULT_IMAGE_TAG;
const regionalCertificateArn = process.env.REGIONAL_CERTIFICATE_ARN || undefined;
const cloudFrontCertificateArn = process.env.CLOUDFRONT_CERTIFICATE_ARN || undefined;
const cloudFrontEnabled = process.env.CLOUDFRONT_ENABLED === 'true';
const cloudFrontPrefixListId = process.env.CLOUDFRONT_PREFIX_LIST_ID || '';
const postgresVersion = process.env.POSTGRES_VERSION || '17.9';
const component = process.env.CDK_COMPONENT || 'all';
const pgSslMode = process.env.PGSSLMODE || PGSSLMODE;
const apiNodeOptions = process.env.API_NODE_OPTIONS || API_NODE_OPTIONS;
const cmsNodeOptions = process.env.CMS_NODE_OPTIONS || CMS_NODE_OPTIONS;
const apiHealthCheckPath = process.env.API_HEALTH_CHECK_PATH || API_HEALTH_CHECK_PATH;
const cmsHealthCheckPath = process.env.CMS_HEALTH_CHECK_PATH || CMS_HEALTH_CHECK_PATH;

const env = { account, region };

if (component === 'all' || component === 'network') {
  new NetworkStack(app, 'OkyNetwork', {
    env,
    environmentName,
    deploymentMode,
    availabilityZoneCount,
    vpcCidr,
  });
}
if (component === 'all' || component === 'ecr') {
  new RepositoryStack(app, 'OkyEcr', {
    env,
    environmentName,
    deploymentMode,
  });
}
if (component === 'all' || component === 'database') {
  new DatabaseStack(app, 'OkyDatabase', {
    env,
    environmentName,
    deploymentMode,
    availabilityZoneCount,
    vpcCidr,
    minCapacity: Number(process.env.DATABASE_MIN_CAPACITY_UNITS || 0),
    maxCapacity: Number(process.env.DATABASE_MAX_CAPACITY_UNITS || 1),
    autoPauseDurationSeconds: Number(process.env.DATABASE_AUTO_PAUSE_DURATION_SECONDS || 300),
    backupRetentionDays: Number(process.env.DATABASE_BACKUP_RETENTION_DAYS
      || (deploymentMode === 'production' ? 35 : 7)),
    postgresVersion,
  });
}

if ((component === 'all' || component === 'certificate')
  && process.env.REGIONAL_CERTIFICATE_REQUEST === 'true') {
  new CertificateStack(app, 'OkyRegionalCertificate', {
    env,
    apiDomainName,
    cmsDomainName,
    deploymentMode,
    parameterName: '/oky/certificate/regional-arn',
  });
}

if ((component === 'all' || component === 'certificate')
  && process.env.CLOUDFRONT_CERTIFICATE_REQUEST === 'true') {
  new CertificateStack(app, 'OkyCloudFrontCertificate', {
    env: { account, region: 'us-east-1' },
    apiDomainName,
    cmsDomainName,
    deploymentMode,
    parameterName: '/oky/certificate/cloudfront-arn',
  });
}

if (component === 'all' || component === 'application') {
  new ApplicationStack(app, 'OkyApplication', {
    env,
    environmentName,
    deploymentMode,
    apiDomainName,
    cmsDomainName,
    apiImageTag,
    cmsImageTag,
    vpcCidr,
    regionalCertificateArn,
    cloudFrontEnabled,
    pgSslMode,
    apiNodeOptions,
    cmsNodeOptions,
    apiHealthCheckPath,
    cmsHealthCheckPath,
  });
}

if ((component === 'all' || component === 'cloudfront') && cloudFrontEnabled) {
  if (!cloudFrontCertificateArn) {
    throw new Error('CLOUDFRONT_CERTIFICATE_ARN is required when CLOUDFRONT_ENABLED=true');
  }
  if (!cloudFrontPrefixListId) {
    throw new Error('CLOUDFRONT_PREFIX_LIST_ID is required when CLOUDFRONT_ENABLED=true');
  }
  const loadBalancerDnsName = ssm.StringParameter.valueForStringParameter(
    app,
    '/oky/application/load-balancer-dns-name',
  );
  const loadBalancerSecurityGroupId = ssm.StringParameter.valueForStringParameter(
    app,
    '/oky/application/load-balancer-security-group-id',
  );
  new CloudFrontStack(app, 'OkyCloudFront', {
    env: { account, region: 'us-east-1' },
    certificateArn: cloudFrontCertificateArn,
    apiDomainName,
    cmsDomainName,
    loadBalancerDnsName,
    loadBalancerSecurityGroupId,
    cloudFrontOriginFacingPrefixListId: cloudFrontPrefixListId,
  });
}

function environmentMode(value?: string): DeploymentMode {
  if (value === 'production') {
    return 'production';
  }
  return 'development';
}

function requiredEnvironment(name: string): string {
  const value = process.env[name];
  if (!value) {
    throw new Error(`${name} is required`);
  }
  return value;
}