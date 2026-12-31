#!/bin/sh
# Copies an app's files to the backup store, encrypted, and proves that they can be
# restored. templates/backup.yaml runs the first two steps every night, and
# templates/restore-check.yaml the last one every week:
#
#   prepare   finds what is wrong before the app is stopped for nothing
#   copy      backs up, removes old backups, and tells an address that it worked
#   check     restores the newest backup into work/ and looks for the named file
#
# All start in the folder that holds work/, and for the first two also files/, with
# the app's files.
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

check_store() {
  check_folder RESTIC_REPOSITORY "${RESTIC_REPOSITORY:-}"
  check_value RESTIC_PASSWORD "${RESTIC_PASSWORD:-}"
}

prepare() {
  check_store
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

check() {
  check_store
  check_room
  # Fails if anything in the backup is missing or damaged
  restic restore latest --host "$APP" --retry-lock 5m --sparse --target work/restored
  # The app file doesn't say which of the app's folders the file is in
  for folder in $FOLDERS; do
    if [ -f "work/restored/files$folder/$FILE" ]; then
      echo "The newest backup can be restored, and $FILE is in it."
      return
    fi
  done
  fail "$FILE is not in the newest backup. Either the app no longer saves it, or backup.nightly.file in the app file is wrong."
}

# Everything on the machine shares this disk. Kubernetes starts to stop apps when it is
# 85 to 90% full, so a fifth stays free:
# https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/
check_room() {
  stats=$(restic stats latest --host "$APP" --retry-lock 5m --mode restore-size --json)
  bytes=$(echo "$stats" | sed -n 's/.*"total_size":\([0-9]*\).*/\1/p')
  files=$(echo "$stats" | sed -n 's/.*"total_file_count":\([0-9]*\).*/\1/p')
  # A small file still takes up 4 kB
  needed=$((bytes / 1024 + files * 4))
  free=$(df -P -k work | awk 'NR == 2 { print $4 }')
  reserved=$(($(df -P -k work | awk 'NR == 2 { print $2 }') / 5))
  [ $((needed + reserved)) -le "$free" ] ||
    fail "not enough room on the machine's disk to restore the newest backup. It needs $((needed / 1024)) MB, and $((reserved / 1024)) MB must stay free for the machine, but only $((free / 1024)) MB is free. Find out what fills the disk, or restore this backup on another computer."
}

"$1"
