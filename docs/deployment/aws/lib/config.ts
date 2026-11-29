export type DeploymentMode = 'development' | 'production';

export interface DeploymentConfig {
  readonly environmentName: string;
  readonly deploymentMode: DeploymentMode;
  readonly accountId: string;
  readonly region: string;
  readonly availabilityZoneCount: 1 | 2;
  readonly vpcCidr: string;
  readonly apiDomainName: string;
  readonly cmsDomainName: string;
  readonly certificateArns?: {
    readonly regional?: string;
  };
}

export const DEVELOPMENT_VPC_CIDR = '10.10.0.0/16';
export const DEFAULT_REGION = 'eu-west-2';
export const DEFAULT_API_DOMAIN = 'api-dev.okyapp.info';
export const DEFAULT_CMS_DOMAIN = 'cms-dev.okyapp.info';
export const DEFAULT_IMAGE_TAG = 'latest';
export const PGSSLMODE = 'no-verify';
export const API_NODE_OPTIONS = '';
export const CMS_NODE_OPTIONS = '--max-old-space-size=768';
export const API_HEALTH_CHECK_PATH = '/';
export const CMS_HEALTH_CHECK_PATH = '/health/live';

export const TASK_SECRET_NAMES = {
  databaseCredentials: '/oky/database/credentials',
  apiApplicationSecret: '/oky/api/application-secret',
  cmsPassportSecret: '/oky/cms/passport-secret',
  cmsGoogleApplicationCredentials: '/oky/cms/google-application-credentials',
  cmsFirebaseServiceAccount: '/oky/cms/firebase-service-account-base64',
} as const;

export const TASK_SECRET_ARN_PARAMETERS = {
  apiApplicationSecret: '/oky/api/application-secret-arn',
  cmsPassportSecret: '/oky/cms/passport-secret-arn',
  cmsGoogleApplicationCredentials: '/oky/cms/google-application-credentials-arn',
  cmsFirebaseServiceAccount: '/oky/cms/firebase-service-account-base64-arn',
  databaseCredentials: '/oky/database/credentials-secret-arn',
  databaseStorageKey: '/oky/database/storage-key-arn',
} as const;
