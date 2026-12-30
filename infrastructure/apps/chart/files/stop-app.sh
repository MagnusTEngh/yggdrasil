#!/bin/sh
# Keeps the app stopped while backup.sh copies its files. templates/backup.yaml runs
# this beside it. Kubernetes stops it last, whatever happens to the backup, and
# whenever it stops, it starts the app again.
#
# Flux leaves the app stopped, because templates/app.yaml says nothing about replicas.
# The mark on the app tells a later run that a backup stopped it, if the machine
# lost power before the app could start. An app that someone else stopped has none.
set -eu

mark=yggdrasil/stopped-for-backup

look_up() {
  kubectl get deployment app --output "jsonpath={$1}"
}

start_app() {
  [ -n "$(look_up ".metadata.annotations['$mark']")" ] || return 0
  until kubectl patch deployment app --patch \
    "{\"metadata\":{\"annotations\":{\"$mark\":null}},\"spec\":{\"replicas\":1}}"; do
    sleep 2
  done
}
trap start_app EXIT
trap 'exit 0' TERM

# Waits so that Kubernetes can still stop this script
pause() {
  sleep "$1" &
  wait $!
}

if [ ! -e work/copied ]; then
  if [ "$(look_up .spec.replicas)" != 0 ]; then
    kubectl patch deployment app --patch \
      "{\"metadata\":{\"annotations\":{\"$mark\":\"true\"}},\"spec\":{\"replicas\":0}}"
  fi
  # Kubernetes keeps a pod that it stopped for using too much disk, but it has ended
  kubectl wait pod --selector "app=$APP" --for=delete --timeout=5m \
    --field-selector 'status.phase!=Failed,status.phase!=Succeeded' &
  wait $!
  # The backup starts when this file is there
  touch work/stopped
fi
until [ -e work/copied ]; do pause 1; done
start_app
while true; do pause 60; done
