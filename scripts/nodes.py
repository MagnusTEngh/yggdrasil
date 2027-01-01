#!/usr/bin/env python3
"""Make Talos settings and the node table from the machine files in nodes/.

    nix develop -c scripts/nodes.py table
    nix develop -c scripts/nodes.py settings nodes/<machine>.yaml \
        --private <folder> --output <folder>

See docs/reference/machine-file.md.
"""

import argparse
import ipaddress
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
NODES = ROOT / "nodes"
SHARED = NODES / "shared"
TABLE = ROOT / "docs" / "reference" / "nodes.md"

CLUSTER_NAME = "yggdrasil"
LABEL_PREFIX = "yggdrasil/"

NUMBERS = ("cores", "memoryGB", "storageGB", "idleWatts", "maxWatts")
CHOICES = {
    "role": ("control-plane", "worker"),
    "availability": ("always-on", "on-demand"),
    "cost": ("low", "medium", "high"),
}
PATTERNS = {
    "model": r"[\w .,+()/-]+",
    # Not /dev/disk/by-id/, because those names contain serial numbers
    "installDisk": r"/dev/[a-z0-9]+",
}
SHARED_NAMES = ("all", *CHOICES["role"])
VERSIONS = SHARED / "versions.yaml"
# https://docs.siderolabs.com/talos/v1.15/platform-specific-installations/boot-assets
TALOS_IMAGE = "factory.talos.dev/metal-installer"
OPTIONS = {*NUMBERS, *CHOICES, *PATTERNS}

IPV4 = re.compile(r"(?<![\d.])\d{1,3}(\.\d{1,3}){3}(?!\.?\d)")
# Written as 00:00:5e:00:53:01, 0000.5e00.5301 or 00005e005301
MAC = re.compile(
    r"\b([0-9a-f]{2}([:-][0-9a-f]{2}){5}|[0-9a-f]{4}(\.[0-9a-f]{4}){2}|[0-9a-f]{12})\b",
    re.IGNORECASE,
)


class Problem(Exception):
    """Something the person running the script has to fix."""


# --- Machine files ---


def find_addresses(text: str) -> list[str]:
    """Return the IP and MAC addresses in a text."""
    found = [match[0] for pattern in (IPV4, MAC) for match in pattern.finditer(text)]
    for word in re.findall(r"[0-9a-f:.]*:[0-9a-f:.]*", text, re.IGNORECASE):
        for candidate in {word, word.strip(":."), word.rstrip(":."), word.lstrip(":.")}:
            try:
                found.append(str(ipaddress.IPv6Address(candidate)))
            except ValueError:
                continue
    return found


def read_public(path: Path) -> str:
    """Return a public file's text, refusing one that contains an address."""
    text = path.read_text(encoding="utf-8")
    if find_addresses(text):
        # The address isn't repeated, because CI logs are public too
        raise Problem(f"{path}: contains an address, which belongs in the admin repo")
    return text


def read_machine(path: Path) -> dict:
    """Return a checked machine file, with the file name as `name`."""
    text = read_public(path)
    try:
        data = yaml.safe_load(text)
    except yaml.YAMLError as error:
        raise Problem(f"{path}: invalid YAML: {error}") from error
    if not isinstance(data, dict):
        raise Problem(f"{path}: must be a list of options")

    problems = []
    if not re.fullmatch(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?", path.stem):
        problems.append("the file name must be a valid host name")
    problems += [f"unknown option {key}" for key in data if key not in OPTIONS]
    problems += [f"{key} is missing" for key in sorted(OPTIONS - data.keys())]
    for key in NUMBERS:
        if key in data and (type(data[key]) is not int or data[key] < 1):
            problems.append(f"{key} must be a whole number above 0")
    for key, choices in CHOICES.items():
        if key in data and data[key] not in choices:
            problems.append(f"{key} must be one of: {', '.join(choices)}")
    for key, pattern in PATTERNS.items():
        if key in data and not re.fullmatch(pattern, str(data[key])):
            problems.append(f"{key} has characters that aren't allowed")
    if data.get("role") == "control-plane" and data.get("availability") == "on-demand":
        problems.append("only an always-on machine can run the control plane")
    if problems:
        raise Problem("\n".join(f"{path}: {problem}" for problem in problems))
    return {"name": path.stem, **data}


def labels(machine: dict) -> dict[str, str]:
    """Return the Kubernetes labels for a machine."""
    return {LABEL_PREFIX + key: machine[key] for key in ("availability", "cost")}


# --- Node table ---


def build_table(folder: Path) -> str:
    """Return the page with the node table."""
    shared = [folder / "shared" / f"{name}.yaml" for name in SHARED_NAMES] + [folder / "shared" / VERSIONS.name]
    for path in sorted(folder.rglob("*")):
        if path in shared:
            read_public(path)
        elif path.name == ".DS_Store":
            continue  # macOS makes these, and Git ignores them
        elif path.is_file() and (path.parent != folder or path.suffix != ".yaml"):
            raise Problem(f"{path}: only machine files and shared settings belong here")
    machines = [read_machine(path) for path in sorted(folder.glob("*.yaml"))]
    if machines:
        rows = [
            "| Machine | Model | Cores | Memory | Storage | Idle | Max | Role | Availability | Cost |",
            "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
        ]
        rows += [
            "| {name} | {model} | {cores} | {memoryGB} GB | {storageGB} GB | {idleWatts} W "
            "| {maxWatts} W | {role} | {availability} | {cost} |".format(**machine)
            for machine in machines
        ]
    else:
        rows = ["No machines have been added yet."]
    return "\n".join(
        [
            "---",
            "what: Every machine in the cluster, with its hardware, wattage and labels",
            "when: you need to know what a node can run, what it costs to run or when it is on",
            "---",
            "",
            "# Nodes",
            "",
            "<!-- Generated by scripts/nodes.py from the files in nodes/. Don't edit this page. -->",
            "",
            "Each row comes from a [machine file](machine-file.md).",
            "",
            *rows,
            "",
        ]
    )


# --- Talos settings ---


def run(*command: str | Path, text: str | None = None) -> str:
    """Run a command, which can read the text, and return what it prints."""
    try:
        result = subprocess.run(command, input=text, capture_output=True, text=True, check=False)
    except FileNotFoundError:
        raise Problem(f"{command[0]} is missing. Run this inside 'nix develop'.") from None
    if result.returncode:
        raise Problem(f"{command[0]} failed:\n{result.stderr or result.stdout}")
    return result.stdout


def refuse_git_repo(folder: Path) -> None:
    """Refuse a folder for secrets that could end up in a commit."""
    folders = (folder.resolve(), *folder.resolve().parents)
    if any((parent / ".git").exists() for parent in folders):
        raise Problem(f"{folder} is in a Git repo, but the result contains secrets")


def read_private(path: Path) -> str:
    """Return a private file's text, decrypted if sops encrypted it."""
    if not path.is_file():
        raise Problem(f"{path} is missing")
    text = path.read_text(encoding="utf-8")
    if re.search(r"^sops:", text, re.MULTILINE):
        return run("sops", "decrypt", path)
    return text


def check_labels(config: str, machine: dict) -> None:
    """Refuse settings that mention the machine file's labels a second time."""
    for label in labels(machine):
        # Also finds them in kubelet arguments and the older nodeLabels
        if config.count(label) != 1:
            raise Problem(f"the label {label} may only come from the machine file")


def talos_version() -> str:
    """Return the version of talosctl, which is also the one to install."""
    printed = run("talosctl", "version", "--client", "--short")
    match = re.search(r"v\d+\.\d+\.\d+\S*", printed)
    if not match:
        raise Problem(f"talosctl did not say which version it is:\n{printed}")
    return match[0]


def settings(path: Path, private: Path, patches: list[Path], output: Path) -> None:
    """Write a machine's Talos settings and a talosconfig to the output folder."""
    machine = read_machine(path)
    role = machine["role"]
    output.mkdir(mode=0o700, parents=True, exist_ok=True)
    refuse_git_repo(output)

    shared = [SHARED / f"{name}.yaml" for name in ("all", role)]
    machine_patches = [
        {
            "apiVersion": "v1alpha1",
            "kind": "HostnameConfig",
            "auto": {"$patch": "delete"},
            "hostname": machine["name"],
        },
        {"apiVersion": "v1alpha1", "kind": "KubeNodeConfig", "labels": labels(machine)},
    ]
    cluster = yaml.safe_load(read_private(private / "cluster.yaml")) or {}
    if "endpoint" not in cluster:
        raise Problem(f"{private / 'cluster.yaml'}: endpoint is missing")

    # Only this user can read the folder, and it is removed afterwards
    with tempfile.TemporaryDirectory() as folder:
        work = Path(folder)
        secrets = work / "secrets.yaml"
        secrets.write_text(read_private(private / "secrets.yaml"), encoding="utf-8")
        # Later patches win, so the machine file comes last
        texts = [read_public(file) for file in shared if file.is_file()]
        texts += [file.read_text(encoding="utf-8") for file in patches]
        texts.append(read_private(private / path.name))
        texts.append(yaml.safe_dump_all(machine_patches))
        arguments = []
        for number, text in enumerate(texts):
            patch = work / f"patch-{number}.yaml"
            patch.write_text(text, encoding="utf-8")
            arguments += ["--config-patch", f"@{patch}"]

        versions = yaml.safe_load(read_public(VERSIONS))
        talos_type = role.replace("-", "")
        run(
            "talosctl", "gen", "config", CLUSTER_NAME, cluster["endpoint"],
            "--with-secrets", secrets,
            "--install-disk", machine["installDisk"],
            "--install-image", f"{TALOS_IMAGE}/{versions['schematic']}:{talos_version()}",
            "--kubernetes-version", versions["kubernetes"],
            "--with-docs=false", "--with-examples=false",
            "--output-types", f"{talos_type},talosconfig",
            "--output", work / "result",
            *arguments,
        )  # fmt: skip
        config = work / "result" / f"{talos_type}.yaml"
        run("talosctl", "validate", "--mode", "metal", "--strict", "--config", config)
        check_labels(config.read_text(encoding="utf-8"), machine)

        for source, name in ((config, path.name), (work / "result/talosconfig", "talosconfig")):
            target = output / name
            target.touch(mode=0o600)
            target.chmod(0o600)
            target.write_text(source.read_text(encoding="utf-8"), encoding="utf-8")
            print(f"Created {target}")


def main() -> int:
    """Run the chosen command and return an exit code."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("table", help="write the node table")
    parse = commands.add_parser("settings", help="make a machine's Talos settings")
    parse.add_argument("machine", type=Path, help="the machine file")
    parse.add_argument("--private", type=Path, required=True, help="folder with private values")
    parse.add_argument("--patch", type=Path, action="append", default=[], help="extra Talos patch")
    parse.add_argument("--output", type=Path, required=True, help="folder outside any Git repo")
    options = parser.parse_args()
    try:
        if options.command == "table":
            TABLE.write_text(build_table(NODES), encoding="utf-8", newline="\n")
        else:
            settings(options.machine, options.private, options.patch, options.output)
    except Problem as problem:
        print(f"error: {problem}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
