#!/usr/bin/env bash
set -euo pipefail

echo "Running gitleaks..."
options=(--redact --verbose --no-banner --no-color)
# Every commit up to this one, then what is about to be committed
gitleaks git "${options[@]}" --log-opts=HEAD
gitleaks git "${options[@]}" --staged
