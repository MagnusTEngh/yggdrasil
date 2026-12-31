#!/usr/bin/env python3
"""Tests of what the nightly backup, the weekly restore check and a restore do with an
app's files and database, without a cluster.
The scripts that run in the cluster use stores and a Postgres in temporary folders here.
Stopping and starting the app, and scripts/restore.py, are tested on the test cluster.

    nix develop -c tests/backup/test_backup.py
"""

import json
import os
import shutil
import subprocess
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
SCRIPTS = ROOT / "infrastructure" / "apps" / "chart" / "files"
# Not the one of nix develop, which is closed to the other user that runs Postgres below
TEMPORARY = "/tmp"


class AppWithFiles(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir=TEMPORARY)
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.pod = self.folder / "pod"
        (self.pod / "work").mkdir(parents=True)
        self.note = self.pod / "files" / "data" / "note"
        self.note.parent.mkdir(parents=True)
        self.note.write_text("keep me")
        self.secret = {
            "RESTIC_REPOSITORY": str(self.folder / "store" / "notes"),
            "RESTIC_PASSWORD": "fake-password",
        }

    def run_script(self, step: str, script: str = "backup.sh", **more: str) -> subprocess.CompletedProcess:
        """Runs a step as the pod does, with the app's secret as its environment."""
        environment = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.folder),
            "RESTIC_CACHE_DIR": str(self.pod / "work" / "cache"),
            "APP": "notes",
            **self.secret,
            **more,
        }
        # Without input, restic fails instead of asking for a password
        return subprocess.run(
            ["sh", SCRIPTS / script, step],
            cwd=self.pod, env=environment, stdin=subprocess.DEVNULL, capture_output=True, text=True,
        )  # fmt: skip

    def back_up(self, **more: str):
        for step in ("prepare", "copy"):
            result = self.run_script(step, **more)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def restic(self, *arguments: str, store: str = "store", password: str = "fake-password") -> str:
        """Looks at a store like the platform admin would."""
        return subprocess.run(
            ["restic", "--no-cache", "--repo", self.folder / store / "notes", *arguments],
            env={"PATH": os.environ["PATH"], "RESTIC_PASSWORD": password},
            capture_output=True, text=True, check=True,
        ).stdout  # fmt: skip

    def ages(self) -> list[int]:
        """How many days old each backup is."""
        found = json.loads(self.restic("snapshots", "--json"))
        return sorted((datetime.now() - datetime.fromisoformat(item["time"][:19])).days for item in found)


    def has_room(self, free: int) -> dict[str, str]:
        """Lets a script see a disk of 100 GB with this much free, in kB."""
        tools = self.folder / "tools"
        tools.mkdir(exist_ok=True)
        df = tools / "df"
        df.write_text(
            "#!/bin/sh\necho Filesystem 1024-blocks Used Available Capacity Mounted on\n"
            f"echo /dev/vda6 100000000 {100_000_000 - free} {free} 50% /backup/work\n"
        )
        df.chmod(0o755)
        return {"PATH": f"{tools}:{os.environ['PATH']}"}


class Backup(AppWithFiles):
    def test_files_can_be_restored(self):
        self.back_up()
        self.restic("restore", "latest", "--target", str(self.folder / "restored"))
        restored = list((self.folder / "restored").rglob("note"))
        self.assertEqual([file.read_text() for file in restored], ["keep me"])

    def test_the_store_cannot_read_the_files(self):
        self.back_up()
        stored = [file.read_bytes() for file in (self.folder / "store").rglob("*") if file.is_file()]
        self.assertTrue(stored)
        self.assertFalse(any(b"keep me" in data or b"note" in data for data in stored))
        with self.assertRaises(subprocess.CalledProcessError):
            self.restic("snapshots", password="password-of-another-app")

    def test_a_lock_that_was_left_behind(self):
        self.back_up()
        locks = self.folder / "store" / "notes" / "locks"
        # A check locks out everything else, as removing old backups does
        check = subprocess.Popen(
            ["restic", "--no-cache", "check"],
            env={"PATH": os.environ["PATH"], **self.secret}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )  # fmt: skip
        while not list(locks.iterdir()):
            self.assertIsNone(check.poll(), "the check ended before it could be killed")
        check.kill()
        check.wait()
        self.back_up()

    def test_a_second_night_adds_a_backup(self):
        self.back_up()
        self.note.write_text("changed")
        self.back_up()
        self.assertEqual(len(self.ages()), 2)

    def test_old_backups_are_removed(self):
        self.assertEqual(self.run_script("prepare").returncode, 0)
        old = [1, 2, 3, 4, 5, 6, 9, 10, 11, 12, 13, 14, 15, 60, 61, 62, 63, 120, 200, 300]

        def back_up_then(days: int):
            # As if the app had another folder then, which must not keep them forever
            folder = "files/data" if days > 100 else "files"
            time = (datetime.now() - timedelta(days=days)).strftime("%Y-%m-%d %H:%M:%S")
            self.assertEqual(self.old_backup(time, folder).returncode, 0)

        with ThreadPoolExecutor(4) as pool:
            list(pool.map(back_up_then, old))
        self.back_up()
        kept = self.ages()
        self.assertEqual([age for age in kept if age < 7], [0, 1, 2, 3, 4, 5, 6], "daily for 7 days")
        self.assertEqual([age for age in kept if age > 190], [], "nothing older")
        # Seven days in a row touch one or two weeks, and four touch one or two months.
        # The last day of a month can be among the seven, and is kept as the monthly one.
        self.assertIn(len([age for age in kept if 9 <= age <= 15]), (1, 2, 3), "weekly for a month")
        self.assertIn(len([age for age in kept if 60 <= age <= 63]), (1, 2), "monthly for 6 months")
        self.assertIn(120, kept, "monthly for 6 months")

    def old_backup(self, time: str, folder: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["restic", "--no-cache", "backup", "--host", "notes", "--time", time, folder],
            cwd=self.pod, env={"PATH": os.environ["PATH"], **self.secret}, capture_output=True,
        )  # fmt: skip

    def test_the_app_may_start_once_its_files_are_copied(self):
        copied = self.pod / "work" / "copied"
        self.assertEqual(self.run_script("prepare").returncode, 0)
        self.assertFalse(copied.exists())
        # Its second copy comes later and fails here
        self.assertNotEqual(self.run_script("copy", SECOND_COPY="true").returncode, 0)
        self.assertTrue(copied.exists())

    def expect_problem(self, expected: str, **more: str):
        """A mistake must be found before the app is stopped."""
        result = self.run_script("prepare", **more)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(expected, result.stderr)

    def test_missing_secret(self):
        self.expect_problem("RESTIC_PASSWORD is missing", RESTIC_PASSWORD="")

    def test_wrong_password(self):
        self.back_up()
        self.expect_problem("wrong password", RESTIC_PASSWORD="another")
        # It must not have made a new, empty store
        self.assertEqual(len(self.ages()), 1)

    def test_the_folder_of_another_app(self):
        self.expect_problem("must end with /notes", RESTIC_REPOSITORY=str(self.folder / "store" / "other-notes"))

    def second(self) -> dict[str, str]:
        return {
            "SECOND_COPY": "true",
            "SECOND_REPOSITORY": str(self.folder / "second" / "notes"),
            "SECOND_PASSWORD": "second-password",
        }

    def test_second_copy(self):
        self.back_up(**self.second())
        self.back_up(**self.second())
        copies = self.restic("snapshots", "--json", store="second", password="second-password")
        self.assertEqual(len(json.loads(copies)), 2)

    def test_no_second_copy_unless_asked(self):
        self.back_up(**{**self.second(), "SECOND_COPY": ""})
        self.assertFalse((self.folder / "second").exists())

    def test_backs_up_even_if_the_second_store_does_not_open(self):
        self.back_up(**self.second())
        wrong = {**self.second(), "SECOND_PASSWORD": "another"}
        self.assertEqual(self.run_script("prepare", **wrong).returncode, 0)
        self.assertNotEqual(self.run_script("copy", **wrong).returncode, 0)
        self.assertEqual(self.ages(), [0, 0])

    def test_second_copy_without_its_secret(self):
        self.expect_problem("SECOND_REPOSITORY is missing", **{**self.second(), "SECOND_REPOSITORY": ""})


class RestoreCheck(AppWithFiles):
    """The weekly proof that the newest backup can be restored."""

    def setUp(self):
        super().setUp()
        self.back_up()
        # The check runs in a pod of its own, which has none of the app's files
        self.pod = self.folder / "check"
        (self.pod / "work").mkdir(parents=True)
        self.room = self.has_room(free=50_000_000)

    def check(self, **more: str) -> subprocess.CompletedProcess:
        return self.run_script("check", **{**self.room, "FOLDERS": "/cache /data", "FILE": "note", **more})

    def expect_failure(self, expected: str, **more: str):
        result = self.check(**more)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(expected, result.stderr)

    def test_a_good_backup_passes(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_backup_without_the_named_file(self):
        self.expect_failure("notes/index.json is not in the newest backup", FILE="notes/index.json")

    def test_only_the_newest_backup_counts(self):
        self.pod = self.folder / "pod"
        self.note.rename(self.note.with_name("other"))
        self.back_up()
        self.pod = self.folder / "check"
        self.expect_failure("note is not in the newest backup")

    def test_a_folder_with_the_name_of_the_file(self):
        self.expect_failure("data is not in the newest backup", FOLDERS="/", FILE="data")

    def test_a_damaged_backup(self):
        self.pod = self.folder / "pod"
        self.note.write_bytes(os.urandom(100_000))
        self.back_up()
        self.pod = self.folder / "check"
        # The largest piece in the store holds the note. The rest can still be read, so
        # only restoring it finds the damage.
        pieces = (file for file in (self.folder / "store" / "notes" / "data").rglob("*") if file.is_file())
        piece = max(pieces, key=lambda file: file.stat().st_size)
        piece.chmod(0o600)
        content = bytearray(piece.read_bytes())
        content[5] ^= 1
        piece.write_bytes(content)
        self.expect_failure("ignoring error for /files/data/note: decrypting blob")

    def test_no_backup_yet(self):
        shutil.rmtree(self.folder / "store")
        self.expect_failure("repository does not exist")
        # It must not have made a new, empty store
        self.assertFalse((self.folder / "store").exists())

    def test_too_little_room_on_the_disk(self):
        # A fifth of the disk must stay free for the machine, and this is just that
        self.has_room(free=20_000_000)
        self.expect_failure("not enough room on the machine's disk")
        self.assertFalse((self.pod / "work" / "restored").exists())

    def test_missing_secret(self):
        self.expect_failure("RESTIC_PASSWORD is missing", RESTIC_PASSWORD="")


class Restore(AppWithFiles):
    """Putting a backup in the app's empty storage."""

    def setUp(self):
        super().setUp()
        self.back_up()
        self.note.write_text("newer")
        self.back_up()
        self.pod = self.folder / "restore"
        (self.pod / "work").mkdir(parents=True)
        self.storage = self.pod / "files" / "data"
        self.storage.mkdir(parents=True)

    def restore(self, backup: str = "latest", folders: str = "/data") -> subprocess.CompletedProcess:
        return self.run_script("restore", BACKUP=backup, FOLDERS=folders)

    def test_newest_and_older(self):
        found = json.loads(self.restic("snapshots", "--json"))
        oldest = min(found, key=lambda backup: backup["time"])["short_id"]
        for backup, expected in ((oldest, "keep me"), ("latest", "newer")):
            result = self.restore(backup)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((self.storage / "note").read_text(), expected)
            (self.storage / "note").unlink()

    def test_never_over_files_that_are_still_there(self):
        (self.storage / "note").write_text("still there")
        result = self.restore()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("/data is not empty", result.stderr)
        self.assertEqual((self.storage / "note").read_text(), "still there")

    def test_a_folder_that_the_app_got_later(self):
        later = self.pod / "files" / "later"
        later.mkdir()
        result = self.restore(folders="/data /later")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("older than the folder /later", result.stdout)
        self.assertEqual((self.storage / "note").read_text(), "newer")
        self.assertEqual(list(later.iterdir()), [])

    def test_a_backup_that_does_not_exist(self):
        self.assertNotEqual(self.restore("0123abcd").returncode, 0)

    def test_find(self):
        result = self.run_script("find", BACKUP="latest")
        self.assertRegex(result.stdout, r"(?m)^found backup=[0-9a-f]{64} database-size=none$")


class Database(AppWithFiles):
    """An app that also has a Postgres."""

    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory(dir=TEMPORARY)
        cls.addClassCleanup(folder.cleanup)
        cls.server = Path(folder.name)
        # Postgres refuses to start as root, which people on their own computer aren't
        cls.user = {"user": 65534, "group": 65534, "extra_groups": []} if os.geteuid() == 0 else {}
        if cls.user:
            os.chown(cls.server, 65534, 65534)
        data = cls.server / "data"
        cls.postgres("initdb", "--pgdata", data, "--username=postgres", "--auth=trust", "--encoding=UTF8", "--locale=C")
        options = f"-c listen_addresses='' -c unix_socket_directories={cls.server} -c fsync=off"
        cls.postgres("pg_ctl", "--pgdata", data, "--wait", "--log", cls.server / "log", "--options", options, "start")
        cls.addClassCleanup(cls.postgres, "pg_ctl", "--pgdata", data, "--mode=immediate", "stop")
        cls.ask("create role app login", "postgres", "postgres")

    @classmethod
    def postgres(cls, *command: str | Path) -> str:
        result = subprocess.run(
            command, env={"PATH": os.environ["PATH"], "PGHOST": str(cls.server)}, cwd=cls.server,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **cls.user,
        )  # fmt: skip
        assert result.returncode == 0, result.stdout
        return result.stdout.strip()

    @classmethod
    def ask(cls, question: str, database: str, user: str = "app") -> str:
        return cls.postgres("psql", "--quiet", "--no-psqlrc", "--tuples-only", "--no-align",
                            "--username", user, "--dbname", database, "--command", question)  # fmt: skip

    def setUp(self):
        super().setUp()
        self.name = f"app_{self._testMethodName}"[:63]
        self.new_database(self.name)
        # Only a superuser can add this one, as the platform admin would
        self.ask("create extension pageinspect", self.name, "postgres")
        self.ask("create table recipes (name text); insert into recipes values ('keep me');"
                 'create table "Empty" (); create schema stats; create table stats.visits as select 1', self.name)  # fmt: skip
        # Kubernetes lets everyone write in these folders of the pod
        self.folder.chmod(0o755)
        (self.pod / "database").mkdir()
        for folder in ("work", "database"):
            (self.pod / folder).chmod(0o777)
        self.room = self.has_room(free=50_000_000)

    def new_database(self, name: str):
        # Unlike the usual template, two tests can use this one at the same time
        self.ask(f"create database {name} owner app template template0", "postgres", "postgres")

    def run_database(self, step: str, database: str = "", **more: str) -> subprocess.CompletedProcess:
        environment = {
            "PATH": os.environ["PATH"], "PGHOST": str(self.server), "PGUSER": "app",
            "PGDATABASE": database or self.name, **more,
        }  # fmt: skip
        return subprocess.run(
            ["sh", SCRIPTS / "database.sh", step],
            cwd=self.pod, env=environment, stdin=subprocess.DEVNULL, capture_output=True, text=True, **self.user,
        )  # fmt: skip

    def worked(self, result: subprocess.CompletedProcess):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def back_up(self, **more: str):
        """In the order of the nightly job."""
        self.worked(self.run_database("prepare"))
        self.worked(self.run_script("prepare", **{**self.room, **more}))
        self.worked(self.run_database("dump"))
        self.worked(self.run_script("copy", **more))

    def check(self, table: str, file: str = "") -> subprocess.CompletedProcess:
        """The weekly check, in a pod of its own."""
        self.pod = self.folder / f"check-{table}-{file}"
        work = self.pod / "work"
        work.mkdir(parents=True)
        work.chmod(0o777)
        result = self.run_script("check", FOLDERS="/data", FILE=file, TABLE=table, **self.room)
        if result.returncode == 0:
            result = self.run_database("check", TABLE=table)
            stop = ["pg_ctl", "--pgdata", work / "postgres", "--mode=immediate", "stop"]
            subprocess.run(stop, capture_output=True, **self.user)
        return result

    def expect_failure(self, expected: str, table: str, file: str = ""):
        result = self.check(table, file)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(expected, result.stderr)

    def test_check(self):
        self.back_up()
        self.worked(self.check("recipes", "note"))
        self.worked(self.check("stats.visits"))
        self.expect_failure("the table Empty in the newest backup has no rows", "Empty")
        self.expect_failure("has no table meals", "meals")
        self.expect_failure("other is not in the newest backup", "recipes", "other")

    def test_the_copy_is_not_compressed(self):
        self.back_up()
        self.assertIn(b"keep me", (self.pod / "database" / "app.dump").read_bytes())

    def test_a_copy_that_does_not_load(self):
        self.worked(self.run_database("dump"))
        copy = self.pod / "database" / "app.dump"
        content = copy.read_bytes()
        self.worked(self.run_script("prepare"))
        copy.unlink()
        copy.write_bytes(content[: len(content) * 2 // 3])
        self.worked(self.run_script("copy"))
        self.assertNotEqual(self.check("recipes").returncode, 0)

    def test_a_backup_from_before_the_database(self):
        super().back_up()
        (self.pod / "database").rmdir()
        super().back_up()
        self.expect_failure("the newest backup has no database", "recipes")

    def test_too_little_room_for_the_copy(self):
        self.worked(self.run_database("prepare"))
        result = self.run_script("prepare", **self.has_room(free=20_000_000))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not enough room on the machine's disk to copy the database", result.stderr)

    def test_restore(self):
        self.back_up()
        self.assertRegex(self.run_script("find", BACKUP="latest").stdout, r"(?m) database-size=\d+$")
        self.pod = self.folder / "restore"
        for folder in ("work", "database", "files/data"):
            (self.pod / folder).mkdir(parents=True)
            (self.pod / folder).chmod(0o777)
        self.worked(self.run_script("restore", BACKUP="latest", FOLDERS="/data", **self.room))
        self.assertEqual((self.pod / "files" / "data" / "note").read_text(), "keep me")

        # Never over data that is still there
        result = self.run_database("load")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("the database is not empty", result.stderr)

        # As scripts/restore.py makes it
        restored = f"{self.name}_restored"
        self.new_database(restored)
        self.ask("create extension pageinspect", restored, "postgres")
        self.worked(self.run_database("load", restored))
        self.assertEqual(self.ask("select name from recipes", restored), "keep me")


class Ping(AppWithFiles):
    """The address that is told about each successful backup."""

    def setUp(self):
        super().setUp()
        pings = self.pings = []

        class Receiver(BaseHTTPRequestHandler):
            def do_GET(self):
                pings.append(self.path)
                self.send_response(200)
                self.end_headers()

            def log_message(self, *_):
                pass

        server = HTTPServer(("127.0.0.1", 0), Receiver)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.secret["PING_URL"] = f"http://127.0.0.1:{server.server_port}/abc"

    def test_a_successful_backup_pings_once(self):
        self.back_up()
        self.assertEqual(self.pings, ["/abc"])

    def test_a_failed_backup_does_not_ping(self):
        self.assertEqual(self.run_script("prepare").returncode, 0)
        shutil.rmtree(self.folder / "store")
        self.assertNotEqual(self.run_script("copy").returncode, 0)
        self.assertEqual(self.pings, [])

    def test_a_failed_second_copy_does_not_ping(self):
        self.assertNotEqual(self.run_script("copy", SECOND_COPY="true").returncode, 0)
        self.assertEqual(self.pings, [])

    def test_an_unreachable_address_does_not_fail_the_backup(self):
        # Failing would stop the app a second time for nothing
        self.back_up(PING_URL="http://127.0.0.1:1/abc")


class AtTheSameTime(unittest.TestSuite):
    """Runs the tests side by side, because restic makes every password slow to try."""

    def run(self, result, debug=False):
        # The usual suite does this by itself
        Database.setUpClass()
        try:
            with ThreadPoolExecutor(4) as pool:
                list(pool.map(lambda test: test.run(result), self))
        finally:
            Database.doClassCleanups()
        return result


def load_tests(loader, *_):
    cases = (Backup, RestoreCheck, Restore, Database, Ping)
    return AtTheSameTime(test for case in cases for test in loader.loadTestsFromTestCase(case))


if __name__ == "__main__":
    unittest.main()
