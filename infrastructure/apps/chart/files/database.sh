#!/bin/sh
# Does what backup.sh can't, because it needs Postgres. The steps run in the same pods,
# with the same folders:
#
#   prepare   waits for the app's database and writes down its size, while the app runs
#   dump      copies the database once the app has stopped
#   check     loads the copy that was restored into a Postgres that exists only for this,
#             and looks for the table that the app file names
#   load      puts the copy in the app's own database, which must be empty
#
# Except in "check", the PG values lead to the app's database, as its own user.
# https://www.postgresql.org/docs/current/libpq-envars.html
set -eu

fail() {
  echo "error: $*" >&2
  exit 1
}

# Runs one question and prints only the answer
ask() {
  psql --no-psqlrc --quiet --tuples-only --no-align --set ON_ERROR_STOP=1 "$@"
}

prepare() {
  # After a power cut, it can start later than this
  tries=60
  until pg_isready --quiet; do
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || fail "the app's database doesn't answer."
    sleep 5
  done
  ask --command 'select pg_database_size(current_database())' >database/size
}

dump() {
  # Uncompressed, so that restic stores only what changed. It compresses by itself.
  # "exec", so that Kubernetes can stop it.
  exec pg_dump --format=custom --compress=0 --file=database/app.dump
}

# Everything in the copy belongs to whoever loads it. Comments on extensions are left
# out, because only the owner of an extension may write one, and the platform admin
# can have added it.
load_copy() {
  pg_restore --list "$1" >work/contents
  sed '/ COMMENT - EXTENSION /d' work/contents >work/without-comments
  pg_restore --dbname="$PGDATABASE" --use-list=work/without-comments \
    --no-owner --no-privileges --exit-on-error --single-transaction "$1"
}

load() {
  # What an extension brings doesn't count
  used=$(ask --command "select count(*) from pg_class
    where relnamespace not in (select oid from pg_namespace where nspname ~ '^pg_' or nspname = 'information_schema')
    and not exists (select from pg_depend where classid = 'pg_class'::regclass and objid = pg_class.oid and deptype = 'e')")
  [ "$used" = 0 ] || fail "the database is not empty. scripts/restore.py puts the app's old database aside first."
  load_copy database/app.dump
  # Or Postgres would answer slowly at first
  ask --command analyze
  echo "The database is restored."
}

check() {
  # Reachable only from this container
  export PGHOST="$PWD/work" PGUSER=postgres PGDATABASE=postgres
  initdb --pgdata=work/postgres --username=postgres --auth=trust --encoding=UTF8 --locale=C >/dev/null
  # Nothing here has to survive a power cut
  pg_ctl --pgdata=work/postgres --wait --silent --log=work/postgres.log start --options="\
    -c listen_addresses='' -c unix_socket_directories=$PGHOST -c shared_buffers=64MB \
    -c fsync=off -c wal_level=minimal -c max_wal_senders=0 -c max_wal_size=256MB" ||
    fail "Postgres didn't start: $(cat work/postgres.log)"
  load_copy work/restored/database/app.dump
  case $TABLE in
    *.*) schema=${TABLE%%.*} table=${TABLE#*.} ;;
    *) schema=public table=$TABLE ;;
  esac
  # psql fills in names only in what it reads, not in --command
  exists=$(echo "select to_regclass(format('%I.%I', :'schema', :'table')) is not null" |
    ask --set schema="$schema" --set table="$table")
  [ "$exists" = t ] ||
    fail "the database in the newest backup has no table $TABLE. Either the app no longer uses it, or backup.nightly.table in the app file is wrong."
  filled=$(echo 'select exists (select from :"schema".:"table")' |
    ask --set schema="$schema" --set table="$table")
  [ "$filled" = t ] || fail "the table $TABLE in the newest backup has no rows."
  echo "The database in the newest backup loads, and $TABLE has rows."
}

"$1"
