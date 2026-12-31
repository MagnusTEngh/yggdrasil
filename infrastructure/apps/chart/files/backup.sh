#!/bin/sh
# Copies an app's files to the backup store, encrypted. templates/backup.yaml runs
# this in two steps, and so does infrastructure/login/backup.yaml:
#
#   prepare   finds what is wrong before the app is stopped for nothing
#   copy      backs up, removes old backups, and tells an address that it worked
#
# Both start in the folder that holds files/, with the app's files, and work/.
# The RESTIC_, SECOND_ and PING_ values come from the app's secret "backup", which
# docs/how-to/set-up-an-app-backup.md describes. tests/backup/test_backup.py tests it all.
# https://restic.readthedocs.io/en/stable/075_scripting.html
set -eu

fail() {
  echo "error: $*" >&2
  exit 1
}

# Runs restic so that it can clean up after itself when the job is stopped. The
# shell would otherwise wait for it to finish, and be killed together with it.
restic() {
  command restic "$@" &
  child=$!
  wait "$child"
}
trap 'kill "$child" 2>/dev/null; wait "$child"; exit 143' TERM
child=

# From here on, everything is about the second copy, which has its own password
use_second_store() {
  export RESTIC_FROM_REPOSITORY="$RESTIC_REPOSITORY" RESTIC_FROM_PASSWORD="$RESTIC_PASSWORD"
  export RESTIC_REPOSITORY="$SECOND_REPOSITORY" RESTIC_PASSWORD="$SECOND_PASSWORD"
}

check_value() {
  [ -n "$2" ] || fail "$1 is missing. Add it to the app's secret \"backup\" in the admin repo."
}

check_folder() {
  check_value "$1" "$2"
  case $2 in
    */"$APP" | */"$APP"/) ;;
    *) fail "$1 must end with /$APP, because every app instance has a folder of its own." ;;
  esac
}

# Removes the locks that a stopped job left behind, and makes the app's folder in the
# store the first time
prepare_store() {
  status=0
  restic unlock || status=$?
  case $status in
    0) ;;
    # Only this means that there is nothing yet
    10) restic init "$@" ;;
    *) exit "$status" ;;
  esac
}

# Grouped by app, or a folder that the app no longer has would keep its old backups
remove_old() {
  restic forget --host "$APP" --group-by host --retry-lock 5m --prune \
    --keep-within-daily 7d --keep-within-weekly 1m --keep-within-monthly 6m
}

prepare() {
  check_folder RESTIC_REPOSITORY "${RESTIC_REPOSITORY:-}"
  check_value RESTIC_PASSWORD "${RESTIC_PASSWORD:-}"
  if [ -n "${SECOND_COPY:-}" ]; then
    check_folder SECOND_REPOSITORY "${SECOND_REPOSITORY:-}"
    check_value SECOND_PASSWORD "${SECOND_PASSWORD:-}"
  fi
  prepare_store
}

copy() {
  # A file that can't be read is a failure too
  restic backup --host "$APP" --group-by host --retry-lock 5m files
  # stop-app.sh waits for this to start the app again
  touch work/copied
  remove_old
  if [ -n "${SECOND_COPY:-}" ]; then
    # Not in the first step, because the first backup is worth having without this
    use_second_store
    # The same pieces in both, or the second one would store everything twice
    prepare_store --copy-chunker-params
    restic copy --host "$APP" --retry-lock 5m
    remove_old
  fi
  ping
}

# Not a failure if it doesn't work, because then the app would be stopped again for
# nothing. Whoever waits for the ping notices.
ping() {
  [ -n "${PING_URL:-}" ] || return 0
  for _ in 1 2 3; do
    ! wget -q -T 20 -O /dev/null "$PING_URL" || return 0
    sleep 5
  done
  echo "The backup worked, but the ping didn't."
}

"$1"
