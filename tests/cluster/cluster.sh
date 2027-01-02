#!/usr/bin/env bash
# What run.sh and upgrade.sh share: starting one virtual machine with Talos and
# Cilium, timing each step, and removing everything again. Only for `source`.

# The version of Talos is the one of talosctl.
# renovate: datasource=helm depName=cilium registryUrl=https://helm.cilium.io
CILIUM_VERSION=1.20.6
# Must be one that this version of Cilium supports, so check that before an update:
# https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/
# renovate: datasource=github-releases depName=kubernetes-sigs/gateway-api
GATEWAY_API_VERSION=1.6.1

CLUSTER=yggdrasil-test
NODE=10.5.0.2
MACHINE=test-node

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
output=$here/output
# Where nodes.py and the version of Kubernetes come from
repo=$here/../..

fail() {
  echo "error: $*" >&2
  exit 1
}

# Stops if one of these tools, or something every test cluster needs, is missing
need() {
  local tool
  for tool in talosctl kubectl helm python3 curl "$@"; do
    command -v "$tool" >/dev/null || fail "$tool is missing. Run this inside 'nix develop'."
  done
  for tool in qemu-system-x86_64 qemu-img; do
    command -v "$tool" >/dev/null || fail "$tool is missing. On Ubuntu: apt-get install qemu-system-x86 qemu-utils ovmf"
  done
  [ -e /dev/kvm ] || fail "/dev/kvm is missing, so this machine cannot run virtual machines."
}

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

save_logs() {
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
    save_logs
  fi
  kill "${background[@]}" 2>/dev/null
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

# Makes sure that everything is removed again. Call this before start_cluster.
prepare() {
  # Everything the cluster leaves on this machine goes in one folder
  work=$(mktemp -d)
  export KUBECONFIG=$work/.kube/config
  export TALOSCONFIG=$work/.talos/config
  rm -rf "$output"
  mkdir -p "$output"

  start_step "Prepare"
  record_memory &
  background=($!)
  trap clean_up EXIT
  trap 'exit 130' INT TERM
}

# Starts Talos with Cilium
start_cluster() {
  start_step "Start Talos and Cilium"
  kubernetes_version=$(sed -n 's/^kubernetes: //p' "$repo/nodes/shared/versions.yaml")
  [ -n "$kubernetes_version" ] || fail "could not read the Kubernetes version from nodes/shared/versions.yaml."
  {
    # The kinds that describe the entrances. Cilium looks for them only when it starts.
    printf 'apiVersion: v1alpha1\nkind: KubeInlineManifestConfig\nname: gateway-api\nmanifest: |\n'
    curl --fail --silent --show-error --location --retry 3 \
      "https://github.com/kubernetes-sigs/gateway-api/releases/download/v$GATEWAY_API_VERSION/standard-install.yaml" |
      sed 's/^/  /'
    printf -- '---\napiVersion: v1alpha1\nkind: KubeInlineManifestConfig\nname: cilium\nmanifest: |\n'
    helm template cilium cilium --repo https://helm.cilium.io --version "$CILIUM_VERSION" \
      --namespace kube-system --kube-version "$kubernetes_version" \
      --values "$here/cilium-values.yaml" | sed 's/^/  /'
  } >"$work/cilium-patch.yaml"

  # The same command as for a real machine, with fake private values
  cp -R "$here/admin-repo/nodes" "$work/private"
  talosctl gen secrets --output-file "$work/private/secrets.yaml"
  "$repo/scripts/nodes.py" settings "$here/nodes/$MACHINE.yaml" \
    --private "$work/private" --patch "$work/cilium-patch.yaml" --output "$work/settings"

  # The machine starts without settings, like a new one at home. talosctl also
  # writes settings of its own to the current folder, which are not used.
  (
    cd "$work" || exit
    talos_root timeout --foreground 10m talosctl cluster create qemu --name "$CLUSTER" \
      --presets iso,maintenance --workers 0 --cpus-controlplanes 4 --memory-controlplanes 10GiB \
      --disks virtio:70GiB
  )
  own_work_files
  export TALOSCONFIG=$work/settings/talosconfig

  retry 120 talosctl apply-config --insecure --nodes "$NODE" --file "$work/settings/$MACHINE.yaml"
  # Works once Talos is installed and has restarted
  retry 420 talosctl --nodes "$NODE" --endpoints "$NODE" bootstrap
  retry 60 talosctl --nodes "$NODE" --endpoints "$NODE" kubeconfig --force "$KUBECONFIG"
  # Without a node, Cilium already counts as rolled out
  retry 180 kubectl get "node/$MACHINE"
  retry 180 kubectl -n kube-system get daemonset/cilium
  kubectl -n kube-system rollout status daemonset/cilium --timeout=5m
  kubectl wait "node/$MACHINE" --for=condition=Ready --timeout=3m
  finish_step
}
