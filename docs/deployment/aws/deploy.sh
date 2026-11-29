#!/bin/bash

set -euo pipefail

PROFILE=""
DEPLOY_ACCOUNT_ID=""
DEPLOY_ROLE_ARN=""
DEPLOY_ROLE_NAME="OrganizationAccountAccessRole"
REGION="eu-west-2"
DEPLOYMENT_ENVIRONMENT="development"
DEPLOYMENT_MODE="development"
VPC_CIDR=""
API_SERVICE_DOMAIN="api.okyapp.info"
CMS_SERVICE_DOMAIN="cms.okyapp.info"
API_IMAGE_TAG="latest"
CMS_IMAGE_TAG="latest"
COMPONENT="all"
REGIONAL_CERTIFICATE_REQUEST="false"
REGIONAL_CERTIFICATE_ARN=""
CLOUDFRONT_CERTIFICATE_REQUEST="false"
CLOUDFRONT_CERTIFICATE_ARN=""
CLOUDFRONT_ENABLED="false"
CLOUDFRONT_PREFIX_LIST_ID=""
POSTGRES_VERSION="17.9"

while [ $# -gt 0 ]; do
  case "$1" in
    --profile) PROFILE="${2:?--profile requires a value}"; shift 2 ;;
    --deploy-account-id) DEPLOY_ACCOUNT_ID="${2:?--deploy-account-id requires a value}"; shift 2 ;;
    --deploy-role-arn) DEPLOY_ROLE_ARN="${2:?--deploy-role-arn requires a value}"; shift 2 ;;
    --deploy-role-name) DEPLOY_ROLE_NAME="${2:?--deploy-role-name requires a value}"; shift 2 ;;
    --region) REGION="${2:?--region requires a value}"; shift 2 ;;
    --deployment-environment) DEPLOYMENT_ENVIRONMENT="${2:?--deployment-environment requires a value}"; shift 2 ;;
    --deployment-mode) DEPLOYMENT_MODE="${2:?--deployment-mode requires a value}"; shift 2 ;;
    --vpc-cidr) VPC_CIDR="${2:?--vpc-cidr requires a value}"; shift 2 ;;
    --api-service-domain) API_SERVICE_DOMAIN="${2:?--api-service-domain requires a value}"; shift 2 ;;
    --cms-service-domain) CMS_SERVICE_DOMAIN="${2:?--cms-service-domain requires a value}"; shift 2 ;;
    --api-image-tag) API_IMAGE_TAG="${2:?--api-image-tag requires a value}"; shift 2 ;;
    --cms-image-tag) CMS_IMAGE_TAG="${2:?--cms-image-tag requires a value}"; shift 2 ;;
    --component) COMPONENT="${2:?--component requires a value}"; shift 2 ;;
    --regional-certificate-request) REGIONAL_CERTIFICATE_REQUEST="true"; shift ;;
    --regional-certificate-arn) REGIONAL_CERTIFICATE_ARN="${2:?--regional-certificate-arn requires a value}"; shift 2 ;;
    --cloudfront-certificate-request) CLOUDFRONT_CERTIFICATE_REQUEST="true"; shift ;;
    --cloudfront-certificate-arn) CLOUDFRONT_CERTIFICATE_ARN="${2:?--cloudfront-certificate-arn requires a value}"; shift 2 ;;
    --cloudfront) CLOUDFRONT_ENABLED="true"; shift ;;
    --cloudfront-prefix-list-id) CLOUDFRONT_PREFIX_LIST_ID="${2:?--cloudfront-prefix-list-id requires a value}"; shift 2 ;;
    --postgres-version) POSTGRES_VERSION="${2:?--postgres-version requires a value}"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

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

export CDK_DEFAULT_ACCOUNT="$TARGET_ACCOUNT_ID"
export CDK_DEFAULT_REGION="$REGION"
export DEPLOYMENT_ENVIRONMENT
export DEPLOYMENT_MODE
export VPC_CIDR
export API_SERVICE_DOMAIN
export CMS_SERVICE_DOMAIN
export API_IMAGE_TAG
export CMS_IMAGE_TAG
export REGIONAL_CERTIFICATE_REQUEST
export REGIONAL_CERTIFICATE_ARN
export CLOUDFRONT_CERTIFICATE_REQUEST
export CLOUDFRONT_CERTIFICATE_ARN
export CLOUDFRONT_ENABLED
export CLOUDFRONT_PREFIX_LIST_ID
export POSTGRES_VERSION

cdk_args=(--tags "Project=Oky" --tags "Environment=$DEPLOYMENT_ENVIRONMENT" --require-approval any-change "${PROFILE_ARGS[@]}")
application_cdk_args=(
  "${cdk_args[@]}"
  --parameters
  "OkyApplication:ApiImageTag=$API_IMAGE_TAG"
  "OkyApplication:CmsImageTag=$CMS_IMAGE_TAG"
)

case "$COMPONENT" in
  network) export CDK_COMPONENT=network; npx cdk deploy OkyNetwork "${cdk_args[@]}" ;;
  ecr) export CDK_COMPONENT=ecr; npx cdk deploy OkyEcr "${cdk_args[@]}" ;;
  database) export CDK_COMPONENT=database; npx cdk deploy OkyDatabase "${cdk_args[@]}" ;;
  certificate)
    if [ "$REGIONAL_CERTIFICATE_REQUEST" = "true" ]; then
      export CDK_COMPONENT=certificate
      npx cdk deploy OkyRegionalCertificate "${cdk_args[@]}"
    fi
    if [ "$CLOUDFRONT_CERTIFICATE_REQUEST" = "true" ]; then
      export CDK_COMPONENT=certificate
      npx cdk deploy OkyCloudFrontCertificate "${cdk_args[@]}"
    fi
    ;;
  application) export CDK_COMPONENT=application; npx cdk deploy OkyApplication "${application_cdk_args[@]}" ;;
  cloudfront) export CDK_COMPONENT=cloudfront; npx cdk deploy OkyCloudFront "${cdk_args[@]}" ;;
  all)
    export CDK_COMPONENT=network
    npx cdk deploy OkyNetwork "${cdk_args[@]}"
    export CDK_COMPONENT=ecr
    npx cdk deploy OkyEcr "${cdk_args[@]}"
    export CDK_COMPONENT=database
    npx cdk deploy OkyDatabase "${cdk_args[@]}"
    if [ "$REGIONAL_CERTIFICATE_REQUEST" = "true" ]; then
      export CDK_COMPONENT=certificate
      npx cdk deploy OkyRegionalCertificate "${cdk_args[@]}"
    fi
    if [ "$CLOUDFRONT_CERTIFICATE_REQUEST" = "true" ]; then
      export CDK_COMPONENT=certificate
      npx cdk deploy OkyCloudFrontCertificate "${cdk_args[@]}"
    fi
    export CDK_COMPONENT=application
    npx cdk deploy OkyApplication "${application_cdk_args[@]}"
    if [ "$CLOUDFRONT_ENABLED" = "true" ]; then
      export CDK_COMPONENT=cloudfront
      npx cdk deploy OkyCloudFront "${cdk_args[@]}"
    fi
    ;;
  *) echo "Unknown component: $COMPONENT" >&2; exit 1 ;;
esac
