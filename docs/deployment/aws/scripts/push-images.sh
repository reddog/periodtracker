#!/bin/bash

set -euo pipefail

PROFILE=""
DEPLOY_ACCOUNT_ID=""
DEPLOY_ROLE_ARN=""
DEPLOY_ROLE_NAME="OrganizationAccountAccessRole"
REGION="eu-west-2"
IMAGE_TAG=""
API_CONTEXT="."
CMS_CONTEXT="."

while [ $# -gt 0 ]; do
  case "$1" in
    --profile) PROFILE="${2:?--profile requires a value}"; shift 2 ;;
    --deploy-account-id) DEPLOY_ACCOUNT_ID="${2:?--deploy-account-id requires a value}"; shift 2 ;;
    --deploy-role-arn) DEPLOY_ROLE_ARN="${2:?--deploy-role-arn requires a value}"; shift 2 ;;
    --deploy-role-name) DEPLOY_ROLE_NAME="${2:?--deploy-role-name requires a value}"; shift 2 ;;
    --region) REGION="${2:?--region requires a value}"; shift 2 ;;
    --image-tag) IMAGE_TAG="${2:?--image-tag requires a value}"; shift 2 ;;
    --api-context) API_CONTEXT="${2:?--api-context requires a value}"; shift 2 ;;
    --cms-context) CMS_CONTEXT="${2:?--cms-context requires a value}"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$IMAGE_TAG" ]; then
  IMAGE_TAG=$(git rev-parse --short=12 HEAD)
fi

PROFILE_ARGS=()
if [ -n "$PROFILE" ]; then
  PROFILE_ARGS=(--profile "$PROFILE")
fi

MANAGEMENT_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text "${PROFILE_ARGS[@]}")
if [ -z "$DEPLOY_ACCOUNT_ID" ]; then
  DEPLOY_ACCOUNT_ID="$MANAGEMENT_ACCOUNT_ID"
fi

if [ "$MANAGEMENT_ACCOUNT_ID" != "$DEPLOY_ACCOUNT_ID" ]; then
  if [ -z "$DEPLOY_ROLE_ARN" ]; then
    DEPLOY_ROLE_ARN="arn:aws:iam::${DEPLOY_ACCOUNT_ID}:role/${DEPLOY_ROLE_NAME}"
  fi
  read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN <<EOF
$(aws sts assume-role \
  --profile "$PROFILE" \
  --role-arn "$DEPLOY_ROLE_ARN" \
  --role-session-name "ecr-push-$(date +%Y%m%d%H%M%S)" \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
  --output text)
EOF
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  unset AWS_PROFILE
fi

TARGET_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
if [ "$TARGET_ACCOUNT_ID" != "$DEPLOY_ACCOUNT_ID" ]; then
  echo "Refusing image push: expected account $DEPLOY_ACCOUNT_ID, got $TARGET_ACCOUNT_ID" >&2
  exit 1
fi

API_URI=$(aws ssm get-parameter \
  --name /oky/ecr/api-repository-uri \
  --query Parameter.Value --output text \
  --region "$REGION")
CMS_URI=$(aws ssm get-parameter \
  --name /oky/ecr/cms-repository-uri \
  --query Parameter.Value --output text \
  --region "$REGION")

aws ecr get-login-password --region "$REGION" |
  docker login --username AWS --password-stdin "$(echo "$API_URI" | cut -d/ -f1)"

docker build -t "${API_URI}:${IMAGE_TAG}" "$API_CONTEXT"
docker push "${API_URI}:${IMAGE_TAG}"

docker build -t "${CMS_URI}:${IMAGE_TAG}" "$CMS_CONTEXT"
docker push "${CMS_URI}:${IMAGE_TAG}"
