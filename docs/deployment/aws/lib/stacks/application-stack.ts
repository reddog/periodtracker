import {
  Annotations,
  CfnOutput,
  CfnParameter,
  Duration,
  Fn,
  RemovalPolicy,
  Stack,
  StackProps,
} from 'aws-cdk-lib';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as ecr from 'aws-cdk-lib/aws-ecr';
import * as ecs from 'aws-cdk-lib/aws-ecs';
import * as elbv2 from 'aws-cdk-lib/aws-elasticloadbalancingv2';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as logs from 'aws-cdk-lib/aws-logs';
import * as acm from 'aws-cdk-lib/aws-certificatemanager';
import * as secretsmanager from 'aws-cdk-lib/aws-secretsmanager';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import { Construct } from 'constructs';
import { DEFAULT_IMAGE_TAG, DeploymentMode, TASK_SECRET_NAMES } from '../config';

export interface ApplicationStackProps extends StackProps {
  readonly deploymentMode: DeploymentMode;
  readonly environmentName: string;
  readonly apiDomainName: string;
  readonly cmsDomainName: string;
  readonly apiImageTag?: string;
  readonly cmsImageTag?: string;
  readonly vpcCidr: string;
  readonly regionalCertificateArn?: string;
  readonly cloudFrontEnabled?: boolean;
}

export class ApplicationStack extends Stack {
  public readonly loadBalancer: elbv2.ApplicationLoadBalancer;
  public readonly loadBalancerSecurityGroup: ec2.SecurityGroup;

  constructor(scope: Construct, id: string, props: ApplicationStackProps) {
    super(scope, id, props);

    const vpcId = ssm.StringParameter.valueForStringParameter(this, '/oky/network/vpc-id');
    const publicSubnetIds = Fn.split(',', ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/network/public-subnet-ids',
    ));
    const availabilityZones = [
      Fn.select(0, Fn.getAzs(this.region)),
      Fn.select(1, Fn.getAzs(this.region)),
    ];

    const vpc = ec2.Vpc.fromVpcAttributes(this, 'Vpc', {
      vpcId,
      vpcCidrBlock: props.vpcCidr,
      availabilityZones,
      publicSubnetIds: [
        Fn.select(0, publicSubnetIds),
        Fn.select(1, publicSubnetIds),
      ],
    });
    for (const subnet of vpc.publicSubnets) {
      Annotations.of(subnet).acknowledgeWarning(
        '@aws-cdk/aws-ec2:noSubnetRouteTableId',
      );
    }

    const apiTaskSecurityGroup = new ec2.SecurityGroup(this, 'ApiTaskSecurityGroup', {
      vpc,
      description: 'Network access for the API ECS task.',
      allowAllOutbound: true,
    });
    const cmsTaskSecurityGroup = new ec2.SecurityGroup(this, 'CmsTaskSecurityGroup', {
      vpc,
      description: 'Network access for the CMS ECS task.',
      allowAllOutbound: true,
    });

    new ssm.StringParameter(this, 'ApiTaskSecurityGroupIdParameter', {
      parameterName: '/oky/application/api-task-security-group-id',
      stringValue: apiTaskSecurityGroup.securityGroupId,
    });
    new ssm.StringParameter(this, 'CmsTaskSecurityGroupIdParameter', {
      parameterName: '/oky/application/cms-task-security-group-id',
      stringValue: cmsTaskSecurityGroup.securityGroupId,
    });

    const databaseSecurityGroupId = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/database/security-group-id',
    );
    const databaseSecurityGroup = ec2.SecurityGroup.fromSecurityGroupId(
      this,
      'DatabaseSecurityGroup',
      databaseSecurityGroupId,
    );
    databaseSecurityGroup.addIngressRule(apiTaskSecurityGroup, ec2.Port.tcp(5432));
    databaseSecurityGroup.addIngressRule(cmsTaskSecurityGroup, ec2.Port.tcp(5432));

    const apiRepositoryUri = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/ecr/api-repository-uri',
    );
    const cmsRepositoryUri = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/ecr/cms-repository-uri',
    );
    const apiRepository = ecr.Repository.fromRepositoryName(
      this,
      'ApiRepository',
      apiRepositoryUri.split('/').slice(-2).join('/'),
    );
    const cmsRepository = ecr.Repository.fromRepositoryName(
      this,
      'CmsRepository',
      cmsRepositoryUri.split('/').slice(-2).join('/'),
    );

    const apiDomainName = new CfnParameter(this, 'ApiServiceDomainName', {
      type: 'String',
      default: props.apiDomainName,
      description: 'Domain name for the API service.',
    });
    const cmsDomainName = new CfnParameter(this, 'CmsServiceDomainName', {
      type: 'String',
      default: props.cmsDomainName,
      description: 'Domain name for the CMS service.',
    });
    const apiDesiredCount = new CfnParameter(this, 'ApiServiceDesiredCount', {
      type: 'Number',
      default: props.deploymentMode === 'production' ? 2 : 1,
      minValue: 0,
      maxValue: 10,
    });
    const cmsDesiredCount = new CfnParameter(this, 'CmsServiceDesiredCount', {
      type: 'Number',
      default: props.deploymentMode === 'production' ? 2 : 1,
      minValue: 0,
      maxValue: 10,
    });
    const apiCpu = new CfnParameter(this, 'ApiServiceCpu', {
      type: 'Number',
      default: 512,
      minValue: 128,
      maxValue: 1024,
    });
    const apiMemory = new CfnParameter(this, 'ApiServiceMemory', {
      type: 'Number',
      default: 1024,
      minValue: 512,
      maxValue: 4096,
    });
    const cmsCpu = new CfnParameter(this, 'CmsServiceCpu', {
      type: 'Number',
      default: 512,
      minValue: 128,
      maxValue: 1024,
    });
    const cmsMemory = new CfnParameter(this, 'CmsServiceMemory', {
      type: 'Number',
      default: 1024,
      minValue: 512,
      maxValue: 4096,
    });
    const databaseSchema = new CfnParameter(this, 'DatabaseSchema', {
      type: 'String',
      default: 'oky_en',
    });
    const deleteAccountUrl = new CfnParameter(this, 'DeleteAccountUrl', {
      type: 'String',
      default: `https://${props.apiDomainName}/delete-account`,
    });
    const nodeEnv = new CfnParameter(this, 'NodeEnv', {
      type: 'String',
      default: props.deploymentMode === 'production' ? 'production' : 'development',
    });
    const apiImageTag = new CfnParameter(this, 'ApiImageTag', {
      type: 'String',
      default: props.apiImageTag || DEFAULT_IMAGE_TAG,
      description: 'Tag of the API image in the deployment ECR repository.',
    });
    const cmsImageTag = new CfnParameter(this, 'CmsImageTag', {
      type: 'String',
      default: props.cmsImageTag || DEFAULT_IMAGE_TAG,
      description: 'Tag of the CMS image in the deployment ECR repository.',
    });

    const logRetention = props.deploymentMode === 'production'
      ? logs.RetentionDays.ONE_YEAR
      : logs.RetentionDays.ONE_WEEK;
    const logRemovalPolicy = props.deploymentMode === 'production'
      ? RemovalPolicy.RETAIN
      : RemovalPolicy.DESTROY;

    const apiLogGroup = new logs.LogGroup(this, 'ApiLogGroup', {
      logGroupName: '/ecs/oky-api',
      retention: logRetention,
      removalPolicy: logRemovalPolicy,
    });
    const cmsLogGroup = new logs.LogGroup(this, 'CmsLogGroup', {
      logGroupName: '/ecs/oky-cms',
      retention: logRetention,
      removalPolicy: logRemovalPolicy,
    });

    const apiExecutionRole = createExecutionRole(this, 'ApiTaskExecutionRole');
    const cmsExecutionRole = createExecutionRole(this, 'CmsTaskExecutionRole');

    const applicationSecret = secretsmanager.Secret.fromSecretNameV2(
      this,
      'ApplicationSecret',
      TASK_SECRET_NAMES.apiApplicationSecret,
    );
    const passportSecret = secretsmanager.Secret.fromSecretNameV2(
      this,
      'PassportSecret',
      TASK_SECRET_NAMES.cmsPassportSecret,
    );
    const googleCredentialsSecret = secretsmanager.Secret.fromSecretNameV2(
      this,
      'GoogleCredentialsSecret',
      TASK_SECRET_NAMES.cmsGoogleApplicationCredentials,
    );
    const firebaseSecret = secretsmanager.Secret.fromSecretNameV2(
      this,
      'FirebaseSecret',
      TASK_SECRET_NAMES.cmsFirebaseServiceAccount,
    );
    const databaseCredentialsSecretArn = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/database/credentials-secret-arn',
    );
    const databaseCredentialsSecret = secretsmanager.Secret.fromSecretCompleteArn(
      this,
      'DatabaseCredentialsSecret',
      databaseCredentialsSecretArn,
    );

    applicationSecret.grantRead(apiExecutionRole);
    passportSecret.grantRead(cmsExecutionRole);
    googleCredentialsSecret.grantRead(cmsExecutionRole);
    firebaseSecret.grantRead(cmsExecutionRole);
    databaseCredentialsSecret.grantRead(apiExecutionRole);
    databaseCredentialsSecret.grantRead(cmsExecutionRole);

    const databaseHost = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/database/endpoint',
    );
    const databasePort = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/database/port',
    );

    const ecsCluster = new ecs.Cluster(this, 'EcsCluster', {
      vpc,
      clusterName: 'oky-ecs-cluster',
      enableFargateCapacityProviders: true,
    });
    const apiAndCmsSubnets = props.deploymentMode === 'production'
      ? { subnetType: ec2.SubnetType.PUBLIC }
      : { subnets: [vpc.publicSubnets[0]] };

    const apiTask = new ecs.FargateTaskDefinition(this, 'ApiTaskDefinition', {
      family: 'oky-ecs-api-task',
      cpu: apiCpu.valueAsNumber,
      memoryLimitMiB: apiMemory.valueAsNumber,
      runtimePlatform: {
        operatingSystemFamily: ecs.OperatingSystemFamily.LINUX,
        cpuArchitecture: ecs.CpuArchitecture.X86_64,
      },
      executionRole: apiExecutionRole,
    });
    const apiContainer = apiTask.addContainer('ApiContainer', {
      image: ecs.ContainerImage.fromEcrRepository(apiRepository, apiImageTag.valueAsString),
      logging: ecs.LogDrivers.awsLogs({ logGroup: apiLogGroup, streamPrefix: 'api' }),
      environment: {
        NODE_ENV: nodeEnv.valueAsString,
        DELETE_ACCOUNT_URL: deleteAccountUrl.valueAsString,
        API_PORT: '3000',
        DATABASE_TYPE: 'postgres',
        DATABASE_SYNCHRONIZE: 'false',
        DATABASE_LOGGING: 'true',
        DATABASE_HOST: databaseHost,
        DATABASE_PORT: databasePort,
        DATABASE_NAME: 'oky',
        DATABASE_SCHEMA: databaseSchema.valueAsString,
        USE_AVATAR_CUSTOMIZATION: 'true',
      },
      secrets: {
        APPLICATION_SECRET: ecs.Secret.fromSecretsManager(applicationSecret),
        DATABASE_USERNAME: ecs.Secret.fromSecretsManager(databaseCredentialsSecret, 'username'),
        DATABASE_PASSWORD: ecs.Secret.fromSecretsManager(databaseCredentialsSecret, 'password'),
      },
    });
    apiContainer.addPortMappings({ containerPort: 3000, protocol: ecs.Protocol.TCP });

    const cmsTask = new ecs.FargateTaskDefinition(this, 'CmsTaskDefinition', {
      family: 'oky-ecs-cms-task',
      cpu: cmsCpu.valueAsNumber,
      memoryLimitMiB: cmsMemory.valueAsNumber,
      runtimePlatform: {
        operatingSystemFamily: ecs.OperatingSystemFamily.LINUX,
        cpuArchitecture: ecs.CpuArchitecture.X86_64,
      },
      executionRole: cmsExecutionRole,
    });
    const cmsContainer = cmsTask.addContainer('CmsContainer', {
      image: ecs.ContainerImage.fromEcrRepository(cmsRepository, cmsImageTag.valueAsString),
      logging: ecs.LogDrivers.awsLogs({ logGroup: cmsLogGroup, streamPrefix: 'cms' }),
      environment: {
        NODE_ENV: nodeEnv.valueAsString,
        DATABASE_TYPE: 'postgres',
        DATABASE_SYNCHRONIZE: 'false',
        DATABASE_LOGGING: 'false',
        DATABASE_HOST: databaseHost,
        DATABASE_PORT: databasePort,
        DATABASE_NAME: 'oky',
        DATABASE_SCHEMA: databaseSchema.valueAsString,
      },
      secrets: {
        PASSPORT_SECRET: ecs.Secret.fromSecretsManager(passportSecret),
        GOOGLE_APPLICATION_CREDENTIALS: ecs.Secret.fromSecretsManager(googleCredentialsSecret),
        FIREBASE_SERVICE_ACCOUNT_BASE64: ecs.Secret.fromSecretsManager(firebaseSecret),
        DATABASE_USERNAME: ecs.Secret.fromSecretsManager(databaseCredentialsSecret, 'username'),
        DATABASE_PASSWORD: ecs.Secret.fromSecretsManager(databaseCredentialsSecret, 'password'),
      },
    });
    cmsContainer.addPortMappings({ containerPort: 5000, protocol: ecs.Protocol.TCP });

    const apiService = new ecs.FargateService(this, 'ApiService', {
      cluster: ecsCluster,
      taskDefinition: apiTask,
      desiredCount: apiDesiredCount.valueAsNumber,
      assignPublicIp: true,
      securityGroups: [apiTaskSecurityGroup],
      vpcSubnets: apiAndCmsSubnets,
      healthCheckGracePeriod: Duration.seconds(60),
      circuitBreaker: { rollback: true },
      minHealthyPercent: 100,
      maxHealthyPercent: 200,
    });
    const cmsService = new ecs.FargateService(this, 'CmsService', {
      cluster: ecsCluster,
      taskDefinition: cmsTask,
      desiredCount: cmsDesiredCount.valueAsNumber,
      assignPublicIp: true,
      securityGroups: [cmsTaskSecurityGroup],
      vpcSubnets: apiAndCmsSubnets,
      healthCheckGracePeriod: Duration.seconds(60),
      circuitBreaker: { rollback: true },
      minHealthyPercent: 100,
      maxHealthyPercent: 200,
    });

    configureAutoscaling(apiService, 'ApiAutoScaling', props.deploymentMode);
    configureAutoscaling(cmsService, 'CmsAutoScaling', props.deploymentMode);

    const apiTargetGroup = new elbv2.ApplicationTargetGroup(this, 'ApiTargetGroup', {
      vpc,
      port: 3000,
      protocol: elbv2.ApplicationProtocol.HTTP,
      targetType: elbv2.TargetType.IP,
      healthCheck: { path: '/health', interval: Duration.seconds(30) },
    });
    const cmsTargetGroup = new elbv2.ApplicationTargetGroup(this, 'CmsTargetGroup', {
      vpc,
      port: 5000,
      protocol: elbv2.ApplicationProtocol.HTTP,
      targetType: elbv2.TargetType.IP,
      healthCheck: { path: '/health', interval: Duration.seconds(30) },
    });
    apiService.attachToApplicationTargetGroup(apiTargetGroup);
    cmsService.attachToApplicationTargetGroup(cmsTargetGroup);

    this.loadBalancerSecurityGroup = new ec2.SecurityGroup(this, 'LoadBalancerSecurityGroup', {
      vpc,
      description: 'Internet-facing traffic for the Oky ALB.',
      allowAllOutbound: true,
    });
    if (!props.cloudFrontEnabled) {
      this.loadBalancerSecurityGroup.addIngressRule(ec2.Peer.anyIpv4(), ec2.Port.tcp(80));
      this.loadBalancerSecurityGroup.addIngressRule(ec2.Peer.anyIpv4(), ec2.Port.tcp(443));
    }

    this.loadBalancer = new elbv2.ApplicationLoadBalancer(this, 'LoadBalancer', {
      vpc,
      internetFacing: true,
      securityGroup: this.loadBalancerSecurityGroup,
      vpcSubnets: { subnets: vpc.publicSubnets },
    });

    if (props.regionalCertificateArn) {
      const certificate = acm.Certificate.fromCertificateArn(
        this,
        'LoadBalancerCertificate',
        props.regionalCertificateArn,
      );
      const httpListener = this.loadBalancer.addListener('HttpListener', {
        port: 80,
        defaultAction: elbv2.ListenerAction.redirect({
          protocol: 'HTTPS',
          port: '443',
          permanent: true,
        }),
      });
      const httpsListener = this.loadBalancer.addListener('HttpsListener', {
        port: 443,
        certificates: [certificate],
        defaultAction: elbv2.ListenerAction.forward([apiTargetGroup]),
      });
      httpsListener.addAction('ApiRule', {
        priority: 1,
        conditions: [elbv2.ListenerCondition.hostHeaders([apiDomainName.valueAsString])],
        action: elbv2.ListenerAction.forward([apiTargetGroup]),
      });
      httpsListener.addAction('CmsRule', {
        priority: 2,
        conditions: [elbv2.ListenerCondition.hostHeaders([cmsDomainName.valueAsString])],
        action: elbv2.ListenerAction.forward([cmsTargetGroup]),
      });
      httpListener.node.addDependency(httpsListener);
    } else {
      const httpListener = this.loadBalancer.addListener('HttpListener', {
        port: 80,
        defaultAction: elbv2.ListenerAction.forward([apiTargetGroup]),
      });
      httpListener.addAction('ApiRule', {
        priority: 1,
        conditions: [elbv2.ListenerCondition.hostHeaders([apiDomainName.valueAsString])],
        action: elbv2.ListenerAction.forward([apiTargetGroup]),
      });
      httpListener.addAction('CmsRule', {
        priority: 2,
        conditions: [elbv2.ListenerCondition.hostHeaders([cmsDomainName.valueAsString])],
        action: elbv2.ListenerAction.forward([cmsTargetGroup]),
      });
    }

    new ssm.StringParameter(this, 'LoadBalancerDnsParameter', {
      parameterName: '/oky/application/load-balancer-dns-name',
      stringValue: this.loadBalancer.loadBalancerDnsName,
    });
    new ssm.StringParameter(this, 'LoadBalancerSecurityGroupIdParameter', {
      parameterName: '/oky/application/load-balancer-security-group-id',
      stringValue: this.loadBalancerSecurityGroup.securityGroupId,
    });

    new CfnOutput(this, 'VpcId', { value: vpc.vpcId });
    new CfnOutput(this, 'EcsClusterName', { value: ecsCluster.clusterName });
    new CfnOutput(this, 'ApiRepositoryUri', { value: apiRepository.repositoryUri });
    new CfnOutput(this, 'CmsRepositoryUri', { value: cmsRepository.repositoryUri });
    new CfnOutput(this, 'LoadBalancerDnsName', {
      value: this.loadBalancer.loadBalancerDnsName,
    });
  }
}

function createExecutionRole(scope: Construct, id: string): iam.Role {
  return new iam.Role(scope, id, {
    assumedBy: new iam.ServicePrincipal('ecs-tasks.amazonaws.com'),
    managedPolicies: [
      iam.ManagedPolicy.fromAwsManagedPolicyName(
        'service-role/AmazonECSTaskExecutionRolePolicy',
      ),
    ],
  });
}

function configureAutoscaling(
  service: ecs.FargateService,
  id: string,
  mode: DeploymentMode,
): void {
  const scaling = service.autoScaleTaskCount({
    minCapacity: mode === 'production' ? 2 : 1,
    maxCapacity: mode === 'production' ? 10 : 3,
  });
  scaling.scaleOnCpuUtilization(`${id}Cpu`, {
    targetUtilizationPercent: 70,
    scaleInCooldown: Duration.seconds(300),
    scaleOutCooldown: Duration.seconds(60),
  });
  scaling.scaleOnMemoryUtilization(`${id}Memory`, {
    targetUtilizationPercent: 75,
    scaleInCooldown: Duration.seconds(300),
    scaleOutCooldown: Duration.seconds(60),
  });
}
