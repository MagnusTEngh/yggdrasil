#!/bin/sh
# Stops the app while its files and database are copied. templates/backup.yaml runs this in
# two steps:
#
#   start          starts the app if an earlier backup left it stopped, because the
#                  machine lost power. It comes first, so it works without the store
#   keep-stopped   stops the app until everything is copied. Kubernetes stops this
#                  one last, whatever happens to the backup, and whenever it stops, it
#                  starts the app again
#
# Flux leaves the app stopped, because templates/app.yaml says nothing about replicas.
# The mark on the app says that a backup stopped it. An app that someone else stopped
# has none, and stays stopped.
set -eu

mark=yggdrasil/stopped-for-backup

# Repeats until Kubernetes answers. No answer must not look like an app without a mark.
look_up() {
  until kubectl get deployment app --output "jsonpath={$1}"; do sleep 2; done
}

# Changes the mark and the number of copies together
change_app() {
  until kubectl patch deployment app --patch \
    "{\"metadata\":{\"annotations\":{\"$mark\":$1}},\"spec\":{\"replicas\":$2}}"; do
    sleep 2
  done
}

start() {
  [ -z "$(look_up ".metadata.annotations['$mark']")" ] || change_app null 1
}

# Waits so that Kubernetes can still stop this script
pause() {
  sleep "$1" &
  wait $!
}

keep_stopped() {
  trap start EXIT
  trap 'exit 0' TERM
  if [ ! -e work/copied ]; then
    [ "$(look_up .spec.replicas)" = 0 ] || change_app '"true"' 0
    # Kubernetes keeps a pod that it stopped for using too much disk, but it has ended
    kubectl wait pod --selector "app=$APP" --for=delete --timeout=5m \
      --field-selector 'status.phase!=Failed,status.phase!=Succeeded' &
    wait $!
    # The backup starts when this file is there
    touch work/stopped
  fi
  until [ -e work/copied ]; do pause 1; done
  start
  while true; do pause 60; done
}

case $1 in
  start) start ;;
  keep-stopped) keep_stopped ;;
esac
