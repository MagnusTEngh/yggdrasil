#!/usr/bin/env bash
# PROTOTYPE: renders the short app files, then shows which mistakes are refused.
cd "$(dirname "$0")" || exit 1
for app in a-short/*/; do
  name=$(basename "$app")
  echo "== $name"
  helm template "$name" chart -f "$app/app.yaml" | grep -E '^(kind|# NOTE)' || exit 1
done
hello=a-short/hello-world/app.yaml
refused() {
  echo "== $1"
  shift
  if out=$(helm template x chart -f "$hello" "$@" 2>&1); then
    echo "NOT REFUSED"
  else
    grep -E '^ *- ' <<<"$out"
  fi
}
refused "no access groups" --set access=null
refused "no backup choice" --set backup=null
refused "no exact version" --set image=example/hello:latest
refused "whole internet without a reason" --set internet.all=
refused "misspelled option" --set statistic=true
refused "own Kubernetes setting" --set hostNetwork=true
refused "port below 1024" --set port=80
