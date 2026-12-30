#!/usr/bin/env python3
"""Tests for scripts/upgrade.py, with a fake talosctl.

Run with: nix develop -c tests/upgrade/test_upgrade.py
tests/cluster/upgrade.sh does a real upgrade.
"""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/upgrade.py"

# Keeps the versions in files, and writes down every command that changes something
FAKE_TALOSCTL = """#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
shift 4 # --nodes and --endpoints
case $1 in
  version)
    if [ -e restarting ]; then rm restarting; echo "no answer" >&2; exit 1; fi
    printf 'Client:\\n\\tTag: v9.9.9\\nServer:\\n\\tTag: %s\\n' "$(cat talos)"
    ;;
  get)
    # Talos 1.15 has two of them for the API server
    while read -r version; do
      [ -z "${more-}" ] || echo ---
      more=1
      printf 'spec:\\n  image: example.com:5000/%s:%s\\n' "$2" "$version"
    done <"$2"
    ;;
  etcd)
    echo snapshot >>changes
    [ ! -e broken-snapshot ] || { echo "no snapshot today" >&2; exit 1; }
    [ -e empty-snapshot ] || echo state >"$3"
    ;;
  upgrade)
    echo "$*" >>changes
    [ -e returns-to-old ] || echo "$3" >talos
    [ ! -e answers-late ] || touch restarting
    [ ! -e upgrade-error ]
    ;;
  upgrade-k8s)
    echo "$*" >>changes
    printf 'v%s\\n' "$3" "$3" >apiserverconfig
    echo "v$3" >kubeletspec
    ;;
  health)
    echo health >>changes
    [ ! -e unhealthy ]
    ;;
  *) exit 1 ;;
esac
"""


class Upgrade(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.saved = self.folder / "saved"
        self.fake = self.folder / "fake"
        self.fake.mkdir()
        (self.fake / "talosctl").write_text(FAKE_TALOSCTL)
        (self.fake / "talosctl").chmod(0o755)
        self.set("talos", "v1.14.9")
        self.set("apiserverconfig", "v1.37.1\nv1.37.1\n")
        self.set("kubeletspec", "v1.37.1\n")

    def set(self, name: str, text: str = ""):
        (self.fake / name).write_text(text)

    def upgrade(self, *arguments: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [SCRIPT, *arguments, "--node", "192.0.2.7", "--save-to", self.saved],
            env=os.environ | {"PATH": f"{self.fake}:{os.environ['PATH']}"},
            capture_output=True,
            text=True,
            check=False,
        )

    def changes(self) -> list[str]:
        """Return the commands that changed something, in order."""
        path = self.fake / "changes"
        return path.read_text().splitlines() if path.exists() else []

    def refuse(self, message: str, *arguments: str):
        result = self.upgrade(*arguments)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(message, result.stderr)

    def test_talos(self):
        result = self.upgrade("talos", "1.15.0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.changes(),
            ["snapshot", "upgrade --talos-version v1.15.0 --drain=false --timeout 15m", "health"],
        )
        (snapshot,) = self.saved.iterdir()
        self.assertEqual(snapshot.read_text(), "state\n")
        self.assertEqual(snapshot.stat().st_mode & 0o777, 0o600)

    def test_kubernetes_separately(self):
        result = self.upgrade("kubernetes", "v1.38.0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.changes(),
            ["snapshot", "upgrade-k8s --to 1.38.0 --with-docs=false --with-examples=false", "health"],
        )
        self.assertEqual((self.fake / "talos").read_text(), "v1.14.9")

    def test_wrong_versions(self):
        for part, version, message in (
            ("talos", "1.16.0", "Upgrade to the newest 1.15 first"),
            ("talos", "2.0.0", "skips a version"),
            ("talos", "1.14.8", "is older than"),
            ("talos", "1.15", "is not a full version"),
            ("kubernetes", "1.39.0", "Upgrade to the newest 1.38 first"),
            ("kubernetes", "1.36.9", "is older than"),
        ):
            with self.subTest(part=part, version=version):
                self.refuse(message, part, version)
        self.assertEqual(self.changes(), [])

    def test_same_version(self):
        self.assertEqual(self.upgrade("talos", "1.14.9").returncode, 0)
        self.assertEqual(self.changes(), [])
        self.assertEqual(self.upgrade("talos", "1.14.9", "--schematic", "abc").returncode, 0)
        self.assertIn("--schematic-id abc", self.changes()[1])

    def test_kubernetes_continues_after_stopping_halfway(self):
        self.set("apiserverconfig", "v1.38.0\n")
        self.refuse("Upgrade to the newest 1.38 first", "kubernetes", "1.39.0")
        self.assertEqual(self.upgrade("kubernetes", "1.38.0").returncode, 0)

    def test_stops_without_a_kubernetes_version(self):
        self.set("kubeletspec", "")
        self.refuse("did not say which Kubernetes version", "kubernetes", "1.38.0")
        self.assertEqual(self.changes(), [])

    def test_stops_when_the_state_is_not_saved(self):
        for problem in ("broken-snapshot", "empty-snapshot"):
            self.set(problem)
            for part, version in (("talos", "1.15.0"), ("kubernetes", "1.38.0")):
                with self.subTest(problem, part=part):
                    self.refuse("nothing was upgraded", part, version)
            (self.fake / problem).unlink()
        self.assertEqual(set(self.changes()), {"snapshot"})

    def test_does_not_save_in_a_git_repo_or_over_a_file(self):
        subprocess.run(["git", "init", "-q", self.saved], check=True)
        self.refuse("in a Git repo", "talos", "1.15.0")
        self.saved = self.folder / "file"
        self.saved.write_text("")
        self.refuse("nothing was upgraded", "talos", "1.15.0")
        self.assertEqual(self.changes(), [])

    def test_talos_returns_to_the_old_version(self):
        self.set("returns-to-old")
        self.refuse("the machine runs Talos 1.14.9, not 1.15.0", "talos", "1.15.0")

    def test_waits_until_the_machine_answers(self):
        self.set("answers-late")
        result = self.upgrade("talos", "1.15.0")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_new_version_but_talosctl_failed(self):
        self.set("upgrade-error")
        self.refuse("runs Talos 1.15.0, but talosctl reported", "talos", "1.15.0")

    def test_unhealthy_afterwards(self):
        self.set("unhealthy")
        self.refuse("the cluster is not healthy", "talos", "1.15.0")


if __name__ == "__main__":
    unittest.main()
