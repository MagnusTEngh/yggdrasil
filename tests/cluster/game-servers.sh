# shellcheck shell=bash
# How a game server starts and stops. Only for `source`, by run.sh, after login.sh and
# people.sh. Here a game stops when nobody has played for a minute, and the two games in
# game-servers/ stand in for real ones. A player is a connection to port 7777.

# Opens the start page of a game as a person does, and prints what it says
start_page() {
  local page
  page=$(ask_authentik "$1" GET "https://$2.example.com/") || return
  case $page in
    *"<h1>"*) sed -n 's#^ *<[hp][1]\?>\(.*\)</[hp][1]\?>$#\1#p' <<<"$page" ;;
    *"Request has been denied"*) echo "Authentik says no" && return 1 ;;
    *'slug="default-authentication-flow"'*) echo "Authentik asks to log in" && return 1 ;;
    *) echo "something else opened: $page" && return 1 ;;
  esac
}

# Starts a game from its page, and succeeds once the page says that it runs
starts_game() {
  local person=$1 game=$2 deadline=$((SECONDS + 120)) page
  while page=$(start_page "$person" "$game") || { echo "$page" && return 1; }; do
    [[ $page != "$game is running"* ]] || break
    [ "$SECONDS" -lt "$deadline" ] || { echo "$game did not start: $page" && return 1; }
    sleep 3
  done
  echo "$game runs"
}

# How many copies of a game should run: 0 or 1
copies() {
  kubectl -n "$1" get deployment app -o jsonpath='{.spec.replicas}'
}

expect_copies() {
  [ "$(copies "$1")" = "$2" ] || fail "$3"
}

expect_stop() {
  kubectl -n "$1" wait deployment/app --for=jsonpath='{.spec.replicas}'=0 --timeout="$2" ||
    fail "$1 should stop when nobody plays"
}

wait_for_sablier() {
  kubectl -n game-servers rollout status deployment/sablier --timeout=3m
}

# Connects a player to small-game, from the platform's pod. A game that just became ready
# can still refuse for a moment, until the network knows where it runs. nc then gives up,
# so this starts another one.
join_small_game() {
  local deadline=$((SECONDS + 60))
  while true; do
    # shellcheck disable=SC2016 # The pod fills these in
    run_in platform sh -c 'sleep 900 2>/dev/null | nc app.small-game 7777 >/dev/null 2>&1 & echo $! >/tmp/player'
    sleep 3
    ! small_game_has_player || return 0
    [ "$SECONDS" -lt "$deadline" ] || fail "no player could connect to small-game"
    # shellcheck disable=SC2016
    run_in platform sh -c 'kill "$(cat /tmp/player)" 2>/dev/null || true'
  done
}

small_game_has_player() {
  timeout 30 kubectl -n small-game exec deployment/app -c game -- \
    grep -qsE ':1E61 [0-9A-F]+:[0-9A-F]+ 01 ' /proc/net/tcp /proc/net/tcp6
}

start_step "Start a game server"
wait_for_job flux-system game-servers "$commit"
for game in small-game other-game; do
  wait_for_job flux-system "$game" "$commit"
  wait_for_job "$game" game "$commit"
  # A new one starts once by itself, because Git doesn't say how many copies should run
  expect_stop "$game" 4m
done
flux -n small-game reconcile kustomization game
expect_copies small-game 0 "Flux started small-game, which nobody plays"
start_backup small-game stopped
finish_job small-game stopped Complete
expect_copies small-game 0 "the backup started small-game, which was stopped before"
# Authentik reads the list of games after it has started
deadline=$((SECONDS + 240))
until sees_app ola small-game && sees_app ola other-game; do
  [ "$SECONDS" -lt "$deadline" ] || fail "ola can't see both games on the homepage"
  sleep 5
done
starts_game ola small-game || fail "ola could not start small-game"
flux -n small-game reconcile kustomization game
expect_copies small-game 1 "Flux stopped small-game, which just started"
result=$(ask_authentik ola GET https://small-game.example.com/)
[[ $result == *"small-game is running"* && $result != *reload* ]] ||
  fail "the page of a running game must not load again by itself, or it keeps the game running: $result"
finish_step

start_step "Back up a game server"
# The script beside the game must not start it again when it stops with a player
join_small_game
start_backup small-game running
expect_stop small-game 2m
sleep 3
expect_copies small-game 0 "small-game started again during its backup"
finish_job small-game running Complete
kubectl -n small-game rollout status deployment/app --timeout=1m
expect_copies small-game 1 "the backup did not start small-game again"
finish_step

start_step "Play on a game server"
pod=$(kubectl -n small-game get pod -l app=small-game -o name)
join_small_game
# It forgets here what runs, and must find out again
kubectl -n game-servers rollout restart deployment/sablier
wait_for_sablier
played=$SECONDS
# The start page needs a moment to find the new one
deadline=$((SECONDS + 60))
until result=$(start_page ola other-game); do
  [ "$SECONDS" -lt "$deadline" ] || fail "ola can't open the page of other-game: $result"
  sleep 3
done
[[ $result == *"other-game can't start now"*"Another game is running"* ]] ||
  fail "the page of other-game should say that another game is running, but says: $result"
# Longer than a game stays up without players
sleep $((played + 100 - SECONDS))
[ "$(kubectl -n small-game get pod -l app=small-game -o name)" = "$pod" ] || fail "small-game stopped while someone played"
expect_copies other-game 0 "other-game started while small-game was running"
finish_step

start_step "Stop a game server"
# The nc of the player, which ends the pipe too
run_in platform sh -c 'kill "$(cat /tmp/player)"'
left=$SECONDS
expect_stop small-game 3m
[ "$((SECONDS - left))" -ge 30 ] || fail "small-game stopped $((SECONDS - left)) seconds after the player left, which is too early"
starts_game ola other-game || fail "ola could not start other-game after small-game had stopped"
# This one stops by itself too, without anyone having played
expect_stop other-game 3m
finish_step
