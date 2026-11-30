# Oky AWS CDK

This CDK application deploys one complete Oky environment into one AWS account.
Production, development, and individual deployment accounts must not share resources.

## Stack set

Deploy in this order:

1. `OkyNetwork`
2. `OkyEcr`
3. `OkyDatabase`
4. Task Secrets bootstrap
5. Existing database migration, when applicable
6. Container image push
7. `OkyApplication` without HTTPS, to publish domain names and application resources
8. ACM certificate helper, when HTTPS is enabled
9. `OkyApplication` again with certificate parameters, when HTTPS is enabled
10. `OkyCloudFront`, when CloudFront is enabled
11. `OkyDatabaseBastion`, optionally, when private database proxy access is needed

The stacks communicate through SSM parameters under `/oky/*`; they do not share CloudFormation outputs.

## Defaults

- Regional deployment: `eu-west-2`
- Development VPC: `10.10.0.0/16`
- Production VPC: `10.20.0.0/16`
- Development workload AZ count: 1
- Production workload AZ count: 2
- Development API domain: `api-dev.okyapp.info`
- Development CMS domain: `cms-dev.okyapp.info`
- Database: Aurora PostgreSQL Serverless v2 with auto-pause
- Deployment environment: `development`
- Deployment mode: `development`

The VPC always has two AZs, with one public and one private subnet in each AZ.
The private subnets route outbound internet traffic through NAT gateways owned
by the `OkyNetwork` stack: one NAT gateway for development and one per AZ for
production. This keeps the database and ECS tasks private while providing the
outbound connectivity needed before the application stack is deployed.

Development places the database writer, ECS tasks, and interface endpoints in
AZ 0. Production places the database reader and ECS tasks in both AZs, and
interface endpoints have an ENI in each AZ.

The Application Load Balancer remains in both AZs in all deployment modes because
AWS requires an ALB to span at least two AZs. Development can therefore keep ECS
compute, the database writer, and interface endpoints in one AZ, but ALB traffic
is regional and can incur cross-AZ data transfer. The application stack uses
CloudFormation to split the existing SSM subnet list and select each subnet
entry explicitly, because JavaScript cannot split an unresolved SSM token during
CDK synthesis. ALB cross-zone load balancing cannot be disabled.

## Account and role deployment

The profile may identify a management account. `--deploy-account-id` identifies the complete deployment account.

./deploy.sh --profile management-profile --deploy-account-id 123456789012 \
  --component database \
  --postgres-version 17.9
```bash
./deploy.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --deploy-role-arn arn:aws:iam::123456789012:role/OrganizationAccountAccessRole \
  --deployment-environment production \
  --deployment-mode production \
  --region eu-west-2
```

Application container settings can be overridden at deployment time:

```bash
./deploy.sh \
  --component application \
  --pg-ssl-mode no-verify \
  --api-node-options "--max-old-space-size=1024" \
  --cms-node-options "--max-old-space-size=768" \
  --api-health-check-path / \
  --cms-health-check-path /health/live
```

The script verifies the assumed account identity before running CDK.

## Stack commands

```bash
./deploy.sh --profile management-profile --deploy-account-id 123456789012 --component network
./deploy.sh --profile management-profile --deploy-account-id 123456789012 --component ecr
./deploy.sh --profile management-profile --deploy-account-id 123456789012 --component database
./deploy.sh --profile management-profile --deploy-account-id 123456789012 --component bastion
# Migrate existing database if required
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

## Optional database bastion

Deploy the database bastion only when private database access is needed:

```bash
./deploy.sh --profile management-profile --deploy-account-id 123456789012 \
  --component bastion
```

The `OkyDatabaseBastion` stack creates an Amazon Linux 2023 ARM64 `t4g.nano`
instance in private subnet 0, enables Session Manager, allows outbound traffic,
and grants it PostgreSQL access to the database security group. The instance
does not accept inbound traffic and is stopped on first boot by EC2 user data.
The EBS root volume is encrypted. No public IP address is assigned. The bastion stack also
creates the `ssm`, `ssmmessages`, and `ec2messages` interface endpoints needed
for Session Manager; these endpoints exist only while the optional bastion
stack is deployed.

Start and stop it explicitly:

```bash
BASTION_INSTANCE_ID="$(aws ssm get-parameter \
  --name /oky/database/bastion-instance-id \
  --query Parameter.Value --output text)"

aws ec2 start-instances --instance-ids "$BASTION_INSTANCE_ID"
aws ec2 wait instance-running --instance-ids "$BASTION_INSTANCE_ID"
aws ec2 stop-instances --instance-ids "$BASTION_INSTANCE_ID"
aws ec2 wait instance-stopped --instance-ids "$BASTION_INSTANCE_ID"
```

Open a Session Manager shell:

```bash
aws ssm start-session --target "$BASTION_INSTANCE_ID"
```

To forward the private database endpoint through Session Manager, leave this
command running locally and connect the database client to `localhost:5432`:

```bash
DATABASE_HOST="$(aws ssm get-parameter \
  --name /oky/database/endpoint \
  --query Parameter.Value --output text)"

aws ssm start-session \
  --target "$BASTION_INSTANCE_ID" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "{\"host\":[\"$DATABASE_HOST\"],\"portNumber\":[\"5432\"],\"localPortNumber\":[\"5432\"]}"
```

`--api-image-tag` and `--cms-image-tag` independently select the image tags
used by the application stack. Both default to `latest`. They should match the
tag passed to `push-images.sh --image-tag` for a fresh build, or the
`--target-api-tag` and `--target-cms-tag` values used by `migrate-images.sh`.

Run the task-secret bootstrap after the secrets are created or before every
application-stack deployment. In addition to creating missing values, the
script publishes each complete Secrets Manager ARN to a matching SSM parameter:
for example, `/oky/api/application-secret` is published as
`/oky/api/application-secret-arn`.

The application stack resolves those complete ARNs for ECS. The API execution
role can read only the API application and shared database secrets, while the
CMS execution role can read only the three CMS secrets and the shared database
secret. Both roles can decrypt the database credential secret with its KMS key.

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

## Migrating an existing PostgreSQL database

Use separate `export-database.sh` and `import-database.sh` scripts from VPC
CloudShell environments in the source and target accounts. An ordinary
CloudShell session cannot route to either private RDS endpoint.

For export, configure source CloudShell with the existing API ECS task security
group. That security group is already allowed on the source RDS security group,
so no new source security group or database ingress rule is needed. Select a
source CloudShell subnet that can route to both the source database and S3.

Do not make either database public. The target application stack is not yet
deployed, so its ECS task security group does not exist. Perform the following in a CloudShell in the target account, or locally with the appropriate AWS profile if required. Create a temporary target migration security group:

Previously deployed stacks provide the required configuration values either as stack outputs or by storing values in Parameter Store.

Stack | Output Variable
------|----------------
OkyNetwork | VpcId

Parameter Store Parameters:

/oky/database/security-group-id

```bash
OKY_VPC_ID="$(aws cloudformation describe-stacks \
  --stack-name OkyNetwork \
  --query "Stacks[0].Outputs[?OutputKey=='VpcId'].OutputValue" \
  --output text)"

OKY_CLOUDSHELL_SG_ID="$(aws ec2 create-security-group \
  --group-name oky-database-migration-cloudshell \
  --description "Temporary CloudShell access for Oky database migration" \
  --vpc-id "$OKY_VPC_ID" \
  --query GroupId --output text)"

OKY_DATABASE_SG_ID="$(aws ssm get-parameter \
  --name /oky/database/security-group-id \
  --query "Parameter.Value" \
  --output text)"

aws ec2 authorize-security-group-ingress \
  --group-id "$OKY_DATABASE_SG_ID" \
  --protocol tcp \
  --port 5432 \
  --source-group "$OKY_CLOUDSHELL_SG_ID"
```

Create or select the target-account VPC CloudShell environment using the first
private subnet (`/oky/network/private-subnet-0-id`) and the newly created
security group. The NAT gateway deployed by `OkyNetwork` provides outbound
connectivity for CloudShell independently of the application stack. Remove the
RDS ingress and, after detaching it from CloudShell, delete the temporary
target security group after verification.

The export script takes the source endpoint, username, and database name as
command-line arguments. It deliberately does not accept the source password as
an argument, because shell history and process logs may expose it. The script
prompts with hidden terminal input and stores the password only in `PGPASSWORD`
for the duration of the PostgreSQL commands.

The import reads the generated target database credentials directly from
Secrets Manager at `/oky/database/credentials`. It does not use SSM. The target
secret contains the target `username`, `password`, `host`, `port`, and `dbname`.
The source database name is retained for provenance; it does not need to match
the target secret's `dbname`.

The export script creates a new private, AES-256 encrypted general-purpose
bucket in the source account's account-regional namespace. The base name is a
random value; AWS requires the account ID, Region, and `-an` suffix on the final
account-regional bucket name. This namespace is local to the source account and
Region, so it does not contend with the global bucket namespace. Versioning is
not enabled: a fresh export can recreate all three temporary artifacts. For a
repeat migration, pass `--bucket-name` with the bucket created by the first
run. The script verifies that the named bucket exists and reuses it rather than
creating another bucket. Each export uses a unique UTC filename such as
`20261128T214500Z.dump`; the script prints the complete S3 URI to use for import.

`--target-account-id` is required. The export script grants only that account permission to read the export
objects. The target CloudShell execution principal must also have
identity-policy permission for `s3:GetObject` on the bucket. This two-sided
authorization is necessary for cross-account S3 access.

Run each script directly in CloudShell in its respective account. The current
CloudShell execution principal needs the permissions below; no role assumption
logic is performed by either script.

The source-account policy must permit creation and configuration of the
temporary bucket and upload of the three export objects:

```bash
cat > source-database-migration-policy.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "CreateAndConfigureExportBucket",
      "Effect": "Allow",
      "Action": [
        "s3:CreateBucket",
        "s3:ListBucket",
        "s3:PutBucketPublicAccessBlock",
        "s3:PutEncryptionConfiguration",
        "s3:PutBucketOwnershipControls",
        "s3:PutBucketPolicy"
      ],
      "Resource": [
        "arn:aws:s3:::oky-db-*-111111111111-eu-west-2-an",
        "arn:aws:s3:::oky-db-*-111111111111-eu-west-2-an/*"
      ]
    },
    {
      "Sid": "UploadExportObjects",
      "Effect": "Allow",
      "Action": "s3:PutObject",
      "Resource": "arn:aws:s3:::oky-db-*-111111111111-eu-west-2-an/*"
    }
  ]
}
EOF
```

The target-account CloudShell policy must permit reading the source export and
the target database secret. Replace the KMS key ARN with the database storage
key created by the target database stack:

```bash
cat > target-database-migration-policy.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ReadSourceExport",
      "Effect": "Allow",
      "Action": "s3:GetObject",
      "Resource": "arn:aws:s3:::oky-db-*-111111111111-eu-west-2-an/*"
    },
    {
      "Sid": "ReadTargetDatabaseSecret",
      "Effect": "Allow",
      "Action": "secretsmanager:GetSecretValue",
      "Resource": "arn:aws:secretsmanager:eu-west-2:222222222222:secret:/oky/database/credentials-*"
    },
    {
      "Sid": "DecryptTargetDatabaseSecret",
      "Effect": "Allow",
      "Action": "kms:Decrypt",
      "Resource": "<target-database-storage-key-arn>"
    }
  ]
}
EOF
```

Attach or merge the appropriate policy into the current CloudShell execution
role in each account. The source permissions do not include Secrets Manager
access because the source database credentials are entered at runtime.

Install `jq` and a PostgreSQL client. The scripts query the server and
`pg_dump`/`pg_restore` major versions before migration. If the client is too
old, they offer to update it with `sudo dnf install postgresql<major>`. Decline
the prompt to leave CloudShell unchanged and install the client manually.
`pg_restore` must be at least as new as the archive's source server, and the
target database must not be older than that source server; a client update
cannot solve a source-newer-than-target incompatibility.

```bash
sudo dnf install -y jq
sudo dnf swap -y postgresql16 postgresql17
```

Export from the old database:

```bash
./export-database.sh \
  --target-account-id 222222222222 \
  --database-host old-cluster.cluster-xxxxxxxx.eu-west-2.rds.amazonaws.com \
  --database-username old_oky_user \
  --database-name oky
```

The script then prompts for the source password without displaying it.
To repeat the export later:

```bash
./export-database.sh \
  --target-account-id 222222222222 \
  --database-host old-cluster.cluster-xxxxxxxx.eu-west-2.rds.amazonaws.com \
  --database-username old_oky_user \
  --database-name oky
```

The export prints the exact `--staging-uri` to pass to the target. Import into
the deployed target database:

```bash
./import-database.sh \
  --staging-uri s3://oky-db-<random>-111111111111-eu-west-2-an/20261128T214500Z.dump
```

If the target database was initialized by the application before cutover, add
`--replace-existing`. This makes `pg_restore` use `--clean --if-exists` and
therefore requires a maintenance window. Without that flag, an existing table
is not replaced: `pg_restore --exit-on-error` stops when its definition already
exists. With the flag, the script lists archived tables and reports target
tables that already conflict, warns that all archived objects will be dropped,
and requires typing `REPLACE <database-name>`. The preflight report is intended
for ordinary schema-qualified PostgreSQL table names; the destructive
confirmation still covers every archived object. The script checks the archive
with `pg_restore --list`, verifies its SHA-256 checksum, and refuses to restore
an invalid archive. The source database name recorded in the manifest is
informational: `pg_restore` connects to the database named by the target
secret's `dbname`, so the source and target database names may differ.

The schema, tables, sequences, data, and object ACLs use the standard PostgreSQL
`pg_dump` custom format and `pg_restore`; no table data is exported through
custom SQL. The `pg_dump` archive includes database-level ACLs and object ACLs,
and `pg_restore` restores them. Restoring with `--no-owner` makes the different
target RDS login own the restored objects instead of attempting to recreate the
source ownership or copy its password.

The one custom SQL step handles a standard cross-account role-name mismatch.
An ACL grant is stored with the grantee name (the source login), and
`pg_restore` does not rewrite that name to the target login. The import therefore
creates the source name as a `NOLOGIN` role when required and grants it to the
target login. This preserves the archived permissions without copying the
source password; the target secret remains the sole source of the target
username and password. Independently named role grantees beyond the main
database login must be prepared in the target before import.

After validation, remove the temporary target ingress and security group:

```bash
aws ec2 revoke-security-group-ingress \
  --group-id <Oky-database-security-group-ID> \
  --protocol tcp \
  --port 5432 \
  --source-group "$OKY_CLOUDSHELL_SG_ID"

aws ec2 delete-security-group \
  --group-id "$OKY_CLOUDSHELL_SG_ID"
```

Delete the source-account bucket after validation. Stop source application
writes before export and keep them stopped until the target is verified so
changes are not lost between the logical dump and the cutover.

## HTTPS certificates

Regional and CloudFront certificates are created outside CDK with
`create-certificate.sh`. This avoids leaving a CloudFormation certificate
resource stalled while DNS validation CNAME records are added by the external
DNS provider.

```bash
./scripts/create-certificate.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --type regional
```

The script reads the API and CMS domains only from `/oky/config/*` SSM
parameters created by `OkyApplication`. Deploy that stack before requesting a
certificate. The script retries briefly for the DNS validation CNAME records,
prints them once available, and publishes `/oky/certificate/regional-arn`.
It does not wait for ACM issuance by default because DNS records may be added
later. Use `--wait` to poll until the certificate is issued. Domain names
cannot be supplied on the command line.

After ACM issues the certificate, the application deployment reads the regional
ARN from SSM automatically:

```bash
./deploy.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --component application
```

## CloudFront

CloudFront certificates must be in `us-east-1`. Request it separately before the distribution:

```bash
./scripts/create-certificate.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --type cloudfront
```

Deploy CloudFront with the issued certificate and the account's CloudFront managed prefix list:

```bash
./deploy.sh \
  --profile management-profile \
  --deploy-account-id 123456789012 \
  --component cloudfront \
  --cloudfront \
  --cloudfront-prefix-list-id pl-xxxxxxxx
```

## Validation

```bash
npm ci
npm run build
npm test
npx cdk synth
```
