#!/bin/bash

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$SCRIPT_DIR"

PROFILE=""
DEPLOY_ACCOUNT_ID=""
DEPLOY_ROLE_ARN=""
DEPLOY_ROLE_NAME="OrganizationAccountAccessRole"
REGION=""
REGION_OVERRIDE=false
DEPLOYMENT_ENVIRONMENT="development"
DEPLOYMENT_MODE="development"
VPC_CIDR=""
API_SERVICE_DOMAIN=""
CMS_SERVICE_DOMAIN=""
API_SERVICE_DOMAIN_OVERRIDE=false
CMS_SERVICE_DOMAIN_OVERRIDE=false
API_IMAGE_TAG=""
CMS_IMAGE_TAG=""
API_IMAGE_TAG_OVERRIDE=false
CMS_IMAGE_TAG_OVERRIDE=false
COMPONENT="all"
REGIONAL_CERTIFICATE_ARN=""
CLOUDFRONT_CERTIFICATE_ARN=""
CLOUDFRONT_ENABLED="false"
CLOUDFRONT_PREFIX_LIST_ID=""
POSTGRES_VERSION="17.9"
PGSSLMODE=""
API_NODE_OPTIONS=""
CMS_NODE_OPTIONS=""
API_HEALTH_CHECK_PATH=""
CMS_HEALTH_CHECK_PATH=""
PGSSLMODE_OVERRIDE=false
API_NODE_OPTIONS_OVERRIDE=false
CMS_NODE_OPTIONS_OVERRIDE=false
API_HEALTH_CHECK_PATH_OVERRIDE=false
CMS_HEALTH_CHECK_PATH_OVERRIDE=false

while [ $# -gt 0 ]; do
  case "$1" in
    --profile) PROFILE="${2:?--profile requires a value}"; shift 2 ;;
    --deploy-account-id) DEPLOY_ACCOUNT_ID="${2:?--deploy-account-id requires a value}"; shift 2 ;;
    --deploy-role-arn) DEPLOY_ROLE_ARN="${2:?--deploy-role-arn requires a value}"; shift 2 ;;
    --deploy-role-name) DEPLOY_ROLE_NAME="${2:?--deploy-role-name requires a value}"; shift 2 ;;
    --region) REGION="${2:?--region requires a value}"; REGION_OVERRIDE=true; shift 2 ;;
    --deployment-environment) DEPLOYMENT_ENVIRONMENT="${2:?--deployment-environment requires a value}"; shift 2 ;;
    --deployment-mode) DEPLOYMENT_MODE="${2:?--deployment-mode requires a value}"; shift 2 ;;
    --vpc-cidr) VPC_CIDR="${2:?--vpc-cidr requires a value}"; shift 2 ;;
    --api-service-domain) API_SERVICE_DOMAIN="${2:?--api-service-domain requires a value}"; API_SERVICE_DOMAIN_OVERRIDE=true; shift 2 ;;
    --cms-service-domain) CMS_SERVICE_DOMAIN="${2:?--cms-service-domain requires a value}"; CMS_SERVICE_DOMAIN_OVERRIDE=true; shift 2 ;;
    --api-image-tag) API_IMAGE_TAG="${2:?--api-image-tag requires a value}"; API_IMAGE_TAG_OVERRIDE=true; shift 2 ;;
    --cms-image-tag) CMS_IMAGE_TAG="${2:?--cms-image-tag requires a value}"; CMS_IMAGE_TAG_OVERRIDE=true; shift 2 ;;
    --component) COMPONENT="${2:?--component requires a value}"; shift 2 ;;
    --regional-certificate-arn) REGIONAL_CERTIFICATE_ARN="${2:?--regional-certificate-arn requires a value}"; shift 2 ;;
    --cloudfront-certificate-arn) CLOUDFRONT_CERTIFICATE_ARN="${2:?--cloudfront-certificate-arn requires a value}"; shift 2 ;;
    --cloudfront) CLOUDFRONT_ENABLED="true"; shift ;;
    --cloudfront-prefix-list-id) CLOUDFRONT_PREFIX_LIST_ID="${2:?--cloudfront-prefix-list-id requires a value}"; shift 2 ;;
    --postgres-version) POSTGRES_VERSION="${2:?--postgres-version requires a value}"; shift 2 ;;
    --pg-ssl-mode) PGSSLMODE="${2:?--pg-ssl-mode requires a value}"; PGSSLMODE_OVERRIDE=true; shift 2 ;;
    --api-node-options) API_NODE_OPTIONS="${2:?--api-node-options requires a value}"; API_NODE_OPTIONS_OVERRIDE=true; shift 2 ;;
    --cms-node-options) CMS_NODE_OPTIONS="${2:?--cms-node-options requires a value}"; CMS_NODE_OPTIONS_OVERRIDE=true; shift 2 ;;
    --api-health-check-path) API_HEALTH_CHECK_PATH="${2:?--api-health-check-path requires a value}"; API_HEALTH_CHECK_PATH_OVERRIDE=true; shift 2 ;;
    --cms-health-check-path) CMS_HEALTH_CHECK_PATH="${2:?--cms-health-check-path requires a value}"; CMS_HEALTH_CHECK_PATH_OVERRIDE=true; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if [ "$REGION_OVERRIDE" != "true" ]; then
  REGION=$(npx ts-node -e "console.log(require('./lib/config').DEFAULT_REGION)")
fi

if [ -z "$VPC_CIDR" ]; then
  if [ "$DEPLOYMENT_MODE" = "production" ]; then
    VPC_CIDR="10.20.0.0/16"
  else
    VPC_CIDR="10.10.0.0/16"
  fi
fi

PROFILE_ARGS=()
if [ -n "$PROFILE" ]; then
  PROFILE_ARGS=(--profile "$PROFILE")
fi

MANAGEMENT_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text "${PROFILE_ARGS[@]}") || {
  echo "Unable to resolve AWS CLI identity; check --profile and run AWS SSO login." >&2
  exit 1
}

if [ -z "$DEPLOY_ACCOUNT_ID" ]; then
  DEPLOY_ACCOUNT_ID="$MANAGEMENT_ACCOUNT_ID"
fi

echo "Deploying to account $DEPLOY_ACCOUNT_ID with management account $MANAGEMENT_ACCOUNT_ID"

if [ "$MANAGEMENT_ACCOUNT_ID" != "$DEPLOY_ACCOUNT_ID" ]; then
  if [ -z "$DEPLOY_ROLE_ARN" ]; then
    DEPLOY_ROLE_ARN="arn:aws:iam::${DEPLOY_ACCOUNT_ID}:role/${DEPLOY_ROLE_NAME}"
  fi

  read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN <<EOF
$(aws sts assume-role \
  --profile "$PROFILE" \
  --role-arn "$DEPLOY_ROLE_ARN" \
  --role-session-name "cdk-${DEPLOYMENT_ENVIRONMENT}-$(date +%Y%m%d%H%M%S)" \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
  --output text)
EOF
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  unset AWS_PROFILE

  # Trap script exit and unset assumed role credentials
  trap 'unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN' EXIT

  # We don't need the user-provided profile anymore after assuming the role
  # Note, the profile setting will remain set if we are not using a role assumption
  PROFILE_ARGS=()
fi

TARGET_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text "${PROFILE_ARGS[@]}")
if [ "$TARGET_ACCOUNT_ID" != "$DEPLOY_ACCOUNT_ID" ]; then
  echo "Refusing deployment: expected account $DEPLOY_ACCOUNT_ID, got $TARGET_ACCOUNT_ID" >&2
  exit 1
fi

if [ -z "$REGIONAL_CERTIFICATE_ARN" ]; then
  REGIONAL_CERTIFICATE_ARN=$(aws ssm get-parameter \
    --name "/oky/certificate/regional-arn" \
    --query Parameter.Value \
    --output text \
    --region "$REGION" "${PROFILE_ARGS[@]}" 2>/dev/null || true)
  if [ "$REGIONAL_CERTIFICATE_ARN" = "None" ]; then
    REGIONAL_CERTIFICATE_ARN=""
  fi
fi

if [ -z "$CLOUDFRONT_CERTIFICATE_ARN" ]; then
  CLOUDFRONT_CERTIFICATE_ARN=$(aws ssm get-parameter \
    --name "/oky/certificate/cloudfront-arn" \
    --query Parameter.Value \
    --output text \
    --region "$REGION" "${PROFILE_ARGS[@]}" 2>/dev/null || true)
  if [ "$CLOUDFRONT_CERTIFICATE_ARN" = "None" ]; then
    CLOUDFRONT_CERTIFICATE_ARN=""
  fi
fi

export CDK_DEFAULT_ACCOUNT="$TARGET_ACCOUNT_ID"
export CDK_DEFAULT_REGION="$REGION"
export DEPLOYMENT_ENVIRONMENT
export DEPLOYMENT_MODE
export VPC_CIDR
if [ "$API_SERVICE_DOMAIN_OVERRIDE" = "true" ]; then export API_SERVICE_DOMAIN; fi
if [ "$CMS_SERVICE_DOMAIN_OVERRIDE" = "true" ]; then export CMS_SERVICE_DOMAIN; fi
if [ "$API_IMAGE_TAG_OVERRIDE" = "true" ]; then export API_IMAGE_TAG; fi
if [ "$CMS_IMAGE_TAG_OVERRIDE" = "true" ]; then export CMS_IMAGE_TAG; fi
export REGIONAL_CERTIFICATE_ARN
export CLOUDFRONT_CERTIFICATE_ARN
export CLOUDFRONT_ENABLED
export CLOUDFRONT_PREFIX_LIST_ID
export POSTGRES_VERSION
if [ "$PGSSLMODE_OVERRIDE" = "true" ]; then export PGSSLMODE; fi
if [ "$API_NODE_OPTIONS_OVERRIDE" = "true" ]; then export API_NODE_OPTIONS; fi
if [ "$CMS_NODE_OPTIONS_OVERRIDE" = "true" ]; then export CMS_NODE_OPTIONS; fi
if [ "$API_HEALTH_CHECK_PATH_OVERRIDE" = "true" ]; then export API_HEALTH_CHECK_PATH; fi
if [ "$CMS_HEALTH_CHECK_PATH_OVERRIDE" = "true" ]; then export CMS_HEALTH_CHECK_PATH; fi

cdk_args=(--tags "Project=Oky" --tags "Environment=$DEPLOYMENT_ENVIRONMENT" --require-approval any-change "${PROFILE_ARGS[@]}")
application_cdk_args=("${cdk_args[@]}")

case "$COMPONENT" in
  network) export CDK_COMPONENT=network; npx cdk deploy OkyNetwork "${cdk_args[@]}" ;;
  ecr) export CDK_COMPONENT=ecr; npx cdk deploy OkyEcr "${cdk_args[@]}" ;;
  database) export CDK_COMPONENT=database; npx cdk deploy OkyDatabase "${cdk_args[@]}" ;;
  application) export CDK_COMPONENT=application; npx cdk deploy OkyApplication "${application_cdk_args[@]}" ;;
  cloudfront) export CDK_COMPONENT=cloudfront; npx cdk deploy OkyCloudFront "${cdk_args[@]}" ;;
  bastion) export CDK_COMPONENT=bastion; npx cdk deploy OkyDatabaseBastion "${cdk_args[@]}" ;;
  all)
    export CDK_COMPONENT=network
    npx cdk deploy OkyNetwork "${cdk_args[@]}"
    export CDK_COMPONENT=ecr
    npx cdk deploy OkyEcr "${cdk_args[@]}"
    export CDK_COMPONENT=database
    npx cdk deploy OkyDatabase "${cdk_args[@]}"
    export CDK_COMPONENT=application
    npx cdk deploy OkyApplication "${application_cdk_args[@]}"
    if [ "$CLOUDFRONT_ENABLED" = "true" ]; then
      export CDK_COMPONENT=cloudfront
      npx cdk deploy OkyCloudFront "${cdk_args[@]}"
    fi
    ;;
  *) echo "Unknown component: $COMPONENT" >&2; exit 1 ;;
esac
