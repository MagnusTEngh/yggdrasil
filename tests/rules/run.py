#!/usr/bin/env python3
"""Asks whether the platform's rules allow something.

Usage: nix develop -c tests/rules/run.py             the examples, without a cluster
       nix develop -c tests/rules/run.py --cluster   the examples, on the test cluster
       nix develop -c tests/rules/run.py <file>      everything in a rendered file

The rules are in infrastructure/apps/refuse-unsafe.yaml. Both ways use the same
examples.yaml, so they prove that a check and the cluster give the same answer.
Nothing is started on the cluster.
"""

import copy
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

HERE = Path(__file__).resolve().parent
APPS = HERE.parent.parent / "infrastructure" / "apps"
RULES = APPS / "refuse-unsafe.yaml"
NETWORK_RULES = APPS / "keep-apart.yaml"
NAMESPACE = "rule-examples"


def with_template(api_version: str, **spec):
    """For the kinds that describe the pods they make."""
    return api_version, lambda pod: {
        **spec,
        "template": {"metadata": {"labels": {"app": "example"}}, "spec": pod},
    }


SELECTOR = {"matchLabels": {"app": "example"}}
_, make_job = with_template("batch/v1")
# Everything that can start a container
KINDS = {
    "Pod": ("v1", lambda pod: pod),
    "ReplicationController": with_template("v1", selector={"app": "example"}),
    "Deployment": with_template("apps/v1", selector=SELECTOR),
    "ReplicaSet": with_template("apps/v1", selector=SELECTOR),
    "StatefulSet": with_template("apps/v1", selector=SELECTOR),
    "DaemonSet": with_template("apps/v1", selector=SELECTOR),
    "Job": ("batch/v1", lambda pod: make_job({**pod, "restartPolicy": "Never"})),
    "CronJob": (
        "batch/v1",
        lambda pod: {
            "schedule": "0 0 * * *",
            "jobTemplate": {"spec": make_job({**pod, "restartPolicy": "Never"})},
        },
    ),
}


# What can open an app to others
OPENINGS = {"Service": "v1", "NetworkPolicy": "networking.k8s.io/v1"}


def merge(base, change):
    """Changes only the settings that are named. None removes one."""
    if not (isinstance(base, dict) and isinstance(change, dict)):
        return change
    merged = {**base, **{name: merge(base.get(name), value) for name, value in change.items()}}
    return {name: value for name, value in merged.items() if value is not None}


def identity(item: dict) -> tuple[str, str, str]:
    metadata = item["metadata"]
    return item["kind"], metadata.get("namespace", "default"), metadata["name"]


def make_specs(safe: dict, change: dict):
    """Gives the kind, version and content of everything to try for one change."""
    for kind, api_version in OPENINGS.items():
        if kind in change:
            yield kind, api_version, change[kind]
            return
    pod = merge(copy.deepcopy(safe), change.get("pod", {}))
    pod["containers"][0] = merge(pod["containers"][0], change.get("container", {}))
    for kind, (api_version, make_spec) in KINDS.items():
        yield kind, api_version, make_spec(pod)


def make_examples() -> tuple[list[dict], dict]:
    """Gives every example as every kind, and the message expected for each.
    The message is None if the example must be allowed."""
    file = yaml.safe_load((HERE / "examples.yaml").read_text())
    items, expected = [], {}
    for example in file["examples"]:
        for answer in ("refused", "allowed"):
            change = example[answer]
            for kind, api_version, spec in make_specs(file["safe"], change):
                item = {
                    "apiVersion": api_version,
                    "kind": kind,
                    "metadata": {
                        "name": f"{example['name']}-{answer}-{kind.lower()}",
                        "namespace": change.get("namespace", NAMESPACE),
                        "annotations": change.get("annotations", {}),
                    },
                    "spec": spec,
                }
                items.append(item)
                expected[identity(item)] = example["because"] if answer == "refused" else None
    return items, expected


def exempt_namespaces() -> list[str]:
    """The platform parts that the rules leave alone, which both files list."""
    selectors = [yaml.safe_load(NETWORK_RULES.read_text())["spec"]["endpointSelector"]]
    for rule in yaml.safe_load_all(RULES.read_text()):
        if rule["kind"] == "ValidatingAdmissionPolicyBinding":
            selectors.append(rule["spec"]["matchResources"]["namespaceSelector"])
    exempt, *others = (selector["matchExpressions"][0]["values"] for selector in selectors)
    if any(other != exempt for other in others):
        sys.exit(f"error: {RULES.name} and {NETWORK_RULES.name} must leave the same platform parts alone.")
    return exempt


def covered_kinds(policy: dict) -> set[str]:
    """The kinds that a policy is about, which it lists by their plural name."""
    rules = policy["spec"]["matchConstraints"]["resourceRules"]
    listed = {name for rule in rules for name in rule["resources"]}
    kinds = {*KINDS, *OPENINGS}
    return {kind for kind in kinds if re.sub("y$", "ie", kind.lower()) + "s" in listed}


def ask_kyverno(items: list[dict]) -> dict:
    """Gives the message for each item that is refused, and None for the others."""
    exempt = exempt_namespaces()
    answers = {}
    for policy in yaml.safe_load_all(RULES.read_text()):
        if policy["kind"] != "ValidatingAdmissionPolicy":
            continue
        # kyverno fails on the kinds that a policy isn't about
        kinds = covered_kinds(policy)
        covered = [item for item in items if item["kind"] in kinds]
        if not covered:
            continue
        results = run_kyverno(covered, policy["metadata"]["name"])
        for where in map(identity, covered):
            # kyverno leaves out the exempt namespaces, but must not skip anything else
            result, message = results.get(where, ("pass" if where[1] in exempt else "no answer", None))
            if result not in ("pass", "fail"):
                sys.exit(f"error: kyverno could not judge {' '.join(where)}: {result} {message or ''}")
            answers[where] = message if result == "fail" else None
    return answers


def run_kyverno(items: list[dict], policy: str) -> dict:
    # Every namespace gets this label from Kubernetes
    namespaces = [
        {"name": name, "labels": {"kubernetes.io/metadata.name": name}}
        for name in sorted({identity(item)[1] for item in items})
    ]
    values = {
        "apiVersion": "cli.kyverno.io/v1alpha1",
        "kind": "Values",
        "metadata": {"name": "values"},
        "namespaceSelector": namespaces,
    }
    with tempfile.TemporaryDirectory() as folder:
        policy_file, items_file, values_file = (Path(folder) / f"{name}.yaml" for name in ("policy", "items", "values"))
        # The policy with its binding
        rules = yaml.safe_load_all(RULES.read_text())
        policy_file.write_text(yaml.safe_dump_all(rule for rule in rules if rule["metadata"]["name"] == policy))
        items_file.write_text(yaml.safe_dump_all(items))
        values_file.write_text(yaml.safe_dump(values))
        result = subprocess.run(
            ["kyverno", "apply", policy_file, "--resource", items_file, "--values-file", values_file]
            + ["--policy-report", "--output-format", "json"],
            capture_output=True,
            text=True,
        )
    try:
        results = json.loads(result.stdout)["results"]
    except (ValueError, KeyError):
        sys.exit(f"error: kyverno gave no answers.\n{result.stdout}{result.stderr}")
    answers = {}
    for item in results:
        resource = item["resources"][0]
        where = resource["kind"], resource["namespace"], resource["name"]
        answers[where] = item["result"], item.get("message")
    return answers


def ask_cluster(items: list[dict]) -> dict:
    """The same, from the cluster that kubectl is connected to."""
    result = subprocess.run(
        ["kubectl", "create", "--dry-run=server", "--output=name", "--filename=-"],
        input=yaml.safe_dump_all(items),
        capture_output=True,
        text=True,
    )
    allowed = {line.split("/")[-1] for line in result.stdout.splitlines()}
    refused = {}
    for error in re.split(r"^(?=Error)", result.stderr, flags=re.MULTILINE):
        if name := re.search(r'"([a-z0-9-]+)" is (?:forbidden|invalid)', error):
            refused[name[1]] = error.strip()
        elif error.strip():
            print(error.strip(), file=sys.stderr)
    answers = {}
    for where in map(identity, items):
        if where[2] in refused:
            answers[where] = refused[where[2]]
        elif where[2] in allowed:
            answers[where] = None
    return answers


def check_examples(answers: dict, expected: dict) -> int:
    wrong = 0
    for where, because in expected.items():
        if where not in answers:
            problem = "got no answer"
        elif because is None and answers[where] is not None:
            problem = f"should be allowed, but was refused: {answers[where]}"
        elif because is not None and answers[where] is None:
            problem = "should be refused, but was allowed"
        elif because is not None and because not in answers[where]:
            problem = f"was refused for another reason: {answers[where]}"
        else:
            continue
        wrong += 1
        print(f"{where[2]} {problem}")
    print(f"{len(expected) - wrong} of {len(expected)} examples were judged as expected.")
    return 1 if wrong else 0


def check_file(path: Path) -> int:
    documents = yaml.safe_load_all(path.read_text())
    items = [item for item in documents if item and item["kind"] in {*KINDS, *OPENINGS}]
    refused = {where: message for where, message in ask_kyverno(items).items() if message}
    for (kind, namespace, name), message in refused.items():
        print(f"{kind} {name} in {namespace} would be refused: {message}")
    print(f"{len(items) - len(refused)} of {len(items)} are allowed by the platform's rules.")
    return 1 if refused or not items else 0


def main() -> int:
    if sys.argv[1:] in ([], ["--cluster"]):
        items, expected = make_examples()
        return check_examples((ask_cluster if sys.argv[1:] else ask_kyverno)(items), expected)
    return check_file(Path(sys.argv[1]))


if __name__ == "__main__":
    sys.exit(main())
