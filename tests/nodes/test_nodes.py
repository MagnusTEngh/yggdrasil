#!/usr/bin/env python3
"""Tests for scripts/nodes.py. Run with: nix develop -c tests/nodes/test_nodes.py"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.dont_write_bytecode = True

import nodes  # noqa: E402

MACHINE = yaml.safe_load((ROOT / "tests/cluster/nodes/test-node.yaml").read_text())
WORKER = MACHINE | {"role": "worker", "availability": "on-demand", "cost": "high"}


class TestCase(unittest.TestCase):
    """A test with its own temporary folder."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)

    def write(self, name: str, content) -> Path:
        path = self.folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content if isinstance(content, str) else yaml.safe_dump(content))
        return path


class MachineFile(TestCase):
    def refuse(self, message: str, content, name: str = "box.yaml"):
        with self.assertRaisesRegex(nodes.Problem, message):
            nodes.read_machine(self.write(name, content))

    def test_valid(self):
        machine = nodes.read_machine(self.write("box.yaml", WORKER))
        self.assertEqual(machine["name"], "box")

    def test_wrong_options(self):
        self.refuse("unknown option ip", MACHINE | {"ip": "somewhere"})
        self.refuse("cost is missing", {k: v for k, v in MACHINE.items() if k != "cost"})
        self.refuse("cores must be", MACHINE | {"cores": "4"})
        self.refuse("cost must be", MACHINE | {"cost": "cheap"})
        self.refuse("installDisk has", MACHINE | {"installDisk": "/dev/disk/by-id/serial"})
        self.refuse("only an always-on", MACHINE | {"availability": "on-demand"})
        self.refuse("host name", MACHINE, name="My_Box.yaml")

    def test_addresses(self):
        text = yaml.safe_dump(MACHINE)
        for address in ("192.0.2.7", "192.0.2.0/24", "2001:db8::7", "00:00:5e:00:53:01"):
            with self.subTest(address):
                self.refuse("contains an address", f"{text}# at {address}\n")


class Table(TestCase):
    def test_table(self):
        self.write("nodes/box.yaml", MACHINE)
        self.write("nodes/away.yaml", WORKER)
        rows = nodes.build_table(self.folder / "nodes").splitlines()[-2:]
        self.assertTrue(rows[0].startswith("| away | Virtual machine | 4 | 8 GB |"))
        self.assertTrue(rows[1].endswith("| control-plane | always-on | low |"))

    def test_shared_settings_with_address(self):
        self.write("nodes/shared/all.yaml", "address: 192.0.2.7")
        with self.assertRaisesRegex(nodes.Problem, "contains an address"):
            nodes.build_table(self.folder / "nodes")

    def test_check_finds_a_difference(self):
        self.write("nodes/box.yaml", MACHINE)
        page = self.folder / "nodes.md"
        with mock.patch.multiple(nodes, NODES=self.folder / "nodes", TABLE=page):
            nodes.table(check=False)
            nodes.table(check=True)
            self.write("nodes/box.yaml", MACHINE | {"cost": "high"})
            with self.assertRaisesRegex(nodes.Problem, "out of date"):
                nodes.table(check=True)


class Settings(TestCase):
    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        secrets = Path(folder.name) / "secrets.yaml"
        nodes.run("talosctl", "gen", "secrets", "--output-file", secrets)
        cls.secrets = secrets.read_text()

    def setUp(self):
        super().setUp()
        self.write("private/secrets.yaml", self.secrets)
        self.write("private/cluster.yaml", {"endpoint": "https://192.0.2.7:6443"})
        self.write("private/box.yaml", self.node_config(nodeIP={"validSubnets": ["192.0.2.0/24"]}))

    def node_config(self, **options) -> dict:
        return {"apiVersion": "v1alpha1", "kind": "KubeNodeConfig", **options}

    def make(self, machine: dict, output: Path | None = None) -> dict:
        """Return the generated documents by kind."""
        output = output or self.folder / "output"
        path = self.write("box.yaml", machine)
        nodes.settings(path, self.folder / "private", [], output)
        self.assertEqual((output / "box.yaml").stat().st_mode & 0o777, 0o600)
        self.assertTrue((output / "talosconfig").is_file())
        documents = yaml.safe_load_all((output / "box.yaml").read_text())
        return {document.get("kind", "main"): document for document in documents}

    def test_control_plane_also_runs_apps(self):
        config = self.make(MACHINE)
        self.assertEqual(config["main"]["machine"]["type"], "controlplane")
        self.assertEqual(config["HostnameConfig"]["hostname"], "box")
        self.assertNotIn("KubeFlannelCNIConfig", config)
        self.assertIn("/dev/vda", str(config["UnattendedInstallConfig"]))
        self.assertEqual(config["KubeClusterConfig"]["endpoint"], "https://192.0.2.7:6443")
        node = config["KubeNodeConfig"]
        self.assertFalse(node.get("taints"))
        self.assertEqual(node["nodeIP"]["validSubnets"], ["192.0.2.0/24"])
        self.assertEqual(node["labels"]["yggdrasil/availability"], "always-on")
        self.assertEqual(node["labels"]["yggdrasil/cost"], "low")

    def test_worker(self):
        config = self.make(WORKER)
        self.assertEqual(config["main"]["machine"]["type"], "worker")
        self.assertEqual(
            config["KubeNodeConfig"]["labels"],
            {"yggdrasil/availability": "on-demand", "yggdrasil/cost": "high"},
        )

    def test_labels_from_another_file(self):
        old_style = {"machine": {"nodeLabels": {"yggdrasil/other": "x"}}}
        for patch in (self.node_config(labels={"yggdrasil/other": "x"}), old_style):
            with self.subTest(patch), self.assertRaises(nodes.Problem):
                self.write("private/box.yaml", patch)
                self.make(MACHINE)

    def test_encrypted_files(self):
        key = self.folder / "key.txt"
        nodes.run("age-keygen", "--output", key)
        public_key = nodes.run("age-keygen", "-y", key).strip()
        for path in (self.folder / "private").iterdir():
            nodes.run("sops", "encrypt", "--in-place", "--age", public_key, path)
            self.assertNotIn("192.0.2.", path.read_text())
        with mock.patch.dict(os.environ, {"SOPS_AGE_KEY_FILE": str(key)}):
            config = self.make(MACHINE)
        self.assertEqual(config["KubeClusterConfig"]["endpoint"], "https://192.0.2.7:6443")

    def test_output_in_a_git_repo(self):
        subprocess.run(["git", "init", "-q", self.folder / "repo"], check=True)
        with self.assertRaisesRegex(nodes.Problem, "in a Git repo"):
            self.make(MACHINE, output=self.folder / "repo" / "output")


if __name__ == "__main__":
    unittest.main()
