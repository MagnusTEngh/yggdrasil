#!/usr/bin/env python3
"""Restore one app from its backups, or open a temporary copy of it.

    nix develop -c scripts/restore.py list <name>
    nix develop -c scripts/restore.py start <name> [--backup <id>]
    nix develop -c scripts/restore.py finish <name>
    nix develop -c scripts/restore.py undo <name>
    nix develop -c scripts/restore.py copy <name> [--backup <id>]
    nix develop -c scripts/restore.py remove-copy <name>

It uses the cluster that kubectl is connected to.
See docs/reference/restore-script.md.
"""

import argparse
import json
import re
import shutil
import sys
import tempfile
import time
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from pathlib import Path

import yaml
from nodes import Problem, run

REPO = Path(__file__).resolve().parent.parent
CHART = REPO / "infrastructure" / "apps" / "chart"
POSTGRES_VERSIONS = REPO / "infrastructure" / "postgres-versions" / "versions.yaml"
ACCESS_GROUPS = REPO / "infrastructure" / "login" / "access-groups.yaml"

# On a volume with an app's old files: whose they are, and the claim that held them
OLD_FILES = "yggdrasil/old-files-of"
OLD_CLAIM = "yggdrasil/old-claim"
# On the nightly backup while "finish" deletes old data, because "undo" needs all of it
FINISHING = "yggdrasil/finishing-restore"
# On the space of a temporary copy: which app it is a copy of
COPY_OF = "yggdrasil/copy-of"
# What the app's database is called while its old data is kept
OLD_DATABASE = "old"

# Postgres keeps its log of changes beside the data, and stops when the volume is full
SPARE_MEGABYTES = 512


def say(text: str) -> None:
    """Tell the person what happens now."""
    print(text, flush=True)


def wait_until(done: Callable[[], bool], seconds: int, problem: str) -> None:
    """Wait until something is done, or say what the problem is."""
    deadline = time.monotonic() + seconds
    while not done():
        if time.monotonic() > deadline:
            raise Problem(problem)
        time.sleep(2)


def mebibytes(size: str) -> int:
    """Return a size as Kubernetes writes it, such as 5Gi, 300Mi or 1048576, in MiB."""
    match = re.fullmatch(r"(\d+)([KMGT]i)?", size)
    if not match:
        raise Problem(f"can't read the size {size}")
    unit = ["", "Ki", "Mi", "Gi", "Ti"].index(match[2] or "")
    return int(match[1]) * 1024**unit // 1024**2


class Space:
    """The space of an app instance, or of a temporary copy of one."""

    def __init__(self, name: str):
        self.name = name
        self.deployments = ["deployment/app"]
        self.selector = f"app={name}"
        # The Helm release to pause during a restore, if Flux would start the app again
        self.release = ""
        if name == "login":
            # Not made by the chart: infrastructure/login/authentik.yaml
            self.deployments = ["deployment/authentik-server", "deployment/authentik-worker"]
            self.selector = "app.kubernetes.io/name=authentik"
            self.release = "authentik"

    def kubectl(self, *arguments: str) -> str:
        """Run kubectl in this space and return what it prints."""
        return run("kubectl", "--namespace", self.name, *arguments)

    def get(self, *arguments: str) -> dict:
        """Return something in this space, or nothing if it isn't there."""
        return json.loads(self.kubectl("get", *arguments, "--ignore-not-found", "--output", "json") or "{}")

    def apply(self, *items: dict) -> None:
        """Make these, or change them if they are there."""
        files = json.dumps({"apiVersion": "v1", "kind": "List", "items": items})
        run("kubectl", "--namespace", self.name, "apply", "--server-side", "--filename", "-", text=files)

    # --- The app ---

    def stop_app(self) -> None:
        """Stop the app. Flux leaves it stopped, because the chart for apps says nothing about it."""
        self.pause_release(True)
        self.kubectl("scale", *self.deployments, "--replicas=0")
        self.kubectl("wait", "pod", "--selector", self.selector, "--for=delete", "--timeout=5m",
                     "--field-selector", "status.phase!=Failed,status.phase!=Succeeded")  # fmt: skip
        # Kubernetes doesn't let go of a volume while a pod has it, also one that has ended
        for phase in ("Succeeded", "Failed"):
            self.kubectl("delete", "pod", "--field-selector", f"status.phase={phase}", "--timeout=2m")

    def start_app(self) -> None:
        """Start the app and wait until it is ready."""
        self.kubectl("scale", *self.deployments, "--replicas=1")
        for deployment in self.deployments:
            self.kubectl("rollout", "status", deployment, "--timeout=10m")
        self.pause_release(False)

    def pause_release(self, paused: bool) -> None:
        """Keep Flux from starting the app while it has to stay stopped, or let it again."""
        if self.release:
            run("kubectl", "--namespace", "flux-system", "patch", "helmrelease", self.release, "--type=merge",
                "--patch", json.dumps({"spec": {"suspend": paused}}))  # fmt: skip

    def pause_backups(self, paused: bool) -> None:
        """Keep the nightly backup from running, or let it run again."""
        self.kubectl("patch", "cronjob/backup", "--patch", json.dumps({"spec": {"suspend": paused}}))

    def backups_paused(self) -> bool:
        """Whether the nightly backup is kept from running, as it is during a restore."""
        return self.get("cronjob/backup")["spec"].get("suspend", False)

    def mark_finishing(self, finishing: bool) -> None:
        """Remember that the old data is being deleted, or forget it."""
        change = {"metadata": {"annotations": {FINISHING: "true" if finishing else None}}}
        self.kubectl("patch", "cronjob/backup", "--patch", json.dumps(change))

    def finishing(self) -> bool:
        """Whether some of the old data may be deleted already."""
        return FINISHING in self.get("cronjob/backup")["metadata"].get("annotations", {})

    def busy(self) -> list[str]:
        """Return the backups and restores that haven't ended, also one that waits for its second try."""
        return [
            job["metadata"]["name"] for job in self.get("jobs")["items"]
            if job["spec"]["template"]["spec"].get("serviceAccountName") == "backup" and not result_of(job)
        ]  # fmt: skip

    # --- The job in infrastructure/apps/chart/templates/restore.yaml ---

    def restore_job(self) -> dict:
        """Return the job that the chart made for restores, which never runs by itself."""
        found = self.get("cronjob/restore")
        if not found:
            raise Problem(f"{self.name} has no nightly backup, or isn't an app from an app file")
        return found["spec"]["jobTemplate"]

    def claims(self) -> list[str]:
        """Return the names of the app's volume claims, one for each folder."""
        volumes = self.restore_job()["spec"]["template"]["spec"]["volumes"]
        return [volume["persistentVolumeClaim"]["claimName"] for volume in volumes if "persistentVolumeClaim" in volume]

    def job_log(self, name: str) -> str:
        """Return what a job printed."""
        log = ""
        for pod in self.get("pods", "--selector", f"job-name={name}")["items"]:
            status = pod["status"]
            for container in [*status.get("initContainerStatuses", []), *status.get("containerStatuses", [])]:
                # kubectl gives an error for one that never started, such as after an earlier one failed
                if "waiting" not in container["state"]:
                    log += self.kubectl("logs", pod["metadata"]["name"], "--container", container["name"])
        return log

    def run_job(self, name: str, job: dict) -> str:
        """Run a job, remove it if it worked, and return its log."""
        self.kubectl("delete", "job", name, "--ignore-not-found", "--cascade=foreground")
        self.apply({"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": name}, "spec": job["spec"]})

        # The job has a time limit of its own
        wait_until(lambda: bool(result_of(self.get("job", name))), 5 * 3600, f"the job {name} doesn't end")
        log = self.job_log(name)
        if result_of(self.get("job", name)) == "Failed":
            raise Problem(f"the job {name} failed:\n{log.strip()}")
        self.kubectl("delete", "job", name)
        return log

    def ask_store(self, step: str, backup: str = "latest") -> str:
        """Run a step of backup.sh that only looks into the store, and return what it prints."""
        job = self.restore_job()
        pod = job["spec"]["template"]["spec"]
        container = next(item for item in [*pod.pop("initContainers", []), *pod["containers"]] if item["name"] == "restore")
        container["args"][-1] = step
        # Not the app's own files, which it has no use for. The login has the script in a volume.
        container["volumeMounts"] = [mount for mount in container["volumeMounts"] if mount["name"] in ("work", "script")]
        pod["volumes"] = [volume for volume in pod["volumes"] if volume["name"] in ("work", "script")]
        pod["containers"] = [with_backup(container, backup)]
        return self.run_job(f"look-into-backups-{step}", job)

    def find_backup(self, backup: str) -> tuple[str, int]:
        """Return the full ID of a backup, and how many MiB its database took."""
        log = self.ask_store("find", backup)
        match = re.search(r"^found backup=([0-9a-f]+) database-size=(\d+|none)$", log, re.MULTILINE)
        if not match:
            raise Problem(f"can't read the backup:\n{log.strip()}")
        if self.has_database() and match[2] == "none":
            raise Problem("this backup has no database. The app got one later, so choose a newer backup.")
        return match[1], 0 if match[2] == "none" else int(match[2]) // 1024**2 + 1

    def fill(self, backup: str) -> None:
        """Put a backup in the empty storage and database."""
        job = self.restore_job()
        pod = job["spec"]["template"]["spec"]
        for containers in (pod.get("initContainers", []), pod["containers"]):
            containers[:] = [with_backup(item, backup) if item["name"] == "restore" else item for item in containers]
        for line in self.run_job("restore", job).splitlines():
            # What backup.sh says about a folder that isn't in the backup
            if line.startswith("This backup is older than"):
                say(line)

    # --- The database ---

    def has_database(self) -> bool:
        """Whether the backup covers a database."""
        volumes = self.restore_job()["spec"]["template"]["spec"]["volumes"]
        return any(volume["name"] == "database" for volume in volumes)

    def in_database(self, *command: str) -> str:
        """Run a command where the database runs, as the one who may do everything there."""
        pods = self.get("pods", "--selector", "cnpg.io/cluster=database,cnpg.io/instanceRole=primary")["items"]
        if not pods:
            raise Problem(f"the database of {self.name} doesn't run")
        return self.kubectl("exec", pods[0]["metadata"]["name"], "--container", "postgres", "--", *command)

    def ask_database(self, question: str, database: str = "postgres") -> str:
        """Ask the database something and return only the answer."""
        return self.in_database("psql", "--no-psqlrc", "--quiet", "--tuples-only", "--no-align",
                                "--set", "ON_ERROR_STOP=1", "--dbname", database, "--command", question).strip()  # fmt: skip

    def database_exists(self, database: str) -> bool:
        """Whether there is a database with this name."""
        return bool(self.ask_database(f"select 1 from pg_database where datname = '{database}'"))

    def disconnect(self, database: str) -> None:
        """End what is still connected, because it would block a new name."""
        self.ask_database(f"select pg_terminate_backend(pid) from pg_stat_activity where datname = '{database}'")

    def extensions_by_admin(self, database: str) -> list[str]:
        """Return the extensions that the app can't add itself."""
        return self.ask_database(
            "select extname from pg_extension join pg_available_extension_versions on name = extname "
            "and version = extversion where superuser and not trusted", database,
        ).split()  # fmt: skip

    def add_extensions(self, extensions: list[str]) -> None:
        """Add extensions to the app's new database."""
        for extension in extensions:
            self.ask_database(f'create extension "{extension}"', "app")

    # --- Old files, on volumes that nothing uses ---

    def old_volumes(self) -> list[dict]:
        """Return the volumes with the app's old files."""
        found = run("kubectl", "get", "persistentvolumes", "--selector", f"{OLD_FILES}={self.name}", "--output", "json")
        return json.loads(found)["items"]

    def old_data(self) -> bool:
        """Whether the data from before a restore is still kept."""
        return bool(self.old_volumes()) or (self.has_database() and self.database_exists(OLD_DATABASE))


def result_of(job: dict) -> str:
    """Return Complete or Failed, or nothing while a job isn't done."""
    conditions = job.get("status", {}).get("conditions", [])
    ends = [item["type"] for item in conditions if item["type"] in ("Complete", "Failed") and item["status"] == "True"]
    return ends[0] if ends else ""


@contextmanager
def if_it_fails(advice: str) -> Iterator[None]:
    """Add what to do next to a problem, also when the person stops the script."""
    try:
        yield
    except (Problem, KeyboardInterrupt) as problem:
        raise Problem(f"{str(problem).strip() or 'stopped halfway'}\n\n{advice}") from None


def with_backup(container: dict, backup: str) -> dict:
    """Return a container of the restore job that uses this backup."""
    others = [item for item in container["env"] if item["name"] != "BACKUP"]
    return container | {"env": [*others, {"name": "BACKUP", "value": backup}]}


def patch_volume(volume: str, change: dict) -> None:
    """Change a volume."""
    run("kubectl", "patch", "persistentvolume", volume, "--type=merge", "--patch", json.dumps(change))


def volume_gone(volume: str) -> bool:
    """Whether a volume and its files are deleted."""
    return not run("kubectl", "get", "persistentvolume", volume, "--ignore-not-found", "--output", "name")


def check_database_room(app: Space, needed: int) -> None:
    """Refuse a restore that would fill the database's volume, where the old data stays too."""
    answer = app.in_database("df", "--output=avail", "--block-size=1M", "/var/lib/postgresql/data")
    free = int(answer.split()[-1])
    if free < needed + SPARE_MEGABYTES:
        raise Problem(
            f"the database's storage has {free} MB free, but the restore needs {needed + SPARE_MEGABYTES} MB, "
            "because the old data stays there until you confirm. Write a larger database.storage in the app file first, "
            "or for the login in infrastructure/login/database.yaml."
        )


def check_disk_room(needed: int) -> None:
    """Refuse new volumes that don't fit on the disk, where the old ones stay too."""
    found = json.loads(run("kubectl", "get", "lvmnodes.local.openebs.io", "--all-namespaces", "--output", "json"))
    free = [mebibytes(group["free"]) for node in found["items"]
            for group in node.get("volumeGroups") or [] if group["name"] == "apps"]  # fmt: skip
    if max(free, default=0) < needed:
        raise Problem(f"the disk has {max(free, default=0)} MB left for storage, but this needs {needed} MB")


def claim_size(claim: dict) -> int:
    """Return how many MiB a volume claim asks for."""
    return mebibytes(claim["spec"]["resources"]["requests"]["storage"])


def clean_claim(claim: dict) -> dict:
    """Return a volume claim as it was before it got its volume."""
    metadata = claim["metadata"]
    kept = {key: value for key, value in metadata.get("annotations", {}).items() if "kubernetes.io/" not in key}
    spec = {key: value for key, value in claim["spec"].items() if key != "volumeName"}
    return {
        "apiVersion": "v1",
        "kind": "PersistentVolumeClaim",
        "metadata": {"name": metadata["name"], "labels": metadata.get("labels", {}), "annotations": kept},
        "spec": spec,
    }


def list_backups(app: Space) -> None:
    """Show the app's backups."""
    say(app.ask_store("list"))


def start(app: Space, backup: str) -> None:
    """Restore the app, and keep its old data."""
    if app.old_data():
        raise Problem(f"the old data of an earlier restore is still there. Run finish or undo for {app.name} first.")
    say("Looking for the backup...")
    backup, database_size = app.find_backup(backup)
    claims = [app.get("persistentvolumeclaim", name) for name in app.claims()]
    if not all(claim and claim["spec"].get("volumeName") for claim in claims):
        raise Problem("some of the app's storage was never made. Start the app once first.")
    if app.has_database():
        check_database_room(app, database_size)
    check_disk_room(sum(map(claim_size, claims)))
    app.mark_finishing(False)
    advice = (
        "The restore isn't done, and nothing is lost. "
        f"To go back to how it was, run: scripts/restore.py undo {app.name}"
    )
    with if_it_fails(advice):
        app.pause_backups(True)
        busy = app.busy()
        if busy:
            app.pause_backups(False)
    if busy:
        raise Problem(f"{busy[0]} runs now. Try again when it is done.")

    with if_it_fails(advice):
        say(f"Stopping {app.name}...")
        app.stop_app()
        say("Putting its old data aside...")
        for claim in claims:
            put_files_aside(app, claim)
        if app.has_database():
            app.disconnect("app")
            app.ask_database(f"alter database app rename to {OLD_DATABASE}")
            app.ask_database("create database app owner app")
            app.add_extensions(app.extensions_by_admin(OLD_DATABASE))
        say(f"Restoring backup {backup[:8]}...")
        app.fill(backup)
        say(f"Starting {app.name}...")
        app.start_app()
        app.pause_backups(False)
    say(
        f"\nDone. Open {app.name} and check it, together with the app owner. Its old data is kept until you run one of these:\n"
        f"  scripts/restore.py finish {app.name}   deletes the old data, when all is well\n"
        f"  scripts/restore.py undo {app.name}     brings the old data back, and deletes what was restored"
    )


def put_files_aside(app: Space, claim: dict) -> None:
    """Keep a volume with its files, and make the app a new, empty one."""
    volume = claim["spec"]["volumeName"]
    old = clean_claim(claim)
    # Kept on the volume itself, so that undo works whatever happens next
    patch_volume(volume, {
        "metadata": {"labels": {OLD_FILES: app.name}, "annotations": {OLD_CLAIM: json.dumps(old)}},
        "spec": {"persistentVolumeReclaimPolicy": "Retain"},
    })  # fmt: skip
    app.kubectl("delete", "persistentvolumeclaim", old["metadata"]["name"], "--timeout=5m")
    app.apply(old)


def finish(app: Space) -> None:
    """Delete the old data."""
    if not app.old_data() and not app.finishing():
        raise Problem(f"there is no old data of {app.name}")
    if app.backups_paused():
        raise Problem(f"the restore of {app.name} isn't done. Run undo instead.")
    app.mark_finishing(True)
    if app.has_database():
        app.ask_database(f"drop database if exists {OLD_DATABASE} with (force)")
    for volume in app.old_volumes():
        # The storage driver deletes a volume without a claim when it sees this
        name = volume["metadata"]["name"]
        patch_volume(name, {"spec": {"persistentVolumeReclaimPolicy": "Delete"}})
        wait_until(lambda name=name: volume_gone(name), 120, f"the volume {name} isn't deleted")
    app.mark_finishing(False)
    say(f"Done. The old data of {app.name} is deleted.")


def undo(app: Space) -> None:
    """Bring the old data back, and delete what was restored."""
    if app.finishing():
        raise Problem(f"finish already deleted some of the old data of {app.name}. Run finish again.")
    if not app.old_data() and not app.backups_paused():
        raise Problem(f"there is no restore of {app.name} to undo")
    app.pause_backups(True)
    say(f"Stopping {app.name}...")
    app.stop_app()
    app.kubectl("delete", "job", "restore", "--ignore-not-found", "--cascade=foreground")
    say("Bringing its old data back...")
    for volume in app.old_volumes():
        bring_files_back(app, volume)
    if app.has_database() and app.database_exists(OLD_DATABASE):
        app.ask_database("drop database if exists app with (force)")
        app.disconnect(OLD_DATABASE)
        app.ask_database(f"alter database {OLD_DATABASE} rename to app")
    say(f"Starting {app.name}...")
    app.start_app()
    app.pause_backups(False)
    say(f"Done. {app.name} is back to how it was before the restore.")


def bring_files_back(app: Space, volume: dict) -> None:
    """Give the app its old volume again."""
    name = volume["metadata"]["name"]
    old = json.loads(volume["metadata"]["annotations"][OLD_CLAIM])
    claim_name = old["metadata"]["name"]
    claim = app.get("persistentvolumeclaim", claim_name)
    # The restore can have stopped before it took this volume away. A claim that is being
    # deleted still has it, but not for long.
    if claim.get("spec", {}).get("volumeName") != name or "deletionTimestamp" in claim["metadata"]:
        app.kubectl("delete", "persistentvolumeclaim", claim_name, "--ignore-not-found", "--timeout=5m")
        # Kept for a claim with this name, also if Flux makes that before this script does.
        # Without a uid, because the new claim has another one than the old:
        # https://kubernetes.io/docs/concepts/storage/persistent-volumes/#reserving-a-persistentvolume
        reserved = {"apiVersion": "v1", "kind": "PersistentVolumeClaim", "namespace": app.name, "name": claim_name}
        patch_volume(name, {"spec": {"claimRef": reserved | {"uid": None, "resourceVersion": None}}})
        app.apply(old)
        app.kubectl("wait", "persistentvolumeclaim", claim_name, "--for=jsonpath={.spec.volumeName}=" + name, "--timeout=2m")
        app.kubectl("wait", "persistentvolumeclaim", claim_name, "--for=jsonpath={.status.phase}=Bound", "--timeout=2m")
    patch_volume(name, {
        "metadata": {"labels": {OLD_FILES: None}, "annotations": {OLD_CLAIM: None}},
        "spec": {"persistentVolumeReclaimPolicy": "Delete"},
    })  # fmt: skip


def copy(app: Space, backup: str, apps: Path) -> None:
    """Restore the app as a temporary copy in a space of its own."""
    app.restore_job()
    path = apps / app.name / "app.yaml"
    if not path.is_file():
        raise Problem(f"{path} is missing")
    if yaml.safe_load(path.read_text()).get("database") == "outside":
        raise Problem("its database runs outside the cluster and isn't in the backup, so a copy would show nothing")
    new = Space(f"{app.name}-copy")
    if run("kubectl", "get", "namespace", new.name, "--ignore-not-found", "--output", "name"):
        raise Problem(f"{new.name} is already there. If it is an earlier copy, run remove-copy for {app.name} first.")
    say("Looking for the backup...")
    backup, _ = app.find_backup(backup)
    items = render_copy(path, app.name, new.name)
    check_disk_room(
        sum(claim_size(item) for item in items if item["kind"] == "PersistentVolumeClaim")
        + sum(mebibytes(item["spec"]["storage"]["size"]) for item in items if item["kind"] == "Cluster")
    )

    with if_it_fails(
        f"The copy isn't done. {app.name} itself wasn't touched. "
        f"To remove what was made, run: scripts/restore.py remove-copy {app.name}"
    ):
        say(f"Making {new.name}...")
        labels = {COPY_OF: app.name, "pod-security.kubernetes.io/enforce": "restricted"}
        new.apply({"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": new.name, "labels": labels}})
        secrets = [app.get("secret", name) for name in ("backup", "secrets")]
        new.apply(
            # Lets the restore reach the store: infrastructure/apps/backup-access.yaml
            {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": "backup"}},
            *({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": secret["metadata"]["name"]}, "data": secret["data"]}
              for secret in secrets if secret),
            *items,
        )  # fmt: skip
        if new.has_database():
            new.kubectl("wait", "clusters.postgresql.cnpg.io/database", "--for=condition=Ready", "--timeout=10m")
            new.add_extensions(app.extensions_by_admin("app"))
        say(f"Restoring backup {backup[:8]}...")
        new.fill(backup)
        say(f"Starting {new.name}...")
        new.start_app()
        new.apply(*visit_helper(new, items))
        new.kubectl("wait", "pod/open", "--for=condition=Ready", "--timeout=2m")
    say(
        "\nDone. To open the copy at http://localhost:8080, leave this running:\n"
        f"  kubectl --namespace {new.name} port-forward pod/open 8080\n"
        f"Then remove it with: scripts/restore.py remove-copy {app.name}"
    )


def visit_helper(new: Space, items: list[dict]) -> list[dict]:
    """Return what passes on visits to a temporary copy.

    kubectl can't open an app in the sandbox itself:
    https://docs.cloud.google.com/kubernetes-engine/docs/concepts/sandbox-pods#limitations
    """
    job = next(item for item in items if item["kind"] == "CronJob" and item["metadata"]["name"] == "restore")
    pod = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]
    # Already downloaded for the restore, and has nc
    image = (pod.get("initContainers") or pod["containers"])[0]["image"]
    visitor, app = {"yggdrasil/opens-copy": "true"}, {"app": new.name}
    container = {
        "name": "open",
        "image": image,
        "command": ["nc", "-lk", "-p", "8080", "-e", "nc", "app", "80"],
        "resources": {"requests": {"cpu": "10m", "memory": "16Mi"}, "limits": {"cpu": "500m", "memory": "64Mi"}},
        "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}},
    }
    return [
        {
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": {"name": "open", "labels": visitor},
            "spec": {
                "automountServiceAccountToken": False,
                "enableServiceLinks": False,
                "securityContext": {
                    "runAsNonRoot": True,
                    "runAsUser": 10001,
                    "seccompProfile": {"type": "RuntimeDefault"},
                },
                "containers": [container],
            },
        },
        # infrastructure/apps/keep-apart.yaml closes everything else
        {
            "apiVersion": "cilium.io/v2",
            "kind": "CiliumNetworkPolicy",
            "metadata": {"name": "open"},
            "specs": [
                {"endpointSelector": {"matchLabels": visitor}, "egress": [{"toEndpoints": [{"matchLabels": app}]}]},
                {"endpointSelector": {"matchLabels": app}, "ingress": [{"fromEndpoints": [{"matchLabels": visitor}]}]},
            ],
        },
    ]


def render_copy(path: Path, name: str, copy_name: str) -> list[dict]:
    """Return the Kubernetes files of a temporary copy, which starts stopped."""
    with tempfile.TemporaryDirectory() as folder:
        chart = Path(folder) / "chart"
        shutil.copytree(CHART, chart)
        # As infrastructure/apps/find-apps.yaml does
        shutil.copyfile(path, chart / "app.yaml")
        shutil.copyfile(POSTGRES_VERSIONS, chart / "postgres-versions.yaml")
        shutil.copyfile(ACCESS_GROUPS, chart / "access-groups.yaml")
        rendered = run("helm", "template", "app", chart, "--namespace", copy_name, "--set", f"copyOf={name}")
    items = [item for item in yaml.safe_load_all(rendered) if item]
    for item in items:
        if item["kind"] == "Deployment":
            item["spec"]["replicas"] = 0
    return items


def remove_copy(app: Space) -> None:
    """Delete the temporary copy with everything in it."""
    name = f"{app.name}-copy"
    found = json.loads(run("kubectl", "get", "namespace", name, "--ignore-not-found", "--output", "json") or "{}")
    if not found:
        raise Problem(f"there is no copy of {app.name}")
    if found["metadata"].get("labels", {}).get(COPY_OF) != app.name:
        raise Problem(f"{name} is an app of its own, not a temporary copy")
    say(f"Removing {name}...")
    run("kubectl", "delete", "namespace", name, "--timeout=5m")
    say(f"Done. The copy is deleted. {app.name} itself wasn't touched.")


ACTIONS = {
    "list": (list_backups, "show the app's backups"),
    "start": (start, "restore the app, and keep its old data"),
    "finish": (finish, "delete the old data, when the restored app works"),
    "undo": (undo, "bring the old data back, and delete what was restored"),
    "copy": (copy, "restore a temporary copy beside the app"),
    "remove-copy": (remove_copy, "delete the temporary copy"),
}


def main() -> int:
    """Do what was asked and return an exit code."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parts = parser.add_subparsers(dest="action", required=True)
    for action, (_, meaning) in ACTIONS.items():
        part = parts.add_parser(action, help=meaning)
        part.add_argument("name", help="the app instance, which is the name of its folder")
    for action in ("start", "copy"):
        parts.choices[action].add_argument("--backup", default="latest", help="the ID of an older backup, from list")
    parts.choices["copy"].add_argument(
        "--apps", type=Path, default=REPO / "apps", help="the folder with app files, if it isn't apps/"
    )
    options = vars(parser.parse_args())
    act, _ = ACTIONS[options.pop("action")]
    try:
        act(Space(options.pop("name")), **options)
    except Problem as problem:
        print(f"error: {problem}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
