#!/bin/bash

set -euo pipefail

export MSYS2_ARG_CONV_EXCL="*"

PROFILE=""
DEPLOY_ACCOUNT_ID=""
DEPLOY_ROLE_ARN=""
DEPLOY_ROLE_NAME="OrganizationAccountAccessRole"
SOURCE_ACCOUNT_ID=""
SOURCE_ROLE_ARN=""
SOURCE_REGION="eu-west-2"
TARGET_REGION="eu-west-2"
SOURCE_API_REPOSITORY=""
SOURCE_CMS_REPOSITORY=""
SOURCE_API_TAG=""
SOURCE_CMS_TAG=""
TARGET_API_TAG=""
TARGET_CMS_TAG=""
COPY_TOOL="auto"

while [ $# -gt 0 ]; do
  case "$1" in
    --profile) PROFILE="${2:?--profile requires a value}"; shift 2 ;;
    --deploy-account-id) DEPLOY_ACCOUNT_ID="${2:?--deploy-account-id requires a value}"; shift 2 ;;
    --deploy-role-arn) DEPLOY_ROLE_ARN="${2:?--deploy-role-arn requires a value}"; shift 2 ;;
    --deploy-role-name) DEPLOY_ROLE_NAME="${2:?--deploy-role-name requires a value}"; shift 2 ;;
    --source-account-id) SOURCE_ACCOUNT_ID="${2:?--source-account-id requires a value}"; shift 2 ;;
    --source-role-arn) SOURCE_ROLE_ARN="${2:?--source-role-arn requires a value}"; shift 2 ;;
    --source-region) SOURCE_REGION="${2:?--source-region requires a value}"; shift 2 ;;
    --target-region) TARGET_REGION="${2:?--target-region requires a value}"; shift 2 ;;
    --source-api-repository) SOURCE_API_REPOSITORY="${2:?--source-api-repository requires a value}"; shift 2 ;;
    --source-cms-repository) SOURCE_CMS_REPOSITORY="${2:?--source-cms-repository requires a value}"; shift 2 ;;
    --source-api-tag) SOURCE_API_TAG="${2:?--source-api-tag requires a value}"; shift 2 ;;
    --source-cms-tag) SOURCE_CMS_TAG="${2:?--source-cms-tag requires a value}"; shift 2 ;;
    --target-api-tag) TARGET_API_TAG="${2:?--target-api-tag requires a value}"; shift 2 ;;
    --target-cms-tag) TARGET_CMS_TAG="${2:?--target-cms-tag requires a value}"; shift 2 ;;
    --copy-tool) COPY_TOOL="${2:?--copy-tool requires docker, skopeo, or auto}"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$SOURCE_ACCOUNT_ID" ] ||
   [ -z "$SOURCE_ROLE_ARN" ] ||
   [ -z "$SOURCE_API_REPOSITORY" ] ||
   [ -z "$SOURCE_CMS_REPOSITORY" ]; then
  echo "The --source-account-id, --source-role-arn, --source-api-repository, and --source-cms-repository arguments are required." >&2
  exit 1
fi

case "$COPY_TOOL" in
  auto)
    if command -v skopeo >/dev/null 2>&1; then
      COPY_TOOL="skopeo"
    elif command -v docker >/dev/null 2>&1; then
      COPY_TOOL="docker"
    else
      echo "Neither skopeo nor docker is installed." >&2
      exit 1
    fi
    ;;
  skopeo|docker)
    if ! command -v "$COPY_TOOL" >/dev/null 2>&1; then
      echo "Requested copy tool is not installed: $COPY_TOOL" >&2
      exit 1
    fi
    ;;
  *)
    echo "Invalid --copy-tool value: $COPY_TOOL (expected docker, skopeo, or auto)." >&2
    exit 1
    ;;
esac

if ! command -v aws >/dev/null 2>&1; then
  echo "The AWS CLI is not installed." >&2
  exit 1
fi

PROFILE_ARGS=()
if [ -n "$PROFILE" ]; then
  PROFILE_ARGS=(--profile "$PROFILE")
fi

CALLER_ACCOUNT_ID=$(aws sts get-caller-identity \
  --query Account --output text "${PROFILE_ARGS[@]}")
if [ -z "$DEPLOY_ACCOUNT_ID" ]; then
  DEPLOY_ACCOUNT_ID="$CALLER_ACCOUNT_ID"
fi

if [ "$CALLER_ACCOUNT_ID" != "$DEPLOY_ACCOUNT_ID" ]; then
  if [ -z "$DEPLOY_ROLE_ARN" ]; then
    DEPLOY_ROLE_ARN="arn:aws:iam::${DEPLOY_ACCOUNT_ID}:role/${DEPLOY_ROLE_NAME}"
  fi

  read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN <<EOF
$(aws sts assume-role \
  "${PROFILE_ARGS[@]}" \
  --role-arn "$DEPLOY_ROLE_ARN" \
  --role-session-name "ecr-migration-$(date +%Y%m%d%H%M%S)" \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
  --output text)
EOF
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  unset AWS_PROFILE
  PROFILE_ARGS=()
fi

TARGET_ACCOUNT_ID=$(aws sts get-caller-identity \
  --query Account --output text "${PROFILE_ARGS[@]}")
if [ "$TARGET_ACCOUNT_ID" != "$DEPLOY_ACCOUNT_ID" ]; then
  echo "Refusing image migration: expected target account $DEPLOY_ACCOUNT_ID, got $TARGET_ACCOUNT_ID" >&2
  exit 1
fi

aws_source() (
  unset AWS_PROFILE AWS_DEFAULT_PROFILE
  export AWS_ACCESS_KEY_ID="$SOURCE_AWS_ACCESS_KEY_ID"
  export AWS_SECRET_ACCESS_KEY="$SOURCE_AWS_SECRET_ACCESS_KEY"
  export AWS_SESSION_TOKEN="$SOURCE_AWS_SESSION_TOKEN"
  aws "$@"
)

read -r SOURCE_AWS_ACCESS_KEY_ID SOURCE_AWS_SECRET_ACCESS_KEY SOURCE_AWS_SESSION_TOKEN <<EOF
$(aws sts assume-role \
  "${PROFILE_ARGS[@]}" \
  --role-arn "$SOURCE_ROLE_ARN" \
  --role-session-name "ecr-migration-source-$(date +%Y%m%d%H%M%S)" \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' \
  --output text)
EOF

SOURCE_CALLER_ACCOUNT_ID=$(
  aws_source sts get-caller-identity \
    --query Account --output text
)
if [ "$SOURCE_CALLER_ACCOUNT_ID" != "$SOURCE_ACCOUNT_ID" ]; then
  echo "Refusing image migration: expected source account $SOURCE_ACCOUNT_ID, got $SOURCE_CALLER_ACCOUNT_ID" >&2
  exit 1
fi

TARGET_API_URI=$(aws ssm get-parameter \
  --name /oky/ecr/api-repository-uri \
  --query Parameter.Value --output text \
  --region "$TARGET_REGION" "${PROFILE_ARGS[@]}")
TARGET_CMS_URI=$(aws ssm get-parameter \
  --name /oky/ecr/cms-repository-uri \
  --query Parameter.Value --output text \
  --region "$TARGET_REGION" "${PROFILE_ARGS[@]}")

if [[ "$TARGET_API_URI" != "${TARGET_ACCOUNT_ID}.dkr.ecr."* ]] ||
   [[ "$TARGET_CMS_URI" != "${TARGET_ACCOUNT_ID}.dkr.ecr."* ]]; then
  echo "The destination SSM repository URIs do not belong to account $TARGET_ACCOUNT_ID." >&2
  exit 1
fi

SOURCE_REGISTRY="${SOURCE_ACCOUNT_ID}.dkr.ecr.${SOURCE_REGION}.amazonaws.com"
TARGET_REGISTRY="${TARGET_ACCOUNT_ID}.dkr.ecr.${TARGET_REGION}.amazonaws.com"
TEMP_DIR=$(mktemp -d)
AUTH_FILE="${TEMP_DIR}/auth.json"

cleanup() {
  rm -f "$AUTH_FILE"
  rmdir "$TEMP_DIR"
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  unset SOURCE_AWS_ACCESS_KEY_ID SOURCE_AWS_SECRET_ACCESS_KEY SOURCE_AWS_SESSION_TOKEN
}
trap cleanup EXIT

login_source_registry() {
  local registry="$1"
  local region="$2"

  if [ "$COPY_TOOL" = "skopeo" ]; then
    aws_source ecr get-login-password \
      --region "$region" |
      skopeo login \
        --username AWS \
        --password-stdin \
        --authfile "$AUTH_FILE" \
        "$registry"
  else
    aws_source ecr get-login-password \
      --region "$region" |
      docker login --username AWS --password-stdin "$registry"
  fi
}

login_target_registry() {
  local registry="$1"
  local region="$2"

  if [ "$COPY_TOOL" = "skopeo" ]; then
    aws ecr get-login-password \
      --region "$region" "${PROFILE_ARGS[@]}" |
      skopeo login \
        --username AWS \
        --password-stdin \
        --authfile "$AUTH_FILE" \
        "$registry"
  else
    aws ecr get-login-password \
      --region "$region" "${PROFILE_ARGS[@]}" |
      docker login --username AWS --password-stdin "$registry"
  fi
}

resolve_source_digest() {
  local repository="$1"
  local tag="$2"
  local digest

  if [ -n "$tag" ]; then
    digest=$(aws_source ecr describe-images \
      --registry-id "$SOURCE_ACCOUNT_ID" \
      --repository-name "$repository" \
      --image-ids "imageTag=$tag" \
      --region "$SOURCE_REGION" \
      --query 'imageDetails[0].imageDigest' \
      --output text)
  else
    digest=$(aws_source ecr describe-images \
      --registry-id "$SOURCE_ACCOUNT_ID" \
      --repository-name "$repository" \
      --region "$SOURCE_REGION" \
      --query 'max_by(imageDetails, &imagePushedAt).imageDigest' \
      --output text)
  fi

  if [ -z "$digest" ] || [ "$digest" = "None" ] || [ "$digest" = "null" ]; then
    if [ -n "$tag" ]; then
      echo "No image with tag $tag exists in $repository." >&2
    else
      echo "No images exist in $repository." >&2
    fi
    exit 1
  fi

  printf '%s\n' "$digest"
}

resolve_source_tags() {
  local repository="$1"
  local digest="$2"

  aws_source ecr describe-images \
    --registry-id "$SOURCE_ACCOUNT_ID" \
    --repository-name "$repository" \
    --image-ids "imageDigest=$digest" \
    --region "$SOURCE_REGION" \
    --query 'imageDetails[0].imageTags[]' \
    --output text
}

copy_image() {
  local source_repository="$1"
  local source_tag="$2"
  local target_uri="$3"
  local target_tag_override="$4"
  local source_digest
  local target_repository
  local source_tags
  local target_tag
  local copied_digest
  local -a target_tags=()

  source_digest=$(resolve_source_digest "$source_repository" "$source_tag")
  target_repository="${target_uri#*/}"

  if [ -n "$target_tag_override" ]; then
    target_tags=("$target_tag_override")
  else
    source_tags=$(resolve_source_tags "$source_repository" "$source_digest")
    if [ -n "$source_tags" ] && [ "$source_tags" != "None" ]; then
      read -r -a target_tags <<< "$source_tags"
    fi

    if [ "${#target_tags[@]}" -eq 0 ]; then
      echo "Source image ${source_repository}@${source_digest} has no tags to preserve. Specify a target tag explicitly." >&2
      exit 1
    fi
  fi

  echo "Copying ${source_repository}@${source_digest} to ${target_repository} with tags: ${target_tags[*]} using ${COPY_TOOL}"

  if [ "$COPY_TOOL" = "docker" ]; then
    docker pull "${SOURCE_REGISTRY}/${source_repository}@${source_digest}"
  fi

  for target_tag in "${target_tags[@]}"; do
    if [ "$COPY_TOOL" = "skopeo" ]; then
      skopeo copy \
        --all \
        --authfile "$AUTH_FILE" \
        "docker://${SOURCE_REGISTRY}/${source_repository}@${source_digest}" \
        "docker://${target_uri}:${target_tag}"
    else
      docker tag \
        "${SOURCE_REGISTRY}/${source_repository}@${source_digest}" \
        "${target_uri}:${target_tag}"
      docker push "${target_uri}:${target_tag}"
    fi

    copied_digest=$(aws ecr describe-images \
      --repository-name "$target_repository" \
      --image-ids "imageTag=$target_tag" \
      --region "$TARGET_REGION" \
      --query 'imageDetails[0].imageDigest' \
      --output text "${PROFILE_ARGS[@]}")

    if [ -z "$copied_digest" ] || [ "$copied_digest" = "None" ]; then
      echo "The copied tag could not be read from ${target_repository}:${target_tag}." >&2
      exit 1
    fi

    if [ "$source_digest" != "$copied_digest" ]; then
      if [ "$COPY_TOOL" = "skopeo" ]; then
        echo "Digest changed while copying ${source_repository}: $source_digest -> $copied_digest" >&2
        exit 1
      fi
      echo "Warning: Docker selected a platform-specific manifest: $source_digest -> $copied_digest" >&2
    fi

    echo "Verified ${target_repository}:${target_tag} at ${copied_digest}"
  done
}

login_source_registry "$SOURCE_REGISTRY" "$SOURCE_REGION"
login_target_registry "$TARGET_REGISTRY" "$TARGET_REGION"

copy_image \
  "$SOURCE_API_REPOSITORY" \
  "$SOURCE_API_TAG" \
  "$TARGET_API_URI" \
  "$TARGET_API_TAG"

copy_image \
  "$SOURCE_CMS_REPOSITORY" \
  "$SOURCE_CMS_TAG" \
  "$TARGET_CMS_URI" \
  "$TARGET_CMS_TAG"

echo "Image migration completed in account $TARGET_ACCOUNT_ID, region $TARGET_REGION."
