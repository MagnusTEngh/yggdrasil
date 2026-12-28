#!/usr/bin/env bash
# Sets up a machine with scripts/nodes.py, lets Flux start from a fake admin repo
# and install main, switches it to the commit being tested like a merge would, and
# removes the cluster again. People, agents and CI all use this.
#
# Usage: nix develop -c tests/cluster/run.sh
#
# Results are written to tests/cluster/output/. See docs/how-to/development.md.
set -euo pipefail

# Flux's own version is in admin-repo/cluster/flux-instance.yaml.
FLUX_OPERATOR_VERSION=0.65.0

# This machine's address, as seen from the cluster
HOST=10.5.0.1
ADMIN_REPO_PORT=2222
PUBLIC_REPO_PORT=8080

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=tests/cluster/cluster.sh
source "$here/cluster.sh"
need flux sops age-keygen sshd git

commit=$(git -C "$here" rev-parse HEAD)
[ -z "$(git -C "$here" status --porcelain)" ] ||
  echo "warning: uncommitted changes are not tested, only commit $commit"
# The version of main that the commit builds on
main_commit=$(git -C "$here" merge-base origin/main "$commit") ||
  fail "cannot find where commit $commit left main. Run 'git fetch origin main' first."

prepare
echo "Testing an update from main ($main_commit) to $commit" | tee "$output/summary.txt"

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
git init -q -b main "$admin_repo"
age-keygen -o "$work/cluster.agekey" 2>/dev/null
ssh-keygen -q -t ed25519 -N '' -f "$work/login"
ssh-keygen -q -t ed25519 -N '' -f "$work/server"

# Makes the fake admin repo look as it does in a commit of this repo, and
# points Flux to that commit
fill_admin_repo() {
  local version=$1
  find "$admin_repo" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -r {} +
  git -C "$here" archive "$version" admin-repo | tar -x -C "$admin_repo" --strip-components=1
  # The cluster never reads these, and here they are not encrypted
  rm -rf "$admin_repo/nodes"
  grep -rlE --exclude-dir=.git 'ADMIN_REPO_URL|PUBLIC_REPO_URL|COMMIT_BEING_TESTED|CLUSTER_KEY' "$admin_repo" |
    xargs sed -i \
      -e "s#ADMIN_REPO_URL#ssh://$(id -un)@$HOST:$ADMIN_REPO_PORT/admin-repo#" \
      -e "s#PUBLIC_REPO_URL#http://$HOST:$PUBLIC_REPO_PORT/yggdrasil#" \
      -e "s#COMMIT_BEING_TESTED#$version#" \
      -e "s#CLUSTER_KEY#$(age-keygen -y "$work/cluster.agekey")#"
  (
    cd "$admin_repo"
    find infrastructure apps -name '*.yaml' -exec sops encrypt --in-place {} \;
    ! grep -rnE --exclude-dir=.git 'example\.com|fake-value' . ||
      fail "the fake admin repo has a value that is not encrypted."
    git add --all
    git -c user.name=test -c user.email=test@example.com commit -q -m "Use $version"
  )
}
fill_admin_repo "$main_commit"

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

# --- This repo, with main and the commit being tested ---

# Served from here, because Flux fetches a commit only if it is on a branch, and
# GitHub's merge of a pull request into main is not on one.
start_step "Serve this repo"
public_repo=$work/public-repo
git init -q --bare -b main "$public_repo"
git -C "$here" push -q --no-verify "$public_repo" \
  "$main_commit:refs/heads/main" "$commit:refs/heads/being-tested"
"$here/serve-repo.py" "$HOST" "$PUBLIC_REPO_PORT" "$public_repo" 2>"$output/public-repo-server.log" &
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

# --- Install main ---

# Waits until a Flux job has installed a commit and everything in it is ready
wait_for_job() {
  local namespace=$1 job=$2 version=$3 deadline=$((SECONDS + 240)) installed=
  kubectl -n "$namespace" wait "kustomization/$job" --for=create --timeout=2m
  until [[ $installed == *"$version" ]]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "Flux job $namespace/$job did not install $version. It is at ${installed:-nothing}."
    sleep 2
    installed=$(kubectl -n "$namespace" get kustomization "$job" -o jsonpath='{.status.lastAppliedRevision}')
  done
  kubectl -n "$namespace" wait "kustomization/$job" --for=condition=Ready --timeout=4m
}

# Waits until everything runs a commit of this repo
wait_for_commit() {
  local version=$1 admin_commit job
  admin_commit=$(git -C "$admin_repo" rev-parse HEAD)
  for job in flux-system platform-values app-secrets; do
    wait_for_job flux-system "$job" "$admin_commit"
  done
  wait_for_job flux-system apps "$version"
  wait_for_job sample sample "$version"
  # Flux updates itself too
  kubectl -n flux-system wait fluxinstance/flux --for=condition=Ready --timeout=5m
}

start_step "Install main"
wait_for_commit "$main_commit"
finish_step

# --- Switch to the commit being tested, as the real cluster does after a merge ---

start_step "Switch to the tested commit"
if [ "$commit" != "$main_commit" ]; then
  fill_admin_repo "$commit"
  flux reconcile source git flux-system
fi
wait_for_commit "$commit"
finish_step

start_step "Check the sample"
sample=/api/v1/namespaces/sample/services/sample:http/proxy
answer=$(kubectl get --raw "$sample/")
[[ $answer == *"Hello from sample.example.com"* ]] || fail "the sample gave an unexpected answer: $answer"
environment=$(kubectl get --raw "$sample/env")
[[ $environment == *FROM_ADMIN_REPO=fake-value-for-sample* ]] ||
  fail "the sample did not get its secret from the admin repo"
finish_step

# --- What is allowed, and what is refused ---

start_step "Check the access cases"
# shellcheck source=tests/cluster/access-cases.sh
source "$here/access-cases.sh"
finish_step
