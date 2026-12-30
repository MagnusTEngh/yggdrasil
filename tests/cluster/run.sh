#!/usr/bin/env bash
# Sets up a machine with scripts/nodes.py, lets Flux start from a fake admin repo
# and install main, switches it to the commit being tested like a merge would, and
# removes the cluster again. People, agents and CI all use this.
#
# Usage: nix develop -c tests/cluster/run.sh
#
# Results are written to tests/cluster/output/. See docs/how-to/development.md.
set -euo pipefail

# The version of Talos is in flake.nix, and of Kubernetes in nodes/shared/versions.yaml.
# renovate: datasource=helm depName=cilium registryUrl=https://helm.cilium.io
CILIUM_VERSION=1.20.6
# Flux's own version is in admin-repo/cluster/flux-instance.yaml.
# renovate: datasource=github-releases depName=controlplaneio-fluxcd/flux-operator
FLUX_OPERATOR_VERSION=0.65.0

CLUSTER=yggdrasil-test
NODE=10.5.0.2
MACHINE=test-node
# This machine's address, as seen from the cluster
HOST=10.5.0.1
ADMIN_REPO_PORT=2222
PUBLIC_REPO_PORT=8080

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
[ -z "$(git -C "$here" status --porcelain)" ] ||
  echo "warning: uncommitted changes are not tested, only commit $commit"
# The version of main that the commit builds on
main_commit=$(git -C "$here" merge-base origin/main "$commit") ||
  fail "cannot find where commit $commit left main. Run 'git fetch origin main' first."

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
  [ -z "$public_repo_server" ] || kill "$public_repo_server" 2>/dev/null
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
public_repo_server=
record_memory &
memory_recorder=$!
trap clean_up EXIT
trap 'exit 130' INT TERM

echo "Testing an update from main ($main_commit) to $commit" | tee "$output/summary.txt"

# --- Talos with Cilium ---

start_step "Start Talos and Cilium"
kubernetes_version=$(sed -n 's/^kubernetes: //p' "$here/../../nodes/shared/versions.yaml")
[ -n "$kubernetes_version" ] || fail "could not read the Kubernetes version from nodes/shared/versions.yaml."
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
    --presets iso,maintenance --workers 0 --cpus-controlplanes 4 --memory-controlplanes 8GiB \
    --disks virtio:60GiB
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
git init -q -b main "$admin_repo"
age-keygen -o "$work/cluster.agekey" 2>/dev/null
ssh-keygen -q -t ed25519 -N '' -f "$work/login"
ssh-keygen -q -t ed25519 -N '' -f "$work/server"

as_test=(-c user.name=test -c user.email=test@example.com)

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
    git "${as_test[@]}" commit -q -m "Use $version"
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
admin_repo_server=$!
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
public_repo_server=$!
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

# Waits until an app runs its app file from the commit being tested
wait_for_app() {
  local app=$1 deadline=$((SECONDS + 240)) found= digest= installed=
  kubectl -n "$app" wait helmrelease/app --for=create --timeout=2m
  until [[ $found == *"$commit" && -n $digest && $installed == *"+${digest:7:12}" ]]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "$app did not get its app file from $commit. Flux found ${found:-nothing} and installed ${installed:-nothing}."
    sleep 2
    found=$(kubectl -n "$app" get externalartifact app -o jsonpath='{.status.artifact.metadata.org\.opencontainers\.image\.revision}')
    digest=$(kubectl -n "$app" get externalartifact app -o jsonpath='{.status.artifact.digest}')
    installed=$(kubectl -n "$app" get helmrelease app -o jsonpath='{.status.lastAttemptedRevision}')
  done
  kubectl -n "$app" wait helmrelease/app --for=condition=Ready --timeout=4m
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
wait_for_job flux-system storage "$commit"
finish_step

start_step "Check the sample"
sample=/api/v1/namespaces/sample/services/sample:http/proxy
answer=$(kubectl get --raw "$sample/")
[[ $answer == *"Hello from sample.example.com"* ]] || fail "the sample gave an unexpected answer: $answer"
environment=$(kubectl get --raw "$sample/env")
[[ $environment == *FROM_ADMIN_REPO=fake-value-for-sample* ]] ||
  fail "the sample did not get its secret from the admin repo"
finish_step

start_step "Check the apps from app files"
for app in hello-world hello-again saves-files whole-internet; do
  wait_for_app "$app"
done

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

# --- Storage ---

# Runs a command in an app's container
in_app() {
  kubectl -n "$1" exec deployment/app -- sh -c "$2"
}

start_step "Fill the storage of one app"
in_app saves-files 'echo keep me >/data/note'
# Twice the size of its storage, so this ends even if there is no limit
! result=$(in_app saves-files 'dd if=/dev/zero of=/data/filler bs=1M count=600' 2>&1) ||
  fail "saves-files could save more than its storage has room for"
[[ $result == *"No space left on device"* ]] || fail "saves-files could not save for another reason: $result"
in_app hello-again 'echo saved >/data/note && sync /data/note && grep -q saved /data/note' ||
  fail "hello-again could not save while the storage of saves-files was full"
finish_step

start_step "Fill the rest of the disk from an app"
pod=$(kubectl -n saves-files get pod -l app=saves-files -o name)
# In synced pieces, because one large write uses up the app's memory, and a
# restart would empty the folder. Kubernetes may stop the app before the end.
in_app saves-files 'for i in $(seq 30); do dd if=/dev/zero of=/tmp/filler$i bs=1M count=50 conv=fsync 2>/dev/null || exit; done' || true
kubectl -n saves-files wait "$pod" --for=jsonpath='{.status.reason}'=Evicted --timeout=3m ||
  fail "saves-files could fill the disk that everything shares"
reason=$(kubectl -n saves-files get "$pod" -o jsonpath='{.status.message}')
[[ $reason == *"ephemeral local storage usage exceeds"* ]] || fail "saves-files was stopped for another reason: $reason"
kubectl -n saves-files rollout status deployment/app --timeout=2m
finish_step

# Lets Flux go from one commit of this repo to another
switch_commit() {
  grep -rl "$1" "$admin_repo/cluster" | xargs sed -i "s/$1/$2/"
  git -C "$admin_repo" "${as_test[@]}" commit -q -a -m "Use $2"
  flux reconcile source git flux-system
  wait_for_commit "$2"
}

# Adds a commit without the folder of an app to the copy that Flux reads
commit_without() {
  local tree
  export GIT_INDEX_FILE=$work/index GIT_DIR=$public_repo
  git read-tree "$commit"
  git rm -r -q --cached "tests/cluster/apps/$1"
  tree=$(git write-tree)
  git "${as_test[@]}" commit-tree "$tree" -p "$commit" -m "Remove $1"
}

start_step "Remove an app"
removed_commit=$(commit_without saves-files)
git -C "$public_repo" update-ref refs/heads/being-tested "$removed_commit"
switch_commit "$commit" "$removed_commit"
kubectl -n saves-files wait helmrelease/app --for=delete --timeout=4m
kubectl -n saves-files wait pod -l app=saves-files --for=delete --timeout=2m
volume=$(kubectl -n saves-files get pvc data -o jsonpath='{.status.phase} {.spec.volumeName}')
[[ $volume == "Bound "* ]] || fail "the storage of saves-files is gone: $volume"
finish_step

# As when its job disappears from the admin repo by mistake. Flux makes the job
# again in the next step.
start_step "Remove the job for storage"
kubectl -n flux-system delete kustomization storage --timeout=2m
! kubectl get storageclass/lvm 2>/dev/null || fail "Flux removed nothing with the job, so this step proves nothing"
for kept in namespace/storage "-n flux-system helmrelease/openebs-lvm"; do
  # shellcheck disable=SC2086 # Two of these are separate words
  deleted=$(kubectl get $kept -o jsonpath='{.metadata.deletionTimestamp}') || fail "$kept is gone, and everyone's files with it"
  [ -z "$deleted" ] || fail "$kept is being deleted, and everyone's files with it"
done
finish_step

start_step "Put the app back"
switch_commit "$removed_commit" "$commit"
wait_for_app saves-files
[ "$(in_app saves-files 'cat /data/note')" = "keep me" ] || fail "saves-files lost its files"
finish_step

start_step "Give a folder more room"
# As when its app file gets a larger size
kubectl -n hello-again patch pvc data -p '{"spec":{"resources":{"requests":{"storage":"600Mi"}}}}'
retry 180 kubectl -n hello-again exec deployment/app -- \
  sh -c '[ "$(df -P -m /data | awk "END {print \$2}")" -gt 450 ]'
in_app hello-again 'grep -q saved /data/note' || fail "hello-again lost its files"
finish_step

# --- What is allowed, and what is refused ---

start_step "Check what the cluster refuses"
# Without Kubernetes' own standards for pods, so that only the platform's rules
# can refuse an example
kubectl create namespace rule-examples
kubectl label namespace rule-examples pod-security.kubernetes.io/enforce=privileged
kubectl -n rule-examples wait serviceaccount/default --for=create --timeout=1m
"$here/../rules/run.py" --cluster || fail "the cluster and tests/rules/examples.yaml disagree, see above"
finish_step

start_step "Check the access cases"
# shellcheck source=tests/cluster/debugging-agent.sh
source "$here/debugging-agent.sh"
prepare_agent
as_agent get nodes,pods,deployments,events,kustomizations,helmreleases --all-namespaces >/dev/null ||
  fail "a debugging agent can't read the cluster's state"
as_agent --namespace storage logs daemonset/openebs-lvm-lvm-localpv-node --all-containers --tail 1 >/dev/null ||
  fail "a debugging agent can't read the logs of the storage driver"
# shellcheck source=tests/cluster/access-cases.sh
source "$here/access-cases.sh"
finish_step

start_step "Check the agents' record"
ask_for_secret before-upgrade
check_record before-upgrade
finish_step

# --- The record must outlive a restart and an upgrade. This does both at once:
# it installs the same version of Talos again, and the machine restarts. ---

start_step "Upgrade Talos"
boot_id() {
  talosctl --nodes "$NODE" --endpoints "$NODE" read /proc/sys/kernel/random/boot_id
}
boot_before=$(boot_id)
# There is no other machine to move the apps to first
talosctl --nodes "$NODE" --endpoints "$NODE" upgrade --drain=false --timeout 10m
ask_for_secret after-upgrade
[ "$(boot_id)" != "$boot_before" ] || fail "the machine did not restart."
check_record before-upgrade
check_record after-upgrade
[ "$(retry 180 kubectl -n saves-files exec deployment/app -- cat /data/note)" = "keep me" ] ||
  fail "saves-files lost its files in the upgrade"
finish_step
