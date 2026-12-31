# shellcheck shell=bash
# Uses Authentik as people do, through the shared entrance. Only for `source`, by
# run.sh, which has run_in, retry, $certificate and fail().

# Asks Authentik for something as a person, like the pages in a browser do:
#   ask_authentik <person> <method> <path> [<JSON to send>]
# The person's cookies stay in the platform's pod.
ask_authentik() {
  # shellcheck disable=SC2016 # The pod fills these in
  run_in platform sh -c '
    echo "$1" >/tmp/certificate
    cookies=/tmp/cookies-$2 method=$3 path=$4 body=$5
    touch "$cookies"
    csrf=$(awk "\$6 == \"authentik_csrf\" { print \$7 }" "$cookies")
    set --
    [ -z "$body" ] || set -- --data "$body" --header "Content-Type: application/json"
    case $method in
      GET) ;;
      # Without --request, curl follows to the next page with GET, as a browser does
      POST) [ -n "$body" ] || set -- --data "" ;;
      *) set -- "$@" --request "$method" ;;
    esac
    exec curl --cacert /tmp/certificate --fail-with-body --silent --show-error --location --max-time 30 \
      --connect-to ::cilium-gateway-shared.entrances:443 \
      --cookie "$cookies" --cookie-jar "$cookies" \
      --header "X-authentik-CSRF: $csrf" --header "Referer: https://login.example.com/" \
      "$@" "https://login.example.com$path"
  ' sh "$certificate" "$1" "$2" "$3" "${4:-}"
}

# Logs a person in with the login page's own steps, and fails if that isn't accepted
log_in() {
  local person=$1 password=$2 steps=/api/v3/flows/executor/default-authentication-flow/ answer
  run_in platform rm -f "/tmp/cookies-$person"
  ask_authentik "$person" GET "$steps" >/dev/null &&
    ask_authentik "$person" POST "$steps" "{\"uid_field\": \"$person\"}" >/dev/null &&
    answer=$(ask_authentik "$person" POST "$steps" "{\"password\": \"$password\"}") || return
  jq --raw-output '.response_errors.password[0].string // .component' <<<"$answer"
  jq --exit-status '.component == "xak-flow-redirect"' <<<"$answer" >/dev/null
}

# Asks as the platform admin
as_authentik_admin() {
  ask_authentik akadmin "$@"
}

group_id() {
  as_authentik_admin GET "/api/v3/core/groups/?name=$1" | jq --exit-status --raw-output '.results[0].pk'
}

# Makes an app on the homepage, open to an access group if one is given
add_to_homepage() {
  local app=$1 group=${2:-} id
  id=$(as_authentik_admin POST /api/v3/core/applications/ \
    "{\"name\": \"$app\", \"slug\": \"$app\", \"meta_launch_url\": \"https://$app.example.com\"}" | jq --raw-output .pk)
  [ -z "$group" ] || as_authentik_admin POST /api/v3/policies/bindings/ \
    "{\"target\": \"$id\", \"group\": \"$(group_id "$group")\", \"order\": 0}" >/dev/null
}

# Makes a person who can log in, and prints their number
add_person() {
  local person=$1 password=$2 id
  id=$(as_authentik_admin POST /api/v3/core/users/ "{\"username\": \"$person\", \"name\": \"$person\"}" | jq .pk)
  as_authentik_admin POST "/api/v3/core/users/$id/set_password/" "{\"password\": \"$password\"}" >/dev/null
  echo "$id"
}

# The names of the apps on a person's homepage
homepage() {
  ask_authentik "$1" GET '/api/v3/core/applications/@accessible/' | jq --raw-output '.results[].slug'
}

# Succeeds if a person sees an app on their homepage
sees_app() {
  local apps
  apps=$(homepage "$1") || return
  echo "$1 sees: ${apps//$'\n'/, }"
  grep -qx "$2" <<<"$apps"
}

members() {
  as_authentik_admin GET "/api/v3/core/groups/?name=$1" | jq --raw-output '.results[0].users_obj[].username'
}
