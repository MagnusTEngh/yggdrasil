#!/usr/bin/env python3
"""Tests of .github/renovate.json: Renovate itself reads a small repo with these
settings, and made-up releases instead of the real ones.

    nix develop -c tests/renovate/test_renovate.py
"""

import json
import os
import subprocess
import tempfile
import unittest
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
SETTINGS = ROOT / ".github" / "renovate.json"

OLD, NEW = "a" * 64, "b" * 64


def days_ago(days: int) -> str:
    return (datetime.now(timezone.utc) - timedelta(days=days)).isoformat()


def renovate(repo: Path, *options: str) -> dict:
    """Runs Renovate on a folder without changing it, and returns its report."""
    with tempfile.TemporaryDirectory() as work:
        report = Path(work) / "report.json"
        environment = {
            "PATH": os.environ["PATH"],
            "HOME": work,
            "LOG_LEVEL": "error",
            # Renovate skips everything on GitHub without one, but it isn't used
            "RENOVATE_GITHUB_COM_TOKEN": "not-a-real-token",
            "RENOVATE_BASE_DIR": work,
            "RENOVATE_REPORT_TYPE": "file",
            "RENOVATE_REPORT_PATH": str(report),
        }
        result = subprocess.run(
            ["renovate", "--platform=local", *options], cwd=repo, env=environment, capture_output=True, text=True
        )
        if result.returncode or not report.is_file():
            raise AssertionError(f"Renovate failed:\n{result.stdout}{result.stderr}")
        return json.loads(report.read_text())["repositories"]["local"]


class Settings(unittest.TestCase):
    def test_valid(self):
        result = subprocess.run(
            ["renovate-config-validator", "--strict", SETTINGS], capture_output=True, text=True
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class Finds(unittest.TestCase):
    """Renovate finds the versions that are really in this repo."""

    @classmethod
    def setUpClass(cls):
        files = subprocess.run(
            ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
            cwd=ROOT, capture_output=True, text=True, check=True,
        ).stdout.splitlines()  # fmt: skip
        with tempfile.TemporaryDirectory() as folder:
            for name in files:
                if (ROOT / name).is_file():
                    target = Path(folder) / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes((ROOT / name).read_bytes())
            report = renovate(Path(folder), "--dry-run=extract")
        cls.found = [
            (file["packageFile"], dep.get("depName"))
            for files in report["packageFiles"].values()
            for file in files
            for dep in file["deps"]
        ]

    def assert_finds(self, name: str, file: str, times: int = 1):
        self.assertEqual(self.found.count((file, name)), times, f"{name} in {file}")

    def test_images(self):
        podinfo = "ghcr.io/stefanprodan/podinfo"
        self.assert_finds(podinfo, "tests/cluster/apps/hello-world/app.yaml")
        self.assert_finds(podinfo, "tests/cluster/apps/hello-again/app.yaml")
        self.assert_finds(podinfo, "tests/cluster/sample/app/sample.yaml")
        backup = "infrastructure/apps/chart/templates/backup.yaml"
        self.assert_finds("docker.io/restic/restic", backup)
        self.assert_finds("ghcr.io/fluxcd/flux-cli", backup)
        # The example must stay the same as the test cluster's app
        self.assert_finds(podinfo, "docs/reference/app-file.md")

    def test_platform_parts(self):
        # Once for the version, and once for each checksum
        self.assert_finds("siderolabs/talos", "flake.nix", 5)
        self.assert_finds("home-operations/flate", "flake.nix", 5)
        self.assert_finds("fluxcd/flux-schema", "flake.nix", 6)
        self.assert_finds("kubernetes/kubernetes", "nodes/shared/versions.yaml")
        self.assert_finds("cilium", "tests/cluster/cluster.sh")
        self.assert_finds("kubernetes-sigs/gateway-api", "tests/cluster/cluster.sh")
        self.assert_finds("cert-manager", "infrastructure/cert-manager/cert-manager.yaml")
        for name in (
            "victoria-metrics-single",
            "prometheus-node-exporter",
            "kube-state-metrics",
            "prometheus-blackbox-exporter",
            "prometheus-smartctl-exporter",
        ):
            self.assert_finds(name, "infrastructure/monitoring/metrics.yaml")
        for name in ("victoria-logs-single", "victoria-logs-collector"):
            self.assert_finds(name, "infrastructure/monitoring/logs.yaml")
        self.assert_finds("victoria-metrics-alert", "infrastructure/monitoring/alerts.yaml")
        self.assert_finds("docker.io/library/python", "infrastructure/monitoring/health-check.yaml")
        self.assert_finds("controlplaneio-fluxcd/flux-operator", "tests/cluster/run.sh")
        self.assert_finds("cloudnative-pg", "infrastructure/databases/cloudnative-pg.yaml")
        self.assert_finds(
            "ghcr.io/cloudnative-pg/cloudnative-pg", "infrastructure/databases/cloudnative-pg.yaml"
        )
        self.assert_finds("ghcr.io/cloudnative-pg/postgresql", "infrastructure/postgres-versions/versions.yaml", 2)
        self.assert_finds("authentik", "infrastructure/login/authentik.yaml")
        self.assert_finds("ghcr.io/goauthentik/server", "infrastructure/login/authentik.yaml")
        # Twice for the backup, and once each for its check and a restore
        self.assert_finds("ghcr.io/cloudnative-pg/postgresql", "infrastructure/login/backup.yaml", 4)
        self.assert_finds("fluxcd/flux2", "tests/cluster/admin-repo/cluster/flux-instance.yaml")

    def test_leaves_the_name_that_a_test_fills_in(self):
        self.assert_finds("yggdrasil", "tests/cluster/admin-repo/cluster/yggdrasil.yaml", 0)


APP = "image: {}:1.0.0@sha256:" + OLD + "\n"
MANIFEST = "apiVersion: v1\nkind: Pod\nspec:\n  containers:\n    - " + APP
VERSION = "# renovate: datasource=github-releases depName={}\nversion = 1.0.0\n"
CHECKSUM = f'hash = "{OLD}"; # {{}} v1.0.0\n'

# Renovate's report has the name of each branch, but not what happens to its pull
# request. These rules come after the real ones and show it in the name.
SHOW = [
    {"matchJsonata": ["$count(assignees) > 0"], "branchPrefix": "assigned/"},
    {"matchJsonata": ["automerge"], "branchPrefix": "merges-itself/"},
    {"matchJsonata": ["enabled = false"], "branchPrefix": "turned-off/"},
]


def release(version: str, age: int | None) -> dict:
    """A made-up release, a number of days old. None means that nobody knows."""
    digest = OLD if version.endswith("1.0.0") else NEW
    # GitHub releases start with a v, and their checksums have no prefix
    found = {"version": version, "digest": digest if version.startswith("v") else f"sha256:{digest}"}
    return found if age is None else {**found, "releaseTimestamp": days_ago(age)}


def updates(files: dict[str, str], releases: dict[str, list[dict]]) -> dict[str, set[tuple[str, str]]]:
    """Returns the new version and the branch of every update, for each file."""
    with tempfile.TemporaryDirectory() as folder:
        repo = Path(folder)
        for name, found in releases.items():
            files = {**files, f"made-up/{name}.json": json.dumps({"releases": found})}
        settings = json.loads(SETTINGS.read_text())
        settings["customDatasources"] = {
            "made-up": {"defaultRegistryUrlTemplate": "file://made-up/{{packageName}}.json"}
        }
        made_up = {"matchPackageNames": ["*"], "overrideDatasource": "custom.made-up"}
        settings["packageRules"] = [made_up, *settings.get("packageRules", []), *SHOW]
        for name, text in {**files, ".github/renovate.json": json.dumps(settings)}.items():
            (repo / name).parent.mkdir(parents=True, exist_ok=True)
            (repo / name).write_text(text)
        # Renovate finds its settings only among files that Git knows
        subprocess.run(["git", "init", "--quiet"], cwd=repo, check=True)
        subprocess.run(["git", "add", "--all"], cwd=repo, check=True)
        report = renovate(repo)
    result = defaultdict(set)
    for file in (file for files in report["packageFiles"].values() for file in files):
        result[file["packageFile"]] |= {
            (update["newValue"], update["branchName"])
            for dep in file["deps"]
            for update in dep["updates"]
            if not update.get("pendingChecks")
        }
    return result


class Proposes(unittest.TestCase):
    """What Renovate does after a new release."""

    @classmethod
    def setUpClass(cls):
        apps = {
            "minor": [release("1.1.0", 8)],
            "patch": [release("1.0.1", 8)],
            "major": [release("2.0.0", 8)],
            "minor-and-major": [release("1.1.0", 8), release("2.0.0", 8)],
            "new": [release("1.1.0", 6)],
            "undated": [release("1.1.0", None)],
            "followed-up": [release("1.0.1", 20), release("1.1.0", 8), release("1.1.1", 6)],
            "rebuilt": [{**release("1.0.0", 90), "digest": f"sha256:{NEW}"}],
        }
        releases = {f"example/{name}": found for name, found in apps.items()}
        releases = {name: [release("1.0.0", 90), *found] for name, found in releases.items()}
        for name in ("siderolabs/talos", "example/tool"):
            releases[name] = [release("v1.0.0", 90), release("v1.1.0", 8)]
        releases["kubernetes/kubernetes"] = [
            release(version, 8) for version in ("v1.0.0", "v1.0.3", "v1.1.0", "v1.2.0")
        ]
        for name in ("example/database", "example/test"):
            releases[name] = [release("1.0.0", 90), release("1.1.0", 8)]
        releases["example/rebuilt"].pop(0)
        releases["example/postgres"] = [
            release(version, 8) for version in ("1.0.0", "1.1.0", "11.0.0", "11.1.0")
        ]
        cls.updates = updates(
            {
                **{f"apps/{name}/app.yaml": APP.format(f"example/{name}") for name in apps},
                "apps/second-instance/app.yaml": APP.format("example/minor"),
                "infrastructure/database/database.yaml": MANIFEST.format("example/database"),
                "infrastructure/postgres-versions/versions.yaml": MANIFEST.format("example/postgres")
                + "    - "
                + APP.format("example/postgres").replace(":1.0.0@", ":11.0.0@"),
                "flake.nix": "".join(
                    VERSION.format(name) + CHECKSUM.format(name) for name in ("siderolabs/talos", "example/tool")
                ),
                "nodes/shared/versions.yaml": VERSION.format("kubernetes/kubernetes"),
                "tests/cluster/apps/test/app.yaml": APP.format("example/test"),
                "tests/cluster/sample/app/sample.yaml": MANIFEST.format("example/test"),
                "docs/reference/app-file.md": APP.format("example/test"),
            },
            releases,
        )

    def assert_app(self, name: str, *expected: tuple[str, str]):
        self.assertEqual(self.updates[f"apps/{name}/app.yaml"], set(expected))

    def test_patch_and_minor_updates_merge_by_themselves(self):
        self.assert_app("patch", ("1.0.1", "merges-itself/patch-example-patch-1.x"))
        self.assert_app("minor", ("1.1.0", "merges-itself/minor-example-minor-1.x"))

    def test_each_app_instance_gets_its_own_pull_request(self):
        self.assert_app("second-instance", ("1.1.0", "merges-itself/second-instance-example-minor-1.x"))

    def test_major_updates_wait(self):
        self.assert_app("major", ("2.0.0", "renovate/major-example-major-2.x"))
        self.assert_app(
            "minor-and-major",
            ("1.1.0", "merges-itself/minor-and-major-example-minor-and-major-1.x"),
            ("2.0.0", "renovate/minor-and-major-example-minor-and-major-2.x"),
        )

    def test_nothing_happens_before_seven_days(self):
        self.assert_app("new")

    def test_updates_without_a_release_date_wait(self):
        self.assert_app("undated", ("1.1.0", "renovate/undated-example-undated-1.x"))

    def test_an_image_that_changed_under_the_same_version_waits(self):
        self.assert_app("rebuilt", ("1.0.0", "renovate/rebuilt-example-rebuilt-1.0.0"))

    def test_minor_update_does_not_wait_for_its_newer_patch(self):
        self.assert_app("followed-up", ("1.1.0", "merges-itself/followed-up-example-followed-up-1.x"))

    def test_platform_parts_wait(self):
        self.assertEqual(
            self.updates["infrastructure/database/database.yaml"], {("1.1.0", "renovate/example-database-1.x")}
        )

    def test_each_postgres_version_stays_on_its_major_version(self):
        self.assertEqual(
            self.updates["infrastructure/postgres-versions/versions.yaml"],
            {
                ("1.1.0", "renovate/postgres"),
                ("11.1.0", "renovate/postgres"),
                ("11.1.0", "turned-off/major-postgres"),
            },
        )

    def test_talos_is_assigned(self):
        # The version and its checksum go together, and other tools stay apart
        self.assertEqual(
            self.updates["flake.nix"],
            {
                ("1.1.0", "assigned/siderolabs-talos-1.1.x"),
                ("v1.1.0", "assigned/siderolabs-talos-1.1.x"),
                ("1.1.0", "renovate/example-tool-1.x"),
                ("v1.1.0", "renovate/example-tool-1.x"),
            },
        )

    def test_kubernetes_is_assigned_and_skips_no_minor_version(self):
        self.assertEqual(
            self.updates["nodes/shared/versions.yaml"],
            {
                ("1.0.3", "assigned/kubernetes-kubernetes-1.0.x"),
                ("1.1.0", "assigned/kubernetes-kubernetes-1.1.x"),
                ("1.2.0", "assigned/kubernetes-kubernetes-1.2.x"),
            },
        )

    def test_the_example_in_the_docs_changes_with_the_test_app(self):
        for file in (
            "docs/reference/app-file.md",
            "tests/cluster/apps/test/app.yaml",
            "tests/cluster/sample/app/sample.yaml",
        ):
            self.assertEqual(self.updates[file], {("1.1.0", "renovate/example-test-1.x")}, file)


if __name__ == "__main__":
    unittest.main()
