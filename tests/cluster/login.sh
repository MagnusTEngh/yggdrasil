# shellcheck shell=bash
# Uses Authentik as people do, through the shared entrance. Only for `source`, by
# run.sh, which has run_in, $here, $certificate and $work.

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

# Takes a person through the pages of a flow. Prints the page where they end up:
#   follow_flow <person> <flow> <query of the link, or ""> <JSON to send>...
follow_flow() {
  local person=$1 path=/api/v3/flows/executor/$2/?query=$3 answer page
  answer=$(ask_authentik "$person" GET "$path") || return
  for page in "${@:4}"; do
    # Nobody gets to fill in the next page after a refusal
    jq --exit-status 'has("response_errors") or has("error_message") | not' <<<"$answer" >/dev/null || break
    answer=$(ask_authentik "$person" POST "$path" "$page") || return
  done
  echo "$answer"
}

# Says what a page is or why it refuses someone, and succeeds if the person got through
got_through() {
  jq --raw-output '.error_message // (.response_errors // {} | [.[][].string] | first) // .component' <<<"$1"
  jq --exit-status '.component == "xak-flow-redirect"' <<<"$1" >/dev/null
}

# Answers a page that asks to make a passkey or to use it, and prints the next page:
#   answer_with_passkey <person> <flow> create|use <the page>
answer_with_passkey() {
  local asked field answer
  if [ "$3" = create ]; then
    asked=.registration field=response
  else
    asked='.device_challenges[] | select(.device_class == "webauthn").challenge' field=webauthn
  fi
  answer=$(jq --exit-status "$asked" <<<"$4" |
    "$here/passkey.py" "$3" "$work/passkey-of-$1" https://login.example.com) || return
  ask_authentik "$1" POST "/api/v3/flows/executor/$2/" "{\"$field\": $answer}"
}

forget_cookies() {
  run_in platform rm -f "/tmp/cookies-$1"
}

# Logs a person in with the login page's own steps, and fails if that isn't accepted.
# Uses their passkey too if the page asks for it and they have one.
log_in() {
  local person=$1 password=$2 flow=default-authentication-flow page
  forget_cookies "$person"
  page=$(follow_flow "$person" "$flow" "" "{\"uid_field\": \"$person\"}" "{\"password\": \"$password\"}") || return
  if [ -e "$work/passkey-of-$person" ] && [[ $page == *'"ak-stage-authenticator-validate"'* ]]; then
    page=$(answer_with_passkey "$person" "$flow" use "$page") || return
  fi
  got_through "$page"
}

# Logs a person in with only their passkey, through the link on the login page
log_in_with_passkey() {
  local person=$1 flow=log-in-with-passkey page
  forget_cookies "$person"
  page=$(follow_flow "$person" "$flow" "") &&
    page=$(answer_with_passkey "$person" "$flow" use "$page") || return
  got_through "$page"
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

# Makes an invitation to an access group, and prints what its link ends with. The last
# argument is when it expires, as for the command "date". With $single_use=false, it works
# more than once.
invite() {
  local group=$1 expires=${2:-+48 hours} flow
  flow=$(as_authentik_admin GET "/api/v3/flows/instances/join-$group/" | jq .pk) || return
  as_authentik_admin POST /api/v3/stages/invitation/invitations/ "{\"name\": \"$group\", \"flow\": $flow,
    \"single_use\": ${single_use:-true}, \"expires\": \"$(date --utc --date "$expires" +%FT%TZ)\"}" |
    jq --raw-output '"itoken%3D\(.pk)"'
}

# Joins with an invitation, and fails if it isn't accepted. Without a password, the person
# chooses a passkey. Their email address is <person>@example.com, or $email.
join() {
  local person=$1 group=$2 invitation=$3 password=${4:-} choice=passkey pages=() page
  [ -z "$password" ] || {
    choice=password
    pages=("{\"password\": \"$password\", \"password_repeat\": \"$password\"}")
  }
  forget_cookies "$person"
  page=$(follow_flow "$person" "join-$group" "$invitation" \
    "{\"name\": \"$person\", \"username\": \"$person\", \"email\": \"${email:-$person@example.com}\", \"log_in_with\": \"$choice\"}" \
    "${pages[@]}") || return
  if [ "$choice" = passkey ] && [[ $page == *'"ak-stage-authenticator-webauthn"'* ]]; then
    page=$(answer_with_passkey "$person" "join-$group" create "$page") || return
  fi
  got_through "$page"
}

person_id() {
  as_authentik_admin GET "/api/v3/core/users/?username=$1" | jq --exit-status '.results[0].pk'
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
