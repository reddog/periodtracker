import { Stack, StackProps } from 'aws-cdk-lib';
import * as acm from 'aws-cdk-lib/aws-certificatemanager';
import * as cloudfront from 'aws-cdk-lib/aws-cloudfront';
import * as origins from 'aws-cdk-lib/aws-cloudfront-origins';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import { Construct } from 'constructs';

export interface CloudFrontStackProps extends StackProps {
  readonly certificateArn: string;
  readonly apiDomainName: string;
  readonly cmsDomainName: string;
  readonly loadBalancerDnsName: string;
  readonly loadBalancerSecurityGroupId: string;
  readonly cloudFrontOriginFacingPrefixListId: string;
}

export class CloudFrontStack extends Stack {
  constructor(scope: Construct, id: string, props: CloudFrontStackProps) {
    super(scope, id, props);

    const certificate = acm.Certificate.fromCertificateArn(
      this,
      'CloudFrontCertificate',
      props.certificateArn,
    );
    const loadBalancerSecurityGroup = ec2.SecurityGroup.fromSecurityGroupId(
      this,
      'LoadBalancerSecurityGroup',
      props.loadBalancerSecurityGroupId,
    );
    loadBalancerSecurityGroup.addIngressRule(
      ec2.Peer.prefixList(props.cloudFrontOriginFacingPrefixListId),
      ec2.Port.tcp(443),
    );

    const origin = new origins.HttpOrigin(props.loadBalancerDnsName, {
      protocolPolicy: cloudfront.OriginProtocolPolicy.HTTPS_ONLY,
      httpsPort: 443,
      customHeaders: {
        'X-Oky-CloudFront-Origin': 'oky-cloudfront',
      },
    });

    new cloudfront.Distribution(this, 'Distribution', {
      comment: 'Oky CloudFront distribution',
      defaultBehavior: {
        origin,
        viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
        allowedMethods: cloudfront.AllowedMethods.ALLOW_ALL,
        cachePolicy: cloudfront.CachePolicy.CACHING_DISABLED,
        originRequestPolicy: cloudfront.OriginRequestPolicy.ALL_VIEWER,
      },
      additionalBehaviors: {
        '/cms/*': {
          origin,
          viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
          allowedMethods: cloudfront.AllowedMethods.ALLOW_ALL,
          cachePolicy: cloudfront.CachePolicy.CACHING_DISABLED,
          originRequestPolicy: cloudfront.OriginRequestPolicy.ALL_VIEWER,
        },
      },
      domainNames: [props.apiDomainName, props.cmsDomainName],
      certificate,
      minimumProtocolVersion: cloudfront.SecurityPolicyProtocol.TLS_V1_2_2021,
    });
  }
}
