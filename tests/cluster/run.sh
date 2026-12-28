#!/usr/bin/env bash
# Sets up a machine with scripts/nodes.py, lets Flux start from a fake admin repo
# and deploy the sample and the apps from the commit being tested, and removes
# the cluster again. People, agents and CI all use this.
#
# Usage: nix develop -c tests/cluster/run.sh
#
# The commit must be pushed, because Flux fetches it from the repo's origin.
# Results are written to tests/cluster/output/. See docs/how-to/development.md.
set -euo pipefail

# Talos and Kubernetes follow talosctl, which flake.nix fixes to one version.
CILIUM_VERSION=1.20.6
# Flux's own version is in admin-repo/cluster/flux-instance.yaml.
FLUX_OPERATOR_VERSION=0.65.0

CLUSTER=yggdrasil-test
NODE=10.5.0.2
MACHINE=test-node
# This machine's address, as seen from the cluster
HOST=10.5.0.1
ADMIN_REPO_PORT=2222

here=$(cd "$(dirname "$0")" && pwd)
output=$here/output

fail() {
  echo "error: $*" >&2
  exit 1
}

# --- Checks before anything is started ---

for tool in talosctl kubectl flux helm sops age-keygen sshd git python3; do
  command -v "$tool" >/dev/null || fail "$tool is missing. Run this inside 'nix develop'."
done
for tool in qemu-system-x86_64 qemu-img; do
  command -v "$tool" >/dev/null || fail "$tool is missing. On Ubuntu: apt-get install qemu-system-x86 qemu-utils ovmf"
done
[ -e /dev/kvm ] || fail "/dev/kvm is missing, so this machine cannot run virtual machines."

commit=$(git -C "$here" rev-parse HEAD)
# Flux needs an https address without a login, whatever origin looks like
repo_url=$(git -C "$here" remote get-url origin |
  sed -E 's#^(ssh://)?git@([^:/]+)[:/]#https://\2/#; s#^https://[^/@]+@#https://#')
[ -n "$(git -C "$here" branch --remotes --contains "$commit")" ] ||
  fail "commit $commit is not pushed, so Flux cannot fetch it."
[ -z "$(git -C "$here" status --porcelain)" ] ||
  echo "warning: uncommitted changes are not tested, only commit $commit"

# --- Everything the cluster leaves on this machine goes in one folder ---

work=$(mktemp -d)
export KUBECONFIG=$work/.kube/config
export TALOSCONFIG=$work/.talos/config
rm -rf "$output"
mkdir -p "$output"

# talosctl needs root for the virtual network. HOME keeps its files in $work.
talos_root() {
  sudo env "PATH=$PATH" "HOME=$work" "KUBECONFIG=$KUBECONFIG" "TALOSCONFIG=$TALOSCONFIG" "$@"
}

own_work_files() {
  sudo chown -R "$(id -u):$(id -g)" "$work"
}

record_memory() {
  while true; do
    free -m | awk '/^Mem:/ {print $3}'
    sleep 3
  done >"$work/memory"
}

# Repeats a command until it succeeds. Shows only the last attempt's output.
retry() {
  local deadline=$((SECONDS + $1)) result
  shift
  until result=$(timeout 30 "$@" 2>&1); do
    [ "$SECONDS" -lt "$deadline" ] || fail "gave up on: $*"$'\n'"$result"
    sleep 3
  done
  echo "$result"
}

start_step() {
  step=$1
  step_started=$SECONDS
}

finish_step() {
  printf '%-32s %4s s\n' "$step" "$((SECONDS - step_started))" | tee -a "$output/summary.txt"
}

save_state() {
  echo "Saving logs and the cluster's state to $output"
  own_work_files
  cp "$work/.talos/clusters/$CLUSTER"/*.log "$output/" 2>/dev/null || true
  timeout 60 talosctl -n "$NODE" -e "$NODE" kubeconfig --force "$KUBECONFIG" || true
  timeout 180 talosctl -n "$NODE" -e "$NODE" support --no-encryption -O "$output/talos-support.zip" >/dev/null || true
  timeout 180 kubectl cluster-info dump --all-namespaces --output-directory "$output/kubernetes" >/dev/null || true
  timeout 60 flux logs --all-namespaces >"$output/flux.log" || true
  # Short enough to read in the run's own log
  {
    timeout 30 kubectl get nodes,pods -A -o wide || true
    echo
    timeout 30 flux get all -A || true
    echo
    timeout 30 kubectl get events -A --sort-by=.lastTimestamp | tail -n 40 || true
  } 2>&1 | tee "$output/state.txt"
}

clean_up() {
  local status=$?
  trap - EXIT
  # A second Ctrl-C must not leave the cluster behind
  trap '' INT TERM
  set +e
  if [ "$status" -ne 0 ]; then
    echo "FAILED during: $step" | tee -a "$output/summary.txt"
    save_state
  fi
  kill "$memory_recorder" 2>/dev/null
  [ -z "$admin_repo_server" ] || kill "$admin_repo_server" 2>/dev/null
  echo "Peak memory in use on this machine: $(sort -n "$work/memory" | tail -n 1) MB" | tee -a "$output/summary.txt"
  start_step "Remove the cluster"
  if talos_root talosctl cluster destroy --name "$CLUSTER" --force; then
    sudo rm -rf "$work"
    finish_step
    printf '%-32s %4s s\n' "Total" "$SECONDS" | tee -a "$output/summary.txt"
  else
    echo "error: could not remove the cluster. Its files are in $work" | tee -a "$output/summary.txt" >&2
    status=1
  fi
  exit "$status"
}

start_step "Prepare"
admin_repo_server=
record_memory &
memory_recorder=$!
trap clean_up EXIT
trap 'exit 130' INT TERM

echo "Testing commit $commit" | tee "$output/summary.txt"

# --- Talos with Cilium ---

start_step "Start Talos and Cilium"
kubernetes_version=$(talosctl cluster create qemu --help | sed -nE 's/.*--kubernetes-version .*default "([^"]+)".*/\1/p')
[ -n "$kubernetes_version" ] || fail "could not read the Kubernetes version from talosctl."
{
  printf 'apiVersion: v1alpha1\nkind: KubeInlineManifestConfig\nname: cilium\nmanifest: |\n'
  helm template cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" \
    --namespace kube-system --kube-version "$kubernetes_version" \
    --values "$here/cilium-values.yaml" | sed 's/^/  /'
} >"$work/cilium-patch.yaml"

# The same command as for a real machine, with fake private values
cp -R "$here/admin-repo/nodes" "$work/private"
talosctl gen secrets --output-file "$work/private/secrets.yaml"
"$here/../../scripts/nodes.py" settings "$here/nodes/$MACHINE.yaml" \
  --private "$work/private" --patch "$work/cilium-patch.yaml" --output "$work/settings"

# The machine starts without settings, like a new one at home. talosctl also
# writes settings of its own to the current folder, which are not used.
(
  cd "$work"
  talos_root timeout --foreground 10m talosctl cluster create qemu --name "$CLUSTER" \
    --presets iso,maintenance --workers 0 --cpus-controlplanes 4 --memory-controlplanes 8GiB
)
own_work_files
export TALOSCONFIG=$work/settings/talosconfig

retry 120 talosctl apply-config --insecure --nodes "$NODE" --file "$work/settings/$MACHINE.yaml"
# Works once Talos is installed and has restarted
retry 420 talosctl --nodes "$NODE" --endpoints "$NODE" bootstrap
retry 60 talosctl --nodes "$NODE" --endpoints "$NODE" kubeconfig --force "$KUBECONFIG"
retry 180 kubectl -n kube-system get daemonset/cilium
kubectl -n kube-system rollout status daemonset/cilium --timeout=5m
kubectl wait "node/$MACHINE" --for=condition=Ready --timeout=3m
finish_step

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
admin_repo_server=$!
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

# --- The sample and the app files, from the commit being tested ---

wait_for_job() {
  kubectl -n "$1" wait "kustomization/$2" --for=create --timeout=2m
  kubectl -n "$1" wait "kustomization/$2" --for=condition=Ready --timeout=4m
}

start_step "Deploy the sample and the apps"
for job in flux-system platform-values apps sample app-secrets; do
  wait_for_job flux-system "$job"
done
wait_for_job sample sample
for app in hello-world hello-again; do
  kubectl -n "$app" wait helmrelease/app --for=create --timeout=2m
  kubectl -n "$app" wait helmrelease/app --for=condition=Ready --timeout=4m
done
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

start_step "Check the apps from app files"
revision=$(kubectl -n flux-system get gitrepository yggdrasil -o jsonpath='{.status.artifact.revision}')
[[ $revision == *"$commit" ]] || fail "Flux found the apps in $revision instead of $commit"

# Prints a page of an app: its folder name, and the path
open_app() {
  kubectl get --raw "/api/v1/namespaces/$1/services/app:http/proxy$2"
}
answer=$(open_app hello-world /env)
[[ $answer == *APP_URL=https://hello-world.example.com* ]] || fail "hello-world has the wrong address: $answer"
[[ $answer != *FROM_ADMIN_REPO* ]] || fail "hello-world got the secret of hello-again"
answer=$(open_app hello-again /env)
[[ $answer == *FROM_ADMIN_REPO=fake-value-for-hello-again* ]] || fail "hello-again did not get its secret"
answer=$(open_app hello-again /)
[[ $answer == *"Hello from https://hello-again.example.com"* ]] || fail "hello-again did not get its settings: $answer"

expect_limits() {
  local app=$1 expected=$2 actual
  actual=$(kubectl -n "$app" get pods -l "app=$app" -o jsonpath='{range .items[*].spec.containers[*].resources}{.requests.memory} {.limits.memory} {.limits.cpu}{end}')
  [ "$actual" = "$expected" ] ||
    fail "$app should have reserved memory, memory limit and CPU limit $expected, but has $actual"
}
expect_limits hello-world "128Mi 128Mi 500m"
expect_limits hello-again "16Mi 64Mi 250m"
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

# Whether the Flux job of one space can read the secrets in another
job_can_read_secrets() {
  kubectl auth can-i get secrets --as "system:serviceaccount:$1:flux" -n "$2" 2>/dev/null || true
}
for app in sample hello-world hello-again; do
  [ "$(job_can_read_secrets "$app" "$app")" = yes ] || fail "the job of $app cannot read its own secrets"
  for other in flux-system sample hello-world hello-again; do
    [ "$app" = "$other" ] || [ "$(job_can_read_secrets "$app" "$other")" = no ] ||
      fail "the job of $app can read the secrets of $other"
  done
done
finish_step
