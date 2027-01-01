#!/usr/bin/env python3
"""Says in plain words what a change would do to the cluster.

    nix develop -c scripts/summary.py [<commit to compare with>]

See docs/reference/summary.md.
"""

import os
import re
import subprocess
import sys
import tempfile
from collections.abc import Iterable
from pathlib import Path
from typing import NamedTuple

import yaml

REPO = Path(__file__).resolve().parent.parent
RENDERED = "tests/render/output/rendered.yaml"

# What an app gets for each option that its file leaves out
DEFAULTS = {
    "agentsMayReadLogs": "Debugging agents can't read its logs",
    "database": "None",
    "internet": "Closed",
    "login": "Authentik's login page is in front of the app",
    "outsideSandbox": "Runs in the sandbox",
    "secrets": "None",
    "settings": "None",
    "sharedMemory": "All its memory is reserved",
    "storage": "Nothing is saved",
    "user": "Runs as user 10001",
}


def plain(text: object) -> str:
    """Text from a file, so that it can't add links, columns or anything else to the page."""
    return re.sub(r"([\\`*_{}\[\]<>|~#&@!])", r"\\\1", " ".join(str(text).split()))


def code(text: object) -> str:
    return "`" + re.sub(r"[`|\s]+", " ", str(text)) + "`"


# --- Apps ---


def read_apps(repo: Path) -> dict[str, dict]:
    """Every app file, without options that have no value, because those get the default too."""
    apps = {path.parent.name: yaml.safe_load(path.read_text()) for path in repo.glob("apps/*/app.yaml")}
    return {name: {key: value for key, value in app.items() if value is not None} for name, app in apps.items()}


def not_built(repo: Path) -> list[str]:
    """The options that the rules for app files refuse for now."""
    rules = repo / "infrastructure/apps/chart/templates/_problems.tpl"
    found = re.search(r"\$notBuilt := list (.*)", rules.read_text()) if rules.is_file() else None
    return re.findall(r'"(\w+)"', found[1]) if found else []


def describe(option: str, app: dict) -> str:
    """What an app gets. Text that people write freely is left out, because it could hold a secret."""
    if option not in app:
        return f"{DEFAULTS[option]} (default)" if option in DEFAULTS else "Not set"
    value = app[option]
    if option in ("owner", "image", "port", "memory", "cpu"):
        return plain(value)
    if option == "user":
        return f"Runs as user {plain(value)}"
    if option == "agentsMayReadLogs" and value:
        return "Debugging agents can read its logs"
    if option == "sharedMemory" and value:
        return "Its memory is shared, and only 16 MB is reserved"
    if option in ("agentsMayReadLogs", "sharedMemory"):
        return DEFAULTS[option]
    if option == "outsideSandbox":
        return "Runs outside the sandbox, with a reason"
    if option == "database":
        if value == "outside":
            return "A Postgres outside the cluster"
        return plain(f"Postgres {value['postgres']} with {value['memory']} memory and {value['storage']} storage")
    if option == "internet" and isinstance(value, dict):
        return "The whole internet, with a reason"
    if option == "storage":
        return plain(", ".join(f"{folder}: {size}" for folder, size in value.items()))
    if option == "backup" and "none" in value:
        return "No backup, with a reason"
    if option == "backup" and "nightly" in value:
        second = ", with a second copy" if value.get("secondCopy") else ""
        stays = "the app stays up, with a reason" if value.get("staysUp") else "the app stops meanwhile"
        return f"Every night{second}, and {stays}"
    if option == "login" and value == "built-in":
        return "The app has its own login with Authentik"
    if option == "access" and not value:
        return "Only the platform admin"
    if option == "settings":
        return plain(", ".join(sorted(value)))
    if option in ("access", "internet", "secrets"):
        return plain(", ".join(value))
    return "Set, see the app file"


def describe_change(option: str, old: dict, new: dict) -> str:
    before, after = describe(option, old), describe(option, new)
    if option == "settings":
        both = old.get(option, {}).keys() & new.get(option, {}).keys()
        changed = sorted(name for name in both if old[option][name] != new[option][name])
        if changed:
            verb = "has another value" if len(changed) == 1 else "have other values"
            values = f"{plain(', '.join(changed))} {verb}"
            after = values if before == after else f"{after}. {values}"
    elif before == after:
        after = "Changed, see the app file"
    return f"| {code(option)} | {before} | {after} |"


def app_section(name: str, old: dict | None, new: dict | None) -> list[str]:
    if new is None:
        return [f"### Removed app {code(name)}", "", "The app stops.", ""]
    options = [*new, *(option for option in DEFAULTS if option not in new)]
    if old is None:
        rows = [f"| {code(option)} | {describe(option, new)} |" for option in options]
        return [f"### New app {code(name)}", "", "| Option | What it gets |", "| --- | --- |", *rows, ""]
    options += [option for option in old if option not in options]
    rows = [describe_change(option, old, new) for option in options if old.get(option) != new.get(option)]
    return [f"### Changed app {code(name)}", "", "| Option | Before | After |", "| --- | --- | --- |", *rows, ""]


# --- What Flux would install ---

# Who installed a file is in its labels. Each installer has its own way to say
# that a file must stay in the cluster when it is removed from Git:
# https://fluxcd.io/flux/components/kustomize/kustomizations/#controlling-the-apply-behavior-of-resources
# https://helm.sh/docs/howto/charts_tips_and_tricks/#tell-helm-not-to-uninstall-a-resource
# https://fluxoperator.dev/docs/crd/resourceset/
INSTALLERS = {
    "helm.toolkit.fluxcd.io": ("HelmRelease", "helm.sh/resource-policy", "keep"),
    "resourceset.fluxcd.controlplane.io": ("ResourceSet", "fluxcd.controlplane.io/prune", "disabled"),
    "kustomize.toolkit.fluxcd.io": ("Kustomization", "kustomize.toolkit.fluxcd.io/prune", "disabled"),
}
# The label on what find-apps.yaml makes for each app
GENERATED = "source.extensions.fluxcd.io/generator"
# These say nothing about what runs, but change with every version of a chart
NOISE = re.compile(
    r"(helm\.sh/chart|chart|(.*/)?version|checksum/.*"
    r"|(helm\.toolkit|kustomize\.toolkit|resourceset)\.fluxcd\.(io|controlplane\.io)/name(space)?)"
)


class Rendered:
    """What Flux would install from one copy of this repo on the real cluster."""

    def __init__(self, repo: Path):
        loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
        items = [item for item in yaml.load_all((repo / RENDERED).read_text(), loader) if item]
        self.all = {identity(item): item for item in items}
        self.apps = {path.parent.name for path in repo.glob("apps/*/app.yaml")}
        self.test_apps = {path.parent.name for path in repo.glob("tests/cluster/apps/*/app.yaml")} - self.apps
        # The fake admin repo, the sample and the test apps are only on the test cluster
        self.items = {where: item for where, item in self.all.items() if self.part(item)}

    def installer(self, item: dict) -> tuple[dict | None, bool]:
        """What installed a file, and whether the file is marked to stay when it is removed."""
        metadata = item["metadata"]
        labels, annotations = metadata.get("labels") or {}, metadata.get("annotations") or {}
        for domain, (kind, annotation, value) in INSTALLERS.items():
            if f"{domain}/name" in labels:
                where = kind, labels.get(f"{domain}/namespace", ""), labels[f"{domain}/name"]
                found = next((item for key, item in self.all.items() if key[1:] == where), None)
                return found, str(annotations.get(annotation, "")).lower() == value
        return None, False

    def part(self, item: dict) -> tuple[str, str] | None:
        """The app or platform part that a file belongs to, or None if the real cluster doesn't get it."""
        metadata = item["metadata"]
        space = metadata["name"] if item["kind"] == "Namespace" else metadata.get("namespace")
        # Only tells Flux where the app file is
        if space in self.test_apps or item["kind"] == "ExternalArtifact":
            return None
        if space in self.apps:
            return "App", space
        installer, _ = self.installer(item)
        if installer is None or identity(installer) == identity(item):
            return None
        if installer["kind"] == "Kustomization":
            path = Path(installer["spec"].get("path", "").lstrip("/")).parts
            if path[:1] == ("infrastructure",) and len(path) > 1:
                return "Platform part", path[1]
        return self.part(installer)

    def stays(self, item: dict, after: "Rendered") -> bool:
        """Whether a file that is gone from Git stays in the cluster."""
        if not self.space_stays(item, after):
            return False
        if GENERATED in (item["metadata"].get("labels") or {}):
            finders = [other for other in after.all.values() if other["kind"] == "ArtifactGenerator"]
            return all(finder["spec"].get("managedNamespaces", {}).get("prune") is False for finder in finders)
        installer, marked = self.installer(item)
        if marked:
            return True
        # Flux removes files by the newest settings of the job
        job = after.all.get(identity(installer), installer) if installer else None
        if job and job["kind"] == "Kustomization" and not job["spec"].get("prune"):
            return True
        # Flux leaves alone what a chart installed as long as the chart itself stays
        gone = installer is not None and identity(installer) not in after.all
        return gone and self.stays(installer, after)

    def taken_over(self, item: dict, after: "Rendered") -> bool:
        """Whether something else installs a file now. What installed it before can still delete it."""
        installer, _ = self.installer(item)
        now, _ = after.installer(after.all[identity(item)])
        # The Flux jobs that the fake admin repo makes say nothing about the real one
        return bool(installer and now and self.part(installer)) and identity(installer) != identity(now)

    def would_delete(self, item: dict, after: "Rendered") -> bool:
        gone = identity(item) not in after.all or self.taken_over(item, after)
        return gone and not self.stays(item, after)

    def space_stays(self, item: dict, after: "Rendered") -> bool:
        where = "", "Namespace", "", item["metadata"].get("namespace", "")
        return where not in self.all or where in after.all or self.stays(self.all[where], after)


def identity(item: dict) -> tuple[str, str, str, str]:
    metadata = item["metadata"]
    group = item["apiVersion"].rpartition("/")[0]
    return group, item["kind"], metadata.get("namespace", ""), metadata["name"]


def label(item: dict) -> str:
    _, kind, space, name = identity(item)
    return f"{plain(kind)} {code(f'{space}/{name}' if space else name)}"


# A value is shown only under these names, where it can't be a secret
SHOWN = {"cpu", "ephemeral-storage", "image", "memory", "replicas", "size", "storage", "version"}
HIDDEN = {"annotations", "args", "command", "data", "env", "labels", "stringData", "values"}
MOST_FIELDS = 8
QUANTITY = r"([+-]?[0-9.]+(?:[eE][+-]?[0-9]+)?)([a-zA-Z]{0,2})"


def named(value: list) -> dict:
    names = [item.get("name") if isinstance(item, dict) else None for item in value]
    unique = all(isinstance(name, str) for name in names) and len(set(names)) == len(names)
    return dict(zip(names if unique else map(str, range(len(value))), value))


def differences(old: object, new: object, path: tuple[str, ...] = ()):
    """Gives the path and both values of every setting that differs."""
    if isinstance(old, list) and isinstance(new, list):
        old, new = named(old), named(new)
        if list(old) != list(new) and old.keys() == new.keys():
            yield path, old, new
    if path == ("metadata",):
        old, new = ({"labels": {}, "annotations": {}} | {k: v for k, v in x.items() if v} for x in (old, new))
    if isinstance(old, dict) and isinstance(new, dict):
        for name in dict.fromkeys([*old, *new]):
            if not (path[-1:] in (("labels",), ("annotations",)) and NOISE.fullmatch(str(name))):
                yield from differences(old.get(name), new.get(name), (*path, str(name)))
    elif old != new:
        yield path, old, new


def changed_fields(old: dict, new: dict) -> list[str]:
    if old["kind"] == "Secret":
        # Some charts make a new password each time they are rendered
        names = [{*(item.get("data") or {}), *(item.get("stringData") or {})} for item in (old, new)]
        return ["which secrets it holds"] if names[0] != names[1] else []
    fields = []
    for path, before, after in differences(old, new):
        # tests/render/run.sh writes the list of apps here
        if old["kind"] == "ResourceSet" and path[:2] == ("spec", "inputs"):
            continue
        field = code(".".join(path))
        shown = path[-1] in SHOWN and not HIDDEN.intersection(path)
        if shown and all(may_show(path[-1], value) for value in (before, after)):
            texts = ["nothing" if value is None else plain(value) for value in (before, after)]
            field += f" from {texts[0]} to {texts[1]}"
        fields.append(field)
    return fields


def may_show(name: str, value: object) -> bool:
    """Whether a value looks like what its name says, and not like something that holds a password."""
    if value is None:
        return True
    pattern = {
        "image": r"[\w.-]+(:\d+)?(/[\w.-]+)*(:[\w.-]+)?(@sha256:[0-9a-f]{64})?",
        "version": r"v?\d+(\.\d+)*([-+][\w.+-]{1,20})?",
    }.get(name, QUANTITY)
    return isinstance(value, (str, int, float)) and re.fullmatch(pattern, str(value)) is not None


def file_changes(before: Rendered, after: Rendered) -> dict[tuple[str, str], list[str]]:
    """One line for each file that differs, for each app or platform part."""
    lines = {}
    for where in sorted(before.items.keys() | after.items.keys()):
        old, new = before.items.get(where), after.items.get(where)
        if old is None:
            line = f"- **Added:** {label(new)}"
        elif new is None:
            stays = ", but it stays in the cluster" if before.stays(old, after) else ""
            line = f"- **Removed:** {label(old)}{stays}"
        elif fields := changed_fields(old, new):
            more = f" and {len(fields) - MOST_FIELDS} more" if len(fields) > MOST_FIELDS else ""
            line = f"- **Changed:** {label(new)}: {', '.join(fields[:MOST_FIELDS])}{more}"
        else:
            continue
        part = after.part(new) if new else before.part(old)
        lines.setdefault(part, []).append(line)
    return lines


# --- Storage ---


class Claim(NamedTuple):
    """One volume that an app or platform part asks for."""

    size: float
    item: dict  # the file that asks for it


def claims(rendered: Rendered) -> dict[tuple[str, str], Claim]:
    """Every volume, by its space and name."""
    found = {}
    for item in rendered.items.values():
        space, name, spec = item["metadata"].get("namespace", ""), item["metadata"]["name"], item.get("spec") or {}
        if item["kind"] == "PersistentVolumeClaim":
            found[space, name] = Claim(claim_size(spec), item)
        if is_database(item):
            for number in range(1, copies(item) + 1):
                found[space, f"{name}-{number}"] = Claim(quantity(spec["storage"]["size"]), item)
        for template in spec.get("volumeClaimTemplates") or [] if item["kind"] == "StatefulSet" else []:
            for number in range(copies(item)):
                found[space, f"{template['metadata']['name']}-{name}-{number}"] = Claim(
                    claim_size(template["spec"]), item
                )
    return found


def is_database(item: dict) -> bool:
    """Whether the operator in infrastructure/databases/ makes the pods and volumes for this file."""
    return identity(item)[:2] == ("postgresql.cnpg.io", "Cluster")


def claim_size(spec: dict) -> float:
    return quantity(spec["resources"]["requests"]["storage"])


def claim_deleted(where: tuple[str, str], claim: Claim, before: Rendered, after: Rendered) -> bool:
    if claim.item["kind"] != "StatefulSet" or not before.space_stays(claim.item, after):
        return before.would_delete(claim.item, after)
    # https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/#persistentvolumeclaim-retention
    gone = before.would_delete(claim.item, after)
    if not gone and where in claims(after):
        return False
    item = claim.item if gone else after.items.get(identity(claim.item), claim.item)
    policy = item["spec"].get("persistentVolumeClaimRetentionPolicy", {})
    return policy.get("whenDeleted" if gone else "whenScaled", "Retain") != "Retain"


def storage_section(before: Rendered, after: Rendered) -> tuple[list[str], list[str]]:
    """What would be deleted, and what else to know about storage."""
    deleted, notes = [], []
    # Deleting one of these deletes storage too. Add a kind here when a platform
    # part brings one that holds data but has no size. Volumes and databases are in claims.
    for item in before.items.values():
        if not before.would_delete(item, after):
            continue
        name = item["metadata"]["name"]
        if item["kind"] == "Namespace":
            deleted.append(f"- the space {code(name)} with everything in it")
        elif item["kind"] == "CustomResourceDefinition":
            deleted.append(f"- everything of the kind {code(name)}")
        elif item["kind"] == "PersistentVolume":
            deleted.append(f"- the volume {code(name)}")
    old_claims, new_claims = claims(before), claims(after)
    for (space, name), claim in sorted(old_claims.items()):
        title = f"{code(f'{space}/{name}')} ({amount(claim.size, 'Gi')})"
        if is_database(claim.item):
            title = f"the database {title}"
        new = new_claims.get((space, name))
        if claim_deleted((space, name), claim, before, after):
            deleted.append(f"- {title}")
        elif new is None and is_database(claim.item):
            notes.append(f"- T{title[1:]} keeps running, also without its app, until the platform admin deletes it.")
        elif new is None:
            notes.append(f"- {title} is no longer used. It stays until the platform admin deletes it by hand.")
        elif new.size < claim.size:
            notes.append(f"- **{title} can't be made smaller.** The cluster will refuse the new size.")
    for where, item in before.items.items():
        if where in after.items and before.installer(item)[1] and not after.installer(after.items[where])[1]:
            notes.append(
                f"- **{label(item)} is no longer protected.** Removing it later would delete it, "
                "with any storage that depends on it."
            )
    if deleted:
        deleted = [
            "## ⚠️ Storage that would be deleted",
            "",
            "Merging this deletes the files in:",
            "",
            *deleted,
            "",
        ]
    return deleted, ["## Storage", "", *notes, ""] if notes else []


# --- What is left on the machine ---


class Room(NamedTuple):
    memory: float  # in bytes
    cpu: float  # in cores
    storage: float  # in bytes


def quantity(text: object) -> float:
    """Reads an amount as Kubernetes writes it, such as 500m, 1Gi or 2."""
    number, unit = re.fullmatch(QUANTITY, str(text)).groups()
    powers = {"n": 1e-9, "u": 1e-6, "m": 1e-3, "": 1, "k": 1e3}
    for power, letter in enumerate("KMGTPE", start=1):
        powers |= {letter: 1000**power, f"{letter}i": 1024**power}
    return float(number) * powers[unit]


def amount(value: float, unit: str) -> str:
    return f"{round(value / 2**30 if unit == 'Gi' else value, 2 if unit == 'cores' else 1):g} {unit}"


def copies(item: dict) -> int:
    replicas = item["spec"].get("instances" if is_database(item) else "replicas")
    return 1 if replicas is None else replicas


def taken(rendered: Rendered, machines: int) -> Room:
    """The memory and storage that are reserved, and the most CPU that may be used."""
    items = rendered.items.values()
    memory, cpu = running(items, machines)
    return Room(memory, cpu, sum(claim.size for claim in claims(rendered).values()))


def running(items: Iterable[dict], machines: int) -> tuple[float, float]:
    """The memory and CPU of what these files run."""
    memory = cpu = 0
    for item in items:
        if is_database(item):
            pod = {"containers": [item["spec"]]}
            memory += copies(item) * needs(pod, "memory", "requests")
            cpu += copies(item) * needs(pod, "cpu", "limits")
            continue
        if item["kind"] not in ("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Pod"):
            continue
        pod = item["spec"] if item["kind"] == "Pod" else item["spec"]["template"]["spec"]
        number = machines if item["kind"] == "DaemonSet" else copies(item)
        memory += number * needs(pod, "memory", "requests")
        cpu += number * needs(pod, "cpu", "limits")
    return memory, cpu


def needs(pod: dict, resource: str, kind: str) -> float:
    def of(container: dict) -> float:
        resources = container.get("resources") or {}
        # Kubernetes reserves the limit if nothing else is written
        found = (resources.get(kind) or {}).get(resource)
        return quantity((resources.get("limits") or {}).get(resource) or 0 if found is None else found)

    # https://kubernetes.io/docs/concepts/workloads/pods/sidecar-containers/#resource-sharing-within-containers
    running = most = 0
    for container in pod.get("initContainers") or []:
        if container.get("restartPolicy") == "Always":
            running += of(container)
            most = max(most, running)
        else:
            most = max(most, running + of(container))
    return max(most, running + sum(map(of, pod["containers"])))


def room_on_machines(repo: Path) -> tuple[Room, int] | None:
    """What the machines that are always on have for apps."""
    machines = [yaml.safe_load(path.read_text()) for path in sorted(repo.glob("nodes/*.yaml"))]
    machines = [machine for machine in machines if machine["availability"] == "always-on"]
    if not machines:
        return None
    settings = yaml.safe_load_all((repo / "nodes/shared/control-plane.yaml").read_text())
    talos = next(file for file in settings if file.get("name") == "EPHEMERAL")
    share = 1 - int(talos["provisioning"]["maxSize"].rstrip("%")) / 100
    # Talos's own partitions, as in docs/reference/machine-file.md
    disks = [
        machine["storageGB"] * 1e9 * share - 2e9 for machine in machines if machine["role"] == "control-plane"
    ]
    room = Room(sum(machine["memoryGB"] for machine in machines) * 2**30, sum(m["cores"] for m in machines), sum(disks))
    return room, len(machines)


def room_section(before: Rendered, after: Rendered, repo: Path) -> list[str]:
    found = room_on_machines(repo)
    machine, count = found or (None, 1)

    def row(name: str, room: Room, bold: bool = False) -> str:
        cells = []
        for value, unit in zip(room, ("Gi", "cores", "Gi")):
            text = amount(value, unit)
            cells.append((f"**{text}**" if bold else text) + (" ⚠️" if bold and value < 0 else ""))
        return f"| {name} | {' | '.join(cells)} |"

    old, new = taken(before, count), taken(after, count)
    # What stays without being used still fills the disk, and a database keeps running
    old_claims, new_claims = claims(before), claims(after)
    kept = [c for at, c in old_claims.items() if at not in new_claims and not claim_deleted(at, c, before, after)]
    databases = {identity(claim.item): claim.item for claim in kept if is_database(claim.item)}
    memory, cpu = running(databases.values(), count)
    new = Room(new.memory + memory, new.cpu + cpu, new.storage + sum(claim.size for claim in kept))
    rows = [row("Taken before", old), row("Taken after", new)]
    if machine:
        left = Room(*(has - uses for has, uses in zip(machine, new)))
        rows = [row("The machine has" if count == 1 else "The machines have", machine), *rows]
        rows.append(row("**Left**", left, bold=True))
    lines = ["## Memory, CPU and storage", "", "| | Memory | CPU | Storage |", "| --- | --- | --- | --- |", *rows, ""]
    if not machine:
        lines += ["No machine has been added yet, so what is left isn't known.", ""]
    return [
        *lines,
        "Memory and storage are reserved. CPU is shared, so with less than 0 left, apps only slow each other down "
        "when all are busy. Not counted: Talos, Kubernetes, Cilium and Flux themselves, platform parts that reserve "
        "no memory, and storage and databases kept from apps that were removed earlier.",
        "",
    ]


# --- The whole summary ---


def read_chart(repo: Path) -> dict[str, str]:
    chart = repo / "infrastructure/apps/chart"
    return {str(path.relative_to(chart)): path.read_text() for path in chart.rglob("*") if path.is_file()}


def summarise(before: Path, after: Path) -> str:
    """Compares two copies of this repo that tests/render/run.sh has rendered."""
    old_apps, new_apps = read_apps(before), read_apps(after)
    old, new = Rendered(before), Rendered(after)
    changes = file_changes(old, new)
    deleted, storage = storage_section(old, new)

    apps = []
    for name in sorted(old_apps.keys() | new_apps.keys()):
        files = changes.get(("App", name), [])
        changed = old_apps.get(name) != new_apps.get(name)
        if changed:
            apps += app_section(name, old_apps.get(name), new_apps.get(name))
            if name not in old_apps and (missing := not_built(after)):
                apps += [f"Not built yet, so no app gets it: {', '.join(map(code, missing))}.", ""]
        elif files:
            apps += [f"### Changed app {code(name)}", "", "Its app file is the same, but the platform changes it.", ""]
        if files:
            apps += ["<details><summary>Its files in the cluster</summary>", "", *files, "", "</details>", ""]
    platform = []
    for (kind, name), files in sorted(changes.items()):
        if kind != "App":
            platform += [f"### {kind} {code(name)}", "", *files, ""]
    if read_chart(before) != read_chart(after):
        platform += ["The chart behind every app file changes, so this can change every app, also later ones.", ""]
    if apps:
        apps = ["## Apps", "", *apps]
    if platform:
        platform = ["## Platform", "", *platform]
    nothing = [] if deleted or apps or platform or storage else ["Nothing that Flux installs changes.", ""]
    title = ["# What this changes in the cluster", ""]
    return "\n".join([*title, *deleted, *nothing, *apps, *platform, *storage, *room_section(old, new, after)])


def fail(message: str) -> None:
    sys.exit(f"error: {message}")


def git(*arguments: str | Path) -> str:
    result = subprocess.run(["git", "-C", REPO, *arguments], capture_output=True, text=True)
    if result.returncode:
        fail(f"git {arguments[0]} failed: {result.stderr.strip()}")
    return result.stdout.strip()


def render(repos: list[Path]) -> None:
    """Renders all repos at the same time, each with its own script."""
    runs = [
        subprocess.Popen(["tests/render/run.sh"], cwd=repo, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        for repo in repos
    ]
    logs = [run.communicate()[0] for run in runs]
    for repo, run, log in zip(repos, runs, logs):
        # Rules can be stricter now than when main was checked. Its files are then still
        # complete, and a change that repairs them must be able to pass.
        complete = (repo / RENDERED).is_file() and "could not render everything" not in log
        if run.returncode and (repo == REPO or not complete):
            which = "this change" if repo == REPO else "what it is compared with"
            fail(f"could not render {which}:\n{log}")


def main() -> int:
    base = git("merge-base", sys.argv[1] if len(sys.argv) > 1 else "origin/main", "HEAD")
    with tempfile.TemporaryDirectory() as folder:
        before = Path(folder) / "before"
        git("worktree", "add", "--quiet", "--detach", before, base)
        try:
            render([before, REPO])
            text = summarise(before, REPO)
        finally:
            git("worktree", "remove", "--force", before)
    print(text)
    # GitHub shows what is in this file on the run's page
    if page := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(page, "a", encoding="utf-8") as file:
            file.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
