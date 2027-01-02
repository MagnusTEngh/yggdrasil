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
#
# run_in and opens, which some commands use, and the platform's pod are in run.sh.
# ask_authentik, opens_app, logs_in_at_app and sees_app are in login.sh, starts_game is in
# game-servers.sh, ask_mealie and logs_in_at_mealie are in mealie.sh, and people.sh makes
# the people they use.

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
  ! result=$("${refused[@]}" 2>&1) || fail "$what: this was not refused: $result"
  [[ $result =~ $expected ]] || fail "$what: refused for another reason: $result"
  echo "refused, as it should be: $what ($result)"
}

# The same for something that is closed to every app. ANY_APP stands for an app in the
# sandbox, and then for one outside it.
closed_to_apps() {
  local app arguments
  for app in whole-internet outside-sandbox; do
    arguments=("${@//ANY_APP/$app}")
    access_case "$1, here $app" "${arguments[@]:1}"
  done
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

# The same for the nightly backup of an app
backup_may() {
  local app=$1
  shift
  kubectl auth can-i "$@" --as "system:serviceaccount:$app:backup"
}

# Lets debugging agents use a role in an app's space, as the app's Flux job would
open_to_agents() {
  local app=$1 role=$2
  kubectl --as "system:serviceaccount:$app:flux" --namespace "$app" \
    create rolebinding access-case --clusterrole "$role" --group debugging-agents --dry-run=server
}

# as_admin and as_agent run kubectl as the platform admin and as a debugging
# agent. as_agent is in debugging-agent.sh.
as_admin() {
  kubectl "$@"
}

# Opens a direct connection to hello-again
forward_port() {
  local result
  # It keeps running once it is connected. timeout can't run a function itself.
  result=$(
    export -f as_admin as_agent
    export work
    timeout 10 bash -c '"$@"' bash "$@" --namespace hello-again port-forward deployment/app :9898 2>&1
  ) || true
  echo "$result"
  [[ $result == *"Forwarding from"* ]]
}

# Looks at every right in every namespace, and succeeds if one allows more than
# reading the cluster's state and logs. Secrets and ConfigMaps always count as
# more. Prints those rights.
may_do_more_than_read() {
  local namespace rights more=
  for namespace in $(kubectl get namespaces -o jsonpath='{.items[*].metadata.name}'); do
    rights=$("$@" auth can-i --list --no-headers --namespace "$namespace") || return
    # Each line ends with what is allowed, such as [get list watch]. Lines that
    # start with a space are about web addresses such as /version.
    more+=$(awk '
      # Everyone may ask Kubernetes who they are and what they may do
      /^selfsubject[a-z]+\.(authentication|authorization)\.k8s\.io / { next }
      /^(secrets|configmaps) / { print; next }
      /^[a-z0-9.-]+ .*\[(get|list|watch)( (get|list|watch))*\]$/ { next }
      /^(pods\/log)? .*\[get\]$/ { next }
      { print }
    ' <<<"$rights")
  done
  echo "${more:-only reads}"
  [ -n "$more" ]
}

# Opens a connection from an app to an address and a port. whole-internet may
# reach the most of all apps in the sandbox, and outside-sandbox the most outside it. What
# they can't reach is closed to every app.
# "platform" is a pod of the platform, which may reach everything, and "backup"
# has the service account of the nightly backup of saves-files. "restore-check" has
# the one of its weekly restore check.
connects() {
  run_in "$1" nc -zv -w 5 "$2" "$3"
}

# Asks a DNS server for an address
asks_dns() {
  run_in "$1" nslookup -type=a github.com "$2"
}

podinfo=$(sed -n 's/^image: //p' "$here/apps/hello-world/app.yaml")

# The same from the database of keeps-records, which has fewer tools
database_connects() {
  local status=0
  # shellcheck disable=SC2016 # The pod fills these in
  kubectl -n keeps-records exec database-1 -c postgres -- \
    timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' bash "$1" "$2" || status=$?
  # What the command "timeout" gives
  [ "$status" -ne 124 ] || echo "timed out"
  return "$status"
}

# Makes a pod in a space, with a label. It succeeds if the pod can connect to an
# address and a port.
pod_connects() {
  local namespace=$1 name=$2 label=$3
  kubectl -n "$namespace" apply -f - <<YAML >/dev/null || return
apiVersion: v1
kind: Pod
metadata:
  name: $name
  labels:
    $label
spec:
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: $name
      image: $podinfo
      resources:
        limits:
          cpu: 100m
          memory: 64Mi
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: [ALL]
YAML
  kubectl -n "$namespace" wait "pod/$name" --for=condition=Ready --timeout=2m >/dev/null &&
    kubectl -n "$namespace" exec "$name" -- nc -zv -w 5 "$4" "$5"
}

# The same for the database of keeps-records
pod_reaches_database() {
  pod_connects "$@" database-rw.keeps-records 5432
}

# Asks to start a Deployment with a service account, as the Flux job of an app
starts_with_account() {
  kubectl --as "system:serviceaccount:$1:flux" --namespace "$1" create --dry-run=server -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: access-case
spec:
  selector:
    matchLabels:
      app: access-case
  template:
    metadata:
      labels:
        app: access-case
    spec:
      serviceAccountName: $2
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $podinfo
          resources:
            limits:
              cpu: 100m
              memory: 64Mi
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: [ALL]
YAML
}

# Gets a page straight from an app, past the entrances. connects isn't enough here:
# after an app has connected to itself, Cilium sometimes lets the start of someone
# else's connection to it through, but no answer to what is sent over it.
gets_page() {
  local from=$1 app=$2
  run_in "$from" curl --fail --silent --show-error --max-time 5 --output /dev/null "http://app.$app/"
}

# Asks an entrance to accept a name for something in a namespace
joins_entrance() {
  local namespace=$1 entrance=$2 deadline=$((SECONDS + 60)) answer=''
  kubectl apply -f - >/dev/null <<YAML || return
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: access-case
  namespace: $namespace
spec:
  parentRefs:
    - name: $entrance
      namespace: entrances
  hostnames:
    # Both entrances cover this name
    - access-case.admin.example.com
YAML
  until [ -n "$answer" ] || [ "$SECONDS" -ge "$deadline" ]; do
    sleep 1
    answer=$(kubectl -n "$namespace" get httproute access-case \
      -o jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].reason}')
  done
  kubectl -n "$namespace" delete httproute access-case >/dev/null
  echo "${answer:-no answer from Cilium}"
  [ "$answer" = Accepted ]
}

# Opens a page at an entrance, but shows only why it failed
opens_page() {
  opens "$@" >/dev/null
}

# Pods with the service accounts of the nightly backup and the weekly restore check
# of saves-files
for account in backup restore-check; do
  kubectl -n saves-files get deployment app -o json |
    jq --arg account "$account" '{apiVersion: "v1", kind: "Pod", metadata: {name: "as-\($account)"},
      spec: (.spec.template.spec | del(.runtimeClassName, .volumes, .containers[0].volumeMounts) + {serviceAccountName: $account})}' |
    kubectl -n saves-files apply -f - >/dev/null
done
kubectl -n saves-files wait pod/as-backup pod/as-restore-check --for=condition=Ready --timeout=2m >/dev/null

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

access_case "log access to another app for an app's job" '^no($| )' \
  allowed job_may hello-again create rolebindings --namespace hello-again \
  refused job_may hello-again create rolebindings --namespace hello-world

access_case "opening more than its logs to debugging agents for an app's job" 'may only let debugging agents read its logs' \
  allowed open_to_agents hello-again debugging-agents-read-logs \
  refused open_to_agents hello-again app-job

access_case "the logs of an app that doesn't allow it, for a debugging agent" 'cannot get resource "pods/log"' \
  allowed as_agent --namespace hello-again logs deployment/app \
  refused as_agent --namespace hello-world logs deployment/app

access_case "logs outside the platform's own namespaces, for a debugging agent" 'cannot get resource "pods/log"' \
  allowed as_agent --namespace flux-system logs deployment/source-controller \
  refused as_agent --namespace sample logs deployment/sample

access_case "secrets for a debugging agent" 'cannot get resource "secrets"' \
  allowed as_admin --namespace hello-again get secret secrets \
  refused as_agent --namespace hello-again get secret secrets

access_case "a list of all secrets for a debugging agent" 'cannot list resource "secrets"' \
  allowed as_agent get deployments --all-namespaces \
  refused as_agent get secrets --all-namespaces

access_case "ConfigMaps for a debugging agent" 'cannot get resource "configmaps"' \
  allowed as_admin --namespace sample get configmap app-values \
  refused as_agent --namespace sample get configmap app-values

access_case "secret web addresses in Flux for a debugging agent" 'cannot list resource "providers"' \
  allowed as_agent get alerts.notification.toolkit.fluxcd.io --all-namespaces \
  refused as_agent get providers.notification.toolkit.fluxcd.io --all-namespaces

access_case "running commands for a debugging agent" 'cannot (get|create) resource "pods/exec"' \
  allowed as_admin --namespace hello-again exec deployment/app -- true \
  refused as_agent --namespace hello-again exec deployment/app -- true

access_case "a direct connection for a debugging agent" 'cannot (get|create) resource "pods/portforward"' \
  allowed forward_port as_admin \
  refused forward_port as_agent

access_case "a direct connection through Kubernetes for a debugging agent" 'cannot get resource "services/proxy"' \
  allowed as_admin get --raw /api/v1/namespaces/hello-again/services/app:http/proxy/ \
  refused as_agent get --raw /api/v1/namespaces/hello-again/services/app:http/proxy/

access_case "the machine's own controls for a debugging agent" 'cannot get resource "nodes/' \
  allowed as_admin get --raw "/api/v1/nodes/$MACHINE/proxy/pods" \
  refused as_agent get --raw "/api/v1/nodes/$MACHINE/proxy/pods"

access_case "changing an app for a debugging agent" 'cannot patch resource "deployments"' \
  allowed as_admin --namespace hello-again annotate deployment/app changed=yes --dry-run=server \
  refused as_agent --namespace hello-again annotate deployment/app changed=yes --dry-run=server

access_case "anything but reading for a debugging agent" '^only reads$' \
  allowed may_do_more_than_read as_admin \
  refused may_do_more_than_read as_agent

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

closed_to_apps "another app for an app" '(Connection|Operation) timed out' \
  allowed gets_page hello-again hello-again \
  refused gets_page ANY_APP hello-again

access_case "an app for anyone else, even the platform" '(Connection|Operation) timed out' \
  allowed gets_page hello-world hello-world \
  refused gets_page platform hello-world

# Its DNS server also shows statistics, which nothing else keeps an app from
closed_to_apps "the platform's own parts for an app" 'timed out' \
  allowed connects platform kube-dns.kube-system 9153 \
  refused connects ANY_APP kube-dns.kube-system 9153

access_case "network rules for the job of an app without an app file" '^no($| )' \
  allowed job_may hello-world create ciliumnetworkpolicies.cilium.io --namespace hello-world \
  refused job_may sample create ciliumnetworkpolicies.cilium.io --namespace sample

access_case "network rules in another app's space for an app file's job" '^no($| )' \
  allowed job_may hello-world create ciliumnetworkpolicies.cilium.io --namespace hello-world \
  refused job_may hello-world create ciliumnetworkpolicies.cilium.io --namespace hello-again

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

closed_to_apps "the cluster's controls for an app" 'timed out' \
  allowed connects platform kubernetes.default 443 \
  refused connects ANY_APP kubernetes.default 443

closed_to_apps "Kubernetes on the machine for an app" 'timed out' \
  allowed connects platform "$NODE" 10250 \
  refused connects ANY_APP "$NODE" 10250

closed_to_apps "Talos on the machine for an app" 'timed out' \
  allowed connects platform "$NODE" 50000 \
  refused connects ANY_APP "$NODE" 50000

# The machine that runs this script is next to the cluster, like one at home
closed_to_apps "the home network for an app" 'timed out' \
  allowed connects platform "$HOST" "$PUBLIC_REPO_PORT" \
  refused connects ANY_APP "$HOST" "$PUBLIC_REPO_PORT"

# Nothing listens there, so without the rule it would say so at once
closed_to_apps "the home network for an app that can reach the internet" 'timed out' \
  allowed connects whole-internet github.com 443 \
  refused connects ANY_APP "$HOST" 443

# If the name weren't opened, it would time out too
kubectl -n hello-again get ciliumnetworkpolicy internet -o yaml | grep -q 'matchName: home.flux-system' ||
  fail "hello-again must list the name that leads to the home network"
access_case "the home network through a name that an app lists" 'timed out' \
  allowed connects platform home.flux-system "$PUBLIC_REPO_PORT" \
  refused connects hello-again home.flux-system "$PUBLIC_REPO_PORT"

access_case "a name that an app doesn't list" 'does not resolve' \
  allowed connects hello-again github.com 443 \
  refused connects hello-again gitlab.com 443

access_case "a name that an app in the sandbox doesn't list" 'does not resolve' \
  allowed connects saves-files github.com 443 \
  refused connects saves-files gitlab.com 443

access_case "a name for an app that lists nothing" 'does not resolve' \
  allowed connects hello-again github.com 443 \
  refused connects hello-world github.com 443

# An app can also know an address without asking for its name
access_case "an address on the internet for an app that lists names" 'timed out' \
  allowed connects whole-internet 1.1.1.1 443 \
  refused connects hello-again 1.1.1.1 443

access_case "an address on the internet for an app that lists nothing" 'timed out' \
  allowed connects whole-internet 1.1.1.1 443 \
  refused connects hello-world 1.1.1.1 443

closed_to_apps "a DNS server outside the cluster, even for an app with the whole internet" 'timed out' \
  allowed asks_dns platform 1.1.1.1 \
  refused asks_dns ANY_APP 1.1.1.1

access_case "an admin tool on the shared entrance" 'error: 404' \
  allowed opens_page platform flux.admin admin \
  refused opens_page platform flux.admin shared

# Everyone's logs are behind these, and none has a login
for page in metrics logs alerts; do
  access_case "the platform admin's $page on the shared entrance" 'error: 404' \
    allowed opens_page platform "$page.admin" admin \
    refused opens_page platform "$page.admin" shared
done

closed_to_apps "everyone's logs for an app" 'timed out' \
  allowed connects platform logs.monitoring 9428 \
  refused connects ANY_APP logs.monitoring 9428

closed_to_apps "everyone's measurements for an app" 'timed out' \
  allowed connects platform metrics.monitoring 8428 \
  refused connects ANY_APP metrics.monitoring 8428

closed_to_apps "sending or silencing alerts for an app" 'timed out' \
  allowed connects platform alertmanager.monitoring 9093 \
  refused connects ANY_APP alertmanager.monitoring 9093

access_case "everyone's logs for a debugging agent" 'cannot get resource "services/proxy"' \
  allowed as_admin get --raw /api/v1/namespaces/monitoring/services/logs:http/proxy/ \
  refused as_agent get --raw /api/v1/namespaces/monitoring/services/logs:http/proxy/

access_case "the shared entrance for the admin's tools" 'NotAllowedByListeners' \
  allowed joins_entrance hello-world shared \
  refused joins_entrance flux-system shared

access_case "the shared entrance for a space that isn't an app's" 'NotAllowedByListeners' \
  allowed joins_entrance hello-world shared \
  refused joins_entrance default shared

access_case "the admin entrance for an app" 'NotAllowedByListeners' \
  allowed joins_entrance flux-system admin \
  refused joins_entrance hello-world admin

closed_to_apps "another app for an app that goes through the shared entrance" 'error: 403' \
  allowed opens_page platform hello-again shared \
  refused opens_page ANY_APP hello-again shared

closed_to_apps "an admin tool for an app that goes through the admin entrance" 'error: 403' \
  allowed opens_page platform flux.admin admin \
  refused opens_page ANY_APP flux.admin admin

access_case "a name on the entrance for an app file's job" '^no($| )' \
  allowed job_may hello-world create deployments --namespace hello-world \
  refused job_may hello-world create httproutes.gateway.networking.k8s.io --namespace hello-world

access_case "a name that isn't a backup store for a backup" 'does not resolve' \
  allowed connects backup home.flux-system "$STORE_PORT" \
  refused connects backup github.com 443

access_case "an address that isn't a backup store for a backup" 'timed out' \
  allowed connects whole-internet 1.1.1.1 443 \
  refused connects backup 1.1.1.1 443

closed_to_apps "a backup store in the home network for an app" 'timed out' \
  allowed connects backup home.flux-system "$STORE_PORT" \
  refused connects ANY_APP home.flux-system "$STORE_PORT"

access_case "stopping another app for a backup" '^no($| )' \
  allowed backup_may saves-files patch deployments/app --namespace saves-files \
  refused backup_may saves-files patch deployments/app --namespace hello-world

access_case "the app's secrets for a backup" '^no($| )' \
  allowed job_may saves-files get secrets --namespace saves-files \
  refused backup_may saves-files get secrets --namespace saves-files

access_case "a name that isn't the backup store for a restore check" 'does not resolve' \
  allowed connects restore-check home.flux-system "$STORE_PORT" \
  refused connects restore-check github.com 443

access_case "an address that isn't the backup store for a restore check" 'timed out' \
  allowed connects whole-internet 1.1.1.1 443 \
  refused connects restore-check 1.1.1.1 443

# A backup may, to stop the app
kubernetes=$(kubectl get service kubernetes -o jsonpath='{.spec.clusterIP}')
access_case "the cluster's controls for a restore check" 'timed out' \
  allowed connects backup "$kubernetes" 443 \
  refused connects restore-check "$kubernetes" 443

# --- Databases ---

closed_to_apps "another app's database for an app" 'timed out' \
  allowed connects keeps-records database-rw.keeps-records 5432 \
  refused connects ANY_APP database-rw.keeps-records 5432

access_case "an app's database for the platform" 'timed out' \
  allowed connects keeps-records database-rw.keeps-records 5432 \
  refused connects platform database-rw.keeps-records 5432

# A backup job uses the same label as the app. With the label, only the space differs.
access_case "a database for the same label in another space" 'timed out' \
  allowed pod_reaches_database keeps-records like-a-backup 'yggdrasil/uses-database: "true"' \
  refused pod_reaches_database flux-system like-a-backup 'yggdrasil/uses-database: "true"'

# Opens its way out, so that only the database itself can refuse it
kubectl apply -f - <<YAML >/dev/null
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: something-else
  namespace: keeps-records
spec:
  endpointSelector:
    matchLabels:
      yggdrasil/something-else: "true"
  egress:
    - toEndpoints:
        - matchLabels:
            cnpg.io/cluster: database
YAML
access_case "a database for something else in its app's space" 'timed out' \
  allowed pod_reaches_database keeps-records like-a-backup 'yggdrasil/uses-database: "true"' \
  refused pod_reaches_database keeps-records something-else 'yggdrasil/something-else: "true"'

access_case "the account of a database for an app" 'may not use the account of a database' \
  allowed starts_with_account keeps-records default \
  refused starts_with_account keeps-records database

# It has to reach Kubernetes itself, for its own settings
access_case "the machine for a database" 'timed out' \
  allowed database_connects "$kubernetes" 443 \
  refused database_connects "$NODE" 10250

access_case "the internet for a database" 'timed out' \
  allowed database_connects "$kubernetes" 443 \
  refused database_connects 1.1.1.1 443

access_case "another app for a database" 'timed out' \
  allowed database_connects "$kubernetes" 443 \
  refused database_connects "$(kubectl -n hello-world get service app -o jsonpath='{.spec.clusterIP}')" 80

access_case "deleting a database for an app file's job" '^no($| )' \
  allowed job_may keeps-records patch clusters.postgresql.cnpg.io --namespace keeps-records \
  refused job_may keeps-records delete clusters.postgresql.cnpg.io --namespace keeps-records

access_case "a database for the job of an app without an app file" '^no($| )' \
  allowed job_may hello-world create clusters.postgresql.cnpg.io --namespace hello-world \
  refused job_may sample create clusters.postgresql.cnpg.io --namespace sample

# --- The login ---

# kari is in the access group family, ola in friends, and nobody isn't logged in
access_case "an app without logging in" 'Authentik asks to log in$' \
  allowed opens_app kari hello-again \
  refused opens_app nobody hello-again

access_case "an app for someone in another access group" 'Authentik says no$' \
  allowed opens_app ola hello-world \
  refused opens_app kari hello-world

access_case "an app without an access group for anyone but the platform admin" 'Authentik says no$' \
  allowed opens_app akadmin without-group \
  refused opens_app kari without-group

access_case "an app with its own login without logging in" 'Authentik asks to log in$' \
  allowed logs_in_at_app kari \
  refused logs_in_at_app nobody

access_case "an app with its own login for someone in another access group" 'Authentik says no$' \
  allowed logs_in_at_app kari \
  refused logs_in_at_app ola

access_case "Mealie for someone in another access group" 'Authentik says no$' \
  allowed logs_in_at_mealie kari \
  refused logs_in_at_mealie ola

access_case "Mealie's recipes for someone who isn't logged in" 'error: 401' \
  allowed ask_mealie kari GET /recipes \
  refused ask_mealie nobody GET /recipes

closed_to_apps "Authentik for an app without its own login" 'timed out' \
  allowed connects own-login authentik-server.login 80 \
  refused connects ANY_APP authentik-server.login 80

# It gives each app its name, and its password if it has its own login
access_case "an app's other secrets for the job that opens apps" '^no($| )' \
  allowed kubectl auth can-i get secrets/login --namespace own-login --as system:serviceaccount:login:open-apps \
  refused kubectl auth can-i get secrets/secrets --namespace hello-again --as system:serviceaccount:login:open-apps

access_case "an app on the homepage of someone in another access group" 'kari sees: hello-again, ' \
  allowed sees_app kari hello-again \
  refused sees_app kari hello-world

access_case "an app without an access group on anyone's homepage" 'kari sees: hello-again, ' \
  allowed sees_app kari hello-again \
  refused sees_app kari without-group

access_case "the homepage for someone who isn't logged in" 'error: 403' \
  allowed sees_app kari hello-again \
  refused sees_app nobody hello-again

# Not curl's error, because Authentik's answer can end up in the middle of it
access_case "Authentik's settings for someone who isn't an admin" 'You do not have permission' \
  allowed ask_authentik akadmin GET /api/v3/admin/settings/ \
  refused ask_authentik kari GET /api/v3/admin/settings/

access_case "the login's logs for a debugging agent" 'cannot get resource "pods/log"' \
  allowed as_agent --namespace databases logs deployment/cloudnative-pg \
  refused as_agent --namespace login logs deployment/authentik-server

closed_to_apps "the login's database for an app" 'timed out' \
  allowed connects keeps-records database-rw.keeps-records 5432 \
  refused connects ANY_APP database-rw.login 5432

# Opens a connection from a part of Authentik, server or worker, which has no nc
login_connects() {
  kubectl -n login exec "deployment/authentik-$1" -c "$1" -- \
    python -c 'import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 5)' "$2" "$3"
}

access_case "a name that isn't Discord's for the login" 'name resolution|not known|No address' \
  allowed login_connects worker discord.com 443 \
  refused login_connects worker github.com 443

access_case "Discord for the part of the login that people reach" 'name resolution|not known|No address' \
  allowed login_connects worker discord.com 443 \
  refused login_connects server discord.com 443

# --- Game servers ---

access_case "starting a game server for someone in another access group" 'Authentik says no$' \
  allowed starts_game ola small-game \
  refused starts_game kari small-game

access_case "starting a game server without logging in" 'Authentik asks to log in$' \
  allowed starts_game ola small-game \
  refused starts_game nobody small-game

# small-game runs now, and may ask to stay up
access_case "what starts game servers for anything but a game and the start page" 'timed out' \
  allowed connects small-game sablier.game-servers 10000 \
  refused connects platform sablier.game-servers 10000

access_case "what starts game servers for the same label in another space" 'timed out' \
  allowed pod_connects small-game like-a-game 'yggdrasil/asks-sablier: "true"' sablier.game-servers 10000 \
  refused pod_connects sample like-a-game 'yggdrasil/asks-sablier: "true"' sablier.game-servers 10000

# It believes what Authentik says about who opens it
access_case "the start page past the login" 'timed out' \
  allowed login_connects server start-page.game-servers 80 \
  refused connects platform start-page.game-servers 80

# Asks Kubernetes whether what starts game servers may do something
sablier_may() {
  kubectl auth can-i "$@" --as system:serviceaccount:game-servers:sablier
}

access_case "stopping an app for what starts game servers" '^no($| )' \
  allowed sablier_may patch deployments/app --subresource scale --namespace small-game \
  refused sablier_may patch deployments/app --subresource scale --namespace hello-world

access_case "changing more than whether a game runs for what starts game servers" '^no($| )' \
  allowed sablier_may patch deployments/app --subresource scale --namespace small-game \
  refused sablier_may patch deployments/app --namespace small-game
