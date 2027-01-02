# shellcheck shell=bash
# Uses Mealie as people do, with its own login, backup and restore. Only for `source`, by
# run.sh, after people.sh made the people and login.sh was read. kari is logged in to
# Mealie afterwards, and access-cases.sh uses logs_in_at_mealie too.

# Asks Mealie for something as a person: ask_mealie <person> <method> <path> [<JSON to send>]
ask_mealie() {
  ask_authentik "$1" "$2" "https://mealie.example.com/api$3" "${4:-}"
}

# Logs a person in to Mealie through Authentik, with the same steps as its login page
logs_in_at_mealie() {
  local person=$1 page
  page=$(show_redirect=yes ask_mealie "$person" GET /auth/oauth) || return
  page=$(show_redirect=yes ask_authentik "$person" GET "$page") || return
  case $page in
    "https://mealie.example.com/login?"*"code="*) ;;
    *"Request has been denied"*) echo "Authentik says no" && return 1 ;;
    *"/if/flow/default-authentication-flow/"*) echo "Authentik asks to log in" && return 1 ;;
    *) echo "something else opened: $page" && return 1 ;;
  esac
  ask_mealie "$person" GET "/auth/oauth/callback?${page#*\?}" >/dev/null || return
  ask_mealie "$person" GET /users/self | jq --exit-status --raw-output \
    '"Mealie knows " + .username + (if .admin then ", an admin" else "" end)'
}

# Tries the admin that every new Mealie starts with, whose password is in its documentation.
# Runs in Mealie itself, so that it works for a temporary copy too, and prints the answer.
try_first_admin() {
  kubectl -n "$1" exec -i deployment/app -- /opt/mealie/bin/python - <<'PYTHON'
import urllib.error, urllib.request
form = b"username=changeme@example.com&password=MyPassword"
try:
    print(urllib.request.urlopen("http://localhost:9000/api/auth/token", form).read().decode())
except urllib.error.HTTPError as error:
    print(error.code, error.read().decode())
PYTHON
}

# Waits until Mealie opens after it started again. The entrance notices a little later than
# Kubernetes does.
wait_for_mealie() {
  local deadline=$((SECONDS + 120)) answer
  kubectl -n mealie rollout status deployment/app --timeout=3m
  until answer=$(ask_mealie nobody GET /app/about 2>&1); do
    [ "$SECONDS" -lt "$deadline" ] || fail "Mealie does not open: $answer"
    sleep 2
  done
}

in_mealies_database() {
  kubectl -n mealie exec database-1 -c postgres -- psql "$@"
}

# Fails if Mealie doesn't have exactly these recipes: expect_recipes <names, or ""> <what is wrong then>
expect_recipes() {
  local found
  found=$(ask_mealie kari GET /recipes | jq --exit-status --raw-output '[.items[].name] | join(", ")') ||
    fail "Mealie did not list its recipes: $found"
  [ "$found" = "$1" ] || fail "$2: $found"
}

# Fails if Mealie doesn't know kari as it should: expect_kari <"" or ", an admin">
expect_kari() {
  local result
  result=$(logs_in_at_mealie kari) || fail "kari could not log in to Mealie: $result"
  [ "$result" = "Mealie knows kari$1" ] || fail "Mealie should know kari$1, but: $result"
}

start_step "Log in to Mealie"
wait_for_app mealie
[ "$(in_app mealie 'id -u')" = 10001 ] || fail "Mealie should run as user 10001, but runs as $(in_app mealie 'id -u')"
# Mealie must trust the fake certificate. A real one needs none of this, so it isn't in the app file.
kubectl -n mealie exec -i deployment/app -- sh -c 'cat >/app/data/fake-certificate.pem' <<<"$certificate"
kubectl -n mealie set env deployment/app OIDC_TLS_CACERTFILE=/app/data/fake-certificate.pem OIDC_VERIFY_X509_STRICT=false
wait_for_mealie
result=$(try_first_admin mealie)
[[ $result == "423 "* ]] || fail "the admin that Mealie starts with should be refused, but: $result"
log_in kari fake-password-of-kari || fail "kari could not log in"
expect_kari ""
as_authentik_admin POST "/api/v3/core/groups/$(group_id admin)/add_user/" "{\"pk\": $kari}"
expect_kari ", an admin"
finish_step

start_step "Import a recipe"
slug=$(ask_mealie kari POST /recipes/create/url \
  "{\"url\": \"https://raw.githubusercontent.com/MagnusTEngh/yggdrasil/$commit/tests/cluster/recipe.html\"}" | jq --raw-output .) ||
  fail "Mealie could not import a recipe. Is commit $commit on GitHub?"
recipe=$(ask_mealie kari GET "/recipes/$slug")
[[ $recipe == *"1 imaginary egg"* ]] || fail "Mealie imported something else: $recipe"
picture=/app/data/recipes/$(jq --raw-output .id <<<"$recipe")/images/original.webp
in_app mealie "test -s $picture" || fail "Mealie did not save the picture of the recipe"
check_not_killed mealie
finish_step

start_step "Back up and restore Mealie"
pause_schedules mealie
start_backup mealie first
finish_job mealie first Complete
wait_for_mealie
good=$(in_store mealie snapshots --json | jq -r '.[0].short_id')
start_once mealie good restore-check
finish_job mealie good Complete
[[ $(kubectl -n mealie logs -l job-name=good --all-containers --tail=-1) == *"recipes has rows"* ]] ||
  fail "the check of Mealie did not look at its recipes"
ask_mealie kari DELETE "/recipes/$slug" >/dev/null
expect_recipes "" "the recipe is still there, so the restore proves nothing"
# Starting again hides whether it ran out of memory, so look before each time
check_not_killed mealie
start_backup mealie empty
finish_job mealie empty Complete
wait_for_mealie
start_once mealie empty-check restore-check
finish_job mealie empty-check Failed
reason=$(kubectl -n mealie logs -l job-name=empty-check --all-containers --tail=-1)
[[ $reason == *"the table recipes in the newest backup has no rows"* ]] || fail "the check of Mealie failed for another reason: $reason"
check_not_killed mealie
restore start mealie --backup "$good"
wait_for_mealie
expect_kari ", an admin"
expect_recipes "Fake Ash Tree Pancakes" "Mealie has other recipes after the restore"
in_app mealie "test -s $picture" || fail "Mealie lost the picture of the recipe"
restore finish mealie
# The restore let the nightly backup run again
pause_schedules mealie
finish_step

# As in the admin repo's guide for the twice-yearly test, because nobody can log in to a
# copy through Authentik
start_step "Log in to a copy of Mealie"
restore copy mealie --backup "$good" --apps "$here/apps"
kubectl -n mealie-copy set env deployment/app ALLOW_PASSWORD_LOGIN=true SECURITY_MAX_LOGIN_ATTEMPTS=5
kubectl -n mealie-copy rollout status deployment/app --timeout=3m
result=$(try_first_admin mealie-copy)
[[ $result == *access_token* ]] || fail "the platform admin can't log in to a copy of Mealie: $result"
restore remove-copy mealie
finish_step

# As in the admin repo's guide
start_step "Use Mealie's own restore"
ask_mealie kari POST /admin/backups >/dev/null
file=$(ask_mealie kari GET /admin/backups | jq --exit-status --raw-output '.imports[0].name')
ask_mealie kari POST /recipes '{"name": "Added later"}' >/dev/null
in_mealies_database app -c 'GRANT SET ON PARAMETER session_replication_role TO app'
ask_mealie kari POST "/admin/backups/$file/restore" >/dev/null || fail "Mealie could not restore its own backup"
in_mealies_database app -c 'REVOKE SET ON PARAMETER session_replication_role FROM app'
rights=$(in_mealies_database -Atc 'SELECT parname, paracl FROM pg_parameter_acl')
[ "$rights" = "" ] || fail "the database user of Mealie still has the extra right: $rights"
check_not_killed mealie
kubectl -n mealie rollout restart deployment/app
wait_for_mealie
expect_kari ", an admin"
expect_recipes "Fake Ash Tree Pancakes" "Mealie has other recipes after its own restore"
as_authentik_admin POST "/api/v3/core/groups/$(group_id admin)/remove_user/" "{\"pk\": $kari}"
expect_kari ""
check_not_killed mealie
echo "Mealie uses this much memory:"
in_app mealie 'cat /sys/fs/cgroup/memory.current'
finish_step
