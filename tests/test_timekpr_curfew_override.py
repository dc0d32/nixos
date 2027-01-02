#!/usr/bin/env python3
"""Tests for the parent's "allow past lights-out" button (timekpr-central.py + timekpr-sync.py)."""
import base64
import http.client
import importlib.util
import json
import os
import stat
import tempfile
import threading
import unittest
from datetime import datetime, timedelta
from http.server import ThreadingHTTPServer
from pathlib import Path

MODULES = Path(__file__).resolve().parents[1] / "flake-modules"


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, MODULES / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


central = load("timekpr_central", "timekpr-central.py")
sync = load("timekpr_sync", "timekpr-sync.py")

HOURS = "6;7;8;9;10;11;12;13;14;15;16;17;18;19;20;21"
WINDOWS = {d: "06:00-22:00" for d in central.DAY_NAMES}
BUDGET = {d: 240 for d in central.DAY_NAMES}


class ControllerAndAgentTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        tmp = Path(cls.tmp.name)
        (tmp / "state").mkdir()
        pw = tmp / "pw"
        pw.write_text("secret\n")
        spec = {
            "users": {"s": {"budgetMinutesByDay": BUDGET, "allowedHoursByDay": WINDOWS}},
            "stateDir": str(tmp / "state"),
            "adminPasswordFile": str(pw),
            "token": "tok",
        }
        controller = central.Controller(spec)
        handler = type("H", (central.Handler,), {"controller": property(lambda self: controller)})
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        cls.controller = controller
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.port = cls.server.server_port

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.tmp.cleanup()

    def call(self, method, path, body=None, auth=True, token=True):
        headers = {"Content-Type": "application/x-www-form-urlencoded"}
        if auth:
            headers["Authorization"] = "Basic " + base64.b64encode(b"parent:secret").decode()
        if token:
            headers["Authorization"] = "Bearer tok"
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        c.request(method, path, body=body, headers=headers)
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, data

    def parent(self, path, body):
        headers = {
            "Content-Type": "application/x-www-form-urlencoded",
            "Authorization": "Basic " + base64.b64encode(b"parent:secret").decode(),
        }
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        c.request("POST", path, body=body, headers=headers)
        r = c.getresponse()
        r.read()
        c.close()
        return r.status

    def test_parent_lifts_and_restores_curfew(self):
        self.assertEqual(self.call("GET", "/curfew?user=s")[1], b'{"until": null}')
        self.assertEqual(self.parent("/curfew", "user=s&minutes=60"), 303)
        until = json.loads(self.call("GET", "/curfew?user=s")[1])["until"]
        delta = datetime.fromisoformat(until) - datetime.now()
        self.assertTrue(timedelta(minutes=59) < delta <= timedelta(minutes=60))
        self.assertEqual(self.parent("/curfew-end", "user=s"), 303)
        self.assertEqual(self.call("GET", "/curfew?user=s")[1], b'{"until": null}')

    def test_until_morning_ends_at_the_next_opening(self):
        late = datetime(2027, 1, 5, 22, 30)  # Tuesday night
        end = self.controller.override_end("s", late, 0)
        self.assertEqual(end, datetime(2027, 1, 6, 6, 0))
        early = datetime(2027, 1, 5, 3, 0)  # before today's opening
        self.assertEqual(self.controller.override_end("s", early, 0), datetime(2027, 1, 5, 6, 0))

    def test_rejects_bad_requests(self):
        self.assertEqual(self.parent("/curfew", "user=nobody&minutes=60"), 404)
        self.assertEqual(self.parent("/curfew", "user=s&minutes=99999"), 400)
        self.assertEqual(self.parent("/curfew", "user=s&minutes=-5"), 400)
        self.assertEqual(self.call("GET", "/curfew?user=s", token=False, auth=False)[0], 401)

    def test_dashboard_shows_the_buttons(self):
        page = central.render_dashboard(self.controller, datetime.now())
        self.assertIn("Allow past lights-out", page)
        self.controller.store.set_override("s", datetime.now() + timedelta(hours=1))
        self.assertIn("Restore curfew", central.render_dashboard(self.controller, datetime.now()))
        self.controller.store.clear_override("s")


class AgentTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        tmp = Path(self.tmp.name)
        (tmp / "config").mkdir()
        self.log = tmp / "calls.log"
        fake = tmp / "timekpra"
        fake.write_text('#!/bin/sh\necho "$@" >> "%s"\n' % self.log)
        fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
        self.now = datetime(2027, 1, 5, 22, 30)  # Tuesday = day 2
        (tmp / "config" / "timekpr.s.conf").write_text("[s]\nALLOWED_HOURS_2 = %s\n" % HOURS)
        self.spec = {
            "serverUrl": "http://x", "timekpra": str(fake), "configDir": str(tmp / "config"),
            "curfewDir": str(tmp / "curfew"), "timeout": 1,
        }
        self.answer = (True, None)
        sync.fetch_override = lambda spec, user: self.answer

    def tearDown(self):
        self.tmp.cleanup()

    def calls(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_lift_then_restore(self):
        self.answer = (True, self.now + timedelta(hours=1))
        sync.sync_curfew(self.spec, "s", self.now)
        self.assertEqual(self.calls(), ["--setallowedhours s 2 " + sync.ALL_HOURS])
        sync.sync_curfew(self.spec, "s", self.now + timedelta(minutes=5))  # still on: no more writes
        self.assertEqual(len(self.calls()), 1)
        self.answer = (True, None)  # parent pressed Restore
        sync.sync_curfew(self.spec, "s", self.now + timedelta(minutes=6))
        self.assertEqual(self.calls()[-1], "--setallowedhours s 2 " + HOURS)
        self.assertFalse(Path(self.spec["curfewDir"], "s.json").exists())

    def test_offline_restores_at_the_saved_end_time(self):
        self.answer = (True, self.now + timedelta(hours=1))
        sync.sync_curfew(self.spec, "s", self.now)
        self.answer = (False, None)  # controller unreachable
        sync.sync_curfew(self.spec, "s", self.now + timedelta(minutes=30))
        self.assertEqual(len(self.calls()), 1)  # before the end: left alone
        sync.sync_curfew(self.spec, "s", self.now + timedelta(minutes=61))
        self.assertEqual(self.calls()[-1], "--setallowedhours s 2 " + HOURS)

    def test_midnight_restores_the_old_day(self):
        self.answer = (True, self.now + timedelta(hours=3))
        sync.sync_curfew(self.spec, "s", self.now)
        Path(self.spec["configDir"], "timekpr.s.conf").write_text(
            "[s]\nALLOWED_HOURS_2 = %s\nALLOWED_HOURS_3 = %s\n" % (sync.ALL_HOURS, HOURS))
        sync.sync_curfew(self.spec, "s", self.now + timedelta(hours=2))  # 00:30 Wednesday
        self.assertEqual(self.calls()[-2:], [
            "--setallowedhours s 2 " + HOURS,
            "--setallowedhours s 3 " + sync.ALL_HOURS,
        ])


if __name__ == "__main__":
    unittest.main()
