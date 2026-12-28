# shellcheck shell=bash
# A debugging agent for the test cluster, and what the machine recorded about it.
# Only for `source`, by scripts that set $here, $work and $NODE and have fail().

# Makes the login. Call this once, before as_agent.
prepare_agent() {
  kubectl apply -f "$here/debugging-agent.yaml"
  kubectl config view --raw --minify --flatten >"$work/agent-kubeconfig"
  kubectl --kubeconfig "$work/agent-kubeconfig" config set-credentials entrance \
    --token "$(kubectl -n tailscale create token kube-apiserver-auth-proxy --duration 2h)"
  kubectl --kubeconfig "$work/agent-kubeconfig" config set-context --current --user entrance
}

# Runs kubectl as a debugging agent
as_agent() {
  kubectl --kubeconfig "$work/agent-kubeconfig" --as test-agent --as-group debugging-agents "$@"
}

# Asks for a secret as a debugging agent, which leaves a line in the record.
# Waits until Kubernetes answers, because it may just have restarted.
ask_for_secret() {
  local name=$1 answer= deadline=$((SECONDS + 180))
  until [[ $answer == *forbidden* ]]; do
    [ "$SECONDS" -lt "$deadline" ] || fail "Kubernetes did not refuse the secret $name, but said: $answer"
    sleep 1
    answer=$(as_agent get secret "$name" 2>&1) || true
  done
}

# Checks that the machine recorded a request from the agent for a secret with
# this name, and only metadata about debugging agents
check_record() {
  local name=$1
  talosctl --nodes "$NODE" --endpoints "$NODE" read /var/log/audit/kube/kube-apiserver.log >"$work/record"
  python3 - "$name" "$work/record" <<'PYTHON' || fail "the record of debugging agents is wrong."
import json
import sys

name, path = sys.argv[1:]
events = [json.loads(line) for line in open(path, encoding="utf-8")]
for event in events:
    if "debugging-agents" not in event.get("impersonatedUser", {}).get("groups", []):
        sys.exit(f"this isn't from a debugging agent: {event}")
    if event["level"] != "Metadata" or "requestObject" in event or "responseObject" in event:
        sys.exit(f"this has more than metadata: {event}")
found = [
    event
    for event in events
    if event.get("objectRef", {}).get("resource") == "secrets"
    and event["objectRef"].get("name") == name
    and event["verb"] == "get"
]
if not found:
    sys.exit(f"the request for the secret {name} isn't among the {len(events)} recorded")
print(f"{len(events)} requests recorded, among them the one for the secret {name}")
PYTHON
}
