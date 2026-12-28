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

# Opens a connection from an app to an address and a port. "platform" is a pod of
# the platform, which may reach everything.
connects() {
  local from=$1 address=$2 port=$3
  run_in "$from" nc -zv -w 5 "$address" "$port"
}

# Opens a page at an entrance, but shows only why it failed
opens_page() {
  opens "$@" >/dev/null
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

access_case "another app's space for an app's files" 'forbidden' \
  allowed sample_job '{"spec":{"targetNamespace":"sample"}}' \
  refused sample_job '{"spec":{"targetNamespace":"hello-world"}}'

access_case "another app's space for an app file's job" '^no($| )' \
  allowed job_may hello-world create deployments --namespace hello-world \
  refused job_may hello-world create deployments --namespace hello-again

# kubectl first warns that these don't belong to a namespace
access_case "rights in the whole cluster for an app file's job" '(^|[[:space:]])no($| - )' \
  allowed job_may hello-world create deployments --namespace hello-world \
  refused job_may hello-world create clusterrolebindings --namespace hello-world

access_case "another app for an app" 'timed out' \
  allowed connects hello-again app.hello-again 80 \
  refused connects hello-world app.hello-again 80

access_case "an app for anyone else, even the platform" 'timed out' \
  allowed connects hello-world app.hello-world 80 \
  refused connects platform app.hello-world 80

# Its DNS server also shows statistics, which nothing else keeps an app from
access_case "the platform's own parts for an app" 'timed out' \
  allowed connects platform kube-dns.kube-system 9153 \
  refused connects hello-world kube-dns.kube-system 9153

access_case "network rules for an app file's job" '^no($| )' \
  allowed job_may hello-world create deployments --namespace hello-world \
  refused job_may hello-world create ciliumnetworkpolicies.cilium.io --namespace hello-world

# The Flux Operator makes what is in one with rights to the whole cluster
access_case "a ResourceSet for an app file's job" '^no($| )' \
  allowed job_may hello-world create deployments --namespace hello-world \
  refused job_may hello-world create resourcesets.fluxcd.controlplane.io --namespace hello-world

access_case "a ResourceSet for the job of an app without an app file" '^no($| )' \
  allowed job_may sample create deployments --namespace sample \
  refused job_may sample create resourcesets.fluxcd.controlplane.io --namespace sample

# Flux would connect to any address for it
access_case "a source for an app file's job" '^no($| )' \
  allowed job_may hello-world create deployments --namespace hello-world \
  refused job_may hello-world create gitrepositories.source.toolkit.fluxcd.io --namespace hello-world

access_case "the cluster's controls for an app" 'timed out' \
  allowed connects platform kubernetes.default 443 \
  refused connects hello-world kubernetes.default 443

access_case "Kubernetes on the machine for an app" 'timed out' \
  allowed connects platform "$NODE" 10250 \
  refused connects hello-world "$NODE" 10250

access_case "Talos on the machine for an app" 'timed out' \
  allowed connects platform "$NODE" 50000 \
  refused connects hello-world "$NODE" 50000

# The machine that runs this script is next to the cluster, like one at home
access_case "the home network for an app" 'timed out' \
  allowed connects platform "$HOST" "$PUBLIC_REPO_PORT" \
  refused connects hello-world "$HOST" "$PUBLIC_REPO_PORT"

# Nothing listens there, so without the rule it would say so at once
access_case "the home network for an app that can reach the internet" 'timed out' \
  allowed connects hello-world github.com 443 \
  refused connects hello-world "$HOST" 443

access_case "an admin tool on the shared entrance" 'error: 404' \
  allowed opens_page platform flux.admin admin \
  refused opens_page platform flux.admin shared

access_case "an app on the admin entrance" 'reset by peer' \
  allowed opens_page platform hello-world shared \
  refused opens_page platform hello-world admin

access_case "another app for an app that goes through the shared entrance" 'error: 403' \
  allowed opens_page platform hello-again shared \
  refused opens_page hello-world hello-again shared

access_case "an admin tool for an app that goes through the admin entrance" 'error: 403' \
  allowed opens_page platform flux.admin admin \
  refused opens_page hello-world flux.admin admin

access_case "a name on the entrance for an app file's job" '^no($| )' \
  allowed job_may hello-world create deployments --namespace hello-world \
  refused job_may hello-world create httproutes.gateway.networking.k8s.io --namespace hello-world
