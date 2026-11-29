import {
  Annotations,
  Duration,
  Fn,
  RemovalPolicy,
  Stack,
  StackProps,
} from 'aws-cdk-lib';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as kms from 'aws-cdk-lib/aws-kms';
import * as rds from 'aws-cdk-lib/aws-rds';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import { Construct } from 'constructs';
import { DeploymentMode, TASK_SECRET_NAMES } from '../config';

function resolveAuroraPostgresEngineVersion(
  version: string,
): rds.AuroraPostgresEngineVersion {
  if (!/^\d+\.\d+$/.test(version)) {
    throw new Error(`Invalid PostgreSQL version "${version}". Use a value such as "17.9".`);
  }

  switch (version) {
    case '16.11':
      return rds.AuroraPostgresEngineVersion.VER_16_11;
    case '17.9':
      return rds.AuroraPostgresEngineVersion.VER_17_9;
  }

  const majorVersion = version.split('.')[0];
  return rds.AuroraPostgresEngineVersion.of(version, majorVersion);
}

export interface DatabaseStackProps extends StackProps {
  readonly deploymentMode: DeploymentMode;
  readonly environmentName: string;
  readonly availabilityZoneCount: 1 | 2;
  readonly vpcCidr: string;
  readonly postgresVersion?: string;
  readonly minCapacity: number;
  readonly maxCapacity: number;
  readonly autoPauseDurationSeconds: number;
  readonly backupRetentionDays: number;
}

export class DatabaseStack extends Stack {
  constructor(scope: Construct, id: string, props: DatabaseStackProps) {
    super(scope, id, props);
    const postgresVersion = props.postgresVersion?.trim() || '17.9';
    const postgresEngineVersion = resolveAuroraPostgresEngineVersion(postgresVersion);

    const vpcId = ssm.StringParameter.valueForStringParameter(this, '/oky/network/vpc-id');
    const privateSubnet0Id = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/network/private-subnet-0-id',
    );
    const privateSubnet1Id = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/network/private-subnet-1-id',
    );
    const privateSubnetIds = [privateSubnet0Id, privateSubnet1Id];
    const availabilityZone0 = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/network/availability-zone-0',
    );
    const availabilityZones = [
      availabilityZone0,
      props.deploymentMode === 'production'
        ? ssm.StringParameter.valueForStringParameter(
          this,
          '/oky/network/availability-zone-1',
        )
        : Fn.select(1, Fn.getAzs(this.region)),
    ];

    const vpc = ec2.Vpc.fromVpcAttributes(this, 'Vpc', {
      vpcId,
      vpcCidrBlock: props.vpcCidr,
      availabilityZones,
      privateSubnetIds,
    });
    for (const subnet of vpc.privateSubnets) {
      Annotations.of(subnet).acknowledgeWarning(
        '@aws-cdk/aws-ec2:noSubnetRouteTableId',
      );
    }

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

    const readers = props.deploymentMode === 'production'
      ? [rds.ClusterInstance.serverlessV2('reader', {
        availabilityZone: availabilityZones[1],
        enablePerformanceInsights: true,
        performanceInsightRetention: rds.PerformanceInsightRetention.DEFAULT,
        scaleWithWriter: true,
      })]
      : [];

    const database = new rds.DatabaseCluster(this, 'Database', {
      engine: rds.DatabaseClusterEngine.auroraPostgres({
        version: postgresEngineVersion,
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
      vpcSubnets: { subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS },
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
    new ssm.StringParameter(this, 'DatabaseStorageKeyArnParameter', {
      parameterName: '/oky/database/storage-key-arn',
      stringValue: databaseStorageKey.keyArn,
    });
    new ssm.StringParameter(this, 'DatabaseSecurityGroupIdParameter', {
      parameterName: '/oky/database/security-group-id',
      stringValue: databaseSecurityGroup.securityGroupId,
    });
  }
}
