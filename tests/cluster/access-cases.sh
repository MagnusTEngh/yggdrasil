# shellcheck shell=bash
# Every access case: something that must be refused, paired with the same thing
# where it is allowed, so that a broken test can't pass. tests/cluster/run.sh
# runs this file once the commit being tested is installed.
#
# To add a case, add an access_case at the end of this file:
#
#   access_case "<what is refused>" '<regular expression that the refusal matches>' \
#     allowed <command that gets access> \
#     refused <command that doesn't>
#
# A command succeeds if it got access. If not, it fails and prints why.

access_case() {
  local what=$1 expected=$2 allowed=() refused=() result
  shift 2
  [ "${1:-}" = allowed ] || fail "the access case '$what' has no allowed command"
  shift
  while [ "$#" -gt 0 ] && [ "$1" != refused ]; do
    allowed+=("$1")
    shift
  done
  refused=("${@:2}")
  [ "${#allowed[@]}" -gt 0 ] && [ "${#refused[@]}" -gt 0 ] ||
    fail "the access case '$what' needs both an allowed and a refused command"

  result=$("${allowed[@]}" 2>&1) || fail "$what: the allowed case was refused: $result"
  ! result=$("${refused[@]}" 2>&1) || fail "$what: this was not refused"
  [[ $result =~ $expected ]] || fail "$what: refused for another reason: $result"
  echo "refused, as it should be: $what ($result)"
}

# --- Commands to use in a case ---

# Runs a copy of the sample's Flux job with one change
sample_job() {
  local change=$1 deadline=$((SECONDS + 120)) ready= message
  kubectl create --dry-run=client -o json -f - <<YAML |
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: access-case
  namespace: sample
spec:
  serviceAccountName: flux
  interval: 10m
  timeout: 1m
  # Removing the copy must leave the sample alone
  prune: false
  path: ./tests/cluster/sample/app
  sourceRef:
    kind: GitRepository
    name: yggdrasil
  postBuild:
    substituteStrategy: Always
    substituteFrom:
      - kind: ConfigMap
        name: app-values
YAML
    kubectl patch --local -f - --type merge -p "$change" -o json |
    kubectl apply -f - >/dev/null || return
  until [ "$ready" = True ] || [ "$ready" = False ] || [ "$SECONDS" -ge "$deadline" ]; do
    sleep 1
    ready=$(kubectl -n sample get kustomization access-case \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
  done
  message=$(kubectl -n sample get kustomization access-case \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}')
  kubectl -n sample delete kustomization access-case >/dev/null
  echo "${message:-no answer from Flux}"
  [ "$ready" = True ]
}

# Asks Kubernetes whether the Flux job of an app may do something
job_may() {
  local app=$1
  shift
  kubectl auth can-i "$@" --as "system:serviceaccount:$app:flux"
}

# --- The cases ---

access_case "a value that the app was not given" 'domain' \
  allowed sample_job '{}' \
  refused sample_job '{"spec":{"postBuild":{"substituteFrom":null}}}'

access_case "the platform's values in an app's job" 'platform-values.*not found' \
  allowed sample_job '{"spec":{"postBuild":{"substituteFrom":[{"kind":"ConfigMap","name":"app-values"}]}}}' \
  refused sample_job '{"spec":{"postBuild":{"substituteFrom":[{"kind":"Secret","name":"platform-values"}]}}}'

access_case "the admin repo in an app's job" 'cross-namespace' \
  allowed sample_job '{"spec":{"sourceRef":{"name":"yggdrasil","namespace":"sample"}}}' \
  refused sample_job '{"spec":{"sourceRef":{"name":"flux-system","namespace":"flux-system"}}}'

access_case "the platform's secrets for an app's job" '^no($| )' \
  allowed job_may sample get secrets --namespace sample \
  refused job_may sample get secrets --namespace flux-system

access_case "another app's secrets for an app's job" '^no($| )' \
  allowed job_may hello-world get secrets --namespace hello-world \
  refused job_may hello-world get secrets --namespace hello-again
