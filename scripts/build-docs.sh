#!/usr/bin/env bash
# Builds the docs site to site/, including the generated Nix API page.
#
# Usage: nix develop -c scripts/build-docs.sh
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p .generated
nixdoc --file flake.nix --category "" --description "" --prefix "" --anchor-prefix "" >.generated/api-nix.md
zensical build --clean --strict
