import {
  CfnOutput,
  RemovalPolicy,
  Stack,
  StackProps,
  Tags,
} from 'aws-cdk-lib';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import { Construct } from 'constructs';
import { DeploymentMode } from '../config';

export interface NetworkStackProps extends StackProps {
  readonly availabilityZoneCount: 1 | 2;
  readonly vpcCidr: string;
  readonly environmentName: string;
  readonly deploymentMode: DeploymentMode;
}

export class NetworkStack extends Stack {
  constructor(scope: Construct, id: string, props: NetworkStackProps) {
    super(scope, id, props);

    const removalPolicy = props.deploymentMode === 'production'
      ? RemovalPolicy.RETAIN
      : RemovalPolicy.DESTROY;

    const vpc = new ec2.Vpc(this, 'Vpc', {
      vpcName: `Oky-${props.environmentName}`,
      ipAddresses: ec2.IpAddresses.cidr(props.vpcCidr),
      maxAzs: 2,
      natGateways: props.deploymentMode === 'production' ? 2 : 1,
      subnetConfiguration: [
        { name: 'Public', subnetType: ec2.SubnetType.PUBLIC, cidrMask: 24 },
        {
          name: 'Private',
          subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS,
          cidrMask: 20,
        },
      ],
    });

    for (const construct of vpc.publicSubnets) {
      Tags.of(construct).add('Project', 'Oky');
      Tags.of(construct).add('Environment', props.environmentName);
    }
    for (const construct of vpc.privateSubnets) {
      Tags.of(construct).add('Project', 'Oky');
      Tags.of(construct).add('Environment', props.environmentName);
    }

    const endpointSecurityGroup = new ec2.SecurityGroup(this, 'VpcEndpointSecurityGroup', {
      vpc,
      description: 'HTTPS access to AWS interface endpoints.',
      allowAllOutbound: true,
    });
    endpointSecurityGroup.addIngressRule(
      ec2.Peer.ipv4(props.vpcCidr),
      ec2.Port.tcp(443),
      'Allow HTTPS from the VPC.',
    );

    for (const service of [
      ec2.InterfaceVpcEndpointAwsService.CLOUDWATCH_LOGS,
      ec2.InterfaceVpcEndpointAwsService.ECR,
      ec2.InterfaceVpcEndpointAwsService.ECR_DOCKER,
      ec2.InterfaceVpcEndpointAwsService.SECRETS_MANAGER,
    ]) {
      vpc.addInterfaceEndpoint(
        `${service.shortName.replace(/[^a-zA-Z0-9]/g, '')}Endpoint`,
        {
          service,
          subnets: props.deploymentMode === 'development'
            ? { subnets: [vpc.privateSubnets[0]] }
            : { subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS },
          securityGroups: [endpointSecurityGroup],
        },
      );
    }

    new ssm.StringParameter(this, 'VpcIdParameter', {
      parameterName: '/oky/network/vpc-id',
      stringValue: vpc.vpcId,
    });
    new ssm.StringParameter(this, 'VpcCidrParameter', {
      parameterName: '/oky/network/vpc-cidr',
      stringValue: props.vpcCidr,
    });
    new ssm.StringParameter(this, 'PublicSubnetIdsParameter', {
      parameterName: '/oky/network/public-subnet-ids',
      stringValue: cdkCommaJoin(vpc.publicSubnets.map((subnet) => subnet.subnetId)),
    });
    new ssm.StringParameter(this, 'PrivateSubnetIdsParameter', {
      parameterName: '/oky/network/private-subnet-ids',
      stringValue: cdkCommaJoin(vpc.privateSubnets.map((subnet) => subnet.subnetId)),
    });
    new ssm.StringParameter(this, 'PrivateSubnet0IdParameter', {
      parameterName: '/oky/network/private-subnet-0-id',
      stringValue: vpc.privateSubnets[0].subnetId,
    });
    new ssm.StringParameter(this, 'PrivateSubnet1IdParameter', {
      parameterName: '/oky/network/private-subnet-1-id',
      stringValue: vpc.privateSubnets[1].subnetId,
    });
    new ssm.StringParameter(this, 'AvailabilityZonesParameter', {
      parameterName: '/oky/network/availability-zones',
      stringValue: cdkCommaJoin(vpc.availabilityZones),
    });
    new ssm.StringParameter(this, 'AvailabilityZone0Parameter', {
      parameterName: '/oky/network/availability-zone-0',
      stringValue: vpc.availabilityZones[0],
    });
    new ssm.StringParameter(this, 'AvailabilityZone1Parameter', {
      parameterName: '/oky/network/availability-zone-1',
      stringValue: vpc.availabilityZones[1],
    });
    new ssm.StringParameter(this, 'EndpointSecurityGroupIdParameter', {
      parameterName: '/oky/network/endpoint-security-group-id',
      stringValue: endpointSecurityGroup.securityGroupId,
    });

    new CfnOutput(this, 'VpcId', { value: vpc.vpcId });

    applyVpcRemovalPolicy(vpc, removalPolicy);
  }
}

function cdkCommaJoin(values: string[]): string {
  return values.join(',');
}

function applyVpcRemovalPolicy(vpc: ec2.Vpc, removalPolicy: RemovalPolicy): void {
  const vpcResource = vpc.node.defaultChild;
  if (vpcResource instanceof ec2.CfnVPC) {
    vpcResource.applyRemovalPolicy(removalPolicy);
  }
  for (const subnet of [...vpc.publicSubnets, ...vpc.privateSubnets]) {
    const subnetResource = subnet.node.defaultChild;
    if (subnetResource instanceof ec2.CfnSubnet) {
      subnetResource.applyRemovalPolicy(removalPolicy);
    }
  }
}
