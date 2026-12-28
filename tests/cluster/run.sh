#!/usr/bin/env bash
# Sets up a machine with scripts/nodes.py, lets Flux start from a fake admin repo
# and deploy the sample from the commit being tested, and removes the cluster
# again. People, agents and CI all use this.
#
# Usage: nix develop -c tests/cluster/run.sh
#
# The commit must be pushed, because Flux fetches it from the repo's origin.
# Results are written to tests/cluster/output/. See docs/how-to/development.md.
set -euo pipefail

# Flux's own version is in admin-repo/cluster/flux-instance.yaml.
FLUX_OPERATOR_VERSION=0.65.0

# This machine's address, as seen from the cluster
HOST=10.5.0.1
ADMIN_REPO_PORT=2222

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=tests/cluster/cluster.sh
source "$here/cluster.sh"
need flux sops age-keygen sshd git

commit=$(git -C "$here" rev-parse HEAD)
# Flux needs an https address without a login, whatever origin looks like
repo_url=$(git -C "$here" remote get-url origin |
  sed -E 's#^(ssh://)?git@([^:/]+)[:/]#https://\2/#; s#^https://[^/@]+@#https://#')
[ -n "$(git -C "$here" branch --remotes --contains "$commit")" ] ||
  fail "commit $commit is not pushed, so Flux cannot fetch it."
[ -z "$(git -C "$here" status --porcelain)" ] ||
  echo "warning: uncommitted changes are not tested, only commit $commit"

prepare
echo "Testing commit $commit" | tee "$output/summary.txt"

start_cluster

start_step "Check the node's labels"
node_labels=$(kubectl get node "$MACHINE" -o jsonpath='{.metadata.labels}')
for option in availability cost; do
  value=$(sed -n "s/^$option: //p" "$here/nodes/$MACHINE.yaml")
  [[ $node_labels == *"\"yggdrasil/$option\":\"$value\""* ]] ||
    fail "the node should have yggdrasil/$option=$value, but has $node_labels"
done
finish_step

# --- A fake admin repo, private and encrypted like the real one ---

start_step "Make the fake admin repo"
admin_repo=$work/admin-repo
cp -R "$here/admin-repo" "$admin_repo"
# The cluster never reads these, and here they are not encrypted
rm -r "$admin_repo/nodes"
age-keygen -o "$work/cluster.agekey" 2>/dev/null
ssh-keygen -q -t ed25519 -N '' -f "$work/login"
ssh-keygen -q -t ed25519 -N '' -f "$work/server"

grep -rlE 'ADMIN_REPO_URL|PUBLIC_REPO_URL|COMMIT_BEING_TESTED|CLUSTER_KEY' "$admin_repo" | xargs sed -i \
  -e "s#ADMIN_REPO_URL#ssh://$(id -un)@$HOST:$ADMIN_REPO_PORT/admin-repo#" \
  -e "s#PUBLIC_REPO_URL#$repo_url#" \
  -e "s#COMMIT_BEING_TESTED#$commit#" \
  -e "s#CLUSTER_KEY#$(age-keygen -y "$work/cluster.agekey")#"
(
  cd "$admin_repo"
  find infrastructure apps -name '*.yaml' -exec sops encrypt --in-place {} \;
  ! grep -rnE 'example\.com|fake-value' . || fail "the fake admin repo has a value that is not encrypted."
  git init -q -b main
  git add .
  git -c user.name=test -c user.email=test@example.com commit -q -m "Fake admin repo"
)

# Serves only this repo, read-only, and only to the key that Flux gets
cat >"$work/sshd_config" <<CONFIG
ListenAddress $HOST:$ADMIN_REPO_PORT
HostKey $work/server
AuthorizedKeysFile $work/login.pub
AuthenticationMethods publickey
StrictModes no
PidFile none
DisableForwarding yes
PermitTTY no
ForceCommand $(command -v git) upload-pack $admin_repo
CONFIG
"$(command -v sshd)" -D -e -f "$work/sshd_config" 2>"$output/admin-repo-server.log" &
background+=($!)
finish_step

# --- Flux ---

start_step "Install Flux"
helm install flux-operator oci://ghcr.io/controlplaneio-fluxcd/charts/flux-operator \
  --version "$FLUX_OPERATOR_VERSION" --namespace flux-system --create-namespace --wait
# The only two secrets made by hand. Everything else comes from the admin repo.
kubectl -n flux-system create secret generic cluster-key --from-file="$work/cluster.agekey"
kubectl -n flux-system create secret generic admin-repo-login \
  --from-file=identity="$work/login" \
  --from-literal=known_hosts="[$HOST]:$ADMIN_REPO_PORT $(cut -d' ' -f1,2 "$work/server.pub")"
kubectl apply -f "$admin_repo/cluster/flux-instance.yaml"
kubectl -n flux-system wait fluxinstance/flux --for=condition=Ready --timeout=5m
finish_step

# --- The sample, from the commit being tested ---

wait_for_job() {
  kubectl -n "$1" wait "kustomization/$2" --for=create --timeout=2m
  kubectl -n "$1" wait "kustomization/$2" --for=condition=Ready --timeout=4m
}

start_step "Deploy the sample"
for job in flux-system platform-values apps app-secrets; do
  wait_for_job flux-system "$job"
done
wait_for_job sample sample
finish_step

start_step "Check the sample"
revision=$(kubectl -n sample get kustomization sample -o jsonpath='{.status.lastAppliedRevision}')
[[ $revision == *"$commit" ]] || fail "Flux deployed $revision instead of $commit"
sample=/api/v1/namespaces/sample/services/sample:http/proxy
answer=$(kubectl get --raw "$sample/")
[[ $answer == *"Hello from sample.example.com"* ]] || fail "the sample gave an unexpected answer: $answer"
environment=$(kubectl get --raw "$sample/env")
[[ $environment == *FROM_ADMIN_REPO=fake-value-for-sample* ]] ||
  fail "the sample did not get its secret from the admin repo"
finish_step

# --- What must not work. The sample above is the allowed case for each. ---

# Starts a copy of the sample's Flux job with one change, and expects it to
# fail with a certain message
expect_refusal() {
  local what=$1 namespace=$2 change=$3 expected=$4 message
  kubectl create --dry-run=client -o json -f - <<YAML |
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: refused
  namespace: $namespace
spec:
  serviceAccountName: flux
  interval: 10m
  timeout: 1m
  prune: true
  path: ./tests/cluster/sample/app
  sourceRef:
    kind: GitRepository
    name: yggdrasil
YAML
    kubectl patch --local -f - --type merge -p "$change" -o json | kubectl apply -f -
  kubectl -n "$namespace" wait kustomization/refused --for=condition=Ready=False --timeout=2m ||
    fail "$what was not refused"
  message=$(kubectl -n "$namespace" get kustomization refused \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}')
  [[ $message =~ $expected ]] || fail "$what was refused for another reason: $message"
  kubectl -n "$namespace" delete kustomization refused
  echo "refused, as it should be: $what ($message)"
}

start_step "Check what is refused"
expect_refusal "a missing value" sample \
  '{"spec":{"postBuild":{"substituteStrategy":"Always"}}}' \
  'domain'
expect_refusal "the platform's values in an app's job" sample \
  '{"spec":{"postBuild":{"substituteFrom":[{"kind":"Secret","name":"platform-values"}]}}}' \
  'platform-values.*not found'
expect_refusal "the admin repo in an app's job" sample \
  '{"spec":{"sourceRef":{"name":"flux-system","namespace":"flux-system"}}}' \
  'cross-namespace'

job_can_read_secrets() {
  kubectl auth can-i get secrets --as system:serviceaccount:sample:flux -n "$1" || true
}
[ "$(job_can_read_secrets sample)" = yes ] || fail "the sample's job cannot read its own secrets"
[ "$(job_can_read_secrets flux-system 2>/dev/null)" = no ] || fail "the sample's job can read the platform's secrets"
finish_step
