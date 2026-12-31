#!/usr/bin/env python3
"""Tests for scripts/summary.py. Run with: nix develop -c tests/summary/test_summary.py

They give it two small repos, already rendered, and read the summary.
"""

import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
sys.dont_write_bytecode = True

import summary  # noqa: E402

APP = yaml.safe_load((ROOT / "tests/cluster/apps/hello-world/app.yaml").read_text())


CHART_KEEPS = {"helm.sh/resource-policy": "keep"}


def item(kind: str, name: str, namespace: str | None = None, by: str = "", keep: dict | None = None, **content) -> dict:
    """One rendered file. `by` is the Flux job that installs it, as <kind>/<namespace>/<name>."""
    metadata = {"name": name, "labels": {}, "annotations": keep or {}}
    if namespace:
        metadata["namespace"] = namespace
    if by:
        prefix, *where = by.split("/")
        domain = {"job": "kustomize.toolkit", "chart": "helm.toolkit"}[prefix]
        metadata["labels"] = dict(zip((f"{domain}.fluxcd.io/namespace", f"{domain}.fluxcd.io/name"), where))
    groups = {"PersistentVolumeClaim": "v1", "Namespace": "v1", "Secret": "v1", "ConfigMap": "v1"}
    groups |= {"HelmRelease": "helm.toolkit.fluxcd.io/v2", "Kustomization": "kustomize.toolkit.fluxcd.io/v1"}
    groups |= {"Cluster": "postgresql.cnpg.io/v1"}
    return {"apiVersion": groups.get(kind, "apps/v1"), "kind": kind, "metadata": metadata, **content}


def job(path: str, **others) -> dict:
    return item("Kustomization", "part", "flux-system", spec={"path": path, "prune": True, **others})


PART = [job("./infrastructure/storage")]
FROM_PART = "job/flux-system/part"


def claim(size: str = "5Gi", keep: dict | None = CHART_KEEPS, namespace: str = "recipes", by: str = "") -> dict:
    spec = {"resources": {"requests": {"storage": size}}}
    by = by or f"chart/{namespace}/app"
    return item("PersistentVolumeClaim", "data", namespace, by, keep, spec=spec)


def pods(kind: str, name: str, resources: dict, by: str = FROM_PART, image: str = "example:1", **spec) -> dict:
    containers = [{"name": "app", "image": image, "resources": resources}]
    return item(kind, name, "storage", by, spec={**spec, "template": {"spec": {"containers": containers}}})


def database(size: str = "2Gi", keep: dict | None = CHART_KEEPS) -> dict:
    resources = {"requests": {"memory": "256Mi", "cpu": "10m"}, "limits": {"memory": "256Mi", "cpu": "1"}}
    spec = {"instances": 1, "storage": {"size": size}, "resources": resources}
    return item("Cluster", "database", "recipes", "chart/recipes/app", keep, spec=spec)


class Summary(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)

    def repo(self, name: str, apps: dict, rendered: list, others: dict) -> Path:
        repo = self.folder / name
        files = {f"apps/{app}/app.yaml": yaml.safe_dump(file) for app, file in apps.items()}
        files["tests/render/output/rendered.yaml"] = yaml.safe_dump_all(rendered)
        files |= {path: yaml.safe_dump(file) for path, file in others.items()}
        for path, text in files.items():
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text)
        return repo

    def summarise(
        self, before: dict, after: dict, old: list | None = None, new: list | None = None, others: dict | None = None
    ) -> str:
        """The app files and the rendered files of both repos, and other files that are in both."""
        return summary.summarise(
            self.repo("before", before, old or [], others or {}),
            self.repo("after", after, old if new is None and old else new or [], others or {}),
        )


class Apps(Summary):
    def test_new_app_with_its_defaults(self):
        text = self.summarise({}, {"recipes": APP | {"internet": ["api.example.com"]}})
        self.assertIn("### New app `recipes`", text)
        self.assertIn("| `memory` | 128Mi |", text)
        self.assertIn("| `internet` | api.example.com |", text)
        self.assertIn("| `storage` | Nothing is saved (default) |", text)
        self.assertIn("| `agentsMayReadLogs` | Debugging agents can't read its logs (default) |", text)

    def test_database(self):
        asked = {"postgres": 17, "memory": "256Mi", "storage": "2Gi"}
        text = self.summarise({"recipes": APP | {"database": "outside"}}, {"recipes": APP | {"database": asked}})
        self.assertIn(
            "| `database` | A Postgres outside the cluster | Postgres 17 with 256Mi memory and 2Gi storage |", text
        )

    def test_who_may_open_it(self):
        new = APP | {"access": [], "login": "built-in"}
        text = self.summarise({"recipes": APP}, {"recipes": new})
        self.assertIn("| `access` | friends | Only the platform admin |", text)
        self.assertIn(
            "| `login` | Authentik's login page is in front of the app (default) "
            "| The app has its own login with Authentik |",
            text,
        )

    def test_changed_app_shows_only_what_changed(self):
        text = self.summarise({"recipes": APP}, {"recipes": APP | {"memory": "1Gi", "storage": {"/data": "5Gi"}}})
        self.assertIn("### Changed app `recipes`", text)
        self.assertIn("| `memory` | 128Mi | 1Gi |", text)
        self.assertIn("| `storage` | Nothing is saved (default) | /data: 5Gi |", text)
        self.assertNotIn("`port`", text)

    def test_option_without_a_value_is_left_out(self):
        empty = APP | dict.fromkeys(("storage", "settings", "secrets", "internet", "user", "sharedMemory"))
        text = self.summarise({}, {"recipes": empty})
        self.assertIn("| `storage` | Nothing is saved (default) |", text)
        self.assertNotIn("### ", self.summarise({"recipes": APP}, {"recipes": empty}))

    def test_what_is_not_built_yet(self):
        path = "infrastructure/apps/chart/templates/_problems.tpl"
        repo = self.repo("after", {"recipes": APP}, [], {})
        (repo / path).parent.mkdir(parents=True)
        (repo / path).write_text((ROOT / path).read_text())
        text = summary.summarise(self.repo("before", {}, [], {}), repo)
        self.assertIn("Not built yet, so no app gets it: `statistics`", text)

    def test_removed_app(self):
        text = self.summarise({"recipes": APP, "stays": APP}, {"stays": APP})
        self.assertIn("### Removed app `recipes`", text)
        self.assertNotIn("stays`", text)

    def test_text_that_could_hold_a_secret(self):
        secret = "hunter2-hunter2"
        old = APP | {"settings": {"TOKEN": secret, "LANGUAGE": "en"}}
        new = APP | {
            "settings": {"TOKEN": f"{secret}-new", "LANGUAGE": "en"},
            "secrets": ["API_KEY"],
            "internet": {"all": secret},
            "outsideSandbox": secret,
            "backup": {"none": secret},
            "unknown": secret,
        }
        for before in ({}, {"recipes": old}):
            text = self.summarise(before, {"recipes": new})
            self.assertNotIn(secret, text)
            self.assertIn("API\\_KEY", text)
            self.assertIn("The whole internet", text)
        self.assertIn("| `settings` | LANGUAGE, TOKEN | TOKEN has another value |", text)

    def test_nightly_backup(self):
        secret = "hunter2-hunter2"
        stops = APP | {"backup": {"nightly": {"file": secret}}}
        stays = APP | {"backup": {"nightly": {"file": secret}, "staysUp": secret, "secondCopy": True}}
        text = self.summarise({"recipes": stops}, {"recipes": stays})
        self.assertIn(
            "| `backup` | Every night, and the app stops meanwhile "
            "| Every night, with a second copy, and the app stays up, with a reason |",
            text,
        )
        self.assertNotIn(secret, text)

    def test_every_option_has_a_default(self):
        """Fails when an option is added to the app file and not here."""
        rules = (ROOT / "infrastructure/apps/chart/templates/_problems.tpl").read_text()
        options = re.findall(r'"(\w+)"', re.search(r"\$optional := list (.*)", rules)[1])
        self.assertEqual(sorted(options), sorted(summary.DEFAULTS))

    def test_text_that_would_change_the_page(self):
        text = self.summarise({}, {"recipes": APP | {"owner": "<b>|[x](https://example.com)\n# Hi"}})
        self.assertIn(r"| `owner` | \<b\>\|\[x\](https://example.com) \# Hi |", text)


DELETED = "## ⚠️ Storage that would be deleted"
SPACES = item("ArtifactGenerator", "apps", "flux-system", FROM_PART, spec={"managedNamespaces": {"prune": False}})


def space(name: str) -> dict:
    result = item("Namespace", name)
    result["metadata"]["labels"] = {"source.extensions.fluxcd.io/generator": ""}
    return result


class Storage(Summary):
    apps = {"recipes": APP}

    def test_files_of_a_removed_app_are_kept(self):
        text = self.summarise(self.apps, {}, [*PART, SPACES, space("recipes"), claim()], [*PART, SPACES])
        self.assertNotIn(DELETED, text)
        self.assertIn("`recipes/data` (5 Gi) is no longer used. It stays until the platform admin deletes it", text)

    def test_unprotected_files(self):
        text = self.summarise(self.apps, self.apps, [claim(keep=None)], [])
        self.assertIn(DELETED, text)
        self.assertIn("`recipes/data` (5 Gi)", text)
        self.assertLess(text.index(DELETED), text.index("## Apps") if "## Apps" in text else len(text))

    def test_database_of_a_removed_app_keeps_running(self):
        text = self.summarise(self.apps, {}, [*PART, SPACES, space("recipes"), database()], [*PART, SPACES])
        self.assertNotIn(DELETED, text)
        self.assertIn("The database `recipes/database-1` (2 Gi) keeps running, also without its app", text)
        self.assertIn("| Taken after | 0.2 Gi | 1 cores | 2 Gi |", text)

    def test_unprotected_database(self):
        text = self.summarise(self.apps, self.apps, [database(keep=None)], [])
        self.assertIn(f"{DELETED}\n\nMerging this deletes the files in:\n\n- the database `recipes/database-1` (2 Gi)", text)
        self.assertIn("| Taken after | 0 Gi | 0 cores | 0 Gi |", text)

    def test_smaller_database(self):
        text = self.summarise(self.apps, self.apps, [database("2Gi")], [database("1Gi")])
        self.assertIn("the database `recipes/database-1` (2 Gi) can't be made smaller", text)
        self.assertIn("`spec.storage.size` from 2Gi to 1Gi", text)

    def test_keep_only_counts_for_the_job_that_reads_it(self):
        old = claim(keep=CHART_KEEPS, namespace="storage", by=FROM_PART)
        self.assertIn(DELETED, self.summarise({}, {}, [*PART, old], PART))
        old = claim(keep={"kustomize.toolkit.fluxcd.io/prune": "disabled"}, namespace="storage", by=FROM_PART)
        self.assertNotIn(DELETED, self.summarise({}, {}, [*PART, old], PART))

    def test_space_with_everything_in_it(self):
        old = [*PART, item("Namespace", "storage", by=FROM_PART), claim(namespace="storage")]
        old.append(item("HelmRelease", "app", "storage", FROM_PART))
        text = self.summarise({}, {}, old, PART)
        self.assertIn(DELETED, text)
        self.assertIn("the space `storage` with everything in it", text)
        self.assertNotIn("stays", text)
        self.assertIn("`storage/data` (5 Gi)", text)

    def test_spaces_of_apps_are_no_longer_kept(self):
        prunes = SPACES | {"spec": {"managedNamespaces": {"prune": True}}}
        old = [*PART, SPACES, space("recipes"), claim()]
        self.assertIn(DELETED, self.summarise(self.apps, {}, old, [*PART, prunes]))

    def test_kept_chart_keeps_what_it_installed(self):
        chart = item("HelmRelease", "app", "storage", FROM_PART, {"kustomize.toolkit.fluxcd.io/prune": "disabled"})
        old = [*PART, chart, claim(keep=None, namespace="storage")]
        self.assertNotIn(DELETED, self.summarise({}, {}, old, PART))
        self.assertIn(DELETED, self.summarise({}, {}, old, [*PART, chart]))

    def test_job_inside_a_platform_part(self):
        inner = item("Kustomization", "inner", "flux-system", FROM_PART, spec={"path": "./more/thing", "prune": True})
        old = claim(keep=None, namespace="storage", by="job/flux-system/inner")
        self.assertIn(DELETED, self.summarise({}, {}, [*PART, inner, old], [*PART, inner]))

    def test_job_that_never_removes_anything(self):
        never = [job("./infrastructure/storage", prune=False)]
        old = claim(keep=None, namespace="storage", by=FROM_PART)
        self.assertNotIn(DELETED, self.summarise({}, {}, [*never, old], never))
        self.assertIn(DELETED, self.summarise({}, {}, [*never, old], PART))

    def test_job_that_installs_itself(self):
        itself = item("Kustomization", "flux-system", "flux-system", "job/flux-system/flux-system", spec={"path": "x"})
        self.assertIn("Nothing that Flux installs changes", self.summarise({}, {}, [itself], [itself]))

    def test_storage_that_another_chart_takes_over(self):
        def installed_by(name, keep):
            chart = item("HelmRelease", name, "storage", FROM_PART)
            return [*PART, chart, claim(keep=keep, namespace="storage", by=f"chart/storage/{name}")]

        text = self.summarise({}, {}, installed_by("old", None), installed_by("new", None))
        self.assertIn(DELETED, text)
        self.assertNotIn(DELETED, self.summarise({}, {}, installed_by("old", CHART_KEEPS), installed_by("new", None)))

    def test_kind_that_storage_depends_on(self):
        old = item("CustomResourceDefinition", "volumes.example.com", by=FROM_PART)
        text = self.summarise({}, {}, [*PART, old], PART)
        self.assertIn(DELETED, text)
        self.assertIn("everything of the kind `volumes.example.com`", text)

    def test_lost_protection(self):
        text = self.summarise(self.apps, self.apps, [claim()], [claim(keep=None)])
        self.assertIn("PersistentVolumeClaim `recipes/data` is no longer protected", text)
        chart = item("HelmRelease", "app", "storage", FROM_PART, {"kustomize.toolkit.fluxcd.io/prune": "disabled"})
        text = self.summarise({}, {}, [*PART, chart], [*PART, item("HelmRelease", "app", "storage", FROM_PART)])
        self.assertIn("HelmRelease `storage/app` is no longer protected", text)

    def test_smaller(self):
        big, small = [claim("1Gi")], [claim("900Mi")]
        self.assertIn("can't be made smaller", self.summarise(self.apps, self.apps, big, small))
        self.assertNotIn("can't be made smaller", self.summarise(self.apps, self.apps, small, big))

    def test_storage_of_a_stateful_set(self):
        def old(policy):
            template = {"metadata": {"name": "data"}, "spec": {"resources": {"requests": {"storage": "2Gi"}}}}
            policy = {"whenDeleted": policy}
            spec = {"volumeClaimTemplates": [template], "persistentVolumeClaimRetentionPolicy": policy}
            return [*PART, pods("StatefulSet", "db", {}, replicas=2, **spec)]

        self.assertNotIn(DELETED, self.summarise({}, {}, old("Retain"), PART))
        text = self.summarise({}, {}, old("Delete"), PART)
        self.assertIn(DELETED, text)
        self.assertIn("`storage/data-db-1` (2 Gi)", text)
        charts = []
        for name in ("old", "new"):
            chart = item("HelmRelease", name, "storage", FROM_PART)
            database = old("Delete")[-1]
            database["metadata"]["labels"] = claim(namespace="storage", by=f"chart/storage/{name}")["metadata"]["labels"]
            charts.append([*PART, chart, database])
        self.assertIn(DELETED, self.summarise({}, {}, *charts))


class Platform(Summary):
    def change(self, old: list, new: list, **others) -> str:
        return self.summarise({}, {}, [*PART, *old], [*PART, *new], **others)

    def test_added_changed_and_removed(self):
        text = self.change(
            [pods("Deployment", "changes", {}), pods("Deployment", "goes", {}), pods("Deployment", "same", {})],
            [pods("Deployment", "changes", {}, image="example:2"), pods("Deployment", "comes", {}),
             pods("Deployment", "same", {})],
        )  # fmt: skip
        self.assertIn("### Platform part `storage`", text)
        self.assertIn("- **Added:** Deployment `storage/comes`", text)
        self.assertIn("- **Removed:** Deployment `storage/goes`", text)
        self.assertIn("- **Changed:** Deployment `storage/changes`", text)
        self.assertIn("`spec.template.spec.containers.app.image` from example:1 to example:2", text)
        self.assertNotIn("storage/same", text)

    def test_small_differences_that_matter(self):
        for old, new in ({}, None), ([], [{}]), ([{"name": "a"}, {"name": "b"}], [{"name": "b"}, {"name": "a"}]), (0, None):
            with self.subTest(old=old, new=new):
                before, after = (item("Rule", "a", "storage", FROM_PART, spec={"from": value}) for value in (old, new))
                self.assertIn("Rule `storage/a`: `spec.from", self.change([before], [after]))

    def test_removed_but_kept(self):
        kept = item("Role", "x", "storage", FROM_PART, {"kustomize.toolkit.fluxcd.io/prune": "disabled"})
        self.assertIn("Role `storage/x`, but it stays in the cluster", self.change([kept], []))

    def test_never_shows_values_that_could_be_secret(self):
        def files(value):
            return [
                item("Secret", "a", "storage", FROM_PART, stringData={"password": value, value: "x"}),
                item("ConfigMap", "b", "storage", FROM_PART, data={"image": value}),
                pods("Deployment", "c", {}, strategy=value),
                item("Bucket", "e", "storage", FROM_PART, spec=dict.fromkeys(("storage", "image", "version"), f"s3://a:{value}@b")),
                item("HelmRelease", "d", "storage", FROM_PART, spec={"values": {"image": value}}),
            ]

        text = self.change(files("hunter2-old"), files("hunter2-new"))
        self.assertNotIn("hunter2", text)
        self.assertIn("ConfigMap `storage/b`", text)

    def test_generated_secret_is_no_change(self):
        old, new = (item("Secret", "a", "storage", FROM_PART, data={"key": value}) for value in ("x", "y"))
        self.assertIn("Nothing that Flux installs changes", self.change([old], [new]))

    def test_version_labels_are_no_change(self):
        old, new = (pods("Deployment", "a", {}) for _ in range(2))
        for file, version in ((old, "1"), (new, "2")):
            file["metadata"]["labels"]["example.com/version"] = version
        self.assertIn("Nothing that Flux installs changes", self.change([old], [new]))

    def test_list_of_apps_that_the_render_script_adds(self):
        old, new = (
            item("ResourceSet", "apps", "flux-system", FROM_PART, spec={"inputs": [{"namespace": name}]})
            for name in ("a", "b")
        )
        self.assertIn("Nothing that Flux installs changes", self.change([old], [new]))

    def test_chart_for_apps_without_any_app(self):
        path = "infrastructure/apps/chart/templates/app.yaml"
        repos = [self.repo(name, {}, PART, {path: {"kind": name}}) for name in ("before", "after")]
        self.assertIn("The chart behind every app file changes", summary.summarise(*repos))

    def test_test_cluster_is_left_out(self):
        test_app = item("Deployment", "app", "hello-world", "chart/hello-world/app")
        chart = item("HelmRelease", "app", "hello-world", FROM_PART)
        text = self.change([], [test_app, chart], others={"tests/cluster/apps/hello-world/app.yaml": APP})
        self.assertIn("Nothing that Flux installs changes", text)
        sample = item("ConfigMap", "sample", "sample", FROM_PART)
        text = self.summarise({}, {}, [job("./tests/cluster/sample")], [job("./tests/cluster/sample"), sample])
        self.assertIn("Nothing that Flux installs changes", text)


MACHINE = yaml.safe_load((ROOT / "tests/cluster/nodes/test-node.yaml").read_text())
MACHINE |= {"memoryGB": 16, "cores": 4, "storageGB": 512}
DISK = [{"kind": "VolumeConfig", "name": "EPHEMERAL", "provisioning": {"maxSize": "20%"}}]


class Room(Summary):
    def room(self, new: list, machines: dict | None = None) -> str:
        repos = []
        for name, rendered in (("before", PART), ("after", [*PART, *new])):
            repos.append(self.repo(name, {}, rendered, machines or {}))
            shared = repos[-1] / "nodes/shared/control-plane.yaml"
            shared.parent.mkdir(parents=True, exist_ok=True)
            shared.write_text(yaml.safe_dump_all(DISK))
        return summary.summarise(*repos)

    def test_what_is_left(self):
        resources = {"requests": {"memory": "512Mi"}, "limits": {"memory": "1Gi", "cpu": "500m"}}
        new = [
            pods("Deployment", "a", resources, replicas=2),
            pods("DaemonSet", "b", {"limits": {"memory": "1Gi", "cpu": 1}}),
            claim("79Gi", namespace="storage", by=FROM_PART),
        ]
        text = self.room(new, {"nodes/box.yaml": MACHINE})
        # 80% of 512 GB, minus 2 GB for Talos, is 379.6 Gi
        self.assertIn("| The machine has | 16 Gi | 4 cores | 379.6 Gi |", text)
        self.assertIn("| Taken before | 0 Gi | 0 cores | 0 Gi |", text)
        self.assertIn("| Taken after | 2 Gi | 2 cores | 79 Gi |", text)
        self.assertIn("| **Left** | **14 Gi** | **2 cores** | **300.6 Gi** |", text)

    def test_storage_that_is_kept_is_still_taken(self):
        text = self.summarise({"recipes": APP}, {}, [claim()], [])
        self.assertIn("| Taken after | 0 Gi | 0 cores | 5 Gi |", text)

    def test_containers_that_start_first(self):
        def container(size, **others):
            return {"name": size, "resources": {"requests": {"memory": size}}, **others}

        first = [container("1Gi", restartPolicy="Always"), container("3Gi")]
        pod = pods("Deployment", "a", {"requests": {"memory": "1Gi"}})
        pod["spec"]["template"]["spec"]["initContainers"] = first
        # The first keeps running, beside the second and then beside the app
        self.assertIn("| Taken after | 4 Gi |", self.room([pod]))

    def test_other_ways_to_write_an_amount(self):
        for size, shown in (("1.073741824e+09", "1 Gi"), ("+1Gi", "1 Gi"), ("1024Mi", "1 Gi"), (None, "0 Gi")):
            with self.subTest(size):
                pod = pods("Deployment", "a", {"requests": {"memory": size}})
                self.assertIn(f"| Taken after | {shown} |", self.room([pod]))

    def test_too_little_left(self):
        text = self.room([claim("400Gi", namespace="storage", by=FROM_PART)], {"nodes/box.yaml": MACHINE})
        self.assertIn("**-20.4 Gi** ⚠️", text)

    def test_only_always_on_machines_count(self):
        away = MACHINE | {"role": "worker", "availability": "on-demand"}
        text = self.room([], {"nodes/box.yaml": MACHINE, "nodes/away.yaml": away})
        self.assertIn("| The machine has | 16 Gi |", text)

    def test_no_machine_yet(self):
        text = self.room([claim("5Gi", namespace="storage", by=FROM_PART)])
        self.assertIn("| Taken after | 0 Gi | 0 cores | 5 Gi |", text)
        self.assertIn("No machine has been added yet, so what is left isn't known", text)


if __name__ == "__main__":
    unittest.main()
