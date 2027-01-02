"""The daily health check: sends one message to Discord if something in the cluster
needs attention, and ends with a sign of life. health-check.yaml runs it.

What it looks for: docs/reference/monitoring.md
"""

import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

# How the queries work: https://docs.victoriametrics.com/victoriametrics/metricsql/
# {label} in a message is a label of the measurement, and {value} its value. An app
# that is stopped on purpose, such as a game server, should have no copies running.
CHECKS = [
    # Down for 15 minutes, so that a backup, an update or a slow start doesn't count.
    # `offset` leaves out what wasn't measured yet at that time, such as a new app.
    (
        "`{namespace}/{deployment}` is down",
        """min_over_time(kube_deployment_spec_replicas[15m])
           > on(namespace, deployment) max_over_time(kube_deployment_status_replicas_available[15m])
           and on(namespace, deployment) kube_deployment_spec_replicas offset 15m""",
    ),
    (
        "`{namespace}/{statefulset}` is down",
        """min_over_time(kube_statefulset_replicas[15m])
           > on(namespace, statefulset) max_over_time(kube_statefulset_status_replicas_available[15m])
           and on(namespace, statefulset) kube_statefulset_replicas offset 15m""",
    ),
    (
        "`{namespace}/{daemonset}` is down",
        """min_over_time(kube_daemonset_status_number_unavailable[15m]) > 0
           and on(namespace, daemonset) kube_daemonset_status_number_unavailable offset 15m""",
    ),
    # The operator makes the pod of a database itself, so it is in none of the above
    (
        "The database `{namespace}/{pod}` is down",
        """max_over_time(kube_pod_status_ready{condition="true"}[15m]) == 0
           and on(uid) kube_pod_info{created_by_kind="Cluster"}
           and on(uid) kube_pod_info offset 15m""",
    ),
    (
        "`{namespace}/{container}` restarted {value:.0f} times since yesterday",
        "sum by (namespace, container) (increase(kube_pod_container_status_restarts_total[24h])) >= 3",
    ),
    # Looks every 5 minutes, so 12 times is an hour. A short peak is harmless. An app in
    # the sandbox is measured as a whole pod, against the limits of its containers together.
    (
        "`{namespace}/{container}` used over 90% of the memory it may use, for {value:.0f} hours since yesterday",
        """count_over_time((max by (namespace, container) (
             (
               max by (namespace, pod) (pod_memory_working_set_bytes)
               / sum by (namespace, pod) (kube_pod_container_resource_limits{resource="memory"})
             ) * on(namespace, pod) group_right() max by (namespace, pod, container) (kube_pod_container_info)
             and on(namespace, pod) kube_pod_runtimeclass_name_info{runtimeclass_name="gvisor"}
             or
             max by (namespace, pod, container) (container_memory_working_set_bytes)
             / max by (namespace, pod, container) (kube_pod_container_resource_limits{resource="memory"})
           ) > 0.9)[24h:5m]) / 12 >= 1""",
    ),
    (
        "The machine `{node}` used over 90% of its memory, for {value:.0f} hours since yesterday",
        """count_over_time(
             (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes > 0.9)[24h:5m]) / 12 >= 1""",
    ),
    # Not ready for 30 minutes. Flux is also briefly not ready when all goes well. What
    # never says whether it is ready has no reason either.
    (
        "Flux can't update the {kind} `{exported_namespace}/{name}`",
        """{__name__=~"flux_(instance|resource|resourceset)_info", ready!="True", reason!="", suspended!="True"}
           unless on(uid) last_over_time({__name__=~"flux_(instance|resource|resourceset)_info", ready="True"}[30m])
           and on(uid) {__name__=~"flux_(instance|resource|resourceset)_info"} offset 30m""",
    ),
    # One that was never issued counts as expired in 1970
    (
        "The certificate `{namespace}/{name}` has {days} left",
        "(certmanager_certificate_expiration_timestamp_seconds - time()) / 86400 < 14",
    ),
]

# Without these, a check would find nothing and all would seem well
NEEDED = {
    "apps": "kube_deployment_spec_replicas",
    "memory limits": "kube_pod_container_resource_limits",
    "the memory of apps": "container_memory_working_set_bytes",
    "the memory of apps in the sandbox": "pod_memory_working_set_bytes",
    "the containers of apps": "kube_pod_container_info",
    "the machine": "node_memory_MemAvailable_bytes",
    "Flux": "flux_resource_info",
    "certificates": "certmanager_certificate_expiration_timestamp_seconds",
    # For alert-rules.yaml, which would be silent without them
    "the shared entrance and the login": "probe_success",
    "the health of disks": "smartctl_device_smart_status",
}

# Renovate names the branch after the package and its version
UPGRADE = re.compile(r"renovate/(siderolabs-talos|kubernetes-kubernetes)-")
UPGRADE_MAY_WAIT = timedelta(weeks=3)

# Discord refuses longer ones: https://docs.discord.com/developers/resources/webhook
LONGEST_MESSAGE = 2000


def ask(address: str, message: dict | None = None) -> bytes:
    """Opens an address, or sends a message to it. Tries three times."""
    request = urllib.request.Request(
        address,
        data=None if message is None else json.dumps(message).encode(),
        # Discord refuses Python's own name, and asks for this form:
        # https://docs.discord.com/developers/reference#user-agent
        headers={"Content-Type": "application/json", "User-Agent": "DiscordBot (https://example.com, 1)"},
    )
    for pause in (10, 30, None):
        try:
            with urllib.request.urlopen(request, timeout=30) as answer:
                return answer.read()
        except OSError:
            if pause is None:
                raise
            time.sleep(pause)


def measure(query: str) -> list[tuple[dict, float]]:
    """Returns the labels and the value of everything that a query finds."""
    address = os.environ["MEASUREMENTS"] + "/api/v1/query?" + urllib.parse.urlencode({"query": query})
    result = json.loads(ask(address))["data"]["result"]
    return [(found["metric"], float(found["value"][1])) for found in result]


def days(number: float) -> str:
    whole = max(0, int(number))
    return f"{whole} day" if whole == 1 else f"{whole} days"


def missing_measurements() -> list[str]:
    """Waits up to ten minutes for them, because the machine may have just started."""
    for minutes_left in range(10, -1, -1):
        try:
            missing = [what for what, name in NEEDED.items() if not measure(f"count({name})")]
        except OSError:
            if not minutes_left:
                raise
        else:
            if not missing or not minutes_left:
                return missing
        time.sleep(60)


def problems_in_cluster() -> list[str]:
    problems = [f"There are no measurements of {what}" for what in missing_measurements()]
    for message, query in CHECKS:
        found = [labels | {"value": value, "days": days(value)} for labels, value in measure(query)]
        problems += sorted(message.format_map(labels) for labels in found)
    return problems


def upgrades_left_open() -> list[str]:
    pull_requests = json.loads(ask(os.environ["PULL_REQUESTS"] + "?state=open&sort=created&direction=asc&per_page=100"))
    problems = []
    for pull_request in pull_requests:
        age = datetime.now(timezone.utc) - datetime.fromisoformat(pull_request["created_at"])
        # Anyone can open one from a branch with such a name, but not as Renovate
        by_renovate = pull_request["user"]["login"] == "renovate[bot]"
        if by_renovate and UPGRADE.match(pull_request["head"]["ref"]) and age >= UPGRADE_MAY_WAIT:
            link = f"[{pull_request['title']}](<{pull_request['html_url']}>)"
            problems.append(f"{link} has been open for {days(age.days)}")
    return problems


def write_message(problems: list[str]) -> str:
    text = "**Needs attention**"
    for number, problem in enumerate(problems):
        line = f"\n- {problem}"
        # Leaves room for the last line
        if len(text) + len(line) > LONGEST_MESSAGE - 50:
            return f"{text}\n- And {len(problems) - number} more"
        text += line
    return text


def main():
    problems = []
    places = {"the measurements": problems_in_cluster, "the pull requests on GitHub": upgrades_left_open}
    for what, look in places.items():
        try:
            problems += look()
        except Exception as error:
            print(f"Could not read {what}: {error!r}", file=sys.stderr)
            problems.append(f"The health check could not read {what}")

    # Both addresses are secret, and an error can quote them. Debugging agents may
    # read what this prints.
    try:
        step = "send the message"
        if problems:
            message = {"content": write_message(problems), "allowed_mentions": {"parse": []}}
            ask(os.environ["DISCORD_URL"], message)
        # Last, so that it stays away when the message didn't arrive
        step = "send the sign of life"
        ask(os.environ["PING_URL"])
    except Exception as error:
        sys.exit(f"Could not {step}: {type(error).__name__} {getattr(error, 'code', '')}")
    print(f"Found {len(problems)} problems")


if __name__ == "__main__":
    main()
