# Oky AWS CDK

This standalone AWS CDK v2 app provisions the initial AWS foundation for an Oky deployment.

It creates:

- Two-AZ VPC with:
  - Two public and two isolated private subnets
  - Private endpoints for CloudWatch Logs, ECR, SSM Parameter Store, and S3, API and CMS ECR repositories
  - An Aurora PostgreSQL Serverless v2 cluster
  - An ECS cluster and task definitions
  - Associated CloudWatch log groups (so that the retention period can be set and the log groups are torn down on stack deletion)
  - A KMS key reserved for the ALB phase.

These stacks are about setting up the infrastructure. They do not deploy container images or provision the database.

The task definitions references `latest` in the new ECR repositories, but the CDK app does not build or push images and does not create ECS services. No containers are started until a later deployment step creates services after images have been pushed.

## Database password prerequisite

CloudFormation cannot create Systems Manager `SecureString` parameters. Before deploying, create these SSM Parameter Store `SecureString` parameters in the target account and region:

- `/oky/database/master-password`
- `/oky/api/application-secret`
- `/oky/cms/passport-secret`
- `/oky/cms/google-application-credentials`

The stack uses the database password for the Aurora master password and injects it into both task definitions as `DATABASE_PASSWORD`. The other values are injected into their respective task definitions as secrets. Keep each parameter version at `1` for this initial stack; changing the database password requires coordinating a database password rotation.

Application secrets are not included as plaintext environment values.

## Commands

```bash
npm install
npm run build
npm test
npx cdk synth
npx cdk deploy --parameters OkyAwsStack:DomainName=okyapp.info
```

Configure AWS credentials before synthesizing or deploying. The default region is `eu-west-2`; set `CDK_DEFAULT_REGION` to override it. Bootstrap the account and region once with `npx cdk bootstrap` before the first deployment.

## Runbook Steps for a New Deployment

1. Create the AWS Account

2. Set environment variables for AWS credentials and region, e.g.:
   ```bash
   export AWS_PROFILE=<profile-name>
   export CDK_DEFAULT_REGION=eu-west-2
   ```

3. Configure AWS credentials for the account, e.g. `aws configure sso` and `aws sso login --profile $AWS_PROFILE` (assuming using AWS SSO with Identity Center).

4. Install NodeJs requirements with `npm install`.

5. Bootstrap the account and region with `npx cdk bootstrap --profile $AWS_PROFILE`.

6. Deploy the CDK stack with the helper script that sets default values, all of which can be overridden, `./deploy.sh --profile $AWS_PROFILE`.

7. Verify the stack deployment and check the CloudFormation outputs for any necessary information for subsequent steps.

8. Proceed with deploying container images and creating ECS services as per the subsequent deployment steps.
