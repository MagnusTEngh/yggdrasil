#!/usr/bin/env python3
"""Upgrade Talos or Kubernetes on a cluster with one machine.

    nix develop -c scripts/upgrade.py talos <version> --node <address> --save-to <folder>
    nix develop -c scripts/upgrade.py kubernetes <version> --node <address> --save-to <folder>

TALOSCONFIG must point to the talosconfig that scripts/nodes.py makes.
See docs/reference/upgrade-script.md.
"""

import argparse
import re
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

import yaml
from nodes import Problem, refuse_git_repo, run

NAMES = {"talos": "Talos", "kubernetes": "Kubernetes"}

# How long the machine may take to answer again after talosctl is done
ANSWER_SECONDS = 300

Version = tuple[int, int, int]


def parse_version(text: str) -> Version:
    """Return a version such as 1.15.0 or v1.15.0 as numbers."""
    match = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", text)
    if not match:
        raise Problem(f"{text} is not a full version, such as 1.15.0")
    return tuple(int(number) for number in match.groups())


def show(version: Version) -> str:
    """Return a version as text, without a v."""
    return ".".join(str(number) for number in version)


def check_step(current: Version, target: Version) -> None:
    """Refuse a version that is older, or more than one minor version newer."""
    if target < current:
        raise Problem(f"{show(target)} is older than {show(current)}, which runs now")
    if target[0] != current[0] or target[1] > current[1] + 1:
        raise Problem(
            f"going from {show(current)} to {show(target)} skips a version. "
            f"Upgrade to the newest {current[0]}.{current[1] + 1} first"
        )


class Machine:
    """The machine to upgrade, reached with talosctl."""

    def __init__(self, address: str):
        self.address = address

    def command(self, *arguments: str | Path) -> list[str | Path]:
        """Return a talosctl command for this machine."""
        return ["talosctl", "--nodes", self.address, "--endpoints", self.address, *arguments]

    def ask(self, *arguments: str | Path) -> str:
        """Run a talosctl command and return what it prints."""
        return run(*self.command(*arguments))

    def follow(self, *arguments: str) -> bool:
        """Run a talosctl command in view of the person, and return if it worked."""
        return subprocess.run(self.command(*arguments), check=False).returncode == 0

    def talos_version(self) -> Version:
        """Return the Talos version that runs now."""
        # talosctl prints its own version first
        server = self.ask("version").partition("Server:")[2]
        match = re.search(r"Tag:\s+(\S+)", server)
        if not match:
            raise Problem("the machine did not say which Talos version it runs")
        return parse_version(match[1])

    def kubernetes_version(self) -> Version:
        """Return the oldest Kubernetes version that runs now.

        An upgrade that stopped halfway leaves the kubelet behind.
        """
        versions = []
        for resource in ("apiserverconfig", "kubeletspec"):
            # Talos 1.15 has more than one for the API server
            answers = list(yaml.safe_load_all(self.ask("get", resource, "--output", "yaml")))
            if not answers:
                raise Problem("the machine did not say which Kubernetes version it runs")
            for answer in answers:
                image = answer["spec"]["image"].partition("@")[0]
                versions.append(parse_version(image.rpartition(":")[2]))
        return min(versions)

    def version(self, part: str) -> Version:
        """Return the version of Talos or Kubernetes that runs now."""
        return self.talos_version() if part == "talos" else self.kubernetes_version()

    def version_after_restart(self, part: str) -> Version:
        """Return the version that runs now, waiting for the machine to answer."""
        deadline = time.monotonic() + ANSWER_SECONDS
        while True:
            try:
                return self.version(part)
            except Problem as problem:
                if time.monotonic() > deadline:
                    raise Problem(f"the machine does not answer.\n{problem}") from None
                time.sleep(5)

    def save_state(self, folder: Path, name: str) -> Path:
        """Save a copy of the cluster's state (etcd) and return its path."""
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        refuse_git_repo(folder)
        path = folder / f"{name}-{datetime.now():%Y%m%d-%H%M%S}.snapshot"
        # Made first, so that nobody else can read it at any moment
        path.touch(mode=0o600, exist_ok=False)
        self.ask("etcd", "snapshot", path)
        if not path.stat().st_size:
            raise Problem(f"{path} is empty")
        return path


def upgrade(part: str, target: Version, machine: Machine, folder: Path, schematic: str | None) -> None:
    """Upgrade one part and check that the machine runs the new version."""
    name = NAMES[part]
    current = machine.version(part)
    print(f"{name} {show(current)} runs now.", flush=True)
    check_step(current, target)
    # Kubernetes may need the rest of an upgrade that stopped halfway
    if part == "talos" and target == current and not schematic:
        print("Nothing to do.")
        return

    try:
        saved = machine.save_state(folder, f"before-{part}-{show(target)}")
    except (Problem, OSError) as error:
        raise Problem(f"nothing was upgraded, because saving the state failed: {error}") from error
    print(f"Saved the cluster's state to {saved}", flush=True)

    if part == "talos":
        # Emptying the machine first makes no sense when its apps have no other
        # machine to go to, and a disruption budget would block it.
        # Talos still stops every app before it restarts.
        arguments = ["upgrade", "--talos-version", f"v{show(target)}", "--drain=false"]
        # Without a limit, a version that can't start keeps the person waiting
        arguments += ["--timeout", "15m"]
        if schematic:
            arguments += ["--schematic-id", schematic]
    else:
        arguments = ["upgrade-k8s", "--to", show(target), "--with-docs=false", "--with-examples=false"]
    worked = machine.follow(*arguments)

    # The old version may run again, because Talos went back or a person picked
    # it in the start menu. So don't trust talosctl alone.
    now = machine.version_after_restart(part)
    running = f"the machine runs {name} {show(now)}"
    if now != target:
        raise Problem(f"the upgrade failed: {running}, not {show(target)}")
    if not worked:
        raise Problem(f"{running}, but talosctl reported the error above")
    if not machine.follow("health", "--wait-timeout", "10m"):
        raise Problem(f"{running}, but the cluster is not healthy")
    print(f"Done. The machine runs {name} {show(now)}.")


def main() -> int:
    """Run the chosen upgrade and return an exit code."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parts = parser.add_subparsers(dest="part", required=True)
    for part, name in NAMES.items():
        parse = parts.add_parser(part, help=f"upgrade {name}")
        parse.add_argument("version", help="the version to upgrade to, such as 1.15.0")
        parse.add_argument("--node", required=True, help="the machine's address")
        parse.add_argument(
            "--save-to", type=Path, required=True, help="folder for the state, outside any Git repo"
        )
        parse.set_defaults(schematic=None)
    parts.choices["talos"].add_argument(
        "--schematic", help="Image Factory schematic, if it should change"
    )
    options = parser.parse_args()
    try:
        target = parse_version(options.version)
        upgrade(options.part, target, Machine(options.node), options.save_to, options.schematic)
    except Problem as problem:
        print(f"error: {problem}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
