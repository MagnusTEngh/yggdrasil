#!/usr/bin/env bash
# Proves that every check works: plants one mistake at a time in a copy of the
# repo and checks that the check meant for it fails, for the right reason.
#
# Usage: nix develop -c tests/mistakes/run.sh
#
# Files that Git doesn't know yet are left out, so `git add` new ones first.
set -euo pipefail

cd "$(dirname "$0")/../.."

# A stash commit holds changes that aren't committed, and is empty without any
commit=$(git stash create)
work=$(mktemp -d)
copy=$work/copy
trap 'git worktree remove --force "$copy"; rm -rf "$work"' EXIT
git worktree add --quiet --detach "$copy" "${commit:-HEAD}"
cd "$copy"
planted_at=$(git rev-parse HEAD)

sample=tests/cluster/sample/app/sample.yaml
failures=0

# expect <hook, or "docs" for the docs build> <text it must print> <what the mistake is>
# Plant the mistake first. This checks it and then removes it.
expect() {
  local hook=$1 text=$2 mistake=$3
  local command=(prek run --all-files "$hook")
  [ "$hook" != docs ] || command=(scripts/build-docs.sh)
  git add --all
  if "${command[@]}" >"$work/log" 2>&1; then
    echo "NOT CAUGHT  $hook: $mistake"
  elif ! grep -qF -- "$text" "$work/log"; then
    echo "WRONG ERROR $hook: $mistake (expected: $text)"
    cat "$work/log"
  else
    echo "caught      $hook: $mistake"
    text=
  fi
  [ -z "$text" ] || failures=$((failures + 1))
  git reset --quiet --hard "$planted_at"
}

# --- Without a mistake everything passes, or the rest proves nothing ---

if ! prek run --all-files >"$work/log" 2>&1; then
  cat "$work/log"
  echo "error: the hooks already fail without a planted mistake." >&2
  exit 1
fi
if ! scripts/build-docs.sh >"$work/log" 2>&1; then
  cat "$work/log"
  echo "error: the docs build already fails without a planted mistake." >&2
  exit 1
fi

# --- Docs ---

echo '#No space after the hash' >>README.md
expect markdownlint MD018 "a heading without a space"

sed -i 's/^what: .*/what: Something else/' docs/reference/backups.md
expect llms-txt "files were modified by this hook" "a page that changed without its index"

echo '[A page](planted.md)' >>docs/reference/backups.md
expect docs "page does not exist" "a link to a page that doesn't exist"

# --- Machine files ---

cp tests/cluster/nodes/test-node.yaml nodes/planted.yaml
expect node-table "files were modified by this hook" "a machine that isn't in the node table"

cp tests/cluster/nodes/test-node.yaml nodes/planted.yaml
echo '# Found at 192.0.2.7' >>nodes/planted.yaml
expect node-table "contains an address" "an address in a machine file"

sed -i '/^taints:/,$d' nodes/shared/control-plane.yaml
expect node-tests "test_control_plane_also_runs_apps" "a control plane that can't run apps"

sed -i 's/"r-apps"/"r-app"/' nodes/shared/control-plane.yaml
expect node-tests "test_storage_uses_its_own_partition" "storage on a partition that doesn't exist"

sed -i 's/current\[1\] + 1:/current[1] + 9:/' scripts/upgrade.py
expect upgrade-tests "test_wrong_versions" "an upgrade that skips a version"

sed -i 's/user.max_user_namespaces: .*/user.max_user_namespaces: "0"/' nodes/shared/all.yaml
expect node-tests "test_sandbox" "a machine that can't run the sandbox"

sed -i 's/audit-log-maxage: "90"/audit-log-maxage: "30"/' nodes/shared/control-plane.yaml
expect node-tests "test_record_of_debugging_agents" "a record of debugging agents that is removed too early"

# --- The summary for the reviewer ---

sed -i 's/$optional := list /&"planted" /' infrastructure/apps/chart/templates/_problems.tpl
expect summary-tests "test_every_option_has_a_default" "an option whose default the summary doesn't know"

sed -i 's/"data", //' scripts/summary.py
expect summary-tests "test_never_shows_values_that_could_be_secret" "a summary that shows values from a ConfigMap"

# --- Nix ---

echo '{ a  =  1; }' >planted.nix
expect nixfmt "files were modified by this hook" "a badly formatted file"

echo '{ a = if true == true then 1 else 2; }' >planted.nix
expect statix "planted.nix" "an unneeded comparison"

echo 'let unused = 1; in 2' >planted.nix
expect deadnix "Unused let binding" "a value nobody uses"

# --- Secrets. Split in two here, so that this file isn't a leak itself ---

echo "token: ghp_""R7kQ2vXw9LmZ4tBn8YcH3dFs6JgP1aUe5TxV" >planted.yaml
expect gitleaks "github-pat" "a secret about to be committed"

echo "token: ghp_""R7kQ2vXw9LmZ4tBn8YcH3dFs6JgP1aUe5TxV" >planted.yaml
git add planted.yaml
git -c user.name=test -c user.email=test@example.com commit --quiet --no-verify -m "Add a secret"
git rm --quiet planted.yaml
git -c user.name=test -c user.email=test@example.com commit --quiet --no-verify -m "Remove it again"
expect gitleaks "github-pat" "a secret that a later commit removed"

# --- App files ---

# Copies the example app to apps/<name>/ and changes it with a sed command
plant_app() {
  mkdir -p "apps/$1"
  sed "$2" tests/cluster/apps/hello-world/app.yaml >"apps/$1/app.yaml"
}

plant_app planted '$a statistic: true'
expect app-files "statistic isn't an option" "a misspelled option in a new folder"

plant_app planted '$a statistics: true'
expect app-files "statistics isn't built yet" "an option that isn't built yet"

plant_app planted '/^access:/d'
expect app-files "access is missing" "no access groups"

plant_app planted 's/^access:.*/access: friends/'
expect app-files "access must be a list" "an access group that isn't in a list"

plant_app planted 's/^access:.*/access: [freinds]/'
expect app-files 'access has "freinds", which isn'"'"'t an access group' "a misspelled access group"

plant_app planted '$a login: builtin'
expect app-files "login can only be built-in" "a misspelled login"

plant_app planted '$a settings: {ID: $(LOGIN_ID)}'
expect app-files "settings.ID uses \$(LOGIN_ID), which isn't filled in" "a login value for an app without its own login"

plant_app planted '/^owner:/d'
expect app-files "owner is missing" "no app owner"

plant_app planted '/^backup:/,$d'
expect app-files "backup is missing" "no backup choice"

plant_app planted 's/none: .*/none: no/'
expect app-files "backup.none needs a reason" "no backup without a reason"

plant_app planted 's/none: .*/nightly: {file: note}/'
expect app-files "backup.nightly needs storage or a database" "a backup of an app that saves nothing"

plant_app planted 's/none: .*/nightly: {file: \/data\/note}/; $a storage: {/data: 1Gi}'
expect app-files "backup.nightly.file must be the path of a file" "a file for the restore check outside the backup"

plant_app planted 's/none: .*/nightly: {table: recipes}/; $a storage: {/data: 1Gi}'
expect app-files "backup.nightly.table needs a database" "a restore check of a database that isn't there"

plant_app planted 's/none: .*/nightly: {file: note}/; $a storage: {/data: 1Gi}\ndatabase: {postgres: 17, memory: 256Mi, storage: 1Gi}'
expect app-files "backup.nightly.table is missing" "a restore check that doesn't look into the database"

plant_app planted 's/none: .*/nightly: {table: "recipes; drop"}/; $a database: {postgres: 17, memory: 256Mi, storage: 1Gi}'
expect app-files "backup.nightly.table must be the name of a table" "a table for the restore check that can't exist"

plant_app planted 's/none: .*/nightly: {table: recipes, file: note}/; $a database: {postgres: 17, memory: 256Mi, storage: 1Gi}'
expect app-files "backup.nightly.file needs storage" "a file for the restore check of an app without storage"

plant_app planted 's/none: .*/nightly: {file: note}\n  staysUp: true/; $a storage: {/data: 1Gi}'
expect app-files "backup.staysUp must say how" "an app that stays up without a safe way to copy it"

plant_app planted 's/none: .*/nightly: {file: note}\n  secondCopy: "no"/; $a storage: {/data: 1Gi}'
expect app-files "backup.secondCopy must be true or false" "a second copy that isn't clearly on or off"

plant_app planted 's/none: .*/nightly: {file: note}\n  stayUp: Its files never change/; $a storage: {/data: 1Gi}'
expect app-files "backup.stayUp isn't an option" "a misspelled option for the backup"

plant_app planted '$a outsideSandbox: true'
expect app-files "outsideSandbox needs a reason" "a reason to run outside the sandbox that isn't one"

plant_app planted 's/^port:.*/port: 80/'
expect app-files "port must be a number from 1024" "a port only root can use"

plant_app planted 's/^memory:.*/memory: 128/'
expect app-files "memory must be a whole number with Mi or Gi" "memory without a unit"

plant_app planted '$a user: 0'
expect app-files "An app can't run as root" "an app that runs as root"

plant_app planted '$a internet: {all: yes}'
expect app-files "internet.all needs a reason" "the whole internet without a reason"

plant_app planted '$a internet: ["https://api.example.com/v1"]'
expect app-files "internet must be a list of names" "a web address where only its name belongs"

plant_app planted '$a internet: [192.0.2.7]'
expect app-files "internet must be a list of names" "a number address the app may reach"

plant_app planted '$a agentsMayReadLogs: "false"'
expect app-files "agentsMayReadLogs must be true or false" "log access that isn't clearly on or off"

plant_app planted '$a settings: {HOST: $(DB_HOST)}'
expect app-files "settings.HOST uses \$(DB_HOST), which isn't filled in" "a value the platform doesn't fill in"

plant_app planted '$a storage: {/data: 5}'
expect app-files "storage./data must have a whole number with Mi or Gi" "storage without a unit"

plant_app planted '$a storage: {data: 1Gi}'
expect app-files "storage.data must be the full path of a folder" "storage for a folder without its full path"

plant_app planted '$a storage: {/data: 299Mi}'
expect app-files "storage./data must be at least 300Mi" "storage that is too small to be formatted"

plant_app planted '$a storage: {/data/../etc: 1Gi}'
expect app-files "storage./data/../etc must be the full path of a folder" "storage for a path that leads elsewhere"

plant_app planted "\$a storage: {/$(printf 'a%.0s' {1..60}): 1Gi}"
expect app-files "must have at most 60 characters" "storage for a path that is too long"

plant_app planted '$a storage: {/app/data: 1Gi, /app-data: 1Gi}'
expect app-files "Both would be called app-data" "two folders that would share their storage"

plant_app planted '$a database: {postgres: 9, memory: 256Mi, storage: 1Gi}'
expect app-files "database.postgres must be one of 17, 18" "a Postgres version that isn't in the shared list"

plant_app planted '$a database: {postgres: 17, storage: 1Gi}'
expect app-files "database.memory must be a whole number with Mi or Gi" "a database without a memory limit"

plant_app planted '$a database: {postgres: 17, memory: 128Mi, storage: 1Gi}'
expect app-files "database.memory must be at least 256Mi" "a database with too little memory"

plant_app planted '$a database: {postgres: 17, memory: 256Mi, storage: 900Mi}'
expect app-files "database.storage must be at least 1Gi" "a database with too little storage"

plant_app planted '$a database: {postgres: 17, memory: 256Mi, storage: 1Gi, superuser: true}'
expect app-files "database.superuser isn't an option" "a misspelled option of a database"

plant_app planted '$a database: {postgres: 17, memory: 256Mi, storage: 1Gi}\nsecrets: [DB_PASSWORD]'
expect app-files "secrets can't contain DB_PASSWORD" "a secret that the platform makes itself"

plant_app planted '$a storage: {/database-1: 1Gi}'
expect app-files "would use the storage of the app's database" "a folder with the name of a database's storage"

plant_app planted 's/^image: .*/image: ghcr.io\/stefanprodan\/podinfo:latest/'
expect app-files "image must name one exact version" "an image without an exact version"

plant_app planted 's/^image: ghcr.io.stefanprodan/image: ghcr.io\/StefanProdan/'
expect app-files "only small letters before the version" "an image name with capitals"

plant_app planted '$a secrets: [TOKEN, TOKEN]'
expect app-files "secrets has the same name twice" "a secret listed twice"

plant_app planted '$a memory: 64Mi'
expect app-files "memory is there twice" "an option written twice"

plant_app planted '$a settings: {NO: "1"}'
expect app-files "put quotes around NO" "a setting that YAML renames"

plant_app planted 's/^owner:.*/owner: 2024-13-45/'
expect app-files "The file can't be read" "a date that doesn't exist"

plant_app planted '$a ---\nstorage: {/data: 1Gi}'
expect app-files "The file can't be read" "a second part that would be ignored"

plant_app planted 's/@sha256:.*//'
expect app-files "$(grep '^image: ' tests/cluster/apps/hello-world/app.yaml)" "an image without its fingerprint"

for name in Planted kube-planted apps admin login; do
  plant_app "$name" ''
  expect app-files "The folder name" "an app folder named $name"
done

mkdir -p apps/planted
touch apps/planted/app.yml
expect app-files "no file named app.yaml" "an app file with the wrong name"

sed -i 's/^memory: 128Mi$/memory: 256Mi/' docs/reference/app-file.md
expect app-files "The smallest example must be the same" "an example in the docs that isn't tested"

sed -i 's/^memory: 1000Mi$/memory: 2000Mi/' docs/reference/app-file.md
expect app-files "The larger example must be the same" "the larger example changed only in the docs"

sed -i 's/^small-game: .*/small-game: [freinds]/' tests/cluster/game-servers/start-pages.yaml
expect app-files "small-game: There is no access group named freinds" "a game server with a misspelled access group"

sed -i 's/^small-game: .*/small-game: friends/' tests/cluster/game-servers/start-pages.yaml
expect app-files "small-game: Write its access groups as a list" "a game server whose access group isn't in a list"

echo 'hello-world: [friends]' >>tests/cluster/game-servers/start-pages.yaml
expect app-files "hello-world: An app has this name already" "a game server with the name of an app"

# --- Backups ---

sed -i 's/--keep-within-daily 7d //' infrastructure/apps/chart/files/backup.sh
expect backup-tests "daily for 7 days" "backups that are removed too early"

sed -i 's/--group-by host --retry-lock 5m --prune/--retry-lock 5m --prune/' infrastructure/apps/chart/files/backup.sh
expect backup-tests "nothing older" "old backups that are kept forever"

# shellcheck disable=SC2016 # The dollars are part of the script
sed -i 's/^  fail "$FILE is not in/  echo "$FILE is not in/' infrastructure/apps/chart/files/backup.sh
expect backup-tests "test_a_backup_without_the_named_file" "a restore check that accepts a backup without the named file"

# shellcheck disable=SC2016 # The dollars are part of the script
sed -i 's/ || fail "the table $TABLE in/ || echo "the table $TABLE in/' infrastructure/apps/chart/files/database.sh
expect backup-tests "test_check" "a restore check that accepts an empty table"

sed -i 's/ || fail "the database is not empty/ || echo "the database is not empty/' infrastructure/apps/chart/files/database.sh
expect backup-tests "test_restore" "a restore over a database that is still in use"

# --- Renovate ---

sed -i 's/"matchUpdateTypes": \["minor", "patch"\]/"matchUpdateTypes": ["major", "minor", "patch"]/' .github/renovate.json
expect renovate "test_major_updates_wait" "major updates that merge by themselves"

sed -i '/^# renovate: .*depName=cilium/d' tests/cluster/cluster.sh
expect renovate "cilium in tests/cluster/cluster.sh" "a version that Renovate can't find"

# --- The daily health check ---

sed -i 's/> on(namespace, deployment)/>= on(namespace, deployment)/' infrastructure/monitoring/health-check.py
expect health-tests "test_a_stopped_game_server_is_not_down" "a stopped game server that counts as down"

sed -i 's/(pod_memory_working_set_bytes)/(container_memory_working_set_bytes)/' infrastructure/monitoring/health-check.py
expect health-tests "test_app_in_the_sandbox_with_high_memory_use" "an app in the sandbox whose memory nobody watches"

# --- Urgent alerts ---

sed -i 's/for: 10m/for: 1m/' infrastructure/monitoring/alert-rules.yaml
expect alert-tests "alertname: LoginDown, time: 14m" "an alert that doesn't wait 10 minutes"

# --- What the cluster refuses ---

sed -i 's/hostNetwork.orValue(false)/hostNetwork.orValue(false) || true/' infrastructure/apps/refuse-unsafe.yaml
expect rule-examples "machine-network-refused-deployment should be refused, but was allowed" "a rule that no longer refuses anything"

sed -i "s/matches('@/matches('never@/" infrastructure/apps/refuse-unsafe.yaml
expect rule-examples "should be allowed, but was refused" "a rule that refuses everything"

sed -i 's/kube-system, flux-system/kube-system/' infrastructure/apps/keep-apart.yaml
expect rule-examples "must leave the same platform parts alone" "a platform part that only one of the rules knows"

# shellcheck disable=SC2016 # The dollar is part of the sed command
sed -i 's/^\( *image: .*postgresql:17[^@]*\)@.*/\1/' infrastructure/postgres-versions/versions.yaml
expect render "infrastructure/postgres-versions/versions.yaml: every image must end with its fingerprint" "a Postgres image without its fingerprint"

sed -i '/cpu: 500m/d' "$sample"
expect render "would be refused: It must have limits" "an app without a CPU limit"

sed -i '/runAsNonRoot/d' infrastructure/apps/chart/templates/app.yaml
expect render "would be refused: It must not run as root" "a chart for app files that allows root"

# --- Rendering ---

# shellcheck disable=SC2016 # Flux fills this in, not the shell
sed -i 's/${domain}/${missing_value}/' "$sample"
expect render 'variable not set (strict mode): "missing_value"' "a value that doesn't exist"

sed -i 's/containerPort:/containerPrt:/' "$sample"
expect render "'containerPrt' not allowed" "a misspelled setting"

sed -i 's/^spec:$/spec: [/' "$sample"
expect render "could not render everything" "a file that isn't valid YAML"

sed -i 's/^kind: Service$/kind: Servce/' "$sample"
expect render "Servce" "a kind that doesn't exist"

mkdir -p infrastructure/planted
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: planted\ndata: wrong\n' >infrastructure/planted/planted.yaml
expect render "ConfigMap/planted is invalid" "an invalid file in a new folder in infrastructure/"

sed -i 's/runAsNonRoot/runAsNonRot/' infrastructure/apps/chart/templates/app.yaml
expect render "'runAsNonRot' not allowed" "a misspelled setting in the chart for app files"

# shellcheck disable=SC2016 # Flux fills this in, not the shell
sed -i 's/${domain}/${missing_value}/' infrastructure/apps/run-apps.yaml
expect render 'variable not set (strict mode): "missing_value"' "a value that app files need but doesn't exist"

[ "$failures" -eq 0 ] || {
  echo "error: $failures mistakes were not caught as expected." >&2
  exit 1
}
