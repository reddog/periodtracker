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
- Development workload AZ count: 1
- Production workload AZ count: 2
- API domain: `api.okyapp.info`
- CMS domain: `cms.okyapp.info`
- Database: Aurora PostgreSQL Serverless v2 with auto-pause
- Deployment environment: `development`
- Deployment mode: `development`

The VPC always has two AZs, with one public and one isolated/private subnet in
each AZ. This gives Aurora at least two distinct subnet AZs. Development places
the database writer, ECS tasks, and interface endpoints in AZ 0. Production places
the database reader and ECS tasks in both AZs, and interface endpoints have an
ENI in each AZ.

The Application Load Balancer remains in both AZs in all deployment modes because
AWS requires an ALB to span at least two AZs. Development can therefore keep ECS
compute, the database writer, and interface endpoints in one AZ, but ALB traffic
is regional and can incur cross-AZ data transfer. The application stack uses
CloudFormation to split the existing SSM subnet list and select each subnet
entry explicitly, because JavaScript cannot split an unresolved SSM token during
CDK synthesis. ALB cross-zone load balancing cannot be disabled.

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
./scripts/migrate-images.sh --profile management-profile --deploy-account-id 123456789012 \
  --source-account-id 987654321098 \
  --source-role-arn arn:aws:iam::987654321098:role/SourceAccountExportECRRole \
  --source-api-repository source-api-repository \
  --source-cms-repository source-cms-repository \
  --target-api-tag api-release-1 \
  --target-cms-tag cms-release-2
./deploy.sh --profile management-profile --deploy-account-id 123456789012 \
  --component application \
  --api-image-tag api-release-1 \
  --cms-image-tag cms-release-2
```

Use `--component all` to deploy the complete regional stack set.

`--api-image-tag` and `--cms-image-tag` independently select the image tags
used by the application stack. Both default to `latest`. They should match the
tag passed to `push-images.sh --image-tag` for a fresh build, or the
`--target-api-tag` and `--target-cms-tag` values used by `migrate-images.sh`.

## Migrating existing ECR images

Keep `push-images.sh` for a fresh installation. To migrate from differently named
repositories without transferring either image through a developer workstation,
run `migrate-images.sh` in AWS CloudShell in the destination account. The script
prefers Skopeo, which streams the image and preserves multi-architecture manifests
with `--all`; it falls back to Docker when Skopeo is unavailable.

Create two short-lived roles for the migration:

1. The migration role in the **destination account** runs CloudShell and performs
   all destination-account actions. Its identity policy must allow:
   - `sts:AssumeRole` on the source-account migration role;
   - `ecr:GetAuthorizationToken` on `*`;
   - `ecr:BatchCheckLayerAvailability`, `ecr:InitiateLayerUpload`,
     `ecr:UploadLayerPart`, `ecr:CompleteLayerUpload`, `ecr:PutImage`, and
     `ecr:DescribeImages` on `oky/api` and `oky/cms`;
   - `ssm:GetParameter` on `/oky/ecr/api-repository-uri` and
     `/oky/ecr/cms-repository-uri`;
   - `cloudshell:CreateSession` on `*`
   We will call the destination account migration role `TargetAccountEcrMigrationRole`.
2. The migration role in the **source account** performs every AWS CLI action
   against the old repositories. Its identity policy must allow:
   - `ecr:GetAuthorizationToken` on `*`;
   - `ecr:DescribeImages`, `ecr:BatchGetImage`, and
     `ecr:GetDownloadUrlForLayer` on the two old repositories.
   We will call the source account migration role `SourceAccountExportECRRole`.

The source role's identity policy must therefore include the repository ARNs
for the two old names:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AuthenticateToSourceEcr",
      "Effect": "Allow",
      "Action": "ecr:GetAuthorizationToken",
      "Resource": "*"
    },
    {
      "Sid": "ReadSourceImages",
      "Effect": "Allow",
      "Action": [
        "ecr:DescribeImages",
        "ecr:BatchGetImage",
        "ecr:GetDownloadUrlForLayer"
      ],
      "Resource": [
        "arn:aws:ecr:eu-west-2:111111111111:repository/old-api-repository",
        "arn:aws:ecr:eu-west-2:111111111111:repository/old-cms-repository"
      ]
    }
  ]
}
```

The source role's trust policy must trust the exact destination migration role, for example with a role in the target account of `TargetAccountEcrMigrationRole`, use:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "AWS": "arn:aws:iam::222222222222:role/TargetAccountEcrMigrationRole"
      },
      "Action": "sts:AssumeRole"
    }
  ]
}
```

Pass the source role ARN to the script with `--source-role-arn`. The script
assumes this role from its destination-account session and verifies that the
resulting identity belongs to `--source-account-id`. Only source-account
operations (`ecr:DescribeImages` and the source `ecr:GetAuthorizationToken`) use
these assumed credentials. The destination SSM parameters, destination ECR
authorization token, destination image verification, and destination pushes
continue to use the migration role in the destination account.

A source ECR repository policy granting direct access to the destination
principal is not required when the script assumes this source role. Do not use
long-lived IAM user keys or grant either role write access outside its own
account. Remove the source role and delete the
destination role after the cutover.

If using CloudShell, due to Docker configuration and disk space limitations, it is recommended to use Skopeo as the copy tool instead of Docker. Skopeo is also much faster.

For example, a CloudShell instance launched in the target account with the `migrate-images.sh` script copied into the current directory, and the necessary roles and account parameters configured, can run the script:

```bash
sudo dnf install -y skopeo
./migrate-images.sh \
  --source-account-id 111111111111 \
  --source-role-arn arn:aws:iam::111111111111:role/OkyEcrMigrationSource \
  --source-api-repository old-api-repository \
  --source-cms-repository old-cms-repository \
  --copy-tool skopeo
```

Without an explicit source tag, the script selects the most recently pushed
image from each old repository by `imagePushedAt`, then copies that immutable
digest. By default, every tag attached to that source image is preserved in the
destination repository. The script never invents a `latest` tag: it is copied
only when the selected source image already has that tag. Use
`--source-api-tag` and `--source-cms-tag` to select specific source images
instead, or use `--target-api-tag` and `--target-cms-tag` to override the
preserved tags and publish each selected image under one explicit destination
tag.

`--copy-tool skopeo` and `--copy-tool docker` override automatic selection.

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
