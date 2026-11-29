#!/bin/bash

set -euo pipefail

# Prevent MSYS2 (git bash on Windows) from converting arguments that start with a forward slash
export MSYS2_ARG_CONV_EXCL="*"

PROFILE=""
DEPLOY_ACCOUNT_ID=""
DEPLOY_ROLE_ARN=""
DEPLOY_ROLE_NAME="OrganizationAccountAccessRole"
REGION="eu-west-2"
CERTIFICATE_TYPE=""
WAIT="false"
WAIT_TIMEOUT_SECONDS=3600
WAIT_INTERVAL_SECONDS=30
RECORD_RETRY_TIMEOUT_SECONDS=300
RECORD_RETRY_INTERVAL_SECONDS=5

while [ $# -gt 0 ]; do
  case "$1" in
    --profile) PROFILE="${2:?--profile requires a value}"; shift 2 ;;
    --deploy-account-id) DEPLOY_ACCOUNT_ID="${2:?--deploy-account-id requires a value}"; shift 2 ;;
    --deploy-role-arn) DEPLOY_ROLE_ARN="${2:?--deploy-role-arn requires a value}"; shift 2 ;;
    --deploy-role-name) DEPLOY_ROLE_NAME="${2:?--deploy-role-name requires a value}"; shift 2 ;;
    --region) REGION="${2:?--region requires a value}"; shift 2 ;;
    --type|--for) CERTIFICATE_TYPE="${2:?--type requires a value}"; shift 2 ;;
    --wait) WAIT="true"; shift ;;
    --no-wait) WAIT="false"; shift ;;
    --wait-timeout) WAIT_TIMEOUT_SECONDS="${2:?--wait-timeout requires a value}"; shift 2 ;;
    --wait-interval) WAIT_INTERVAL_SECONDS="${2:?--wait-interval requires a value}"; shift 2 ;;
    --record-retry-timeout) RECORD_RETRY_TIMEOUT_SECONDS="${2:?--record-retry-timeout requires a value}"; shift 2 ;;
    --record-retry-interval) RECORD_RETRY_INTERVAL_SECONDS="${2:?--record-retry-interval requires a value}"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

case "$CERTIFICATE_TYPE" in
  regional|load-balancer) CERTIFICATE_TYPE="regional"; TARGET_REGION="$REGION" ;;
  cloudfront) CERTIFICATE_TYPE="cloudfront"; TARGET_REGION="us-east-1" ;;
  *) echo "Certificate type must be regional, load-balancer, or cloudfront" >&2; exit 1 ;;
esac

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

if [ "$MANAGEMENT_ACCOUNT_ID" != "$DEPLOY_ACCOUNT_ID" ]; then
  if [ -z "$DEPLOY_ROLE_ARN" ]; then
    DEPLOY_ROLE_ARN="arn:aws:iam::${DEPLOY_ACCOUNT_ID}:role/${DEPLOY_ROLE_NAME}"
  fi

  read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN <<EOF
$(aws sts assume-role \
  --profile "$PROFILE" \
  --role-arn "$DEPLOY_ROLE_ARN" \
  --role-session-name "certificate-bootstrap-$(date +%Y%m%d%H%M%S)" \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
  --output text)
EOF
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  unset AWS_PROFILE
  trap 'unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN' EXIT
  PROFILE_ARGS=()
fi

TARGET_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text "${PROFILE_ARGS[@]}")
if [ "$TARGET_ACCOUNT_ID" != "$DEPLOY_ACCOUNT_ID" ]; then
  echo "Refusing certificate creation: expected account $DEPLOY_ACCOUNT_ID, got $TARGET_ACCOUNT_ID" >&2
  exit 1
fi

get_ssm_domain() {
  local name="$1"
  aws ssm get-parameter \
    --name "$name" \
    --query Parameter.Value \
    --output text \
    --region "$REGION" "${PROFILE_ARGS[@]}" 2>/dev/null || true
}

API_DOMAIN_NAME=$(get_ssm_domain "/oky/config/api-domain-name")
CMS_DOMAIN_NAME=$(get_ssm_domain "/oky/config/cms-domain-name")

if [ -z "$API_DOMAIN_NAME" ] || [ "$API_DOMAIN_NAME" = "None" ]; then
  echo "Missing SSM parameter /oky/config/api-domain-name. Deploy OkyApplication first." >&2
  exit 1
fi
if [ -z "$CMS_DOMAIN_NAME" ] || [ "$CMS_DOMAIN_NAME" = "None" ]; then
  echo "Missing SSM parameter /oky/config/cms-domain-name. Deploy OkyApplication first." >&2
  exit 1
fi

echo "Creating $CERTIFICATE_TYPE ACM certificate in account $TARGET_ACCOUNT_ID, region $TARGET_REGION"
echo "API domain: $API_DOMAIN_NAME"
echo "CMS domain: $CMS_DOMAIN_NAME"

CERTIFICATE_ARN=""
for candidate_arn in $(aws acm list-certificates \
  --certificate-statuses ISSUED PENDING_VALIDATION \
  --region "$TARGET_REGION" \
  --query 'CertificateSummaryList[].CertificateArn' \
  --output text "${PROFILE_ARGS[@]}"); do
  candidate_domain=$(aws acm describe-certificate \
    --certificate-arn "$candidate_arn" \
    --region "$TARGET_REGION" \
    --query 'Certificate.DomainName' \
    --output text "${PROFILE_ARGS[@]}")
  candidate_sans=$(aws acm describe-certificate \
    --certificate-arn "$candidate_arn" \
    --region "$TARGET_REGION" \
    --query 'Certificate.SubjectAlternativeNames[]' \
    --output text "${PROFILE_ARGS[@]}")

  if [ "$candidate_domain" = "$API_DOMAIN_NAME" ] &&
     printf ' %s ' "$candidate_sans" | grep -Fq " $CMS_DOMAIN_NAME "; then
    CERTIFICATE_ARN="$candidate_arn"
    break
  fi
done

if [ -z "$CERTIFICATE_ARN" ]; then
  idempotency_value=$(printf '%s|%s|%s' "$API_DOMAIN_NAME" "$CMS_DOMAIN_NAME" "$CERTIFICATE_TYPE" | cksum | awk '{print $1}')
  idempotency_token="oky${idempotency_value}"

  CERTIFICATE_ARN=$(aws acm request-certificate \
    --domain-name "$API_DOMAIN_NAME" \
    --subject-alternative-names "$CMS_DOMAIN_NAME" \
    --validation-method DNS \
    --idempotency-token "$idempotency_token" \
    --tags "Key=Project,Value=Oky" "Key=CertificateType,Value=$CERTIFICATE_TYPE" \
    --region "$TARGET_REGION" \
    --query 'CertificateArn' \
    --output text "${PROFILE_ARGS[@]}")
  echo "Requested certificate: $CERTIFICATE_ARN"
else
  echo "Using existing matching certificate: $CERTIFICATE_ARN"
fi

CERTIFICATE_PARAMETER="/oky/certificate/regional-arn"
if [ "$CERTIFICATE_TYPE" = "cloudfront" ]; then
  CERTIFICATE_PARAMETER="/oky/certificate/cloudfront-arn"
fi

aws ssm put-parameter \
  --name "$CERTIFICATE_PARAMETER" \
  --type String \
  --value "$CERTIFICATE_ARN" \
  --overwrite \
  --region "$TARGET_REGION" "${PROFILE_ARGS[@]}"

if [ "$CERTIFICATE_TYPE" = "cloudfront" ] && [ "$REGION" != "$TARGET_REGION" ]; then
  aws ssm put-parameter \
    --name "$CERTIFICATE_PARAMETER" \
    --type String \
    --value "$CERTIFICATE_ARN" \
    --overwrite \
    --region "$REGION" "${PROFILE_ARGS[@]}"
fi

VALIDATION_RECORDS=""
record_elapsed_seconds=0
while [ "$record_elapsed_seconds" -lt "$RECORD_RETRY_TIMEOUT_SECONDS" ]; do
  VALIDATION_RECORDS=$(aws acm describe-certificate \
    --certificate-arn "$CERTIFICATE_ARN" \
    --region "$TARGET_REGION" \
    --query 'Certificate.DomainValidationOptions[].ResourceRecord.[Name,Type,Value]' \
    --output text "${PROFILE_ARGS[@]}" 2>/dev/null || true)

  if [ -n "$VALIDATION_RECORDS" ] && [ "$VALIDATION_RECORDS" != "None" ]; then
    break
  fi

  echo "DNS validation CNAME records are not available yet (${record_elapsed_seconds}s/${RECORD_RETRY_TIMEOUT_SECONDS}s)"
  sleep "$RECORD_RETRY_INTERVAL_SECONDS"
  record_elapsed_seconds=$((record_elapsed_seconds + RECORD_RETRY_INTERVAL_SECONDS))
done

if [ -z "$VALIDATION_RECORDS" ] || [ "$VALIDATION_RECORDS" = "None" ]; then
  echo "Timed out waiting for ACM DNS validation CNAME records after ${RECORD_RETRY_TIMEOUT_SECONDS}s: $CERTIFICATE_ARN" >&2
  exit 1
fi

echo "DNS validation CNAME records:"
printf '%s\n' "$VALIDATION_RECORDS" |
while read -r name type value; do
  [ -n "$name" ] && printf '  %s  %s  %s\n' "$name" "$type" "$value"
done

STATUS=$(aws acm describe-certificate \
  --certificate-arn "$CERTIFICATE_ARN" \
  --region "$TARGET_REGION" \
  --query 'Certificate.Status' \
  --output text "${PROFILE_ARGS[@]}")

if [ "$STATUS" = "ISSUED" ]; then
  echo "Certificate is issued: $CERTIFICATE_ARN"
  echo "Stored ARN at $CERTIFICATE_PARAMETER"
  exit 0
fi

if [ "$WAIT" = "false" ]; then
  echo "Certificate is $STATUS. DNS records may be added later; re-run with --wait to poll for issuance."
  exit 0
fi

elapsed_seconds=0
while [ "$elapsed_seconds" -lt "$WAIT_TIMEOUT_SECONDS" ]; do
  STATUS=$(aws acm describe-certificate \
    --certificate-arn "$CERTIFICATE_ARN" \
    --region "$TARGET_REGION" \
    --query 'Certificate.Status' \
    --output text "${PROFILE_ARGS[@]}")

  case "$STATUS" in
    ISSUED)
      echo "Certificate is issued: $CERTIFICATE_ARN"
      echo "Stored ARN at $CERTIFICATE_PARAMETER"
      exit 0
      ;;
    FAILED|VALIDATION_TIMED_OUT|REVOKED)
      echo "Certificate entered $STATUS status: $CERTIFICATE_ARN" >&2
      exit 1
      ;;
  esac

  echo "Certificate status: $STATUS (${elapsed_seconds}s/${WAIT_TIMEOUT_SECONDS}s)"
  sleep "$WAIT_INTERVAL_SECONDS"
  elapsed_seconds=$((elapsed_seconds + WAIT_INTERVAL_SECONDS))
done

echo "Timed out waiting for ACM certificate validation after ${WAIT_TIMEOUT_SECONDS}s: $CERTIFICATE_ARN" >&2
exit 1
