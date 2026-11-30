import { Annotations, CfnOutput, Stack, StackProps } from 'aws-cdk-lib';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import { Construct } from 'constructs';

export interface DatabaseBastionStackProps extends StackProps {
  readonly environmentName: string;
  readonly vpcCidr: string;
}

export class DatabaseBastionStack extends Stack {
  public readonly instance: ec2.Instance;

  constructor(scope: Construct, id: string, props: DatabaseBastionStackProps) {
    super(scope, id, props);

    const vpcId = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/network/vpc-id',
    );
    const privateSubnet0Id = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/network/private-subnet-0-id',
    );
    const databaseSecurityGroupId = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/database/security-group-id',
    );
    const endpointSecurityGroupId = ssm.StringParameter.valueForStringParameter(
      this,
      '/oky/network/endpoint-security-group-id',
    );

    const vpc = ec2.Vpc.fromVpcAttributes(this, 'Vpc', {
      vpcId,
      vpcCidrBlock: props.vpcCidr,
      availabilityZones: [
        ssm.StringParameter.valueForStringParameter(
          this,
          '/oky/network/availability-zone-0',
        ),
      ],
      privateSubnetIds: [privateSubnet0Id],
    });
    for (const subnet of vpc.privateSubnets) {
      Annotations.of(subnet).acknowledgeWarning(
        '@aws-cdk/aws-ec2:noSubnetRouteTableId',
      );
    }

    const bastionSecurityGroup = new ec2.SecurityGroup(this, 'BastionSecurityGroup', {
      vpc,
      description: 'Session Manager database bastion with no inbound access.',
      allowAllOutbound: true,
    });

    const endpointSecurityGroup = ec2.SecurityGroup.fromSecurityGroupId(
      this,
      'VpcEndpointSecurityGroup',
      endpointSecurityGroupId,
    );
    for (const service of [
      ec2.InterfaceVpcEndpointAwsService.SSM,
      ec2.InterfaceVpcEndpointAwsService.SSM_MESSAGES,
      ec2.InterfaceVpcEndpointAwsService.EC2_MESSAGES,
    ]) {
      vpc.addInterfaceEndpoint(
        `Bastion${service.shortName.replace(/[^a-zA-Z0-9]/g, '')}Endpoint`,
        {
          service,
          subnets: { subnets: [vpc.privateSubnets[0]] },
          securityGroups: [endpointSecurityGroup],
          privateDnsEnabled: true,
        },
      );
    }

    const databaseSecurityGroup = ec2.SecurityGroup.fromSecurityGroupId(
      this,
      'DatabaseSecurityGroup',
      databaseSecurityGroupId,
    );
    databaseSecurityGroup.addIngressRule(
      bastionSecurityGroup,
      ec2.Port.tcp(5432),
      'PostgreSQL access from the database bastion.',
    );

    this.instance = new ec2.Instance(this, 'DatabaseBastion', {
      vpc,
      vpcSubnets: { subnets: [vpc.privateSubnets[0]] },
      instanceType: ec2.InstanceType.of(
        ec2.InstanceClass.T4G,
        ec2.InstanceSize.NANO,
      ),
      machineImage: ec2.MachineImage.latestAmazonLinux2023({
        cpuType: ec2.AmazonLinuxCpuType.ARM_64,
      }),
      securityGroup: bastionSecurityGroup,
      requireImdsv2: true,
      ssmSessionPermissions: true,
      instanceName: `Oky-${props.environmentName}-database-bastion`,
      blockDevices: [{
        deviceName: '/dev/xvda',
        volume: ec2.BlockDeviceVolume.ebs(8, {
          deleteOnTermination: true,
          encrypted: true,
          volumeType: ec2.EbsDeviceVolumeType.GP3,
        }),
      }],
      instanceInitiatedShutdownBehavior: ec2.InstanceInitiatedShutdownBehavior.STOP,
    });

    this.instance.role.addManagedPolicy(
      iam.ManagedPolicy.fromAwsManagedPolicyName('CloudWatchAgentServerPolicy'),
    );
    this.instance.addUserData(
      '/sbin/shutdown -h now',
    );

    new ssm.StringParameter(this, 'BastionInstanceIdParameter', {
      parameterName: '/oky/database/bastion-instance-id',
      stringValue: this.instance.instanceId,
    });
    new ssm.StringParameter(this, 'BastionSecurityGroupIdParameter', {
      parameterName: '/oky/database/bastion-security-group-id',
      stringValue: bastionSecurityGroup.securityGroupId,
    });

    new CfnOutput(this, 'DatabaseBastionInstanceId', {
      value: this.instance.instanceId,
    });
  }
}
