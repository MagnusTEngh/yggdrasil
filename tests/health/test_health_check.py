#!/usr/bin/env python3
"""Tests for infrastructure/monitoring/health-check.py, with made-up measurements.

Run with: nix develop -c tests/health/test_health_check.py
The measurements are in a real VictoriaMetrics, so that the queries are tested too.
tests/cluster/run.sh causes some of the problems on a real cluster.
"""

import contextlib
import importlib.util
import io
import json
import os
import socket
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("health_check", ROOT / "infrastructure/monitoring/health-check.py")
health_check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(health_check)

MINUTE = 60
HOUR = 60 * MINUTE
DAY = 24 * HOUR
MIB = 1024 * 1024

# Each measurement as a value, or as a function from its age in seconds to a value.
# None means that it wasn't measured then.
APP = '{namespace="mealie",deployment="app"}'
CONTAINER = '{namespace="mealie",pod="app-1",container="app"}'
LIMIT = '{namespace="mealie",pod="app-1",container="app",resource="memory"}'
FLUX = 'flux_resource_info{{uid="1",kind="HelmRelease",exported_namespace="mealie",name="app",ready="{}",reason="{}",suspended="{}"}}'
READY = FLUX.format("True", "UpgradeSucceeded", "False")
FAILED = FLUX.format("False", "UpgradeFailed", "False")
CERTIFICATE = 'certmanager_certificate_expiration_timestamp_seconds{namespace="entrances",name="wildcard"}'
HEALTHY = {
    f"kube_deployment_spec_replicas{APP}": 1,
    f"kube_deployment_status_replicas_available{APP}": 1,
    'kube_statefulset_replicas{namespace="monitoring",statefulset="logs"}': 1,
    'kube_statefulset_status_replicas_available{namespace="monitoring",statefulset="logs"}': 1,
    'kube_daemonset_status_number_unavailable{namespace="monitoring",daemonset="log-collector"}': 0,
    'kube_pod_info{namespace="mealie",pod="database-1",uid="2",created_by_kind="Cluster"}': 1,
    'kube_pod_status_ready{namespace="mealie",pod="database-1",uid="2",condition="true"}': 1,
    f"kube_pod_container_status_restarts_total{CONTAINER}": 40,
    f"container_memory_working_set_bytes{CONTAINER}": 50 * MIB,
    'pod_memory_working_set_bytes{namespace="mealie",pod="app-1"}': 50 * MIB,
    f"kube_pod_container_info{CONTAINER}": 1,
    f"kube_pod_container_resource_limits{LIMIT}": 100 * MIB,
    'node_memory_MemAvailable_bytes{node="home"}': 8,
    'node_memory_MemTotal_bytes{node="home"}': 16,
    READY: 1,
    CERTIFICATE: time.time() + 30 * DAY,
    'probe_success{probe="login"}': 1,
    'smartctl_device_smart_status{node="home"}': 1,
}


def free_port() -> int:
    with socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        return server.getsockname()[1]


class Outside(BaseHTTPRequestHandler):
    """Plays Discord, GitHub and the machine that waits for a sign of life."""

    def do_GET(self):
        self.answer()

    def do_POST(self):
        self.answer(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))

    def answer(self, message=None):
        path = urllib.parse.urlparse(self.path).path
        self.server.seen.append(path)
        if message:
            self.server.messages.append(message)
        self.send_response(500 if path in self.server.broken else 200)
        self.end_headers()
        self.wfile.write(json.dumps(self.server.pull_requests).encode() if path == "/pulls" else b"")

    def log_message(self, *_):
        pass


class HealthCheck(unittest.TestCase):
    def setUp(self):
        self.outside = ThreadingHTTPServer(("127.0.0.1", 0), Outside)
        self.outside.seen, self.outside.messages = [], []
        self.outside.broken, self.outside.pull_requests = set(), []
        threading.Thread(target=self.outside.serve_forever, daemon=True).start()
        self.addCleanup(self.outside.server_close)
        self.addCleanup(self.outside.shutdown)

        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        port = free_port()
        self.measurements = f"http://127.0.0.1:{port}"
        # As in infrastructure/monitoring/metrics.yaml
        server = subprocess.Popen(
            ["victoria-metrics", f"-storageDataPath={folder.name}", f"-httpListenAddr=127.0.0.1:{port}",
             "-retentionPeriod=90d", "-memory.allowedBytes=64MiB", "-loggerLevel=ERROR"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )  # fmt: skip
        self.addCleanup(server.wait)
        self.addCleanup(server.terminate)
        for _ in range(100):
            with contextlib.suppress(OSError):
                self.open_measurements("/health")
                break
            time.sleep(0.1)

    def open_measurements(self, path: str, data: bytes | None = None):
        with urllib.request.urlopen(self.measurements + path, data=data, timeout=10) as answer:
            return answer.read()

    def measured(self, changes: dict):
        """Saves a day of measurements: those of a healthy cluster, with these changes."""
        now = int(time.time())
        lines = []
        for name, value in (HEALTHY | changes).items():
            for age in range(DAY, -1, -MINUTE):
                at_age = value(age) if callable(value) else value
                if at_age is not None:
                    lines.append(f"{name} {at_age} {(now - age) * 1000}")
        self.open_measurements("/api/v1/import/prometheus", "\n".join(lines).encode())
        self.open_measurements("/internal/force_flush", b"")

    def run_check(self, **settings: str) -> str | None:
        """Runs the check. Returns why it failed, if it did."""
        address = f"http://127.0.0.1:{self.outside.server_port}"
        environment = {
            "MEASUREMENTS": self.measurements,
            "PULL_REQUESTS": f"{address}/pulls",
            "DISCORD_URL": f"{address}/discord",
            "PING_URL": f"{address}/ping",
        } | settings
        self.printed = io.StringIO()
        with (
            mock.patch.dict(os.environ, environment),
            mock.patch.object(health_check.time, "sleep", self.sleep),
            contextlib.redirect_stdout(self.printed),
            contextlib.redirect_stderr(self.printed),
        ):
            try:
                health_check.main()
            except SystemExit as stopped:
                return str(stopped)

    def sleep(self, seconds: int):
        """What happens while the check waits. Here nothing, and at once."""

    def assert_reports(self, *problems: str):
        """Checks that one message has exactly these lines, and a ping came after it."""
        self.assertIsNone(self.run_check())
        self.assertEqual([m["content"].splitlines()[1:] for m in self.outside.messages], [[f"- {p}" for p in problems]])
        self.assertEqual(self.outside.seen, ["/pulls", "/discord", "/ping"])

    def assert_all_well(self):
        self.assertIsNone(self.run_check())
        self.assertEqual(self.outside.messages, [])
        self.assertEqual(self.outside.seen, ["/pulls", "/ping"])

    # --- Nothing to report ---

    def test_sends_only_a_sign_of_life_when_all_is_well(self):
        self.measured({})
        self.assert_all_well()

    def test_a_stopped_game_server_is_not_down(self):
        self.measured({
            'kube_deployment_spec_replicas{namespace="valheim",deployment="server"}': lambda age: int(age > HOUR),
            'kube_deployment_status_replicas_available{namespace="valheim",deployment="server"}': lambda age: int(age > HOUR),
            'kube_statefulset_replicas{namespace="terraria",statefulset="server"}': 0,
            'kube_statefulset_status_replicas_available{namespace="terraria",statefulset="server"}': 0,
        })  # fmt: skip
        self.assert_all_well()

    def test_a_game_server_that_is_starting_is_not_down(self):
        self.measured({
            f"kube_deployment_spec_replicas{APP}": lambda age: int(age < 5 * MINUTE),
            f"kube_deployment_status_replicas_available{APP}": 0,
        })  # fmt: skip
        self.assert_all_well()

    def test_what_was_just_installed_or_switched_on(self):
        def new(value):
            return lambda age: value if age <= 2 * MINUTE else None

        self.measured({name: new(value) for name, value in HEALTHY.items()} | {
            f"kube_deployment_status_replicas_available{APP}": new(0),
            'kube_statefulset_status_replicas_available{namespace="monitoring",statefulset="logs"}': new(0),
            'kube_daemonset_status_number_unavailable{namespace="monitoring",daemonset="log-collector"}': new(1),
            'kube_pod_status_ready{namespace="mealie",pod="database-1",uid="2",condition="true"}': new(0),
            f"container_memory_working_set_bytes{CONTAINER}": new(95 * MIB),
            'node_memory_MemAvailable_bytes{node="home"}': new(1),
            READY: lambda age: None,
            FLUX.format("Unknown", "Progressing", "False"): new(1),
        })  # fmt: skip
        self.assert_all_well()

    def test_waits_for_measurements_after_the_machine_started(self):
        def sleep(seconds):
            if seconds == 60:
                self.measured({})

        self.sleep = sleep
        self.assert_all_well()

    def test_a_database_that_was_just_replaced_is_not_down(self):
        name = 'namespace="mealie",pod="database-1"'
        self.measured({
            f'kube_pod_info{{{name},uid="2",created_by_kind="Cluster"}}': lambda age: 1 if age > 2 * MINUTE else None,
            f'kube_pod_status_ready{{{name},uid="2",condition="true"}}': lambda age: 1 if age > 2 * MINUTE else None,
            f'kube_pod_info{{{name},uid="4",created_by_kind="Cluster"}}': lambda age: 1 if age <= 2 * MINUTE else None,
            f'kube_pod_status_ready{{{name},uid="4",condition="true"}}': lambda age: 0 if age <= 2 * MINUTE else None,
        })  # fmt: skip
        self.assert_all_well()

    def test_short_troubles_do_not_count(self):
        self.measured({
            f"kube_deployment_status_replicas_available{APP}": lambda age: int(age > 5 * MINUTE),
            f"kube_pod_container_status_restarts_total{CONTAINER}": lambda age: 40 if age > HOUR else 42,
            f"container_memory_working_set_bytes{CONTAINER}": lambda age: (99 if age < 30 * MINUTE else 50) * MIB,
            READY: lambda age: 1 if age > 10 * MINUTE else None,
            FAILED: lambda age: 1 if age <= 10 * MINUTE else None,
        })  # fmt: skip
        self.assert_all_well()

    def test_flux_jobs_that_are_suspended_or_never_say_if_they_are_ready(self):
        self.measured({
            READY: lambda age: None,
            FLUX.format("False", "UpgradeFailed", "True"): 1,
            FLUX.format("Unknown", "", "False").replace('uid="1"', 'uid="2"'): 1,
        })  # fmt: skip
        self.assert_all_well()

    # --- Each reason for a message ---

    def test_app_that_is_down(self):
        self.measured({f"kube_deployment_status_replicas_available{APP}": lambda age: int(age > HOUR)})
        self.assert_reports("`mealie/app` is down")

    def test_other_kinds_that_are_down(self):
        self.measured({
            'kube_statefulset_status_replicas_available{namespace="monitoring",statefulset="logs"}': 0,
            'kube_daemonset_status_number_unavailable{namespace="monitoring",daemonset="log-collector"}': 1,
        })  # fmt: skip
        self.assert_reports("`monitoring/logs` is down", "`monitoring/log-collector` is down")

    def test_database_that_is_down(self):
        self.measured({
            'kube_pod_status_ready{namespace="mealie",pod="database-1",uid="2",condition="true"}': 0,
            # A finished job isn't ready either, but that is no problem
            'kube_pod_info{namespace="mealie",pod="backup-1",uid="3",created_by_kind="Job"}': 1,
            'kube_pod_status_ready{namespace="mealie",pod="backup-1",uid="3",condition="true"}': 0,
        })  # fmt: skip
        self.assert_reports("The database `mealie/database-1` is down")

    def test_app_that_keeps_restarting(self):
        self.measured({f"kube_pod_container_status_restarts_total{CONTAINER}": lambda age: 40 if age > HOUR else 43})
        self.assert_reports("`mealie/app` restarted 3 times since yesterday")

    def test_restarts_of_a_new_pod(self):
        new_pod = CONTAINER.replace("app-1", "app-2")
        self.measured({
            f"kube_pod_container_status_restarts_total{new_pod}": lambda age: max(0, 5 - age // HOUR) if age < 6 * HOUR else None,
        })  # fmt: skip
        self.assert_reports("`mealie/app` restarted 5 times since yesterday")

    def test_app_with_high_memory_use(self):
        self.measured({f"container_memory_working_set_bytes{CONTAINER}": lambda age: (95 if age < 2 * HOUR else 50) * MIB})
        self.assert_reports("`mealie/app` used over 90% of the memory it may use, for 2 hours since yesterday")

    def test_app_in_the_sandbox_with_high_memory_use(self):
        self.measured({
            # What the machine says about the container itself is of no use
            f"container_memory_working_set_bytes{CONTAINER}": 0,
            'pod_memory_working_set_bytes{namespace="mealie",pod="app-1"}': 95 * MIB,
            'kube_pod_runtimeclass_name_info{namespace="mealie",pod="app-1",runtimeclass_name="gvisor"}': 1,
        })  # fmt: skip
        self.assert_reports("`mealie/app` used over 90% of the memory it may use, for 24 hours since yesterday")

    def test_app_in_the_sandbox_with_two_containers(self):
        self.measured({
            f"container_memory_working_set_bytes{CONTAINER}": 0,
            'kube_pod_container_resource_limits{namespace="mealie",pod="app-1",container="helper",resource="memory"}': 100 * MIB,
            'pod_memory_working_set_bytes{namespace="mealie",pod="app-1"}': 95 * MIB,
            'kube_pod_runtimeclass_name_info{namespace="mealie",pod="app-1",runtimeclass_name="gvisor"}': 1,
        })  # fmt: skip
        self.assert_all_well()

    def test_machine_with_high_memory_use(self):
        self.measured({'node_memory_MemAvailable_bytes{node="home"}': 1})
        self.assert_reports("The machine `home` used over 90% of its memory, for 24 hours since yesterday")

    def test_failed_flux_update(self):
        self.measured({
            READY: lambda age: 1 if age > HOUR else None,
            FAILED: lambda age: 1 if age <= HOUR else None,
        })  # fmt: skip
        self.assert_reports("Flux can't update the HelmRelease `mealie/app`")

    def test_certificate_that_expires(self):
        self.measured({CERTIFICATE: time.time() + 13.5 * DAY})
        self.assert_reports("The certificate `entrances/wildcard` has 13 days left")

    def test_certificate_that_was_never_issued(self):
        self.measured({CERTIFICATE: 0})
        self.assert_reports("The certificate `entrances/wildcard` has 0 days left")

    def test_upgrade_left_open(self):
        def pull_request(title: str, branch: str, days: int, author: str = "renovate[bot]") -> dict:
            opened = datetime.now(timezone.utc) - timedelta(days=days)
            return {
                "title": title,
                "html_url": "https://example.com/1",
                "head": {"ref": branch},
                "user": {"login": author},
                "created_at": opened.strftime("%Y-%m-%dT%H:%M:%SZ"),
            }

        self.outside.pull_requests = [
            pull_request("Update Talos to v1.16.0", "renovate/siderolabs-talos-1.16.x", 21),
            pull_request("Update Kubernetes to v1.38.0", "renovate/kubernetes-kubernetes-1.38.x", 40),
            pull_request("A newer one", "renovate/siderolabs-talos-1.17.x", 20),
            pull_request("Of something else", "renovate/cilium-1.x", 40),
            pull_request("From someone else", "renovate/siderolabs-talos-1.16.x", 40, "someone"),
        ]
        self.measured({})
        self.assert_reports(
            "[Update Talos to v1.16.0](<https://example.com/1>) has been open for 21 days",
            "[Update Kubernetes to v1.38.0](<https://example.com/1>) has been open for 40 days",
        )

    # --- When the check itself has a problem ---

    def test_measurements_that_are_missing(self):
        self.measured({READY: lambda age: None})
        self.assert_reports("There are no measurements of Flux")

    def test_measurements_that_urgent_alerts_need(self):
        self.measured({'probe_success{probe="login"}': lambda age: None, 'smartctl_device_smart_status{node="home"}': lambda age: None})
        self.assert_reports(
            "There are no measurements of the shared entrance and the login",
            "There are no measurements of the health of disks",
        )

    def test_measurements_that_stopped(self):
        self.measured({CERTIFICATE: lambda age: time.time() + 30 * DAY if age > HOUR else None})
        self.assert_reports("There are no measurements of certificates")

    def test_places_that_do_not_answer(self):
        self.outside.broken = {"/pulls"}
        self.assertIsNone(self.run_check(MEASUREMENTS=f"http://127.0.0.1:{free_port()}"))
        lines = self.outside.messages[0]["content"].splitlines()[1:]
        self.assertEqual(lines, [
            "- The health check could not read the measurements",
            "- The health check could not read the pull requests on GitHub",
        ])  # fmt: skip
        self.assertEqual(self.outside.seen[-1], "/ping")

    def test_no_sign_of_life_without_the_message(self):
        self.measured({CERTIFICATE: 0})
        self.outside.broken = {"/discord"}
        self.assertEqual(self.run_check(), "Could not send the message: HTTPError 500")
        self.assertNotIn("/ping", self.outside.seen)

    def test_never_prints_the_secret_addresses(self):
        self.measured({CERTIFICATE: 0})
        for address in ("secret", "http://secret example", "http://127.0.0.1:1/secret", "https://secret.invalid/"):
            for name in ("DISCORD_URL", "PING_URL"):
                with self.subTest(name=name, address=address):
                    reason = self.run_check(**{name: address})
                    self.assertIn("Could not send", reason)
                    self.assertNotIn("secret", reason + self.printed.getvalue())

    def test_a_long_message_fits_and_mentions_nobody(self):
        down = {}
        for number in range(200):
            app = f'{{namespace="app-{number:03}",deployment="app"}}'
            down |= {f"kube_deployment_spec_replicas{app}": 1, f"kube_deployment_status_replicas_available{app}": 0}
        self.measured({name: (lambda age, v=v: v if age <= HOUR else None) for name, v in down.items()})
        self.assertIsNone(self.run_check())
        (message,) = self.outside.messages
        self.assertLessEqual(len(message["content"]), 2000)
        shown = message["content"].count("is down")
        self.assertTrue(message["content"].endswith(f"\n- And {200 - shown} more"))
        self.assertEqual(message["allowed_mentions"], {"parse": []})


if __name__ == "__main__":
    unittest.main()
