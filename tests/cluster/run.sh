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
# renovate: datasource=github-releases depName=controlplaneio-fluxcd/flux-operator
FLUX_OPERATOR_VERSION=0.65.0

# This machine's address, as seen from the cluster
HOST=10.5.0.1
ADMIN_REPO_PORT=2222
PUBLIC_REPO_PORT=8080
# Also in admin-repo/monitoring/health-check.yaml and admin-repo/login/
MESSAGE_PORT=8002
# These are also in admin-repo/apps/*/backup.yaml
STORE_PORT=9000
SECOND_STORE_PORT=8000
PING_PORT=8001
# On that machine too, for a database outside the cluster and messages from the login. An
# address on the internet, because the home network is closed to apps. This one is
# reserved for examples.
OUTSIDE=203.0.113.1

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=tests/cluster/cluster.sh
source "$here/cluster.sh"
need flux sops age-keygen sshd git initdb postgres psql jq restic rest-server versitygw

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
    # Everything but what is no secret here. main can lack a folder that is new.
    find */ -name '*.yaml' ! -path 'cluster/*' ! -path 'certificates/*' -exec sops encrypt --in-place {} \;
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

# --- Stand-ins for the backup stores, the address that hears of each success, and Discord ---

start_step "Serve the outside world"
# A name in the cluster that leads to this machine, which is outside it, like one at
# home. hello-again lists the name in its app file too, and must not reach it.
kubectl apply -f - <<YAML
apiVersion: v1
kind: Service
metadata:
  name: home
  namespace: flux-system
spec:
  clusterIP: None
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: home
  namespace: flux-system
  labels:
    kubernetes.io/service-name: home
addressType: IPv4
endpoints:
  - addresses: ["$HOST"]
YAML
"$here/outside.py" "$HOST" "$MESSAGE_PORT" "$output/outside.log" &
background+=($!)
mkdir -p "$work/store/backups" "$work/second-store" "$work/pings"
touch "$work/pings/saves-files" "$work/pings/hello-again" "$work/pings/keeps-records" "$work/pings/login" "$work/pings/mealie"
# Has the S3 interface, like the real store
ROOT_ACCESS_KEY=fake-value-for-store-login ROOT_SECRET_KEY=fake-value-for-store-key \
  versitygw --port "$HOST:$STORE_PORT" posix --nometa "$work/store" >"$output/store.log" 2>&1 &
store=$!
rest-server --listen "$HOST:$SECOND_STORE_PORT" --path "$work/second-store" --no-auth \
  >"$output/second-store.log" 2>&1 &
background+=("$store" $!)
python3 -u -m http.server --bind "$HOST" --directory "$work/pings" "$PING_PORT" \
  >"$output/pings.log" 2>&1 &
background+=($!)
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

# --- A database outside the cluster, for one app ---

start_step "Start an outside database"
bridge=$(ip -o -4 address show to "$HOST" | awk '{print $2}')
# Goes away together with the cluster's network
sudo ip address add "$OUTSIDE/32" dev "$bridge"
outside=$work/outside-database
outside_password=$(sed -n 's/^  DB_PASSWORD: //p' "$here/admin-repo/apps/outside-database/secrets.yaml")
initdb --pgdata "$outside" --username outside --pwfile <(echo "$outside_password") \
  --auth-host scram-sha-256 --auth-local trust >/dev/null
echo "host all all all scram-sha-256" >>"$outside/pg_hba.conf"
postgres -D "$outside" -h "$OUTSIDE" -k "$outside" 2>"$output/outside-database.log" &
background+=($!)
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
wait_for_job flux-system databases "$commit"
wait_for_job flux-system postgres-versions "$commit"
for app in hello-world hello-again saves-files whole-internet keeps-records outside-database without-group outside-sandbox; do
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

# Runs a command in an app's container
in_app() {
  kubectl -n "$1" exec deployment/app -- sh -c "$2"
}

# --- The sandbox ---

# Succeeds if an app runs in the sandbox, where it sees another Linux than the machine's
in_sandbox() {
  local seen
  seen=$(in_app "$1" 'uname -r') && [ -n "$seen" ] || fail "could not ask $1 which Linux it sees"
  echo "$1 sees Linux $seen"
  [ "$seen" != "$machine_linux" ]
}

start_step "Check the sandbox"
machine_linux=$(kubectl get node "$MACHINE" -o jsonpath='{.status.nodeInfo.kernelVersion}')
for app in hello-world whole-internet saves-files keeps-records; do
  in_sandbox "$app" || fail "$app runs outside the sandbox, without a reason in its app file"
done
for app in hello-again outside-sandbox; do
  ! in_sandbox "$app" || fail "$app runs in the sandbox, but its app file gives a reason not to"
done
# The machine allows user namespaces for the sandbox, but an app outside it must not get one.
# If the machine still forbade them, it would say "No space left on device".
! result=$(in_app hello-again 'unshare -U true' 2>&1) || fail "hello-again could make a user namespace"
[[ $result == *"Operation not permitted"* ]] || fail "hello-again got no user namespace for another reason: $result"
class=$(kubectl -n keeps-records get pod database-1 -o jsonpath='{.spec.runtimeClassName}')
[ -z "$class" ] || fail "the database of keeps-records should run outside the sandbox, but has $class"
finish_step

# --- Databases ---

# Asks keeps-records for its categories, which are in its database, or adds one. With
# $instance, it asks that app instance instead.
records() {
  in_app "${instance:-keeps-records}" "wget -qO- --header 'Authorization: Basic $(printf admin:fake-password | base64)' $* http://localhost:8080/v1/categories"
}

# Starts the app again too, because it could remember what it read before
expect_record() {
  kubectl -n keeps-records rollout restart deployment/app
  kubectl -n keeps-records rollout status deployment/app --timeout=3m
  [[ $(records) == *'"keep me"'* ]] || fail "$1"
}

start_step "Use a database"
records --header "'Content-Type: application/json'" --post-data "'{\"title\": \"keep me\"}'"
expect_record "keeps-records did not save anything in its database"
limits=$(kubectl -n keeps-records get pod database-1 -o jsonpath='{.spec.containers[*].resources.limits.memory}')
[ "$limits" = 256Mi ] || fail "the database of keeps-records should have at most 256Mi of memory, but has $limits"
size=$(kubectl -n keeps-records get pvc database-1 -o jsonpath='{.spec.resources.requests.storage}')
[ "$size" = 1Gi ] || fail "the database of keeps-records should have 1Gi of storage, but has $size"
echo "The database uses this much memory:"
kubectl -n keeps-records exec database-1 -c postgres -- cat /sys/fs/cgroup/memory.current
finish_step

start_step "Use a database outside"
[ "$(open_app outside-database /healthcheck)" = OK ] || fail "outside-database does not work"
tables=$(psql --host "$outside" --username outside --dbname postgres --tuples-only --command '\dt')
[[ $tables == *categories* ]] || fail "outside-database did not use the outside database: $tables"
! kubectl -n outside-database get clusters.postgresql.cnpg.io/database 2>/dev/null ||
  fail "outside-database also got a database in the cluster"
finish_step

start_step "Stop the operator"
kubectl -n databases scale deployment/cloudnative-pg --replicas 0
kubectl -n databases wait pod --all --for=delete --timeout=2m
expect_record "keeps-records can't use its database while the operator is stopped"
[ "$(kubectl -n databases get pods -o name)" = "" ] || fail "the operator came back too early, so this step proves nothing"
kubectl -n databases scale deployment/cloudnative-pg --replicas 1
kubectl -n databases rollout status deployment/cloudnative-pg --timeout=2m
finish_step

# --- A greedy app, which uses up all it may while another app keeps answering ---

# Keeps opening an app, which must answer within 5 seconds every time, until
# neighbour_answered
ask_neighbour() {
  neighbour=$1
  : >"$work/answers"
  rm -f "$work/stop-asking"
  # Without open_app, because timeout can't run a function
  while true; do
    if timeout 5 kubectl get --raw "/api/v1/namespaces/$neighbour/services/app:http/proxy/" >/dev/null 2>&1; then
      echo yes
    else
      echo no
    fi >>"$work/answers"
    [ ! -e "$work/stop-asking" ] || break
    sleep 1
  done &
  asking=$!
  background+=("$asking")
}
neighbour_answered() {
  # It asks a last time, so that a page that never comes counts too
  touch "$work/stop-asking"
  wait "$asking"
  ! grep -q no "$work/answers" || fail "$neighbour stopped answering while $1"
  grep -q yes "$work/answers" || fail "nobody asked $neighbour, so this step proves nothing"
}

fill_storage() {
  local app=$1 other=$2 result
  ask_neighbour "$other"
  # Twice the size of its storage, so this ends even if there is no limit
  # Waits for the disk after each small part, because the app's memory also holds what the disk
  # doesn't have yet, and the app is stopped if that is too much.
  ! result=$(in_app "$app" 'for part in $(seq 0 59); do
      dd if=/dev/zero of=/data/filler bs=1M count=10 seek=$((part * 10)) conv=notrunc,fsync || exit
    done' 2>&1) ||
    fail "$app could save more than its storage has room for"
  [[ $result == *"No space left on device"* ]] || fail "$app could not save for another reason: $result"
  in_app "$other" 'echo saved >/data/try && sync /data/try && grep -q saved /data/try && rm /data/try' ||
    fail "$other could not save while the storage of $app was full"
  neighbour_answered "$app filled its storage"
}

# The disk that everything shares, outside the app's storage
fill_disk() {
  local app=$1 other=$2 pod reason
  pod=$(kubectl -n "$app" get pod -l "app=$app" -o name)
  ask_neighbour "$other"
  # In small synced pieces, because a larger write uses up the app's memory, and a
  # restart would empty /var/tmp. Kubernetes may stop the app before the end.
  # In two folders, which the sandbox keeps in different ways: 300 MB and 900 MB, which
  # are only together too much. The least in /tmp, because that has a limit of its own, and
  # the sandbox can take up far more room there than what was written.
  in_app "$app" 'for i in $(seq 30); do for file in /tmp/a /var/tmp/a /var/tmp/b /var/tmp/c; do
    dd if=/dev/zero of=$file$i bs=1M count=10 conv=fsync 2>/dev/null || exit
  done; done' || true
  kubectl -n "$app" wait "$pod" --for=jsonpath='{.status.reason}'=Evicted --timeout=3m ||
    fail "$app could fill the disk that everything shares"
  reason=$(kubectl -n "$app" get "$pod" -o jsonpath='{.status.message}')
  [[ $reason == *"ephemeral local storage usage exceeds"* ]] || fail "$app was stopped for another reason: $reason"
  kubectl -n "$app" rollout status deployment/app --timeout=2m
  neighbour_answered "$app filled the disk"
}

# Prints something about an app's pod. Kubernetes keeps the one that it stopped above,
# which the first backup must also be able to handle.
running_pod() {
  kubectl -n "$1" get pod -l "app=$1" --field-selector status.phase=Running -o jsonpath="{.items[0].$2}"
}

# Keeps this many bytes in the memory of an app
use_memory() {
  in_app "$1" "x=\$(head -c $2 /dev/zero | tr '\\0' x); echo \${#x}"
}
restarts() {
  running_pod "$1" 'status.containerStatuses[0].restartCount'
}

use_up_memory() {
  local app=$1 other=$2 before result deadline reason
  before=$(restarts "$app")
  # Far below the limit of both apps, and then far above it
  [ "$(use_memory "$app" 5000000)" = 5000000 ] && [ "$(restarts "$app")" = "$before" ] ||
    fail "$app can't use the memory it may have, so this step proves nothing"
  ask_neighbour "$other"
  ! result=$(use_memory "$app" 400000000 2>&1) || fail "$app used more memory than it may: $result"
  deadline=$((SECONDS + 120))
  until [ "$(restarts "$app")" = "$((before + 1))" ]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "$app was not stopped for using too much memory: $result"
    sleep 2
  done
  kubectl -n "$app" rollout status deployment/app --timeout=2m
  reason=$(running_pod "$app" 'status.containerStatuses[0].lastState.terminated.reason')
  [ "$reason" = OOMKilled ] || fail "$app was stopped for another reason than its memory: $reason"
  neighbour_answered "$app used up its memory"
}

# In microseconds, as the machine counts it
cpu_used() {
  talosctl --nodes "$NODE" --endpoints "$NODE" read "/sys/fs/cgroup/kubepods/burstable/pod$1/cpu.stat" |
    awk '$1 == "usage_usec" { print $2 }'
}

# $3 is what the app may use in 10 seconds, in milliseconds
use_up_cpu() {
  local app=$1 other=$2 expected=$3 pod before used
  pod=$(running_pod "$app" metadata.uid)
  before=$(cpu_used "$pod")
  ask_neighbour "$other"
  in_app "$app" 'for i in $(seq 8); do timeout 10 sh -c "while :; do :; done" & done; wait' || true
  used=$((($(cpu_used "$pod") - before) / 1000))
  echo "$app used $used ms of CPU in 10 seconds"
  # Without a limit, it would take all four cores of the machine, which is 40000
  [ "$used" -gt $((expected * 6 / 10)) ] && [ "$used" -lt $((expected * 2)) ] ||
    fail "$app should use about $expected ms of CPU in 10 seconds, but used $used"
  neighbour_answered "$app used up its CPU"
}

be_greedy() {
  local app=$1 other=$2 cpu=$3 note
  start_step "Fill the storage of $app"
  note=$(in_app "$app" 'cat /data/note')
  fill_storage "$app" "$other"
  finish_step
  start_step "Fill the disk from $app"
  fill_disk "$app" "$other"
  finish_step
  start_step "Use up memory of $app"
  use_up_memory "$app" "$other"
  finish_step
  start_step "Use up CPU of $app"
  use_up_cpu "$app" "$other" "$cpu"
  # Full until here, because an app must also be able to start again with full storage
  in_app "$app" 'rm /data/filler'
  [ "$(in_app "$app" 'cat /data/note')" = "$note" ] || fail "$app lost its files when it was stopped"
  finish_step
}

start_step "Save something in two apps"
in_app saves-files 'echo keep me >/data/note'
in_app hello-again 'echo saved >/data/note'
finish_step
# In the sandbox, and then outside it
be_greedy saves-files hello-again 5000
be_greedy hello-again saves-files 2500

# --- Backups ---

# Runs an app's nightly backup now. Call finish_job next.
start_backup() {
  kubectl -n "$1" create job "$2" --from=cronjob/backup
}

# Runs an app's nightly backup or weekly restore check now, with one try
start_once() {
  kubectl -n "$1" create job "$2" --from="cronjob/$3" --dry-run=client -o json |
    jq '.spec.backoffLimit = 0' | kubectl apply -f -
}

# Waits until a backup or restore check ends as expected: Complete or Failed
finish_job() {
  kubectl -n "$1" wait "job/$2" --for="condition=$3" --timeout=4m ||
    fail "the job $2 of $1 should be $3: $(kubectl -n "$1" logs --all-containers --prefix -l "job-name=$2" --tail=20)"
}

# Looks at the backups of an app as the platform admin would
in_store() {
  local app=$1
  shift
  AWS_ACCESS_KEY_ID=fake-value-for-store-login AWS_SECRET_ACCESS_KEY=fake-value-for-store-key \
    RESTIC_PASSWORD=${password:-fake-value-for-backup-of-$app} \
    restic --no-cache --repo "s3:http://$HOST:$STORE_PORT/backups/$app" "$@"
}

pings() {
  grep -c "GET /$1 " "$output/pings.log" || true
}

# The real time of a backup or restore check must not come in the middle of a test.
# Flux leaves this alone, because the chart doesn't mention it.
pause_schedules() {
  kubectl -n "$1" patch cronjob backup restore-check -p '{"spec":{"suspend":true}}'
}

start_step "Back up an app"
pause_schedules saves-files
pause_schedules hello-again
# Only for the first run after main got shared volumes: main made these without, and
# then two pods can't have the same one. Remove this once main has them.
kubectl -n storage get lvmvolumes -o name | while read -r volume; do
  kubectl -n storage patch "$volume" --type merge -p '{"spec":{"shared":"yes"}}'
done
start_backup saves-files first
kubectl -n saves-files wait deployment/app --for=jsonpath='{.spec.replicas}'=0 --timeout=3m
# The store hangs, so the app stays stopped while Flux installs it again
kill -STOP "$store"
kubectl -n saves-files wait pod -l app=saves-files --field-selector status.phase=Running --for=delete --timeout=1m
flux -n saves-files reconcile helmrelease app --force
[ "$(kubectl -n saves-files get deployment app -o jsonpath='{.spec.replicas}')" = 0 ] ||
  fail "Flux started saves-files during its backup"
kill -CONT "$store"
finish_job saves-files first Complete
kubectl -n saves-files rollout status deployment/app --timeout=2m
[ "$(pings saves-files)" = 1 ] || fail "the backup of saves-files should ping once, but did $(pings saves-files) times"
finish_step

start_step "Look into the backup stores"
[ "$(in_store saves-files dump latest /files/data/note)" = "keep me" ] || fail "the backup of saves-files has other files"
! grep -rq "keep me" "$work/store" "$work/second-store" || fail "the backup of saves-files is not encrypted"
! result=$(password=fake-value-for-backup-of-hello-again in_store saves-files snapshots 2>&1) ||
  fail "the password of hello-again opens the backup of saves-files"
[[ $result == *"wrong password"* ]] || fail "the backup of saves-files did not open for another reason: $result"
note=$(RESTIC_PASSWORD=fake-value-for-second-copy-of-saves-files restic --no-cache \
  --repo "rest:http://$HOST:$SECOND_STORE_PORT/saves-files" dump latest /files/data/note)
[ "$note" = "keep me" ] || fail "the second copy of saves-files has other files"
finish_step

start_step "Back up a stopped app"
# An old backup, which this one must remove
old=$(date -d '300 days ago' +%F)
in_store saves-files backup --host saves-files --time "$old 12:00:00" "$here/apps"
kubectl -n saves-files scale deployment/app --replicas=0
start_backup saves-files stopped
finish_job saves-files stopped Complete
[ "$(kubectl -n saves-files get deployment app -o jsonpath='{.spec.replicas}')" = 0 ] ||
  fail "the backup started saves-files, which was stopped before"
kubectl -n saves-files scale deployment/app --replicas=1
kubectl -n saves-files rollout status deployment/app --timeout=2m
found=$(in_store saves-files snapshots)
[[ $found == *saves-files* && $found != *"$old"* ]] || fail "a backup of saves-files that is 300 days old should be gone: $found"
finish_step

start_step "Start an app after a power cut"
# As a backup leaves it when the machine loses power, with a store that doesn't answer
kubectl -n saves-files patch deployment app -p \
  '{"metadata":{"annotations":{"yggdrasil/stopped-for-backup":"true"}},"spec":{"replicas":0}}'
kubectl -n saves-files wait pod -l app=saves-files --field-selector status.phase=Running --for=delete --timeout=1m
kill -STOP "$store"
start_backup saves-files after-power-cut
kubectl -n saves-files wait deployment/app --for=jsonpath='{.status.readyReplicas}'=1 --timeout=3m ||
  fail "saves-files stayed stopped after a power cut"
kill -CONT "$store"
finish_job saves-files after-power-cut Complete
kubectl -n saves-files rollout status deployment/app --timeout=2m
finish_step

start_step "Fail a backup"
before=$(pings saves-files)
in_app saves-files 'touch /data/closed && chmod 0 /data/closed'
# With one try, because Kubernetes makes the file readable when the app starts again,
# so the second one would work
start_once saves-files failing backup
finish_job saves-files failing Failed
kubectl -n saves-files rollout status deployment/app --timeout=2m
[ "$(pings saves-files)" = "$before" ] || fail "a failed backup of saves-files pinged"
in_app saves-files 'rm -f /data/closed && grep -q "keep me" /data/note' || fail "saves-files did not start again as it was"
finish_step

start_step "Back up an app that stays up"
generation=$(kubectl -n hello-again get deployment app -o jsonpath='{.metadata.generation}')
start_backup hello-again first
finish_job hello-again first Complete
[ "$(in_store hello-again dump latest /files/data/note)" = saved ] || fail "the backup of hello-again has other files"
[ "$(kubectl -n hello-again get deployment app -o jsonpath='{.metadata.generation}')" = "$generation" ] ||
  fail "the backup stopped hello-again, which should stay up"
[ ! -e "$work/second-store/hello-again" ] || fail "hello-again got a second copy without asking for one"
finish_step

# Shows the temporary space of a restore check, on the machine itself
temporary_space() {
  local pod
  pod=$(kubectl -n "$1" get pod -l "job-name=$2" -o jsonpath='{.items[0].metadata.uid}')
  talosctl --nodes "$NODE" --endpoints "$NODE" list "/var/lib/kubelet/pods/$pod/volumes/kubernetes.io~empty-dir" 2>&1
}

start_step "Restore the backups"
# The store hangs, so the first check can't end before the second one wants to start
kill -STOP "$store"
start_once saves-files restores restore-check
retry 120 kubectl -n saves-files wait pod -l job-name=restores --for=jsonpath='{.status.phase}'=Running --timeout=10s
[[ $(temporary_space saves-files restores) == *work* ]] || fail "the check of saves-files has no temporary space, so this step proves nothing"
start_once hello-again restores restore-check
# Gives up if both apps are checked at the same time
retry 60 kubectl -n hello-again wait pod -l job-name=restores --timeout=10s \
  --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable
reason=$(kubectl -n hello-again get pod -l job-name=restores -o jsonpath='{.items[0].status.conditions[0].message}')
[[ $reason == *anti-affinity* ]] || fail "the check of hello-again waits for another reason: $reason"
kill -CONT "$store"
finish_job saves-files restores Complete
finish_job hello-again restores Complete
for app in saves-files hello-again; do
  deadline=$((SECONDS + 60))
  while [[ $(temporary_space "$app" restores) == *work* ]]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "the temporary space of the check of $app is still there"
    sleep 2
  done
done
finish_step

# --- An app with a database: backing it up, checking that and restoring it ---

start_step "Back up a database"
pause_schedules keeps-records
in_app keeps-records 'echo keep me >/data/note'
start_backup keeps-records first
finish_job keeps-records first Complete
kubectl -n keeps-records rollout status deployment/app --timeout=3m
good=$(in_store keeps-records snapshots --json | jq -r '.[0].short_id')
[ "$(in_store keeps-records dump "$good" /files/data/note)" = "keep me" ] || fail "the backup of keeps-records has other files"
in_store keeps-records dump "$good" /database/app.dump >"$work/app.dump"
# Compressed, this could not be found
grep -aq "keep me" "$work/app.dump" || fail "the backup of keeps-records has no uncompressed copy of its database"
start_once keeps-records good restore-check
finish_job keeps-records good Complete
finish_step

start_step "Catch an empty table"
# As when something goes wrong in the app, and the next night's backup saves that
kubectl -n keeps-records exec database-1 -c postgres -- psql app -c 'truncate categories cascade'
in_app keeps-records 'echo broken >/data/note'
start_backup keeps-records broken
finish_job keeps-records broken Complete
kubectl -n keeps-records rollout status deployment/app --timeout=3m
start_once keeps-records empty restore-check
finish_job keeps-records empty Failed
reason=$(kubectl -n keeps-records logs -l job-name=empty --all-containers --tail=-1)
[[ $reason == *"the table categories in the newest backup has no rows"* ]] ||
  fail "the check of keeps-records failed for another reason: $reason"
finish_step

# As the platform admin runs it
restore() {
  "$here/../../scripts/restore.py" "$@"
}

# What keeps-records or a copy of it has now: its note, and which of the two records
state_of() {
  echo "$(in_app "${1:-keeps-records}" 'cat /data/note')," \
    "$(instance=${1:-keeps-records} records | jq -r '[.[].title | select(. == "keep me" or . == "broken")] | join(" and ")')"
}

start_step "Restore an app with a database"
# Only in the broken data, so that undoing a restore must bring it back
records --header "'Content-Type: application/json'" --post-data "'{\"title\": \"broken\"}'"
[ "$(state_of)" = "broken, broken" ] || fail "keeps-records isn't broken, so this step proves nothing: $(state_of)"
[[ $(restore list keeps-records) == *"$good"* ]] || fail "the good backup of keeps-records isn't listed"
ask_neighbour hello-again
restore start keeps-records --backup "$good"
[ "$(state_of)" = "keep me, keep me" ] || fail "keeps-records was not restored: $(state_of)"
! result=$(restore start keeps-records 2>&1) || fail "a second restore could delete the old data of the first"
[[ $result == *"old data of an earlier restore"* ]] || fail "a second restore was refused for another reason: $result"
finish_step

start_step "Undo a restore"
restore undo keeps-records
[ "$(state_of)" = "broken, broken" ] || fail "keeps-records did not get its old data back: $(state_of)"
finish_step

start_step "Undo a failed restore"
# The newest backup looks good, but its copy of the database is not one
mkdir -p "$work/broken/database"
echo 1000 >"$work/broken/database/size"
echo broken >"$work/broken/database/app.dump"
(cd "$work/broken" && in_store keeps-records backup --host keeps-records database)
! result=$(restore start keeps-records 2>&1) || fail "keeps-records was restored from a broken backup"
[[ $result == *"restore.py undo keeps-records"* ]] || fail "the restore of keeps-records failed too early: $result"
! result=$(restore finish keeps-records 2>&1) || fail "the old data could be deleted after a failed restore"
[[ $result == *"isn't done"* ]] || fail "finish was refused for another reason: $result"
restore undo keeps-records
[ "$(state_of)" = "broken, broken" ] || fail "keeps-records did not get its old data back: $(state_of)"
finish_step

start_step "Confirm a restore"
restore start keeps-records --backup "$good"
kept=$(kubectl get pv -l yggdrasil/old-files-of=keeps-records -o name)
[ -n "$kept" ] || fail "the old files of keeps-records are not kept"
restore finish keeps-records
kubectl -n storage wait "lvmvolume/${kept#persistentvolume/}" --for=delete --timeout=1m
[ "$(state_of)" = "keep me, keep me" ] || fail "keeps-records lost what was restored: $(state_of)"
neighbour_answered "keeps-records was restored"
# The restore let the nightly backup run again
pause_schedules keeps-records
finish_step

start_step "Open a temporary copy"
restore copy keeps-records --backup "$good" --apps "$here/apps"
[ "$(state_of keeps-records-copy)" = "keep me, keep me" ] || fail "the copy has other data: $(state_of keeps-records-copy)"
in_app keeps-records-copy 'echo changed >/data/note'
[ "$(state_of)" = "keep me, keep me" ] || fail "the copy changed keeps-records itself: $(state_of)"
# As the script tells the platform admin to open it
kubectl -n keeps-records-copy port-forward pod/open 8080 >"$output/port-forward.log" 2>&1 &
background+=($!)
for _ in 1 2; do
  [ "$(retry 60 curl --fail --silent --show-error --max-time 5 http://localhost:8080/healthcheck)" = OK ] ||
    fail "the copy doesn't open at the address that the script gives"
done
restore remove-copy keeps-records
! kubectl get namespace keeps-records-copy 2>/dev/null || fail "the copy is still there"
left=$(kubectl get pv | grep keeps-records-copy || true)
[ -z "$left" ] || retry 60 bash -c '! kubectl get pv | grep keeps-records-copy'
finish_step

start_step "Catch a backup that lacks a file"
# Newer than the good one, without the file that the app file names
in_store hello-again backup --host hello-again "$here/apps"
start_once hello-again lacks-file restore-check
finish_job hello-again lacks-file Failed
reason=$(kubectl -n hello-again logs -l job-name=lacks-file --tail=-1)
[[ $reason == *"note is not in the newest backup"* ]] || fail "the check of hello-again failed for another reason: $reason"
finish_step

# Waits until Discord got an urgent message with a line that matches this
expect_message() {
  local title=$1 line=$2 deadline=$((SECONDS + 330))
  # As it is in JSON, after "alert" and the address from the admin repo
  until grep -F "alert /discord?key=fake-value-for-discord \"$title: " "$output/outside.log" 2>/dev/null |
    grep -qE -- "- $line\\\\n"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "no message with $title says: $line"$'\n'"$(cat "$output/outside.log")"
    sleep 2
  done
}

start_step "Hear of a failed backup"
wait_for_job flux-system monitoring "$commit"
# The job "failing" above, which no later backup made good
expect_message Urgent "The backup of \`saves-files\` failed"
finish_step

# Lets Flux go from one commit of this repo to another
switch_commit() {
  grep -rl "$1" "$admin_repo/cluster" | xargs sed -i "s/$1/$2/"
  git -C "$admin_repo" "${as_test[@]}" commit -q -a -m "Use $2"
  flux reconcile source git flux-system
  wait_for_commit "$2"
}

# Adds a commit without the folders of some apps to the copy that Flux reads
commit_without() {
  local tree
  export GIT_INDEX_FILE=$work/index GIT_DIR=$public_repo
  git read-tree "$commit"
  git rm -r -q --cached "${@/#/tests/cluster/apps/}"
  tree=$(git write-tree)
  git "${as_test[@]}" commit-tree "$tree" -p "$commit" -m "Remove $*"
}

start_step "Remove two apps"
database=$(kubectl -n keeps-records get pod database-1 -o jsonpath='{.metadata.uid}')
removed_commit=$(commit_without saves-files keeps-records)
git -C "$public_repo" update-ref refs/heads/being-tested "$removed_commit"
switch_commit "$commit" "$removed_commit"
for app in saves-files keeps-records; do
  kubectl -n "$app" wait helmrelease/app --for=delete --timeout=4m
  kubectl -n "$app" wait pod -l "app=$app" --for=delete --timeout=2m
done
volume=$(kubectl -n saves-files get pvc data -o jsonpath='{.status.phase} {.spec.volumeName}')
[[ $volume == "Bound "* ]] || fail "the storage of saves-files is gone: $volume"
kept=$(kubectl -n keeps-records get pod database-1 -o jsonpath='{.metadata.uid}') && [ "$kept" = "$database" ] ||
  fail "the database of keeps-records was stopped"
finish_step

# As when their jobs disappear from the admin repo by mistake. Flux makes the jobs
# again in the next step.
start_step "Remove the platform's jobs"
kubectl -n flux-system delete kustomization storage postgres-versions databases --timeout=2m
for removed in storageclass/lvm "-n flux-system helmrepository/cloudnative-pg"; do
  # shellcheck disable=SC2086 # One of these is separate words
  ! kubectl get $removed 2>/dev/null || fail "Flux did not remove $removed with its job, so this step proves nothing"
done
for kept in namespace/storage "-n flux-system helmrelease/openebs-lvm" \
  namespace/databases "-n flux-system helmrelease/cloudnative-pg" clusterimagecatalog/postgres \
  "-n keeps-records cluster.postgresql.cnpg.io/database"; do
  # shellcheck disable=SC2086 # Two of these are separate words
  deleted=$(kubectl get $kept -o jsonpath='{.metadata.deletionTimestamp}') || fail "$kept is gone, and with it what apps saved"
  [ -z "$deleted" ] || fail "$kept is being deleted, and with it what apps saved"
done
finish_step

start_step "Put the apps back"
switch_commit "$removed_commit" "$commit"
wait_for_job flux-system databases "$commit"
wait_for_job flux-system postgres-versions "$commit"
wait_for_app saves-files
wait_for_app keeps-records
[ "$(in_app saves-files 'cat /data/note')" = "keep me" ] || fail "saves-files lost its files"
expect_record "keeps-records lost what was in its database"
pause_schedules saves-files
pause_schedules keeps-records
finish_step

start_step "Give a folder more room"
# As when its app file gets a larger size
kubectl -n hello-again patch pvc data -p '{"spec":{"resources":{"requests":{"storage":"600Mi"}}}}'
retry 180 kubectl -n hello-again exec deployment/app -- \
  sh -c '[ "$(df -P -m /data | awk "END {print \$2}")" -gt 450 ]'
in_app hello-again 'grep -q saved /data/note' || fail "hello-again lost its files"
finish_step

# --- The entrances ---

start_step "Open the entrances"
wait_for_job flux-system cert-manager "$commit"
# Only for the first run after the shared entrance got an address that stays the same: Cilium
# made it with another one on main, and would do that again. Remove this once main has it.
if [ "$(kubectl -n entrances get service cilium-gateway-shared -o jsonpath='{.spec.clusterIP}')" != 10.96.0.100 ]; then
  kubectl -n kube-system scale deployment/cilium-operator --replicas 0
  kubectl -n kube-system wait pod -l name=cilium-operator --for=delete --timeout=2m
  kubectl -n entrances delete service cilium-gateway-shared
  flux reconcile kustomization entrances
  kubectl -n kube-system scale deployment/cilium-operator --replicas 1
fi
wait_for_job flux-system entrances "$commit"
# For the health check below. They need a few minutes to show.
kubectl apply -f "$here/problems.yaml"
# Without a port on the machine, only something inside the cluster can connect
ports=$(kubectl -n entrances get services -o jsonpath='{.items[*].spec.ports[*].nodePort}')
[ -z "$ports" ] || fail "the entrances also open on the machine itself, on port $ports"
# Made by the fake admin repo, so nobody trusts it without being told to
certificate=$(kubectl -n entrances get secret wildcard -o jsonpath='{.data.tls\.crt}' | base64 -d)
# A pod of the platform, which may reach everything
kubectl -n flux-system run platform \
  --image="$(sed -n 's/^image: //p' "$here/apps/hello-world/app.yaml")" >/dev/null
kubectl -n flux-system wait pod/platform --for=condition=Ready --timeout=2m >/dev/null

# Runs a command in an app, or in the platform's pod. access-cases.sh makes the ones
# for a backup and a restore check.
run_in() {
  local pod=(-n "$1" deployment/app)
  [ "$1" != platform ] || pod=(-n flux-system pod/platform)
  [ "$1" != backup ] || pod=(-n saves-files pod/as-backup)
  [ "$1" != restore-check ] || pod=(-n saves-files pod/as-restore-check)
  kubectl exec "${pod[@]}" -- "${@:2}"
}

# Opens https://<name>.example.com<path> like a browser would, from an app or the
# platform, at an entrance. On the real cluster, DNS leads to the entrance.
opens() {
  local from=$1 name=$2 entrance=$3 path=${4:-/}
  # shellcheck disable=SC2016 # The pod fills these in
  run_in "$from" sh -c 'echo "$1" >/tmp/certificate && shift && exec curl --cacert /tmp/certificate "$@"' sh \
    "$certificate" --fail --silent --show-error --max-time 5 \
    --connect-to "::cilium-gateway-$entrance.entrances:443" "https://$name.example.com$path"
}

# The entrances need a moment after the last change
expect_page() {
  local name=$1 entrance=$2 path=$3 expected=$4 deadline=$((SECONDS + 120)) answer=
  until answer=$(opens platform "$name" "$entrance" "$path" 2>&1) && [[ $answer == *"$expected"* ]]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "$name did not open on the $entrance entrance: $answer"
    sleep 3
  done
}
url_encode() {
  python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$1"
}

# Looks something up at the admin entrance, as the platform admin does, and waits
# until there is an answer
expect_answer() {
  local tool=$1 path=$2 query=$3 expected=$4
  expect_page "$tool.admin" admin "$path?query=$(url_encode "$query")" "$expected"
}
expect_measured() {
  expect_answer metrics /api/v1/query "$1" '"value":['
}
# Prints a measurement, rounded down
measured() {
  opens platform metrics.admin admin "/api/v1/query?query=$(url_encode "$1")" |
    jq -r '.data.result[0].value[1] | tonumber | floor'
}

expect_page sample shared / "Hello from sample.example.com"
expect_page flux.admin admin / "<title>Flux"
finish_step

# --- The login ---

# shellcheck source=tests/cluster/login.sh
source "$here/login.sh"

# Checks that nothing in a space was stopped for using too much memory
check_not_killed() {
  local stopped
  stopped=$(kubectl -n "$1" get pods \
    -o jsonpath='{.items[*].status.initContainerStatuses[*].lastState.terminated.reason} {.items[*].status.containerStatuses[*].lastState.terminated.reason}')
  [[ $stopped != *OOMKilled* ]] || fail "a part of $1 ran out of memory"
}

# Runs a command of Authentik's own, as the platform admin can
in_authentik() {
  kubectl -n login exec deployment/authentik-worker -c worker -- ak "$@"
}

start_step "Start the login"
# Plays Discord, for the messages about access groups
"$here/outside.py" "$OUTSIDE" "$MESSAGE_PORT" "$output/discord.log" &
background+=($!)
wait_for_job flux-system login "$commit"
wait_for_job flux-system login-secrets "$(git -C "$admin_repo" rev-parse HEAD)"
kubectl -n flux-system wait helmrelease/authentik --for=condition=Ready --timeout=10m
# Gets its password for Authentik from there
wait_for_app own-login
expect_page login shared /if/flow/default-authentication-flow/ "<title>"
finish_step

admin_password=$(sed -n 's/^  AUTHENTIK_BOOTSTRAP_PASSWORD: //p' "$here/admin-repo/login/secrets.yaml")
# shellcheck source=tests/cluster/people.sh
source "$here/people.sh"

start_step "Show people their apps"
# Authentik reads the list of apps after it has started
deadline=$((SECONDS + 240))
until opens_app akadmin without-group; do
  [ "$SECONDS" -lt "$deadline" ] || fail "the platform admin can't open without-group"
  sleep 5
done
log_in kari fake-password-of-kari || fail "kari could not log in"
[ "$(homepage ola | sort | xargs)" = "hello-world other-game small-game" ] ||
  fail "the homepage of ola should show only hello-world and the two games, but shows: $(homepage ola)"
homepage_of_kari=$(homepage kari)
finish_step

# shellcheck source=tests/cluster/game-servers.sh
source "$here/game-servers.sh"

start_step "Let Git change the access groups"
blueprint() {
  as_authentik_admin GET '/api/v3/managed/blueprints/?name=Access%20groups' | jq --exit-status --raw-output ".results[0].$1"
}
as_authentik_admin PATCH "/api/v3/core/groups/$(group_id admin)/" '{"is_superuser": false}' >/dev/null
applied=$(blueprint last_applied)
# A change of access-groups.yaml. Nothing tells Authentik about it.
flux suspend kustomization login
kubectl -n login get configmap access-groups -o json |
  jq '{data: {"access-groups.yaml": (.data["access-groups.yaml"] + "# Changed\n")}}' >"$work/access-groups.json"
kubectl -n login patch configmap access-groups --type merge --patch-file "$work/access-groups.json"
# Kubernetes takes about a minute to give the file to Authentik
deadline=$((SECONDS + 240))
until [ "$(blueprint last_applied)" != "$applied" ] && [ "$(blueprint status)" = successful ]; do
  [ "$SECONDS" -lt "$deadline" ] || fail "Authentik did not read the changed access groups: $(blueprint status)"
  sleep 3
done
flux resume kustomization login
as_authentik_admin GET '/api/v3/core/groups/?name=admin' | jq --exit-status '.results[0].is_superuser' >/dev/null ||
  fail "Authentik did not take the access groups from Git, so this step proves nothing"
[ "$(members family)" = kari ] || fail "kari was added to family by hand and is no longer in it: $(members family)"
finish_step

# The rules, but with seconds instead of minutes, and a disk that is "almost full" a
# little above what is used now. tests/alerts/ tests the real numbers.
start_step "Shorten the alerts"
wait_for_job flux-system monitoring "$commit"
disk_full='100 * (1 - node_filesystem_avail_bytes{mountpoint="/var"} / node_filesystem_size_bytes{mountpoint="/var"})'
expect_measured "$disk_full"
disk_limit=$(($(measured "$disk_full") + 6))
flux suspend kustomization monitoring
kubectl -n monitoring get configmap alert-rules -o json |
  jq --arg limit "$disk_limit" '{data: {"alert-rules.yaml": (.data["alert-rules.yaml"]
    | gsub("for: [0-9]+m"; "for: 10s") | sub("> 85"; "> " + $limit))}}' >"$work/alert-rules.json"
[ "$(grep -o 'for: 10s' "$work/alert-rules.json" | wc -l)" = 2 ] && grep -q "> $disk_limit" "$work/alert-rules.json" ||
  fail "alert-rules.yaml looks different now, so change this step too"
kubectl -n monitoring patch configmap alert-rules --type merge --patch-file "$work/alert-rules.json"
# Kubernetes would take a minute to give it the file
kubectl -n monitoring delete pod -l app.kubernetes.io/instance=alerts,app=server
kubectl -n monitoring rollout status deployment/alerts --timeout=2m
finish_step

# Authentik opens a little later than its pod says
until_logged_in() {
  local deadline=$((SECONDS + 60))
  until log_in "$1" "$2"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "$1 could not log in after Authentik started again"
    sleep 3
  done
}

# As after a restore, when the database has an old rule. The worker is off, because it would
# put the rule back too, but only after Authentik has opened.
start_step "Put back an old rule about who may open an app"
flux suspend helmrelease authentik
kubectl -n login scale deployment/authentik-worker --replicas 0
kubectl -n login wait pod -l app.kubernetes.io/component=worker --for=delete --timeout=2m
rule=$(as_authentik_admin GET '/api/v3/policies/expression/?name=Access%20to%20hello-world' |
  jq --exit-status --raw-output '.results[] | select(.name == "Access to hello-world").pk')
as_authentik_admin PATCH "/api/v3/policies/expression/$rule/" '{"expression": "return True"}' >/dev/null
opens_app kari hello-world || fail "the changed rule did not open hello-world, so this step proves nothing"
kubectl -n login rollout restart deployment/authentik-server
kubectl -n login rollout status deployment/authentik-server --timeout=5m
until_logged_in kari fake-password-of-kari
! result=$(opens_app kari hello-world) || fail "Authentik opened with an old rule"
[[ $result == *"Authentik says no"* ]] || fail "kari can't open hello-world for another reason: $result"
kubectl -n login scale deployment/authentik-worker --replicas 1
flux resume helmrelease authentik
finish_step

start_step "Back up and restore the login"
pause_schedules login
pods=$(kubectl -n login get pods -l app.kubernetes.io/name=authentik -o name)
start_backup login first
finish_job login first Complete
[ "$(kubectl -n login get pods -l app.kubernetes.io/name=authentik -o name)" = "$pods" ] ||
  fail "the backup stopped the login, which should stay up"
[ "$(pings login)" = 1 ] || fail "the backup of the login should ping once, but did $(pings login) times"
in_store login dump latest /database/app.dump >"$work/login.dump"
grep -aq kari "$work/login.dump" || fail "the backup of the login does not have kari"
grep -aq authentik_core_user "$work/login.dump" || fail "the next check looks for the wrong text"
! grep -rq authentik_core_user "$work/store" || fail "the backup of the login is not encrypted"
good=$(in_store login snapshots --json | jq -r '.[0].short_id')
start_once login good restore-check
finish_job login good Complete
# What went wrong since the backup
as_authentik_admin DELETE "/api/v3/core/users/$kari/"
! log_in kari fake-password-of-kari || fail "kari can still log in, so the restore proves nothing"
# The restore replaces these pods, so this is the last chance to see it
check_not_killed login
[[ $(restore list login) == *login* ]] || fail "the restore script doesn't show the backup of the login"
# First from a broken backup. Flux must not start Authentik on what that leaves behind.
(cd "$work/broken" && in_store login backup --host login database)
! result=$(restore start login 2>&1) || fail "the login was restored from a broken backup"
[[ $result == *"restore.py undo login"* ]] || fail "the restore of the login failed too early: $result"
flux reconcile kustomization login
kubectl -n flux-system annotate --overwrite helmrelease/authentik "reconcile.fluxcd.io/requestedAt=$(date +%s)"
sleep 15
[ "$(kubectl -n login get deployment authentik-server authentik-worker -o jsonpath='{.items[*].spec.replicas}')" = "0 0" ] ||
  fail "Flux started the login during a restore"
expect_message Urgent "The login has been down for 10 minutes. Nobody can log in"
! result=$(restore finish login 2>&1) || fail "the old data of the login could be deleted after a failed restore"
[[ $result == *"isn't done"* ]] || fail "finish was refused for another reason: $result"
restore undo login
retry 60 kubectl -n flux-system wait helmrelease/authentik --for=condition=Ready --timeout=10s
until_logged_in akadmin "$admin_password"
restore start login --backup "$good"
until_logged_in kari fake-password-of-kari
[ "$(homepage kari)" = "$homepage_of_kari" ] || fail "the homepage of kari is different after the restore: $(homepage kari)"
restore finish login
log_in akadmin "$admin_password" ||
  fail "akadmin could not log in after the restore"
# The restore let the nightly backup run again
pause_schedules login
finish_step

# --- Mealie ---

# shellcheck source=tests/cluster/mealie.sh
source "$here/mealie.sh"

# --- Measurements and logs ---

start_step "Look up measurements and logs"
expect_page metrics.admin admin /vmui/ "<title>vmui"
expect_page logs.admin admin /select/vmui/ "<title>UI for VictoriaLogs"
# The machine. Its restarts come after the upgrade below.
expect_measured 'time() - node_boot_time_seconds > 0'
expect_measured 'node_cpu_seconds_total > 0'
expect_measured 'node_memory_MemAvailable_bytes > 0'
expect_measured 'node_filesystem_avail_bytes{mountpoint="/var"} > 0'
expect_measured 'lvm_vg_free_size_bytes > 0'
# The same for an app
expect_measured 'kube_deployment_status_replicas_available{namespace="saves-files"} == 1'
expect_measured 'kube_pod_container_status_restarts_total{namespace="saves-files"} >= 0'
expect_measured 'container_cpu_usage_seconds_total{namespace="hello-again"} > 0'
expect_measured 'container_memory_working_set_bytes{namespace="hello-again"} > 0'
# In the sandbox, only the whole app is measured
expect_measured 'pod_cpu_usage_seconds_total{namespace="saves-files"} > 0'
expect_measured 'pod_memory_working_set_bytes{namespace="saves-files"} > 0'
# The health check knows by these which apps are in the sandbox
expect_measured 'kube_pod_runtimeclass_name_info{namespace="saves-files", runtimeclass_name="gvisor"}'
expect_measured 'kube_pod_container_info{namespace="saves-files"}'
expect_measured 'kubelet_volume_stats_used_bytes{namespace="saves-files"} > 0'
# A failed restore check, which also sends an urgent alert
expect_measured 'kube_job_failed{namespace="hello-again",job_name="lacks-file",condition="true"} == 1'
expect_answer logs /select/logsql/query '{kubernetes.pod_namespace="hello-world"} | limit 1' '"_msg"'
expect_answer logs /select/logsql/query 'file:~"^/var/log/" | limit 1' "\"node\":\"$MACHINE\""
expect_page metrics.admin admin /flags '-retentionPeriod="90d"'
expect_page logs.admin admin /flags '-retentionPeriod="14d"'
expect_page logs.admin admin /flags '-retention.maxDiskSpaceUsageBytes="8GiB"'
finish_step

# --- The daily health check ---

start_step "Check the cluster's health"
# The real time of the check must not come in the middle of this. Flux leaves this
# alone, because Git doesn't mention it.
kubectl -n monitoring patch cronjob health-check -p '{"spec":{"suspend":true}}'
# Flux's state is measured from a report that is made every five minutes
kubectl -n flux-system annotate --overwrite fluxreport/flux "reconcile.fluxcd.io/requestedAt=$(date +%s)"
expect_measured 'kube_pod_container_status_restarts_total{namespace="problems", container="keeps-restarting"} >= 3'
# Long enough ago for the check below
expect_measured 'container_memory_working_set_bytes{namespace="problems", container="uses-much-memory"} offset 90s > 58 * 1024^2'
expect_measured 'flux_resource_info{name="broken-update", ready="False"} offset 90s'
expect_measured 'certmanager_certificate_expiration_timestamp_seconds{name="expires-soon"} > 0'
# None is down here, so at least check that a database can be recognised
expect_measured 'kube_pod_info{namespace="keeps-records", created_by_kind="Cluster"}'
wait_for_job flux-system monitoring-secrets "$(git -C "$admin_repo" rev-parse HEAD)"
# Three changes: it looks for pull requests here, because none has to be open. It doesn't
# ask for the health of disks, because the machine's disk is made up and has none. And the
# problems are minutes old, so what must last 15 minutes or longer lasts one here.
shorter='sed -E "/smartctl_device_smart_status/d; s/\[(15|30)m\]/[1m]/; s/offset (15|30)m/offset 1m/; s/\[24h:5m\]/[24h:5s]/" /script/health-check.py | python3 -'
kubectl -n monitoring create job health-check-now --from=cronjob/health-check --dry-run=client -o json |
  kubectl set env --local -f - "PULL_REQUESTS=http://$HOST:$MESSAGE_PORT/pulls" -o json |
  python3 -c '
import json, sys
job = json.load(sys.stdin)
job["spec"]["template"]["spec"]["containers"][0]["command"] = ["sh", "-c", sys.argv[1]]
json.dump(job, sys.stdout)' "$shorter" |
  kubectl apply -f -
kubectl -n monitoring wait job/health-check-now --for=condition=Complete --timeout=4m ||
  fail "the health check failed: $(kubectl -n monitoring logs job/health-check-now)"
# Urgent alerts go there too
[ "$(grep -v '^alert' "$output/outside.log" | cut -d' ' -f1 | xargs)" = "/pulls /discord?key=fake-value-for-discord /health-check" ] ||
  fail "the health check should send one message and then a sign of life, but did: $(cat "$output/outside.log")"
message=$(sed -n 's#^/discord[^ ]* ##p' "$output/outside.log" | python3 -c 'import json, sys; print(json.load(sys.stdin))')
echo "The health check says: $message"
for problem in "\`problems/keeps-restarting\` is down" "\`problems/keeps-restarting\` restarted" \
  "\`problems/uses-much-memory\` used over 90%" "Flux can't update the Kustomization \`flux-system/broken-update\`" \
  "The certificate \`problems/expires-soon\` has 9 days left" "[Update Talos](<https://example.com/pull>) has been open for 22 days"; do
  [[ $message == *"- $problem"* ]] || fail "the health check should say: $problem"
done
for mistake in stopped-game-server "Update Kubernetes" "no measurements" "could not read"; do
  [[ $message != *"$mistake"* ]] || fail "the health check should not say: $mistake"
done
kubectl delete -f "$here/problems.yaml" --timeout=2m
finish_step

# --- Urgent alerts. Some were caused above, where something failed anyway. ---

start_step "Send urgent alerts"
# Fires all the time, but goes nowhere yet
expect_page alerts.admin admin '/api/v2/alerts?receiver=sign-of-life' AlwaysFiring
expect_message Urgent "The restore check of \`hello-again\` failed"
expect_measured 'probe_success{probe="shared-entrance"} == 1'
expect_measured 'probe_success{probe="login"} == 1'
expect_measured 'smartctl_devices == 0'
# The newest backup becomes 27 hours old. Kubernetes would correct this from the job.
kubectl -n hello-again delete job first
kubectl -n hello-again patch cronjob backup --subresource=status --type merge \
  -p "{\"status\":{\"lastSuccessfulTime\":\"$(date -u -d '27 hours ago' +%FT%TZ)\"}}"
# Fills 8% of the disk, which was not too full before
! grep -q 'The disk of' "$output/outside.log" || fail "the disk was too full already, so this step proves nothing"
filler=$(measured 'node_filesystem_size_bytes{mountpoint="/var"} / 1024^2 * 0.08')
run_in platform dd if=/dev/zero of=/tmp/filler bs=1M count="$filler"
# The entrance no longer answers to any name
flux suspend kustomization entrances
kubectl -n entrances patch gateway shared --type json \
  -p '[{"op": "replace", "path": "/spec/listeners/0/hostname", "value": "*.elsewhere.example.com"}]'
expect_message Urgent "The shared entrance has been down for 10 minutes. Nobody can open an app"
expect_message Urgent "The newest backup of \`hello-again\` is older than 26 hours"
expect_message Urgent "The disk of \`$MACHINE\` is [0-9]+% full"
run_in platform rm /tmp/filler
flux resume kustomization entrances
flux resume kustomization monitoring
expect_page login shared /if/flow/default-authentication-flow/ "<title>"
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
as_agent get nodes,pods,deployments,events,kustomizations,helmreleases,clusters.postgresql.cnpg.io --all-namespaces >/dev/null ||
  fail "a debugging agent can't read the cluster's state"
as_agent --namespace storage logs daemonset/openebs-lvm-lvm-localpv-node --all-containers --tail 1 >/dev/null ||
  fail "a debugging agent can't read the logs of the storage driver"
# shellcheck source=tests/cluster/access-cases.sh
source "$here/access-cases.sh"
finish_step

start_step "Close the apps for someone who is removed"
for person in eva liv; do
  join "$person" family "$(invite family)" "fake-password-of-$person" || fail "$person could not join"
  log_in "$person" "fake-password-of-$person" || fail "$person could not log in"
  opens_app "$person" hello-again || fail "$person can't open hello-again"
done
as_authentik_admin DELETE "/api/v3/core/users/$(person_id eva)/"
as_authentik_admin PATCH "/api/v3/core/users/$(person_id liv)/" '{"is_active": false}' >/dev/null
# Authentik tells the part in front of the apps what changed, one thing at a time. After it
# started, or after a change of the apps, it is busy with that for some minutes.
deadline=$((SECONDS + 900))
for person in eva liv; do
  while result=$(opens_app "$person" hello-again); do
    [ "$SECONDS" -lt "$deadline" ] || fail "$person can still open hello-again after being removed"
    sleep 5
  done
  [[ $result == *"Authentik asks to log in"* ]] || fail "$person can't open hello-again for another reason: $result"
done
finish_step

start_step "Change who may open an app"
export GIT_INDEX_FILE=$work/index GIT_DIR=$public_repo
git read-tree "$commit"
# Replaces an app file: change_app <name> <sed command>
change_app() {
  local file=tests/cluster/apps/$1/app.yaml
  git update-index --cacheinfo "100644,$(git show "$commit:$file" | sed "$2" | git hash-object -w --stdin),$file"
}
change_app hello-again 's/^access: .*/access: [friends]/'
change_app own-login '/^login:/d; /^settings:/,$d'
change_app hello-world 's/^access: .*/&\nlogin: built-in/'
git rm -r -q --cached tests/cluster/apps/without-group
changed_commit=$(git "${as_test[@]}" commit-tree "$(git write-tree)" -p "$commit" -m "Change who may open an app")
git update-ref refs/heads/being-tested "$changed_commit"
unset GIT_INDEX_FILE GIT_DIR
# The name of hello-world leads past Authentik afterwards, so the app must not open before
# it has its own login. Looks all the time, because that could be short.
while true; do
  page=$(opens platform hello-world shared /env 2>&1) || true
  [[ $page != *APP_URL=* ]] || [[ $page == *LOGIN_ID=hello-world* ]] || echo "opened to everyone: $page"
  sleep 0.5
done >"$work/hello-world-opened" &
looking=$!
background+=("$looking")
switch_commit "$commit" "$changed_commit"
deadline=$((SECONDS + 300))
until opens platform hello-world shared /env | grep -F LOGIN_ID=hello-world; do
  [ "$SECONDS" -lt "$deadline" ] || fail "hello-world did not get its own login"
  sleep 3
done
kill "$looking"
[ ! -s "$work/hello-world-opened" ] || fail "hello-world had no login for a while: $(cat "$work/hello-world-opened")"
until opens_app ola hello-again; do
  [ "$SECONDS" -lt "$deadline" ] || fail "ola can't open hello-again, which is now for friends"
  sleep 5
done
until opens_app akadmin own-login; do
  [ "$SECONDS" -lt "$deadline" ] || fail "own-login did not get Authentik's page in front"
  sleep 5
done
# Someone who had the app open keeps it for up to a day, unless they log in again
log_in kari fake-password-of-kari || fail "kari could not log in"
! result=$(opens_app kari hello-again) || fail "kari can still open hello-again, which is no longer for family"
[[ $result == *"Authentik says no"* ]] || fail "kari can't open hello-again for another reason: $result"
result=$(homepage akadmin)
[[ $result == *hello-again* && $result != *without-group* ]] ||
  fail "without-group should be gone from the homepage of akadmin, who sees: $result"
! result=$(opens platform without-group shared 2>&1) || fail "without-group still opens after its folder was removed"
[[ $result == *"error: 404"* ]] || fail "without-group doesn't open for another reason: $result"
finish_step

start_step "Check the agents' record"
ask_for_secret before-upgrade
check_record before-upgrade
finish_step

# After the other steps, so that everything has been busy for a while
start_step "Check the memory"
# Looks up a number of bytes, and prints it in Mi
measured_mi() {
  measured "($1) / 1024^2"
}
# Checks that a platform part stays within the memory planned for it, in Mi
check_memory() {
  local space=$1 planned=$2 limits total stopped
  # Without jobs, such as the daily health check, which runs a few minutes a day
  limits=$(kubectl -n "$space" get pods --field-selector status.phase=Running -l '!batch.kubernetes.io/job-name' \
    -o jsonpath='{range .items[*].spec.containers[*]}{.name} {.resources.limits.memory}{"\n"}{end}')
  total=$(awk '!/^[^ ]+ [0-9]+[MG]i$/ { exit 1 } { total += $2 * (/Gi$/ ? 1024 : 1) } END { print total }' <<<"$limits") ||
    fail "every container in $space needs a memory limit in Mi or Gi, but they have: $limits"
  [ "$total" -le "$planned" ] || fail "$space may use $total Mi of memory, but $planned Mi is planned"
  check_not_killed "$space"
  echo "Most memory used by $space: $(measured_mi "max_over_time(sum(container_memory_working_set_bytes{namespace=\"$space\"})[1h:30s])") of $total Mi" |
    tee -a "$output/summary.txt"
}
# 0.75 for measurements, 0.65 for logs and 0.4 GiB for the rest: research/monitoring-memory.md
check_memory monitoring 1843
# With its database, from the same page
check_memory login 2048
echo "Most memory used by the whole cluster: $(measured_mi \
  'max_over_time((node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes)[1h:30s])') of $(measured_mi \
  node_memory_MemTotal_bytes) Mi" | tee -a "$output/summary.txt"
finish_step

start_step "Look at all urgent messages"
# Alertmanager waits five minutes before it says more about the same
expect_message Solved "The shared entrance has been down for 10 minutes. Nobody can open an app"
# Everything that was caused on purpose. Nothing else may be sent.
others=$(sed -n 's/^alert [^ ]* //p' "$output/outside.log" | jq -r . | sed -E 's/^(Urgent|Solved): //' |
  grep -vxE "|Solved:|- The (login|shared entrance) has been down for 10 minutes\. .*|- The disk of \`$MACHINE\` is [0-9]+% full|- The (backup|restore check) of \`(saves-files|hello-again|keeps-records|mealie)\` failed|- The newest backup of \`hello-again\` is older than 26 hours" || true)
[ -z "$others" ] || fail "nobody caused these urgent messages: $others"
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
kubectl -n keeps-records wait pod/database-1 --for=condition=Ready --timeout=3m
expect_record "keeps-records lost what was in its database in the upgrade"
# Also proves that measurements from before the restart are still there. The
# platform's pod isn't, so this doesn't go through the entrance.
query=$(url_encode 'resets((time() - node_boot_time_seconds)[1h:30s]) == 1')
# shellcheck disable=SC2016 # The inner shell fills this in
retry 180 bash -c 'kubectl get --raw "$1" | grep -F "\"value\":["' bash \
  "/api/v1/namespaces/monitoring/services/metrics:http/proxy/api/v1/query?query=$query"
finish_step
