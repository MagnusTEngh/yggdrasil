# shellcheck shell=bash
# How people join, log in and are removed. Only for `source`, by run.sh, after login.sh.
# It leaves behind kari in family with a password, whose number is $kari, ola in friends
# with a passkey, and per, who was removed. akadmin has a passkey afterwards.
# run.sh has in_authentik, $admin_password, and the stand-in that writes discord.log.

start_step "Give the admin a passkey"
! result=$(log_in akadmin wrong-password) || fail "akadmin could log in with a wrong password"
[[ $result == *"Invalid password"* ]] || fail "akadmin could not log in for another reason: $result"
! result=$(log_in akadmin "$admin_password") || fail "akadmin could log in without a passkey"
[[ $result == *"authenticator"* ]] || fail "akadmin could not log in for another reason: $result"
# The way in for an admin without a passkey, as in the admin repo's guide
link=$(in_authentik create_recovery_key 10 akadmin | grep -o '/recovery/use-token/.*')
forget_cookies akadmin
ask_authentik akadmin GET "$link" >/dev/null
page=$(follow_flow akadmin default-authenticator-webauthn-setup "")
got_through "$(answer_with_passkey akadmin default-authenticator-webauthn-setup create "$page")" ||
  fail "akadmin could not make a passkey"
! ask_authentik nobody GET "$link" >/dev/null 2>&1 || fail "the way in for a locked-out admin works twice"
log_in akadmin "$admin_password" || fail "akadmin could not log in with the password and the passkey"
log_in_with_passkey akadmin || fail "akadmin could not log in with only the passkey"
finish_step

start_step "Invite people"
for page in "$here"/../../infrastructure/login/join-*.yaml; do
  group=$(basename "$page" .yaml)
  diff <(sed "s/${group#join-}/family/g" "$page") "$here/../../infrastructure/login/join-family.yaml" ||
    fail "$page should differ from join-family.yaml only in the name of the group"
done
# Makes an invitation look as if it was made some hours ago
make_older() {
  in_authentik shell -c "
from datetime import timedelta
from authentik.events.models import Event
event = Event.objects.get(action='model_created', context__model__pk='${1#itoken%3D}'.replace('-', ''))
Event.objects.filter(pk=event.pk).update(created=event.created - timedelta(hours=$2))" >/dev/null
}
invitation=$(invite family)
join kari family "$invitation" fake-password-of-kari || fail "kari could not join"
[ "$(members family)" = kari ] || fail "kari should be the only one in family, but in it are: $(members family)"
[ "$(members admin)" = "" ] || fail "someone joined admin"
log_in kari fake-password-of-kari || fail "kari could not log in with the password they chose"
join ola friends "$(invite friends)" || fail "ola could not join with a passkey"
[ "$(members friends)" = ola ] || fail "ola should be the only one in friends, but in it are: $(members friends)"
log_in_with_passkey ola || fail "ola could not log in with only their passkey"

expect_no_entry() {
  local why=$1 result
  shift
  ! result=$("$@") || fail "someone could join with $why"
  [[ $result == *"${expected:-invitation}"* ]] || fail "joining with $why was refused for another reason: $result"
}
expect_no_entry "a used invitation" join mallory family "$invitation" fake-password-of-mallory
expect_no_entry "an expired invitation" join mallory family "$(invite family '-1 minute')" fake-password-of-mallory
old=$(invite family '+7 days')
make_older "$old" 49
expect_no_entry "an invitation from more than 48 hours ago" join mallory family "$old" fake-password-of-mallory
expect_no_entry "an invitation that works more than once" join mallory family "$(single_use=false invite family)" fake-password-of-mallory
expect_no_entry "an invitation for another group" join mallory family "$(invite friends)" fake-password-of-mallory
expect_no_entry "no invitation" join mallory family "" fake-password-of-mallory
# Some apps know people by their email address
email=Kari@example.com expected=already expect_no_entry "the address of someone else" \
  join mallory family "$(invite family)" fake-password-of-mallory
expected=already expect_no_entry "the username of someone else in capitals" \
  join Kari family "$(invite family)" fake-password-of-mallory
finish_step

start_step "Hear about changed access groups"
# Waits until the stand-in for Discord has got a number of messages with a text
expect_messages() {
  local count=$1 text=$2 deadline=$((SECONDS + 60))
  until [ "$(grep -cF "$text" "$output/discord.log")" = "$count" ]; do
    [ "$SECONDS" -lt "$deadline" ] ||
      fail "there should be $count messages with '$text', but these came: $(cat "$output/discord.log")"
    sleep 2
  done
}
# From the steps before this one
expect_messages 1 'Someone used an invitation: `join-family`.'
expect_messages 1 'Someone used an invitation: `join-friends`.'
kari=$(person_id kari)
as_authentik_admin POST "/api/v3/core/groups/$(group_id friends)/add_user/" "{\"pk\": $kari}"
expect_messages 1 'The access group `friends` was changed.'
as_authentik_admin POST "/api/v3/core/groups/$(group_id friends)/remove_user/" "{\"pk\": $kari}"
expect_messages 2 'The access group `friends` was changed.'
# The page of a person can change their groups too, and can't do it unnoticed
as_authentik_admin PATCH "/api/v3/core/users/$kari/" "{\"groups\": [\"$(group_id family)\"]}" >/dev/null
expect_messages 1 'A person was changed or removed by hand'
! grep -qE 'kari|ola|akadmin' "$output/discord.log" || fail "a message has the name of a person"
finish_step

start_step "Remove a person"
almost_old=$(invite friends)
make_older "$almost_old" 47
join per friends "$almost_old" fake-password-of-per || fail "per could not join"
log_in per fake-password-of-per || fail "per could not log in"
homepage per >/dev/null || fail "per could not open the homepage"
as_authentik_admin PATCH "/api/v3/core/users/$(person_id per)/" '{"is_active": false}' >/dev/null
! result=$(homepage per 2>&1) || fail "per is still logged in after being removed"
[[ $result == *"error: 403"* ]] || fail "the homepage of per was refused for another reason: $result"
! result=$(log_in per fake-password-of-per) || fail "per could log in after being removed"
[[ $result == *"Invalid password"* ]] || fail "per could not log in for another reason: $result"
finish_step
