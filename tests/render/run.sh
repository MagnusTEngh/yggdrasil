#!/usr/bin/env bash
# Renders everything Flux would install from this repo, with fake values, and
# checks the result, also against the platform's rules. It needs no cluster.
# People, agents and CI all use this.
#
# Usage: nix develop -c tests/render/run.sh
#
# The rendered files are written to tests/render/output/.
# See docs/reference/checks.md for what a failure means.
set -euo pipefail
shopt -s nullglob

cd "$(dirname "$0")/../.."
output=tests/render/output

fail() {
  echo "error: $*" >&2
  exit 1
}

for tool in curl flate flux flux-schema helm kyverno; do
  command -v "$tool" >/dev/null || fail "$tool is missing. Run this inside 'nix develop'."
done

rm -rf "$output"
mkdir -p "$output/schemas"

# flate skips files that Git ignores, so give it a copy of the repo.
# A Git index of its own takes along files not yet committed.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
repo=$work/repo
GIT_INDEX_FILE=$work/index git add --all
GIT_INDEX_FILE=$work/index git checkout-index --all --prefix="$repo/"

# --- Tell Flux which apps there are, because only a cluster can list them ---

apps=(tests/cluster/apps/*/ apps/*/)
apps=("${apps[@]%/}")
{
  cat <<YAML
patches:
  - target:
      kind: ResourceSet
    patch: |
      - op: remove
        path: /spec/inputsFrom
      - op: add
        path: /spec/inputs
        value:
YAML
  for app in "${apps[@]}"; do
    # The fake admin repo looks only in the test cluster's folder
    [ "${app%/*}" = tests/cluster/apps ] || cp -R "$app" "$repo/tests/cluster/apps/"
    echo "          - {name: app, namespace: \"${app##*/}\"}"
  done
} >>"$repo/infrastructure/apps/kustomization.yaml"

# flate reads the last commit
git init --quiet -b main "$repo"
git -C "$repo" add --all
git -C "$repo" -c user.name=test -c user.email=test@example.com commit --quiet -m "Copy to render"

# --- Start where Flux starts: the fake admin repo, here without encryption ---

# The names in capitals are also filled in by tests/cluster/run.sh
admin_repo=$repo/tests/cluster/admin-repo
sed -i \
  -e "s#ADMIN_REPO_URL#ssh://git@example.com/admin-repo#" \
  -e "s#PUBLIC_REPO_URL#https://github.com/MagnusTEngh/yggdrasil#" \
  -e "s#COMMIT_BEING_TESTED#$(git -C "$repo" rev-parse HEAD)#" \
  "$admin_repo"/cluster/*.yaml

# --- Add a Flux job for every platform part that the fake admin repo has none for ---

parts=()
for part in infrastructure/*/; do
  part=${part%/}
  # The fake admin repo already has a job for some
  ! grep -qx "  path: ./$part" "$admin_repo"/cluster/*.yaml || continue
  parts+=("$part")
  cat >"$admin_repo/cluster/${part//\//-}.yaml" <<YAML
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: ${part//\//-}
  namespace: flux-system
spec:
  dependsOn:
    - name: platform-values
  interval: 1h
  prune: true
  path: ./$part
  sourceRef:
    kind: GitRepository
    name: yggdrasil
  postBuild:
    substituteStrategy: Always
    substituteFrom:
      - kind: Secret
        name: platform-values
YAML
done
printf 'Rendering %s\n' "the fake admin repo and the sample" "${apps[@]}" "${parts[@]}"

# --- Render ---

kubernetes_version=$(sed -n 's/^kubernetes: //p' nodes/shared/versions.yaml)
[ -n "$kubernetes_version" ] || fail "could not read the Kubernetes version from nodes/shared/versions.yaml."

# An empty --skip-kinds includes Secrets and custom resource definitions
flate build all --path "$admin_repo/cluster" \
  --source-root "flux-system/flux-system=$admin_repo" \
  --source-root "flux-system/yggdrasil=$repo" \
  --source-root "sample/yggdrasil=$repo" \
  --source-root "small-game/yggdrasil=$repo" \
  --source-root "other-game/yggdrasil=$repo" \
  --strict-substitutions --skip-kinds= --kube-version "$kubernetes_version" \
  --no-progress >"$output/rendered.yaml" ||
  fail "could not render everything, see above."

# --- Check every rendered file against its schema ---

# Parts can bring their own kinds, so take the schemas of those from the result
flux-schema extract crd "$output/rendered.yaml" --output-dir "$output/schemas" >/dev/null
# Flux's own kinds are newer than the ones that flux-schema brings
flux install --export --components-extra=source-watcher >"$work/flux.yaml"
operator_version=$(sed -n 's/^FLUX_OPERATOR_VERSION=//p' tests/cluster/run.sh)
helm template flux-operator oci://ghcr.io/controlplaneio-fluxcd/charts/flux-operator \
  --version "$operator_version" --include-crds >"$work/flux-operator.yaml" ||
  fail "could not download the Flux Operator's chart, see above."
# Cilium brings its own kinds when it starts
cilium_version=$(sed -n 's/^CILIUM_VERSION=//p' tests/cluster/cluster.sh)
for kind in v2/ciliumnetworkpolicies v2/ciliumclusterwidenetworkpolicies v2alpha1/ciliumgatewayclassconfigs; do
  echo ---
  curl --fail --silent --show-error --location --retry 3 \
    "https://raw.githubusercontent.com/cilium/cilium/v$cilium_version/pkg/k8s/apis/cilium.io/client/crds/$kind.yaml"
done >"$work/cilium.yaml" || fail "could not download Cilium's kinds, see above."
flux-schema extract crd "$work/flux.yaml" "$work/flux-operator.yaml" "$work/cilium.yaml" \
  --output-dir "$output/schemas" >/dev/null

flux-schema validate "$output/rendered.yaml" \
  --schema-location "$output/schemas" --schema-location "$FLUX_SCHEMA_CATALOG" |
  tee "$output/result.txt" ||
  fail "some rendered files are invalid, see above."

# flux-schema also passes when it was given nothing
grep -q 'Valid: [1-9]' "$output/result.txt" || fail "nothing was rendered, so nothing was checked."

# --- Check the images that only the operator for databases uses ---

# It starts them in the spaces of apps, where the cluster refuses an image without one
for file in infrastructure/databases/*.yaml infrastructure/postgres-versions/*.yaml; do
  ! grep -E '^[ -]+(image|tag): .' "$file" | grep -vE '@sha256:[0-9a-f]{64}$' ||
    fail "$file: every image must end with its fingerprint, @sha256: and 64 letters and numbers."
done

# --- Ask whether the cluster would refuse any of it ---

tests/rules/run.py "$output/rendered.yaml" || fail "the platform's rules refuse some rendered files, see above."
