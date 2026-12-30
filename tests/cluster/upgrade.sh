#!/usr/bin/env bash
# Starts a test cluster with the previous minor version of Talos and Kubernetes,
# and upgrades both with scripts/upgrade.py to the versions this repo uses. An
# app and its data must survive, also when the new Talos version can't start and
# a person picks the old one in the start menu.
#
# Usage: nix develop -c tests/cluster/upgrade.sh
#
# Results are written to tests/cluster/output/. See docs/how-to/development.md.
set -euo pipefail

# The newest release of the minor version before the one in flake.nix. Change
# version and hash together. The hash is in sha256sum.txt on the release's page.
OLD_TALOS=1.14.9
OLD_TALOSCTL_SHA256=08a909d44f01b9e808734cef4d06c8968b98c4518af2a26f98bcbd21c7e112f8
# The newest release of the minor version before the one in nodes/shared/versions.yaml
OLD_KUBERNETES=1.37.1

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=tests/cluster/cluster.sh
source "$here/cluster.sh"
need curl

upgrade() {
  local part=$1 version=$2
  shift 2
  "$repo/scripts/upgrade.py" "$part" "$version" --node "$NODE" --save-to "$work/saved" "$@"
}

# Runs an upgrade that must fail with a certain message
expect_failure() {
  local expected=$1 message
  shift
  if message=$(upgrade "$@" 2>&1); then
    fail "this should have failed: upgrade $*"$'\n'"$message"
  fi
  echo "$message"
  [[ $message == *"$expected"* ]] || fail "it failed for another reason than: $expected"
}

snapshots() {
  find "$work/saved" -name '*.snapshot' -size +0 2>/dev/null | wc -l
}

# Not a function, because `retry` can only run commands
in_app=(kubectl -n keeps-data exec deployment/keeps-data --)

count_in_log() {
  retry 120 "${in_app[@]}" sh -c "grep -c $1 /data/log || true"
}

# Checks that the app has restarted cleanly and still has its data
check_app() {
  local starts=$((starts_before + 1)) deadline=$((SECONDS + 180))
  until [ "$(count_in_log started)" -ge "$starts" ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the app has not started again."
    sleep 3
  done
  [ "$(retry 60 "${in_app[@]}" cat /data/name)" = "$name" ] || fail "the app lost its data."
  starts_before=$(count_in_log started)
  [ "$(count_in_log stopped)" -eq $((starts_before - 1)) ] ||
    fail "the app was not stopped cleanly. Its log: $("${in_app[@]}" cat /data/log)"
}

prepare
new_talos=$(talosctl version --client --short | sed -nE 's/.*v([0-9.]+).*/\1/p' | head -n 1)
new_kubernetes=$(sed -n 's/^kubernetes: //p' "$repo/nodes/shared/versions.yaml")
[ -n "$new_talos" ] && [ -n "$new_kubernetes" ] || fail "could not read the new versions."
echo "Testing an upgrade from Talos $OLD_TALOS to $new_talos, and Kubernetes $OLD_KUBERNETES to $new_kubernetes" |
  tee "$output/summary.txt"

mkdir "$work/old"
curl -fsSL --retry 3 -o "$work/old/talosctl" \
  "https://github.com/siderolabs/talos/releases/download/v$OLD_TALOS/talosctl-linux-amd64"
echo "$OLD_TALOSCTL_SHA256  $work/old/talosctl" | sha256sum --check --quiet
chmod +x "$work/old/talosctl"

# A home machine that hasn't been upgraded yet was also set up by the old
# talosctl, with the old version of Kubernetes
new_path=$PATH new_repo=$repo
PATH=$work/old:$PATH
repo=$work/old-repo
mkdir "$repo"
cp -R "$new_repo/scripts" "$new_repo/nodes" "$repo/"
sed -i "s/^kubernetes: .*/kubernetes: $OLD_KUBERNETES/" "$repo/nodes/shared/versions.yaml"
start_cluster
PATH=$new_path repo=$new_repo

start_step "Start an app with data"
kubectl apply -f "$here/keeps-data.yaml"
kubectl -n keeps-data rollout status deployment/keeps-data --timeout=3m
name=$(retry 60 "${in_app[@]}" cat /data/name)
starts_before=$(count_in_log started)
finish_step

start_step "Refuse to skip a version"
IFS=. read -r major minor _ <<<"$OLD_TALOS"
expect_failure "skips a version" talos "$major.$((minor + 2)).0"
[ "$(snapshots)" -eq 0 ] || fail "a refused upgrade should not get as far as saving the state."
finish_step

# The new version with kernel settings that stop it right after it starts. It
# doesn't return by itself, so this follows the platform admin's guide.
start_step "Return from a broken Talos"
broken=$(curl -fsS --retry 3 --data-binary @- https://factory.talos.dev/schematics <<'YAML' |
customization:
  extraKernelArgs:
    - rdinit=/does-not-exist
    - panic=5
YAML
  python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])')
expect_failure "the machine runs Talos $OLD_TALOS, not $new_talos" talos "$new_talos" --schematic "$broken" &
attempt=$!
machine=$work/.talos/clusters/$CLUSTER/$CLUSTER-controlplane-1
talos_root "$here/pick-old-talos.py" "$machine.log" "$machine.monitor"
wait "$attempt"
check_app
# Without this, the next restart starts the broken version again
talosctl --nodes "$NODE" --endpoints "$NODE" rollback
check_app
# A full restart, so that the start menu decides
talosctl --nodes "$NODE" --endpoints "$NODE" reboot --mode powercycle
check_app
[ "$(talos_root grep -c 'Kernel panic' "$machine.log")" -eq 1 ] || fail "the broken Talos started again."
finish_step

start_step "Upgrade Talos"
upgrade talos "$new_talos"
check_app
kubectl get node "$MACHINE" -o jsonpath='{.status.nodeInfo.osImage}{"\n"}' | grep -F "v$new_talos"
kubectl get node "$MACHINE" -o jsonpath='{.status.nodeInfo.kubeletVersion}{"\n"}' | grep -Fx "v$OLD_KUBERNETES"
finish_step

start_step "Upgrade Kubernetes"
upgrade kubernetes "$new_kubernetes"
kubectl get node "$MACHINE" -o jsonpath='{.status.nodeInfo.kubeletVersion}{"\n"}' | grep -Fx "v$new_kubernetes"
[ "$(retry 120 "${in_app[@]}" cat /data/name)" = "$name" ] || fail "the app lost its data."
finish_step

[ "$(snapshots)" -eq 3 ] || fail "each of the three upgrades should have saved the state first."
