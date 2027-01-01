# shellcheck shell=bash
# Uses Authentik as people do, through the shared entrance. Only for `source`, by
# run.sh, which has run_in, $here, $certificate and $work.

# Asks Authentik for something as a person, like the pages in a browser do:
#   ask_authentik <person> <method> <path, or complete address> [<JSON to send>]
# The person's cookies stay in the platform's pod.
ask_authentik() {
  # shellcheck disable=SC2016 # The pod fills these in
  run_in platform sh -c '
    echo "$1" >/tmp/certificate
    cookies=/tmp/cookies-$2 method=$3 path=$4 body=$5 redirect=$6
    touch "$cookies"
    csrf=$(awk "\$6 == \"authentik_csrf\" { print \$7 }" "$cookies")
    case $path in /*) path=https://login.example.com$path ;; esac
    set --
    [ -z "$body" ] || set -- --data "$body" --header "Content-Type: application/json"
    case $method in
      GET) ;;
      # Without --request, curl follows to the next page with GET, as a browser does
      POST) [ -n "$body" ] || set -- --data "" ;;
      *) set -- "$@" --request "$method" ;;
    esac
    # Shows the page after the last redirect, or only where the first one leads
    [ -n "$redirect" ] && set -- "$@" --write-out "%{redirect_url}" || set -- "$@" --location
    exec curl --cacert /tmp/certificate --fail-with-body --silent --show-error --max-time 30 \
      --connect-to ::cilium-gateway-shared.entrances:443 \
      --cookie "$cookies" --cookie-jar "$cookies" \
      --header "X-authentik-CSRF: $csrf" --header "Referer: https://login.example.com/" \
      "$@" "$path"
  ' sh "$certificate" "$1" "$2" "$3" "${4:-}" "${show_redirect:-}"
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

# Opens an app as a person does in a browser, also through Authentik's pages, and
# succeeds if the app itself answers
opens_app() {
  local person=$1 app=$2 page
  page=$(ask_authentik "$person" GET "https://$app.example.com/env") || return
  case $page in
    *"APP_URL=https://$app.example.com"*) echo "$app opened" ;;
    *"Request has been denied"*) echo "Authentik says no" && return 1 ;;
    *'slug="default-authentication-flow"'*) echo "Authentik asks to log in" && return 1 ;;
    *) echo "something else opened: $page" && return 1 ;;
  esac
}

# Logs a person in to own-login, an app with its own login. This plays the app's part in
# it: it uses only what the app was given, from inside the app.
# https://openid.net/specs/openid-connect-core-1_0.html#CodeFlowAuth
logs_in_at_app() {
  local person=$1 back=https://own-login.example.com/callback page code
  # Everyone gets to the app itself, which then sends them to Authentik
  page=$(ask_authentik "$person" GET https://own-login.example.com/env) || return
  [[ $page == *"LOGIN_ID=own-login"* ]] || { echo "something else opened: $page" && return 1; }
  # The app has no such page, so stop where Authentik sends the person back to it
  page=$(show_redirect=yes ask_authentik "$person" GET \
    "/application/o/authorize/?response_type=code&scope=openid+profile&client_id=own-login&redirect_uri=$back") || return
  case $page in
    "$back?code="*) code=${page#*code=} && code=${code%%&*} ;;
    *"Request has been denied"*) echo "Authentik says no" && return 1 ;;
    *"/if/flow/default-authentication-flow/"*) echo "Authentik asks to log in" && return 1 ;;
    *) echo "something else opened: $page" && return 1 ;;
  esac
  # shellcheck disable=SC2016 # The app fills these in
  run_in own-login sh -ec '
    echo "$1" >/tmp/certificate
    ask() { curl --cacert /tmp/certificate --fail --silent --show-error --max-time 10 "$@"; }
    address() { sed -n "s/.*\"$1\": *\"\([^\"]*\)\".*/\1/p"; }
    settings=$(ask "$LOGIN_URL")
    tokens=$(ask --user "$LOGIN_ID:$LOGIN_SECRET" --data "grant_type=authorization_code&code=$2&redirect_uri=$3" \
      "$(echo "$settings" | address token_endpoint)")
    ask --header "Authorization: Bearer $(echo "$tokens" | address access_token)" \
      "$(echo "$settings" | address userinfo_endpoint)"
  ' sh "$certificate" "$code" "$back" | jq --exit-status --raw-output '"own-login knows " + .preferred_username'
}
