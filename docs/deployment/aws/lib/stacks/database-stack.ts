import { Duration, RemovalPolicy, Stack, StackProps } from 'aws-cdk-lib';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as kms from 'aws-cdk-lib/aws-kms';
import * as rds from 'aws-cdk-lib/aws-rds';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import { Construct } from 'constructs';
import { DeploymentMode, TASK_SECRET_NAMES } from '../config';

export interface DatabaseStackProps extends StackProps {
  readonly deploymentMode: DeploymentMode;
  readonly environmentName: string;
  readonly availabilityZoneCount: 1 | 2;
  readonly vpcCidr: string;
  readonly minCapacity: number;
  readonly maxCapacity: number;
  readonly autoPauseDurationSeconds: number;
  readonly backupRetentionDays: number;
}

export class DatabaseStack extends Stack {
  constructor(scope: Construct, id: string, props: DatabaseStackProps) {
    super(scope, id, props);

    const vpcId = ssm.StringParameter.valueForStringParameter(this, '/oky/network/vpc-id');
    const privateSubnetIds = ssm.StringParameter.valueForStringParameter(this, '/oky/network/private-subnet-ids')
      .split(',');
    const availabilityZones = ssm.StringParameter.valueForStringParameter(this, '/oky/network/availability-zones')
      .split(',');

    const vpc = ec2.Vpc.fromVpcAttributes(this, 'Vpc', {
      vpcId,
      vpcCidrBlock: props.vpcCidr,
      availabilityZones,
      isolatedSubnetIds: privateSubnetIds,
    });

    const databaseStorageKey = new kms.Key(this, 'DatabaseStorageKey', {
      alias: `alias/oky-${props.environmentName}-database`,
      description: 'CMK for encrypting the Oky database.',
      enableKeyRotation: true,
      removalPolicy: props.deploymentMode === 'production'
        ? RemovalPolicy.RETAIN
        : RemovalPolicy.DESTROY,
    });

    const databaseSecurityGroup = new ec2.SecurityGroup(this, 'DatabaseSecurityGroup', {
      vpc,
      description: 'PostgreSQL access from Oky ECS tasks.',
      allowAllOutbound: false,
    });

    const readers = props.availabilityZoneCount > 1
      ? [rds.ClusterInstance.serverlessV2('reader', {
        availabilityZone: availabilityZones[1],
        enablePerformanceInsights: true,
        performanceInsightRetention: rds.PerformanceInsightRetention.DEFAULT,
        scaleWithWriter: true,
      })]
      : [];

    const database = new rds.DatabaseCluster(this, 'Database', {
      engine: rds.DatabaseClusterEngine.auroraPostgres({
        version: rds.AuroraPostgresEngineVersion.VER_16_11,
      }),
      credentials: rds.Credentials.fromGeneratedSecret('clusteradmin', {
        secretName: TASK_SECRET_NAMES.databaseCredentials,
        encryptionKey: databaseStorageKey,
      }),
      defaultDatabaseName: 'oky',
      writer: rds.ClusterInstance.serverlessV2('writer', {
        availabilityZone: availabilityZones[0],
        enablePerformanceInsights: true,
        performanceInsightRetention: rds.PerformanceInsightRetention.DEFAULT,
      }),
      readers,
      vpc,
      vpcSubnets: { subnetType: ec2.SubnetType.PRIVATE_ISOLATED },
      securityGroups: [databaseSecurityGroup],
      serverlessV2MinCapacity: props.minCapacity,
      serverlessV2MaxCapacity: props.maxCapacity,
      serverlessV2AutoPauseDuration: Duration.seconds(props.autoPauseDurationSeconds),
      enablePerformanceInsights: true,
      performanceInsightRetention: rds.PerformanceInsightRetention.DEFAULT,
      databaseInsightsMode: rds.DatabaseInsightsMode.STANDARD,
      engineLifecycleSupport: rds.EngineLifecycleSupport.OPEN_SOURCE_RDS_EXTENDED_SUPPORT_DISABLED,
      backup: {
        retention: Duration.days(props.backupRetentionDays),
        preferredWindow: '02:00-03:00',
      },
      storageEncrypted: true,
      storageEncryptionKey: databaseStorageKey,
      deletionProtection: props.deploymentMode === 'production',
      removalPolicy: props.deploymentMode === 'production'
        ? RemovalPolicy.SNAPSHOT
        : RemovalPolicy.DESTROY,
    });

    new ssm.StringParameter(this, 'DatabaseEndpointParameter', {
      parameterName: '/oky/database/endpoint',
      stringValue: database.clusterEndpoint.hostname,
    });
    new ssm.StringParameter(this, 'DatabasePortParameter', {
      parameterName: '/oky/database/port',
      stringValue: database.clusterEndpoint.port.toString(),
    });
    new ssm.StringParameter(this, 'DatabaseCredentialsSecretArnParameter', {
      parameterName: '/oky/database/credentials-secret-arn',
      stringValue: database.secret!.secretArn,
    });
    new ssm.StringParameter(this, 'DatabaseSecurityGroupIdParameter', {
      parameterName: '/oky/database/security-group-id',
      stringValue: databaseSecurityGroup.securityGroupId,
    });
  }
}
