#!/bin/bash

set -euo pipefail

# Prevent MSYS2 (git bash on Windows) from converting arguments that start with a forward slash
export MSYS2_ARG_CONV_EXCL="*"

PROFILE=""
DEPLOY_ACCOUNT_ID=""
DEPLOY_ROLE_ARN=""
DEPLOY_ROLE_NAME="OrganizationAccountAccessRole"
REGION="eu-west-2"
UPDATE_EXISTING="false"

while [ $# -gt 0 ]; do
  case "$1" in
    --profile) PROFILE="${2:?--profile requires a value}"; shift 2 ;;
    --deploy-account-id) DEPLOY_ACCOUNT_ID="${2:?--deploy-account-id requires a value}"; shift 2 ;;
    --deploy-role-arn) DEPLOY_ROLE_ARN="${2:?--deploy-role-arn requires a value}"; shift 2 ;;
    --deploy-role-name) DEPLOY_ROLE_NAME="${2:?--deploy-role-name requires a value}"; shift 2 ;;
    --region) REGION="${2:?--region requires a value}"; shift 2 ;;
    --update-existing) UPDATE_EXISTING="true"; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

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
  --role-session-name "secrets-bootstrap-$(date +%Y%m%d%H%M%S)" \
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
  echo "Refusing secret bootstrap: expected account $DEPLOY_ACCOUNT_ID, got $TARGET_ACCOUNT_ID" >&2
  exit 1
fi

SECRET_NAMES=(
  "/oky/api/application-secret"
  "/oky/cms/passport-secret"
  "/oky/cms/google-application-credentials"
  "/oky/cms/firebase-service-account-base64"
)

for secret_name in "${SECRET_NAMES[@]}"; do
  echo "Checking for pre-existing secret: $secret_name"
  if aws secretsmanager describe-secret --secret-id "$secret_name" --region "$REGION" "${PROFILE_ARGS[@]}" >/dev/null; then
    echo "Secret already exists: $secret_name"
    SECRET_EXISTS="true"
  else
    echo "Secret does not exist, creating secret with no initial value: $secret_name"
    aws secretsmanager create-secret \
      --name "$secret_name" \
      --description "Oky task secret bootstrapped by create-task-secrets.sh" \
      --region "$REGION" "${PROFILE_ARGS[@]}"
    SECRET_EXISTS="false"
  fi

  if [ "$SECRET_EXISTS" = "false" ] || [ "$UPDATE_EXISTING" = "true" ]; then
    printf "Enter value for %s (input is hidden): " "$secret_name"
    read -r -s secret_value
    echo
    if [ -z "$secret_value" ]; then
      echo "Refusing to store an empty secret: $secret_name" >&2
      exit 1
    fi
    aws secretsmanager put-secret-value \
      --secret-id "$secret_name" \
      --secret-string "$secret_value" \
      --region "$REGION" "${PROFILE_ARGS[@]}"
    unset secret_value
  fi

  secret_arn=$(aws secretsmanager describe-secret \
    --secret-id "$secret_name" \
    --query ARN \
    --output text \
    --region "$REGION" "${PROFILE_ARGS[@]}")
  aws ssm put-parameter \
    --name "${secret_name}-arn" \
    --type String \
    --value "$secret_arn" \
    --overwrite \
    --region "$REGION" "${PROFILE_ARGS[@]}"
done

echo "Task secrets are ready in account $TARGET_ACCOUNT_ID, region $REGION"
