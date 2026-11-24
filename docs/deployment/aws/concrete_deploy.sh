#!/bin/bash

set -euo pipefail

./deploy.sh \
  --profile oky-iac-dev \
  --deploy-account-id 805516212678 \
  --deployment-environment dev \
  --deployment-mode development
