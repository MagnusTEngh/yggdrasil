#!/bin/sh
# Copies an app's files and database to the backup store, encrypted, proves that they
# can be restored, and restores them. database.sh does what needs Postgres.
#
# templates/backup.yaml runs these every night:
#   prepare   finds what is wrong before the app is stopped for nothing
#   copy      backs up, removes old backups, and tells an address that it worked
#
# templates/restore-check.yaml runs this every week:
#   check     restores the newest backup into work/ and looks for the named file
#
# scripts/restore.py runs these in the job from templates/restore.yaml:
#   list      shows all backups
#   find      says which backup BACKUP is, and how large its database was
#   restore   puts the files of that backup in files/, and its database in database/
#
# infrastructure/login/backup.yaml runs them for Authentik, which isn't made by the chart.
#
# All start in the folder that holds work/. The nightly backup and the restore also have
# files/, with the app's storage. With a database, they have database/ too, which holds
# app.dump, a copy of the database, and size, how many bytes the database itself took.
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
  if [ -e database/size ]; then
    # Written out as text, some data takes twice the room
    check_room $(($(cat database/size) / 1024 * 2)) "copy the database"
  fi
  prepare_store
}

copy() {
  # An app can have only one of them
  set --
  for folder in files database; do
    [ ! -d "$folder" ] || set -- "$@" "$folder"
  done
  # A file that can't be read is a failure too
  restic backup --host "$APP" --group-by host --retry-lock 5m "$@"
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

# Finds the backup that BACKUP names, such as "latest". Everything after this uses its
# ID, so that files and database can't come from different nights.
find_backup() {
  # restic refuses a host beside an ID
  set -- "$BACKUP"
  [ "$BACKUP" != latest ] || set -- latest --host "$APP"
  found=$(restic snapshots "$@" --retry-lock 5m --json)
  id=$(echo "$found" | sed -n 's/.*"id":"\([0-9a-f]*\)".*/\1/p')
  [ -n "$id" ] || fail "$APP has no backup yet."
}

# Prints the size of a file in the backup, or nothing if it isn't there
size_in_backup() {
  listed=$(restic ls "$id" "$1" --json)
  echo "$listed" | sed -n 's/.*"type":"file".*"size":\([0-9]*\).*/\1/p'
}

check() {
  check_store
  BACKUP=latest
  find_backup
  stats=$(restic stats "$id" --retry-lock 5m --mode restore-size --json)
  bytes=$(echo "$stats" | sed -n 's/.*"total_size":\([0-9]*\).*/\1/p')
  files=$(echo "$stats" | sed -n 's/.*"total_file_count":\([0-9]*\).*/\1/p')
  # A small file still takes up 4 kB
  needed=$((bytes / 1024 + files * 4))
  if [ -n "${TABLE:-}" ]; then
    dump=$(size_in_backup /database/app.dump)
    [ -n "$dump" ] || fail "the newest backup has no database."
    # database.sh also loads the copy into a Postgres of its own, which starts at 500 MB
    needed=$((needed + dump / 1024 * 2 + 500 * 1024))
  fi
  check_room "$needed" "restore the newest backup"
  # restic would make it a folder that only this user can open, and Postgres has another
  mkdir work/restored
  # Fails if anything in the backup is missing or damaged
  restic restore "$id" --retry-lock 5m --sparse --target work/restored
  if [ -z "${FILE:-}" ]; then
    echo "The newest backup can be restored."
    return
  fi
  # The app file doesn't say which of the app's folders the file is in
  for folder in $FOLDERS; do
    if [ -f "work/restored/files$folder/$FILE" ]; then
      echo "The newest backup can be restored, and $FILE is in it."
      return
    fi
  done
  fail "$FILE is not in the newest backup. Either the app no longer saves it, or backup.nightly.file in the app file is wrong."
}

list() {
  check_store
  restic snapshots --host "$APP" --retry-lock 5m
}

# scripts/restore.py reads the line that this prints
find() {
  check_store
  find_backup
  size=
  if [ -n "$(size_in_backup /database/size)" ]; then
    size=$(restic dump "$id" /database/size)
  fi
  echo "found backup=$id database-size=${size:-none}"
}

restore() {
  check_store
  for folder in $FOLDERS; do
    [ -z "$(ls -A "files$folder")" ] || fail "$folder is not empty. scripts/restore.py puts the app's old files aside first."
  done
  find_backup
  if [ -d database ]; then
    dump=$(size_in_backup /database/app.dump)
    [ -n "$dump" ] || fail "this backup has no database. The app got one later."
    check_room $((dump / 1024)) "fetch the database"
    restic restore "$id:/database" --retry-lock 5m --target database
  fi
  for folder in $FOLDERS; do
    listed=$(restic ls "$id" "/files$folder")
    if echo "$listed" | grep -qxF "/files$folder"; then
      restic restore "$id:/files$folder" --retry-lock 5m --sparse --target "files$folder"
    else
      echo "This backup is older than the folder $folder, which stays empty."
    fi
  done
}

# Everything on the machine shares this disk. Kubernetes starts to stop apps when it is
# 85 to 90% full, so a fifth stays free:
# https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/
check_room() {
  free=$(df -P -k work | awk 'NR == 2 { print $4 }')
  reserved=$(($(df -P -k work | awk 'NR == 2 { print $2 }') / 5))
  [ $(($1 + reserved)) -le "$free" ] ||
    fail "not enough room on the machine's disk to $2. It needs $(($1 / 1024)) MB, and $((reserved / 1024)) MB must stay free for the machine, but only $((free / 1024)) MB is free. Find out what fills the disk."
}

"$1"
