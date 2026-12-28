#!/usr/bin/env bash
# Starts a test cluster on a machine set up with scripts/nodes.py, lets Flux deploy the sample from the commit being
# tested, and removes the cluster again. People, agents and CI all use this.
#
# Usage: nix develop -c tests/cluster/run.sh
#
# The commit must be pushed, because Flux fetches it from the repo's origin.
# Results are written to tests/cluster/output/. See docs/how-to/development.md.
set -euo pipefail

# Talos and Kubernetes follow talosctl, which flake.nix fixes to one version.
CILIUM_VERSION=1.20.6
FLUX_OPERATOR_VERSION=0.65.0
FLUX_VERSION=2.10.2

CLUSTER=yggdrasil-test
NODE=10.5.0.2
MACHINE=test-node
FAKE_DOMAIN=example.com

here=$(cd "$(dirname "$0")" && pwd)
output=$here/output

fail() {
  echo "error: $*" >&2
  exit 1
}

# --- Checks before anything is started ---

for tool in talosctl kubectl flux helm python3; do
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
cp -r "$here/private" "$work/private"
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

# --- Flux ---

start_step "Install Flux"
helm install flux-operator oci://ghcr.io/controlplaneio-fluxcd/charts/flux-operator \
  --version "$FLUX_OPERATOR_VERSION" --namespace flux-system --create-namespace --wait
kubectl apply -f - <<YAML
apiVersion: fluxcd.controlplane.io/v1
kind: FluxInstance
metadata:
  name: flux
  namespace: flux-system
spec:
  distribution:
    version: "$FLUX_VERSION"
    registry: ghcr.io/fluxcd
  components: [source-controller, kustomize-controller, helm-controller, notification-controller]
YAML
kubectl -n flux-system wait fluxinstance/flux --for=condition=Ready --timeout=5m
finish_step

# --- The sample, from the commit being tested ---

start_step "Deploy the sample"
kubectl apply -f - <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata:
  name: yggdrasil
  namespace: flux-system
spec:
  interval: 10m
  url: $repo_url
  ref:
    commit: $commit
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: sample
  namespace: flux-system
spec:
  interval: 10m
  timeout: 3m
  prune: true
  wait: true
  path: ./tests/cluster/sample
  sourceRef:
    kind: GitRepository
    name: yggdrasil
  postBuild:
    substitute:
      domain: $FAKE_DOMAIN
YAML
kubectl -n flux-system wait kustomization/sample --for=condition=Ready --timeout=4m

finish_step

start_step "Check the sample"
revision=$(kubectl -n flux-system get kustomization sample -o jsonpath='{.status.lastAppliedRevision}')
[[ $revision == *"$commit" ]] || fail "Flux deployed $revision instead of $commit"
answer=$(kubectl get --raw /api/v1/namespaces/sample/services/sample:http/proxy/)
[[ $answer == *"Hello from sample.$FAKE_DOMAIN"* ]] || fail "the sample gave an unexpected answer: $answer"
finish_step
