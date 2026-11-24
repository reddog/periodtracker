# Oky AWS CDK

This CDK application deploys one complete Oky environment into one AWS account.
Production, development, and individual deployment accounts must not share resources.

## Stack set

Deploy in this order:

1. `OkyNetwork`
2. `OkyEcr`
3. `OkyDatabase`
4. `OkyRegionalCertificate` or `OkyCloudFrontCertificate`, when HTTPS is enabled
5. Task Secrets bootstrap
6. Container image push
7. `OkyApplication`
8. `OkyCloudFront`, when CloudFront is enabled

The stacks communicate through SSM parameters under `/oky/*`; they do not share CloudFormation outputs.

## Defaults

- Regional deployment: `eu-west-2`
- Development VPC: `10.10.0.0/16`
- Production VPC: `10.20.0.0/16`
- Development AZ count: 1
- Production AZ count: 2
- API domain: `api.okyapp.info`
- CMS domain: `cms.okyapp.info`
- Database: Aurora PostgreSQL Serverless v2 with auto-pause

## Account and role deployment

The profile may identify a management account. `--deploy-account-id` identifies the complete deployment account.

```bash
./deploy.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --deploy-role-arn arn:aws:iam::123456789012:role/OrganizationAccountAccessRole \
  --deployment-environment production \
  --deployment-mode production \
  --region eu-west-2
```

The script verifies the assumed account identity before running CDK.

## Stack commands

```bash
./deploy.sh --profile management-profile --deploy-account-id 123456789012 --component network
./deploy.sh --profile management-profile --deploy-account-id 123456789012 --component ecr
./deploy.sh --profile management-profile --deploy-account-id 123456789012 --component database
./scripts/create-task-secrets.sh --profile management-profile --deploy-account-id 123456789012
./scripts/push-images.sh --profile management-profile --deploy-account-id 123456789012 \
  --api-context /path/to/api --cms-context /path/to/cms
./deploy.sh --profile management-profile --deploy-account-id 123456789012 --component application
```

Use `--component all` to deploy the complete regional stack set.

## HTTPS certificates

The regional certificate request creates `AWS::CertificateManager::Certificate` for DNS validation.
The external domain DNS provider must create the returned ACM validation CNAME records.
The certificate stack does not own or update third-party DNS.

```bash
./deploy.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --component certificate \
  --regional-certificate-request
```

To enable the ALB HTTPS listener, obtain the issued ARN and pass it:

```bash
./deploy.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --component application \
  --regional-certificate-arn arn:aws:acm:eu-west-2:123456789012:certificate/example
```

## CloudFront

CloudFront certificates must be in `us-east-1`. Request it separately before the distribution:

```bash
./deploy.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --component certificate \
  --cloudfront-certificate-request
```

Deploy CloudFront with the issued certificate and the account's CloudFront managed prefix list:

```bash
./deploy.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --component cloudfront \
  --cloudfront \
  --cloudfront-certificate-arn arn:aws:acm:us-east-1:123456789012:certificate/example \
  --cloudfront-prefix-list-id pl-xxxxxxxx
```

## Validation

```bash
npm ci
npm run build
npm test
npx cdk synth
```
