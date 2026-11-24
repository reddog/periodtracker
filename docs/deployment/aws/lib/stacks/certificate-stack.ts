import { CfnOutput, RemovalPolicy, Stack, StackProps } from 'aws-cdk-lib';
import * as acm from 'aws-cdk-lib/aws-certificatemanager';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import { Construct } from 'constructs';
import { DeploymentMode } from '../config';

export interface CertificateStackProps extends StackProps {
  readonly apiDomainName: string;
  readonly cmsDomainName: string;
  readonly deploymentMode: DeploymentMode;
  readonly parameterName?: string;
}

export class CertificateStack extends Stack {
  public readonly certificate: acm.CfnCertificate;

  constructor(scope: Construct, id: string, props: CertificateStackProps) {
    super(scope, id, props);

    this.certificate = new acm.CfnCertificate(this, 'Certificate', {
      domainName: props.apiDomainName,
      subjectAlternativeNames: [props.cmsDomainName],
      validationMethod: 'DNS',
    });

    this.certificate.applyRemovalPolicy(
      props.deploymentMode === 'production'
        ? RemovalPolicy.RETAIN
        : RemovalPolicy.DESTROY,
    );

    new ssm.StringParameter(this, 'CertificateArnParameter', {
      parameterName: props.parameterName ?? '/oky/certificate/regional-arn',
      stringValue: this.certificate.attrCertificateArn,
    });
    new CfnOutput(this, 'CertificateArn', {
      value: this.certificate.attrCertificateArn,
    });
  }
}
