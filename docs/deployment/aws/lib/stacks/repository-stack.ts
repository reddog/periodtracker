import { Duration, RemovalPolicy, Stack, StackProps } from 'aws-cdk-lib';
import * as ecr from 'aws-cdk-lib/aws-ecr';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import { Construct } from 'constructs';
import { DeploymentMode } from '../config';

export interface RepositoryStackProps extends StackProps {
  readonly environmentName: string;
  readonly deploymentMode: DeploymentMode;
}

export class RepositoryStack extends Stack {
  constructor(scope: Construct, id: string, props: RepositoryStackProps) {
    super(scope, id, props);

    const removalPolicy = props.deploymentMode === 'production'
      ? RemovalPolicy.RETAIN
      : RemovalPolicy.DESTROY;
    const retainedImageCount = props.deploymentMode === 'production' ? 30 : 10;

    const apiRepository = createRepository(this, 'ApiRepository', 'oky/api', retainedImageCount, removalPolicy);
    const cmsRepository = createRepository(this, 'CmsRepository', 'oky/cms', retainedImageCount, removalPolicy);

    new ssm.StringParameter(this, 'ApiRepositoryUriParameter', {
      parameterName: '/oky/ecr/api-repository-uri',
      stringValue: apiRepository.repositoryUri,
    });
    new ssm.StringParameter(this, 'CmsRepositoryUriParameter', {
      parameterName: '/oky/ecr/cms-repository-uri',
      stringValue: cmsRepository.repositoryUri,
    });
  }
}

function createRepository(
  scope: Construct,
  id: string,
  repositoryName: string,
  retainedImageCount: number,
  removalPolicy: RemovalPolicy,
): ecr.Repository {
  const repository = new ecr.Repository(scope, id, {
    repositoryName,
    imageTagMutability: ecr.TagMutability.MUTABLE,
    imageScanOnPush: true,
    removalPolicy,
  });
  repository.addLifecycleRule({
    rulePriority: 1,
    description: 'Remove untagged images after seven days',
    tagStatus: ecr.TagStatus.UNTAGGED,
    maxImageAge: Duration.days(7),
  });
  repository.addLifecycleRule({
    rulePriority: 2,
    description: 'Retain a bounded number of tagged images',
    tagStatus: ecr.TagStatus.TAGGED,
    tagPrefixList: ['release-', 'sha-'],
    maxImageCount: retainedImageCount,
  });
  return repository;
}
