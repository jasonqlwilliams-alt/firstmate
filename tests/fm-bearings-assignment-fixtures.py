"""Exercise the protected publisher and owner with local fixture stores."""
import copy
import fcntl
import hashlib
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

from fm_bearings_assignment import (
    EnablementStore, LavishCaptures, Publisher, SupervisorEndpoint, TasksAxiBacklog,
    Unavailable, digest, encode, open_destination, tasks_axi_barrier,
)

TEMP, ROOT = map(Path, sys.argv[1:])
sys.argv[1:] = []
TASKS_AXI = shutil.which("tasks-axi")
SURFACE = "protected-fixture"
SOURCE = "lavish-fixture"
ASSIGNMENT_ADAPTER = b"lavish\nassignments=v1\n"
ROLLOUT_PROPERTIES = ("confirmation", "exact-request", "owner-barrier", "publication", "handled")
MIXED_CAPTURE = """session:
  status: feedback
prompts[2]{uid,prompt,selector,tag,text}:
  1,"Context data: {\\"schema\\":\\"fm-bearings-assignment.v1\\",\\"question\\":\\"deploy\\",\\"owner\\":\\"owner\\",\\"agent\\":\\"helper\\"}",form,choice,Help
  2,"Context data: {\\"question\\":\\"another-action\\",\\"answer\\":\\"go\\"}",form,choice,Other action
next_step: Review the feedback
"""


class FixtureHost:
    def __init__(self, directory):
        self.directory = directory
        self.origin = str(directory / "origin")
        self.capture_inbox = Path(self.origin) / "state" / "procevent-inbox"
        self.owner = directory / "owner" / "data"
        self.owner.mkdir(parents=True)
        self.backlog = self.owner / "backlog.md"
        self.backlog.write_text("## In flight\n\n## Queued\n\n## Done\n")
        self.inbox = directory / "router" / "inbox" / "new"
        self.inbox.mkdir(parents=True)
        self.marker = directory / "capture.handled"
        self.marker_failure = False
        self.lock = threading.Lock()
        self.choices = [{"question": "deploy", "owner": "owner", "agent": "helper"}]
        self.capture_digest = hashlib.sha256(b"board fixture").hexdigest()
        self.complete = True
        self.coordinated = True
        self.available = True
        self.permitted = True
        self.failure = None
        self.on_read = None
        self.on_stage = None
        self.on_install = None
        self.note_override = None
        self.mutate("add", "prep", "Gather prerequisites")
        self.mutate("add", "deploy", "Deploy", "--blocked-by", "prep")
        self.capture_calls = []
        private = directory / "private"
        private.mkdir(mode=0o700)
        (private / "bindings").mkdir(mode=0o700)
        (private / "evidence").mkdir(mode=0o700)
        self.enablement = EnablementStore(private)
        self.enablement_file = self.install_binding(SURFACE)
        self.publisher = Publisher(private / "ledger.sqlite", self)

    def write_evidence(self, payload):
        signature = digest(payload)
        path = self.enablement.directory / "evidence" / (signature + ".json")
        path.write_bytes(encode(payload))
        return signature

    def install_binding(self, surface, owner="owner"):
        scope = {"surface": surface, "origin": self.origin, "owner": owner}
        binding = {"schema": "fm-bearings-assignment-enablement.v1", **scope}
        for axis in ("surface_evidence", "owner_evidence"):
            binding[axis] = {}
            for name in ROLLOUT_PROPERTIES:
                binding[axis][name] = self.write_evidence({
                    "schema": "fm-bearings-assignment-verification.v1", "scope": scope,
                    "axis": axis, "property": name, "passed": True,
                })
        key = digest([surface, self.origin, owner])
        path = self.enablement.directory / "bindings" / (key + ".json")
        path.write_bytes(encode(binding))
        return path

    def mutate(self, *arguments, check=True):
        env = {**os.environ, "FM_HOME": str(self.owner.parent), "FM_DATA_OVERRIDE": str(self.owner)}
        return subprocess.run([ROOT / "bin/fm-tasks-axi.sh", *arguments, "--json"],
                              capture_output=True, text=True, check=check, env=env)

    def capture(self, origin, source, sequence):
        self.capture_calls.append((origin, source, sequence))
        return {
            "origin": self.origin, "source": SOURCE, "sequence": 1, "digest": self.capture_digest,
            "inbox": str(self.capture_inbox),
            "assignments": copy.deepcopy(self.choices), "complete": self.complete,
        }

    def use_durable_captures(self):
        inbox = self.capture_inbox
        inbox.mkdir(parents=True, exist_ok=True)
        captures = LavishCaptures(
            self.origin, inbox, ROOT / "bin/fm-procevent-lavish.sh", self.publisher.ledger.parent,
        )
        self.capture = captures.capture
        self.commit_handled = captures.commit_handled
        return inbox

    def binding(self, surface, origin, owner):
        return self.enablement.binding(surface, origin, owner)

    def verification_evidence(self, *args):
        return self.enablement.verification_evidence(*args)

    @contextmanager
    def owning_backlog(self, _binding):
        if not self.coordinated:
            raise Unavailable("owner has no write barrier")
        if not self.available:
            raise Unavailable("authoritative owner is unavailable")
        with tasks_axi_barrier(self.backlog):
            backlog = TasksAxiBacklog(self.backlog, TASKS_AXI, self)
            yield self.wrap_backlog(backlog)

    def wrap_backlog(self, backlog):
        host = self

        class Backlog:
            def read(self, task, role):
                snapshot = backlog.read(task, role)
                if host.note_override is not None:
                    snapshot["note"] = host.note_override
                if host.on_read:
                    host.on_read(snapshot)
                return snapshot

            def destination(self, identity):
                return host.destination(identity)

        return Backlog()

    def read(self, role):
        info = self.inbox.stat()
        return (role in {"helper", "another"} and self.permitted,
                [str(self.inbox), info.st_dev, info.st_ino])

    @contextmanager
    def destination(self, identity):
        with open_destination(self.inbox, identity) as destination:
            if self.failure == "before-install":
                def fail_stage(_payload):
                    raise OSError("stage failed")
                destination.stage = fail_stage
            elif self.on_stage:
                original_stage = destination.stage

                @contextmanager
                def stage(payload):
                    with original_stage(payload) as filename:
                        self.on_stage()
                        yield filename

                destination.stage = stage
            if self.on_install:
                original = destination.install

                def install(stage, packet_id):
                    original(stage, packet_id)
                    self.on_install(packet_id)

                destination.install = install
            yield destination

    def committed_destination(self, identity):
        return open_destination(Path(identity[0]), identity)

    def source_lock(self, _origin, _source):
        return self.lock

    def commit_handled(self, capture, previously_acknowledged):
        assert self.lock.locked()
        if self.marker_failure:
            return None
        mode = "already-handled" if previously_acknowledged and self.marker.exists() else "handled"
        self.marker.write_text(capture["digest"])
        return mode

    def preview(self, position=1):
        return self.publisher.preview(SURFACE, self.origin, SOURCE, 1, position, inbox=str(self.capture_inbox))

    def display(self, request):
        return self.publisher.display_preview(SURFACE, self.origin, request)["draft"]

    def decision(self, request, decision="confirm", **overrides):
        return self.publisher.record_human_decision({
            "decision": decision, "principal": "authenticated-operator",
            "interaction": "chat-" + request, "request": request, "draft_digest": request,
            "surface": SURFACE, "origin": self.origin, **overrides,
        })

    def publish(self, request):
        return self.publisher.publish(SURFACE, self.origin, request)

    def ack(self):
        return self.publisher.acknowledge(SURFACE, self.origin, SOURCE, 1, self.capture_digest, inbox=str(self.capture_inbox))

    def packets(self):
        return list(self.inbox.glob("*.md"))


class PublisherTests(unittest.TestCase):
    def setUp(self):
        self.host = FixtureHost(TEMP / self._testMethodName)

    def confirmed(self):
        request = self.host.preview()["request"]
        self.host.decision(request)
        return request

    def test_confirmation_and_enablement(self):
        host = self.host
        status = subprocess.run(
            [ROOT / "bin/fm-bearings-assignment.py", "status", "0" * 64],
            env={**os.environ, "FM_HOME": str(host.directory)}, capture_output=True, text=True,
        )
        self.assertEqual(status.returncode, 1)
        self.assertIn("invalid operation", status.stderr)
        binding = host.enablement_file.read_bytes()
        host.enablement_file.unlink()
        with self.assertRaises(Unavailable):
            host.preview()
        host.enablement_file.write_bytes(binding)
        role = "another"
        host.choices[0]["agent"] = role
        request = host.preview()["request"]
        draft = host.display(request)
        self.assertEqual(host.packets(), [])
        with self.assertRaises(Unavailable):
            host.publish(request)
        with self.assertRaises(Unavailable):
            host.decision(request, draft_digest="0" * 64)
        with self.assertRaises(Unavailable):
            host.decision(request, origin="/wrong")
        host.decision(request)
        with self.assertRaises(Unavailable):
            host.decision(request)
        self.assertEqual(host.packets(), [])
        result = host.publish(request)
        self.assertEqual(result["message"], "Published to Packet Router")
        self.assertEqual(result["receipt"]["draft_digest"], request)
        packet = host.packets()[0].read_bytes()
        headers, body = packet.removeprefix(b"---\n").split(b"\n---\n\n", 1)
        fields = dict(line.split(": ", 1) for line in headers.decode().splitlines())
        self.assertEqual(json.loads(fields["role_target"]), role)
        self.assertEqual(json.loads(fields["ask_of"]), role)
        self.assertEqual(body, (draft["note"] + "\n").encode())
        self.assertEqual(result["receipt"]["packet_digest"],
                         hashlib.sha256(packet).hexdigest())
        with sqlite3.connect(host.publisher.ledger) as ledger:
            record = json.loads(ledger.execute("SELECT decision FROM requests").fetchone()[0])
        self.assertEqual(record["principal"], "authenticated-operator")
        self.assertEqual(record["interaction"], "chat-" + request)

    def test_rollout_requires_every_property_at_both_scopes(self):
        host = self.host
        original = host.enablement_file.read_bytes()
        for axis in ("surface_evidence", "owner_evidence"):
            for name in ROLLOUT_PROPERTIES:
                binding = json.loads(original)
                signature = binding[axis].pop(name)
                with self.subTest(axis=axis, property=name, problem="missing requirement"):
                    host.enablement_file.write_bytes(encode(binding))
                    with self.assertRaises(Unavailable):
                        host.preview()

                path = host.enablement.directory / "evidence" / (signature + ".json")
                evidence = path.read_bytes()
                with self.subTest(axis=axis, property=name, problem="missing evidence"):
                    host.enablement_file.write_bytes(original)
                    path.unlink()
                    try:
                        with self.assertRaises(Unavailable):
                            host.preview()
                    finally:
                        path.write_bytes(evidence)

                for coordinate in ("surface", "origin", "owner"):
                    with self.subTest(axis=axis, property=name, wrong_scope=coordinate):
                        elsewhere = json.loads(evidence)
                        elsewhere["scope"][coordinate] = "another-" + coordinate
                        binding[axis][name] = host.write_evidence(elsewhere)
                        host.enablement_file.write_bytes(encode(binding))
                        with self.assertRaises(Unavailable):
                            host.preview()
        host.enablement_file.write_bytes(original)
        self.assertEqual(host.preview()["outcome"], "awaiting-confirmation")
        self.assertEqual(host.packets(), [])

    def test_observed_enablement_withdrawal_retires_all_unsettled_previews(self):
        for operation in ("preview", "display", "confirm", "decline", "publish", "staged-publish"):
            with self.subTest(operation=operation):
                host = FixtureHost(self.host.directory / operation)
                host.choices *= 2
                request = host.preview()["request"]
                sibling = host.preview(2)["request"]
                host.decision(sibling)
                binding = host.enablement_file.read_bytes()
                if operation in {"publish", "staged-publish"}:
                    host.decision(request)
                if operation == "staged-publish":
                    host.on_stage = host.enablement_file.unlink
                elif operation == "display":
                    host.enablement_file.write_bytes(b"invalid binding record")
                else:
                    host.enablement_file.unlink()
                operations = {
                    "preview": host.preview,
                    "display": lambda: host.publisher.display_preview(SURFACE, host.origin, request),
                    "confirm": lambda: host.decision(request),
                    "decline": lambda: host.decision(request, "decline"),
                    "publish": lambda: host.publish(request),
                    "staged-publish": lambda: host.publish(request),
                }
                with self.assertRaises(Unavailable):
                    operations[operation]()
                host.enablement_file.write_bytes(binding)
                host.on_stage = None
                with self.assertRaisesRegex(Unavailable, "superseded"):
                    host.publish(sibling)
                with self.assertRaisesRegex(Unavailable, "superseded"):
                    host.decision(request)
                with self.assertRaises(Unavailable):
                    host.ack()
                self.assertEqual(host.packets(), [])
                fresh = host.preview()["request"]
                self.assertNotEqual(fresh, request)
                host.decision(fresh)
                self.assertEqual(host.publish(fresh)["outcome"], "published")
                self.assertEqual(len(host.packets()), 1)

    def test_identical_positions_need_separate_decisions(self):
        host = self.host
        host.choices.append(copy.deepcopy(host.choices[0]))
        first = host.preview(1)["request"]
        second = host.preview(2)["request"]
        self.assertNotEqual(first, second)
        host.decision(first)
        with self.assertRaises(Unavailable):
            host.publish(second)
        with self.assertRaises(Unavailable):
            host.ack()
        one = host.publish(first)
        with self.assertRaises(Unavailable):
            host.decision(second, interaction="chat-" + first)
        host.decision(second)
        two = host.publish(second)
        self.assertNotEqual(one["receipt"]["packet_id"], two["receipt"]["packet_id"])
        self.assertEqual(len(host.packets()), 2)

    def test_replaced_draft_invalidates_confirmation(self):
        host = self.host
        old = self.confirmed()
        host.note_override = "Changed disclosed note"
        new = host.preview()["request"]
        self.assertNotEqual(old, new)
        with self.assertRaises(Unavailable):
            host.publish(old)
        with self.assertRaises(Unavailable):
            host.publish(new)
        host.note_override = None
        reissued = host.preview()["request"]
        self.assertNotIn(reissued, {old, new})
        with self.assertRaises(Unavailable):
            host.publish(reissued)
        self.assertEqual(host.packets(), [])

    def test_capture_identity(self):
        host = self.host
        request = self.confirmed()
        for origin, seq in (("/other", 1), (host.origin, 2)):
            with self.assertRaises(Unavailable):
                host.publisher.preview(SURFACE, origin, SOURCE, seq, 1, inbox=str(host.capture_inbox))
        host.capture_digest = "f" * 64
        with self.assertRaises(Unavailable):
            host.ack()
        self.assertEqual(host.publish(request)["outcome"], "stale")
        self.assertEqual(host.packets(), [])

    def test_changed_recipient(self):
        request = self.confirmed()
        self.host.choices[0]["agent"] = "another"
        self.assertEqual(self.host.publish(request)["outcome"], "stale")
        self.assertEqual(self.host.packets(), [])

    def test_recipient_loses_eligibility(self):
        request = self.confirmed()
        self.host.permitted = False
        result = self.host.publish(request)
        self.assertEqual(result["outcome"], "stale")
        self.assertIn("role is no longer eligible", result["reason"])
        self.assertEqual(self.host.packets(), [])

    def test_eligible_repreview_replaces_a_stale_request_with_identical_fields(self):
        host = self.host
        old = host.preview()["request"]
        original = host.display(old)
        host.decision(old)
        host.permitted = False
        self.assertEqual(host.publish(old)["outcome"], "stale")

        host.permitted = True
        reissued = host.preview()
        fresh = reissued["request"]
        self.assertNotEqual(fresh, old)
        self.assertEqual(reissued["outcome"], "awaiting-confirmation")
        replacement = host.display(fresh)
        for draft in (original, replacement):
            del draft["preview"]
        self.assertEqual(original, replacement)
        replacement_binding = host.install_binding("replacement-surface")
        host.enablement_file.unlink()
        with self.assertRaisesRegex(Unavailable, "different surface"):
            host.publisher.preview("replacement-surface", host.origin, SOURCE, 1, 1, inbox=str(host.capture_inbox))
        replacement_binding.unlink()
        host.install_binding(SURFACE)
        with self.assertRaises(Unavailable):
            host.publish(old)
        with self.assertRaises(Unavailable):
            host.publish(fresh)
        with self.assertRaises(Unavailable):
            host.ack()
        self.assertEqual(host.packets(), [])
        host.decision(fresh)
        self.assertEqual(host.publish(fresh)["outcome"], "published")
        self.assertEqual(host.ack()["marker"], "handled")

    def test_settled_and_uncertain_drafts_stay_private_across_surfaces(self):
        for outcome in ("declined", "published", "indeterminate"):
            with self.subTest(outcome=outcome):
                host = FixtureHost(self.host.directory / outcome)
                request = host.preview()["request"]
                host.decision(request, "decline" if outcome == "declined" else "confirm")
                if outcome == "published":
                    host.publish(request)
                elif outcome == "indeterminate":
                    def interrupted(packet_id):
                        (host.inbox / (packet_id + ".md")).unlink()
                        raise OSError("commit interrupted")
                    host.on_install = interrupted
                    with self.assertRaises(OSError):
                        host.publish(request)

                self.assertEqual(host.preview(), {"request": request, "outcome": outcome})
                other = "second-surface"
                host.install_binding(other)
                host.enablement_file.unlink()
                with self.assertRaisesRegex(Unavailable, "different surface"):
                    host.publisher.preview(other, host.origin, SOURCE, 1, 1, inbox=str(host.capture_inbox))
                if outcome == "indeterminate":
                    with self.assertRaises(Unavailable):
                        host.ack()
                else:
                    self.assertEqual(host.ack()["marker"], "handled")

    def test_changed_destination(self):
        request = self.confirmed()
        self.host.inbox.rename(self.host.inbox.with_name("old-new"))
        self.host.inbox.mkdir()
        self.assertEqual(self.host.publish(request)["outcome"], "stale")
        self.assertEqual(self.host.packets(), [])

    def test_decisions_require_a_fresh_preview_after_inbox_replacement(self):
        host = self.host
        old = host.preview()["request"]
        original_inbox = host.inbox.with_name("old-new")
        host.inbox.rename(original_inbox)
        host.inbox.mkdir()
        with self.assertRaisesRegex(Unavailable, "changed after preview"):
            host.decision(old, "decline")
        host.inbox.rmdir()
        original_inbox.rename(host.inbox)
        for decision in ("confirm", "decline"):
            with self.subTest(decision=decision):
                with self.assertRaisesRegex(Unavailable, "preview was superseded"):
                    host.decision(old, decision)
        with self.assertRaisesRegex(Unavailable, "preview was superseded"):
            host.publisher.display_preview(SURFACE, host.origin, old)
        with self.assertRaisesRegex(Unavailable, "preview was superseded"):
            host.publish(old)
        with self.assertRaises(Unavailable):
            host.ack()
        self.assertFalse(host.marker.exists())
        self.assertEqual(host.packets(), [])

        fresh = host.preview()["request"]
        self.assertNotEqual(old, fresh)
        self.assertEqual(host.decision(fresh, "decline")["outcome"], "declined")
        self.assertEqual(host.ack()["marker"], "handled")
        self.assertEqual(host.packets(), [])

    def test_start_commits_before_the_publish_eligibility_read(self):
        host = self.host
        request = self.confirmed()
        owner = host.owning_backlog
        arrived, committed = threading.Event(), threading.Event()

        @contextmanager
        def after_start(binding):
            arrived.set()
            self.assertTrue(committed.wait(10))
            with owner(binding) as backlog:
                yield backlog

        host.owning_backlog = after_start
        with ThreadPoolExecutor(1) as pool:
            publish = pool.submit(host.publish, request)
            self.assertTrue(arrived.wait(10))
            host.mutate("start", "deploy")
            committed.set()
            result = publish.result(10)
        self.assertEqual(result["outcome"], "stale")
        self.assertIn("no longer queued", result["reason"])
        fresh = host.preview()
        self.assertEqual(fresh["outcome"], "stale")
        self.assertFalse(host.display(fresh["request"])["eligibility"])
        self.assertEqual(host.packets(), [])

    def test_recreated_identical_task_cannot_reuse_confirmation(self):
        host = self.host
        request = self.confirmed()
        original_bytes = host.backlog.read_bytes()
        host.mutate("rm", "deploy")
        host.mutate("add", "deploy", "Deploy", "--blocked-by", "prep")
        self.assertEqual(host.backlog.read_bytes(), original_bytes)
        self.assertEqual(host.publish(request)["outcome"], "stale")
        self.assertEqual(host.packets(), [])

    def test_prerequisite_completion(self):
        request = self.confirmed()
        self.host.mutate("done", "prep")
        result = self.host.publish(request)
        self.assertEqual(result["outcome"], "stale")
        self.assertIn("no current unmet start condition", result["reason"])
        fresh = self.host.preview()
        self.assertEqual(fresh["outcome"], "stale")
        draft = self.host.display(fresh["request"])
        self.assertFalse(draft["eligibility"])
        self.assertEqual(draft["prerequisite"], [])
        self.assertEqual(self.host.packets(), [])

    def test_publisher_waits_for_canonical_lock_recovery(self):
        host = self.host
        request = self.confirmed()
        guard_path = host.backlog.with_name(host.backlog.name + ".lock-recovery")
        with guard_path.open("a") as guard:
            fcntl.flock(guard, fcntl.LOCK_EX)
            with self.assertRaisesRegex(Unavailable, "barrier is busy"):
                host.publish(request)
            self.assertFalse(host.backlog.with_name(host.backlog.name + ".lock").exists())
            self.assertEqual(host.packets(), [])
        self.assertEqual(host.publish(request)["outcome"], "published")

    def test_publish_wins_at_normal_tasks_axi_write_barrier(self):
        host = self.host
        request = self.confirmed()
        read, allow = threading.Event(), threading.Event()

        def pause(draft):
            self.assertTrue(draft["eligible"])
            read.set()
            self.assertTrue(allow.wait(10))

        host.on_read = pause
        with ThreadPoolExecutor(2) as pool:
            publish = pool.submit(host.publish, request)
            self.assertTrue(read.wait(10))
            write = pool.submit(host.mutate, "start", "deploy", check=False)
            self.assertTrue(host.backlog.with_suffix(".md.lock").is_file())
            self.assertEqual(host.packets(), [])
            refused = write.result(10)
            self.assertNotEqual(refused.returncode, 0)
            self.assertIn("LOCKED", refused.stdout + refused.stderr)
            allow.set()
            receipt = publish.result(10)
        host.mutate("start", "deploy")
        self.assertEqual(receipt["outcome"], "published")
        self.assertEqual(len(host.packets()), 1)

    def test_uncoordinated_and_unavailable_owner(self):
        host = self.host
        request = self.confirmed()
        for option in ("coordinated", "available"):
            setattr(host, option, False)
            with self.assertRaises(Unavailable):
                host.publish(request)
            setattr(host, option, True)
        self.assertEqual(host.packets(), [])

    def test_failure_before_install_and_concurrent_replay(self):
        host = self.host
        request = self.confirmed()
        host.failure = "before-install"
        with self.assertRaises(OSError):
            host.publish(request)
        self.assertEqual(host.packets(), [])
        self.assertEqual(host.preview()["outcome"], "confirmed")
        host.failure = None
        with ThreadPoolExecutor(2) as pool:
            one, two = pool.map(host.publish, [request, request])
        self.assertEqual(one, two)
        self.assertEqual(len(host.packets()), 1)
        host.mutate("start", "deploy")
        self.assertEqual(host.publish(request), one)

    def test_dated_hold_settles_before_owner_goes_offline(self):
        host = self.host
        host.mutate("unblock", "deploy", "--by", "prep")
        host.mutate("hold", "deploy", "--reason", "Wait for launch", "--until", "2099-01-15")
        host.choices *= 4
        held = True
        run = subprocess.run

        def owner_read(args, **kwargs):
            result = run(args, **kwargs)
            if args[:3] == [TASKS_AXI, "show", "deploy"]:
                self.assertIn("  held: yes\n", result.stdout)
                if not held:
                    result.stdout = result.stdout.replace("  held: yes\n", "  held: no\n", 1)
            return result

        def release_hold():
            nonlocal held
            held = False

        utc_after_midnight = datetime(2099, 1, 15, 0, 30, tzinfo=timezone.utc).timestamp()
        with (patch("fm_bearings_assignment.subprocess.run", side_effect=owner_read),
              patch("fm_bearings_assignment.time.time", return_value=utc_after_midnight)):
            first, second, third, fourth = (host.preview(i)["request"] for i in range(1, 5))
            self.assertEqual(host.decision(third)["outcome"], "confirmed")
            self.assertEqual(host.decision(fourth)["outcome"], "confirmed")
            held = False
            for request, decision in ((first, "confirm"), (second, "decline")):
                self.assertEqual(host.decision(request, decision)["outcome"], "stale")

            held = True
            host.on_stage = release_hold
            result = host.publish(third)
            self.assertEqual(result["outcome"], "stale")
            self.assertNotIn("receipt", result)
            self.assertEqual(host.packets(), [])

            held = True
            host.on_stage = None
            self.assertEqual(host.publish(fourth)["outcome"], "published")

        host.available = False
        endpoint = SupervisorEndpoint(host.publisher, SURFACE, host.origin, os.geteuid() + 1)
        handled = {"operation": "handled", "origin": host.origin, "source": SOURCE, "sequence": 1,
                   "inbox": str(host.capture_inbox), "digest": host.capture_digest}
        proof = {**handled, "operation": "is-handled"}
        with self.assertRaises(Unavailable):
            endpoint.dispatch(proof)
        self.assertEqual(endpoint.dispatch(handled),
                         {"marker": "handled", "message": "Board feedback acknowledged"})
        self.assertEqual(host.marker.read_text(), host.capture_digest)
        self.assertEqual(endpoint.dispatch(proof), {"marker": "already-handled"})
        self.assertEqual(endpoint.dispatch(handled)["marker"], "already-handled")

    def test_replaced_inbox_after_staging_can_settle_without_a_receipt(self):
        host = self.host
        request = self.confirmed()
        displaced = host.inbox.with_name("displaced")

        def replace_inbox():
            host.inbox.rename(displaced)
            host.inbox.mkdir()

        host.on_stage = replace_inbox
        outcome = host.publish(request)
        self.assertEqual(outcome["outcome"], "stale")
        self.assertNotIn("receipt", outcome)
        self.assertEqual(list(displaced.iterdir()), [])
        self.assertEqual(host.packets(), [])
        self.assertEqual(host.ack()["marker"], "handled")

    def after_install(self, alter_packet=None):
        host = self.host
        request = self.confirmed()

        def interrupt(packet_id):
            if alter_packet is not None:
                alter_packet(host.inbox / (packet_id + ".md"))
            raise OSError("transport response interrupted")

        host.on_install = interrupt
        with self.assertRaises(OSError):
            host.publish(request)
        self.assertEqual(host.preview()["outcome"], "indeterminate")
        host.on_install = None
        return host.publish(request)

    def test_recover_matching_install(self):
        result = self.after_install()
        self.assertEqual(result["message"], "Published to Packet Router")
        self.assertEqual(len(self.host.packets()), 1)

    def test_recover_large_matching_install(self):
        host = self.host
        host.note_override = "x" * (2**20)
        result = self.after_install()
        self.assertEqual(result.get("message"), "Published to Packet Router")
        packet, = host.packets()
        payload = packet.read_bytes()
        self.assertGreater(len(payload), 2**20)
        self.assertEqual(result["receipt"]["packet_digest"], hashlib.sha256(payload).hexdigest())
        self.assertEqual(host.ack()["marker"], "handled")

    def test_recovery_refuses_extra_bytes_after_exact_mib(self):
        host = self.host
        host.note_override = ""
        request = host.preview()["request"]
        _, packet_without_note = host.publisher.packet(request, host.display(request))
        host.note_override = "x" * (2**20 - len(packet_without_note))

        def append_extra_bytes(packet):
            self.assertEqual(packet.stat().st_size, 2**20)
            with packet.open("ab") as stream:
                stream.write(b"extra bytes")

        result = self.after_install(append_extra_bytes)
        self.assertEqual(result["outcome"], "indeterminate")
        self.assertNotIn("receipt", result)
        self.assertNotIn("message", result)
        packet, = host.packets()
        self.assertTrue(packet.read_bytes().endswith(b"extra bytes"))
        with self.assertRaises(Unavailable):
            host.ack()
        self.assertFalse(host.marker.exists())

    def test_moved_without_receipt_remains_indeterminate(self):
        result = self.after_install(lambda packet: packet.rename(self.host.directory / "consumed.md"))
        self.assertEqual(result["outcome"], "indeterminate")
        self.assertNotIn("message", result)
        self.assertEqual(self.host.packets(), [])
        with self.assertRaises(Unavailable):
            self.host.ack()

    def test_decline_stale_and_marker_failure(self):
        host = self.host
        host.choices.append(copy.deepcopy(host.choices[0]))
        decline, stale = [host.preview(position)["request"] for position in (1, 2)]
        host.decision(decline, "decline")
        host.decision(stale)
        host.mutate("start", "deploy")
        result = host.publish(stale)
        self.assertEqual(result["outcome"], "stale")
        self.assertIn("no longer queued", result["reason"])
        self.assertEqual(host.publish(decline)["outcome"], "declined")
        host.marker_failure = True
        with self.assertRaises(Unavailable):
            host.ack()
        self.assertFalse(host.publisher.acknowledged(
            SURFACE, host.origin, SOURCE, 1, host.capture_digest, inbox=str(host.capture_inbox)))
        host.marker_failure = False
        host.complete = False
        with self.assertRaises(Unavailable):
            host.ack()
        host.complete = True
        self.assertEqual(host.ack(), {"marker": "handled", "message": "Board feedback acknowledged"})
        self.assertEqual(host.ack()["marker"], "already-handled")
        self.assertEqual(host.packets(), [])

    def test_real_capture_mixed_and_concrete_protected_marker(self):
        host = self.host
        current = host.use_durable_captures()
        stem = current / (SOURCE + ".1")
        result = Path(str(stem) + ".result")
        adapter = Path(str(stem) + ".adapter")
        marker = Path(str(stem) + ".handled")
        adapter.write_bytes(ASSIGNMENT_ADAPTER + b"capture-tail=n\n")
        result.write_text(MIXED_CAPTURE.removesuffix("\n"))
        host.capture_digest = hashlib.sha256(adapter.read_bytes() + b"\x00" + result.read_bytes()).hexdigest()
        other = subprocess.check_output([ROOT / "bin/fm-procevent-lavish.sh", "answers", result])
        self.assertIn(b"another-action", other)
        request = host.preview()["request"]
        host.decision(request, "decline")
        marker.symlink_to(host.directory / "elsewhere")
        with self.assertRaises(OSError):
            host.ack()
        marker.unlink()
        marker.write_text("")
        self.assertFalse(host.publisher.acknowledged(
            SURFACE, host.origin, SOURCE, 1, host.capture_digest, inbox=str(current)))
        self.assertEqual(host.ack()["marker"], "handled")
        self.assertEqual(marker.read_text().strip(), host.capture_digest)
        self.assertEqual(host.ack()["marker"], "already-handled")

        second = current / (SOURCE + ".2.result")
        second_adapter = b"lavish\nassignments=ordinary\n"
        second.with_suffix(".adapter").write_bytes(second_adapter)
        complete = MIXED_CAPTURE
        second.write_text(complete)
        preview = host.publisher.preview(SURFACE, host.origin, SOURCE, 2, 1, inbox=str(current))
        request = preview["request"]
        clipped = "".join(complete.splitlines(keepends=True)[:4])
        second.write_text(clipped)
        with self.assertRaises(Unavailable):
            host.decision(request)
        second.write_text(complete)
        host.decision(request)

        for incomplete in (clipped, complete.split("next_step:")[0]):
            with self.subTest(incomplete=incomplete):
                second.write_text(incomplete)
                inspection = subprocess.check_output([ROOT / "bin/fm-procevent-lavish.sh", "assignments", second])
                self.assertEqual([json.loads(line) for line in inspection.splitlines()],
                                 [{"question": "deploy", "owner": "owner", "agent": "helper"}])
                with self.assertRaises(Unavailable):
                    host.publisher.preview(SURFACE, host.origin, SOURCE, 2, 1, inbox=str(current))
                with self.assertRaises(Unavailable):
                    host.publisher.display_preview(SURFACE, host.origin, request)
                with self.assertRaises(Unavailable):
                    host.publish(request)
                capture_digest = hashlib.sha256(second_adapter + b"\x00" + second.read_bytes()).hexdigest()
                with self.assertRaises(Unavailable):
                    host.publisher.acknowledge(SURFACE, host.origin, SOURCE, 2, capture_digest, inbox=str(current))
                self.assertEqual(host.packets(), [])
                self.assertFalse(second.with_suffix(".handled").exists())

    def endpoints(self, *surfaces):
        return [SupervisorEndpoint(self.host.publisher, surface, self.host.origin, os.geteuid() + 1)
                for surface in surfaces]

    def handled_request(self, operation="handled"):
        host = self.host
        return {"operation": operation, "origin": host.origin, "source": SOURCE, "sequence": 1,
                "inbox": str(host.capture_inbox), "digest": host.capture_digest}

    def test_replacement_surface_cannot_acknowledge_another_surfaces_capture(self):
        root = self.host.directory
        for outcome in ("declined", "stale"):
            with self.subTest(outcome=outcome):
                self.host = host = FixtureHost(root / outcome)
                current = host.use_durable_captures()
                result = current / f"{SOURCE}.1.result"
                result.write_text(MIXED_CAPTURE)
                result.with_suffix(".adapter").write_bytes(ASSIGNMENT_ADAPTER)
                host.capture_digest = hashlib.sha256(ASSIGNMENT_ADAPTER + b"\0" + result.read_bytes()).hexdigest()
                marker = current / f"{SOURCE}.1.handled"
                request = host.preview()["request"]
                if outcome == "declined":
                    self.assertEqual(host.decision(request, "decline")["outcome"], outcome)
                else:
                    host.decision(request)
                    host.mutate("start", "deploy")
                    self.assertEqual(host.publish(request)["outcome"], outcome)

                host.enablement_file.unlink()
                host.install_binding("replacement-surface")
                settling, replacement = self.endpoints(SURFACE, "replacement-surface")
                preview = {"operation": "preview", "origin": host.origin, "source": SOURCE,
                           "sequence": 1, "inbox": str(current), "position": 1}
                handled = self.handled_request()
                status = self.handled_request("is-handled")
                refusals = ((preview, "request belongs to a different surface or originating home"),
                            (handled, "assignment capture still lacks protected outcomes from this surface"),
                            (status, "protected acknowledgement is pending"))
                for operation, message in refusals:
                    with self.assertRaises(Unavailable) as error:
                        replacement.dispatch(operation)
                    self.assertEqual(str(error.exception), message)
                self.assertFalse(marker.exists())
                self.assertEqual(host.publish(request)["outcome"], outcome)
                host.available = False
                self.assertEqual(settling.dispatch(handled),
                                 {"marker": "handled", "message": "Board feedback acknowledged"})
                self.assertEqual(marker.read_text().strip(), host.capture_digest)
                self.assertEqual(settling.dispatch(status), {"marker": "already-handled"})
                for operation, message in refusals:
                    with self.assertRaises(Unavailable) as error:
                        replacement.dispatch(operation)
                    self.assertEqual(str(error.exception), message)
                host.install_binding(SURFACE)
                with self.assertRaisesRegex(Unavailable, "capture is already acknowledged"):
                    settling.dispatch(preview)

    def test_capture_settled_through_two_surfaces_stays_pending(self):
        host = self.host
        host.choices.append(copy.deepcopy(host.choices[0]))
        host.decision(host.preview(1)["request"], "decline")
        host.enablement_file.unlink()
        host.install_binding("replacement-surface")
        second = host.publisher.preview(
            "replacement-surface", host.origin, SOURCE, 1, 2, inbox=str(host.capture_inbox))["request"]
        self.assertEqual(host.decision(second, "decline", surface="replacement-surface")["outcome"], "declined")
        for endpoint in self.endpoints(SURFACE, "replacement-surface"):
            for operation in ("handled", "is-handled"):
                with self.assertRaises(Unavailable):
                    endpoint.dispatch(self.handled_request(operation))
        self.assertFalse(host.marker.exists())

    def test_acknowledgement_recorded_without_a_surface_stays_pending(self):
        host = self.host
        host.decision(host.preview()["request"], "decline")
        legacy_marker = f"{host.capture_digest}\n"
        host.marker.write_text(legacy_marker)
        legacy_capture = {
            "origin": host.origin,
            "inbox": str(host.capture_inbox),
            "source": SOURCE,
            "sequence": 1,
            "digest": host.capture_digest,
        }
        legacy_bytes = json.dumps(legacy_capture, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        key = hashlib.sha256(legacy_bytes).hexdigest()
        with closing(sqlite3.connect(host.publisher.ledger)) as ledger:
            ledger.executescript(
                "DROP TABLE acknowledgements; CREATE TABLE acknowledgements (capture TEXT PRIMARY KEY);")
            ledger.execute("INSERT INTO acknowledgements VALUES (?)", (key,))
            ledger.commit()
        host.publisher = Publisher(host.publisher.ledger, host)
        endpoint, = self.endpoints(SURFACE)
        for operation, message in (("is-handled", "pending"), ("handled", "not bound to this surface")):
            with self.assertRaisesRegex(Unavailable, message):
                endpoint.dispatch(self.handled_request(operation))
        host.install_binding("replacement-surface")
        for surface in (SURFACE, "replacement-surface"):
            with self.assertRaisesRegex(Unavailable, "different surface"):
                host.publisher.preview(surface, host.origin, SOURCE, 1, 1, inbox=str(host.capture_inbox))
        self.assertEqual(host.marker.read_text(), legacy_marker)

    def test_durable_capture_preserves_unicode_owner_in_json_lines(self):
        host = self.host
        inbox = host.use_durable_captures()
        unicode_owner = "owner\u2028west"
        host.install_binding(SURFACE, unicode_owner)
        task_title = "Deploy\u0085west"
        blocker_title = "Gather\u0085prerequisites"
        hold_reason = "Wait\u0085for launch"
        host.mutate("add", "prep-unicode", blocker_title)
        host.mutate("add", "deploy-unicode", task_title, "--blocked-by", "prep-unicode")
        host.mutate("hold", "deploy-unicode", "--reason", hold_reason, "--until", "2099-01-15")
        choices = [{"question": "deploy", "owner": "owner", "agent": "helper"},
                   {"question": "deploy-unicode", "owner": unicode_owner, "agent": "helper"}]
        prompts = []
        for position, choice in enumerate(choices, 1):
            context = json.dumps({"schema": "fm-bearings-assignment.v1", **choice})
            prompt = json.dumps("Context data: " + context)
            prompts.append(f"  {position},{prompt},form,choice,Help\n")
        payload = ("session:\n  status: feedback\nprompts[2]{uid,prompt,selector,tag,text}:\n"
                   + "".join(prompts) + "next_step: Review the feedback\n").encode()
        result = inbox / f"{SOURCE}.1.result"
        result.write_bytes(payload)
        result.with_suffix(".adapter").write_bytes(ASSIGNMENT_ADAPTER)
        host.capture_digest = hashlib.sha256(ASSIGNMENT_ADAPTER + b"\0" + payload).hexdigest()
        self.assertEqual(host.capture(host.origin, SOURCE, 1)["assignments"], choices)
        for position, choice in enumerate(choices, 1):
            request = host.preview(position)["request"]
            draft = host.display(request)
            self.assertEqual(draft["owner"], choice["owner"])
            if choice["owner"] == unicode_owner:
                self.assertIn(f"{task_title} (deploy-unicode)", draft["note"])
                self.assertIn(f"- {blocker_title} (prep-unicode)", draft["note"])
                self.assertIn(f"- {hold_reason} (until 2099-01-15)", draft["note"])
            self.assertEqual(host.decision(request, "decline")["outcome"], "declined")
        self.assertEqual(host.ack()["marker"], "handled")
        self.assertTrue(host.publisher.acknowledged(SURFACE, host.origin, SOURCE, 1, host.capture_digest, inbox=str(inbox)))

    def test_durable_capture_survives_a_lower_launch_limit(self):
        host = self.host
        with patch.dict(os.environ, {"FM_PROCEVENT_MAX_OUTPUT_BYTES": "2097152"}):
            inbox = host.use_durable_captures()
            result = inbox / f"{SOURCE}.1.result"
            result.write_text(MIXED_CAPTURE + 'dom_snapshot: "' + 'a' * 1572864 + '"\n')
            result.with_suffix(".adapter").write_bytes(ASSIGNMENT_ADAPTER)
            host.capture_digest = hashlib.sha256(ASSIGNMENT_ADAPTER + b"\0" + result.read_bytes()).hexdigest()
            request = host.preview()["request"]
        with patch.dict(os.environ, {"FM_PROCEVENT_MAX_OUTPUT_BYTES": "1048576"}):
            host.use_durable_captures()
            host.publisher = Publisher(host.publisher.ledger, host)
            self.assertEqual(host.preview(), {"request": request, "outcome": "awaiting-confirmation"})
            host.display(request)
            host.decision(request)
            self.assertEqual(host.publish(request)["outcome"], "published")
            self.assertEqual(host.ack()["marker"], "handled")
            self.assertTrue(host.publisher.acknowledged(
                SURFACE, host.origin, SOURCE, 1, host.capture_digest, inbox=str(inbox)))

    def test_endpoint_acknowledges_retained_assignment_after_board_repoint(self):
        host = self.host
        inbox = host.use_durable_captures()
        home = Path(host.origin)
        initial, replacement = home / "previous-board", home / "replacement-board"
        for target in (initial, replacement):
            target.mkdir()
            (target / "bearings-board.html").touch()
        alias = home / ".lavish"
        alias.symlink_to(initial, target_is_directory=True)
        source_id = [ROOT / "bin/fm-procevent-lavish.sh", "source-id", alias / "bearings-board.html"]
        retained = subprocess.check_output(source_id, text=True).strip()
        result = inbox / f"{retained}.1.result"
        result.write_text(MIXED_CAPTURE)
        result.with_suffix(".adapter").write_bytes(ASSIGNMENT_ADAPTER)
        capture_digest = hashlib.sha256(ASSIGNMENT_ADAPTER + b"\0" + result.read_bytes()).hexdigest()

        alias.unlink()
        alias.symlink_to(replacement, target_is_directory=True)
        active = subprocess.check_output(source_id, text=True).strip()
        self.assertNotEqual(retained, active)
        active_result = inbox / f"{active}.1.result"
        active_result.write_bytes(result.read_bytes())
        active_result.with_suffix(".adapter").write_bytes(ASSIGNMENT_ADAPTER)

        endpoint = SupervisorEndpoint(host.publisher, SURFACE, host.origin, os.geteuid() + 1)
        coordinates = {"origin": host.origin, "source": retained, "sequence": 1, "inbox": str(inbox)}
        preview = endpoint.dispatch({"operation": "preview", **coordinates, "position": 1})
        self.assertEqual(set(preview), {"request", "outcome"})
        self.assertEqual(preview["outcome"], "awaiting-confirmation")
        self.assertIn("Gather prerequisites", host.display(preview["request"])["note"])
        host.decision(preview["request"], "decline")
        with self.assertRaises(Unavailable):
            endpoint.dispatch({"operation": "handled", **coordinates, "digest": "0" * 64})
        self.assertFalse(result.with_suffix(".handled").exists())
        self.assertEqual(
            endpoint.dispatch({"operation": "handled", **coordinates, "digest": capture_digest}),
            {"marker": "handled", "message": "Board feedback acknowledged"},
        )
        self.assertEqual(result.with_suffix(".handled").read_text(), capture_digest + "\n")
        proof = {"operation": "is-handled", **coordinates, "digest": capture_digest}
        self.assertEqual(endpoint.dispatch(proof), {"marker": "already-handled"})
        with self.assertRaises(Unavailable):
            endpoint.dispatch({**proof, "source": active})
        self.assertFalse(active_result.with_suffix(".handled").exists())
        self.assertEqual(host.packets(), [])

    def test_protected_operations_refuse_a_copied_capture_inbox(self):
        host = self.host
        inbox = host.use_durable_captures()
        result = inbox / f"{SOURCE}.1.result"
        result.write_text(MIXED_CAPTURE)
        result.with_suffix(".adapter").write_bytes(ASSIGNMENT_ADAPTER)
        capture_digest = hashlib.sha256(ASSIGNMENT_ADAPTER + b"\0" + result.read_bytes()).hexdigest()
        copied_inbox = host.directory / "copied-state" / inbox.name
        shutil.copytree(inbox, copied_inbox)
        endpoint = SupervisorEndpoint(host.publisher, SURFACE, host.origin, os.geteuid() + 1)
        coordinates = {"origin": host.origin, "source": SOURCE, "sequence": 1, "inbox": str(inbox)}
        preview = {"operation": "preview", **coordinates, "position": 1}
        handled = {"operation": "handled", **coordinates, "digest": capture_digest}
        with self.assertRaisesRegex(Unavailable, "different capture inbox"):
            endpoint.dispatch({**preview, "inbox": str(copied_inbox)})
        request = endpoint.dispatch(preview)["request"]
        host.decision(request, "decline")
        with self.assertRaisesRegex(Unavailable, "different capture inbox"):
            endpoint.dispatch({**handled, "inbox": str(copied_inbox)})
        marker = result.with_suffix(".handled")
        self.assertFalse(marker.exists())
        self.assertFalse((copied_inbox / marker.name).exists())
        self.assertEqual(endpoint.dispatch(handled)["marker"], "handled")
        shutil.copy2(marker, copied_inbox)
        proof = {**handled, "operation": "is-handled"}
        self.assertEqual(endpoint.dispatch(proof)["marker"], "already-handled")
        with self.assertRaisesRegex(Unavailable, "different capture inbox"):
            endpoint.dispatch({**proof, "inbox": str(copied_inbox)})

    def test_ordinary_feedback_uses_generic_handling_only(self):
        host = self.host
        inbox = host.use_durable_captures()
        result = inbox / f"{SOURCE}.1.result"
        payload = b"session:\n  status: feedback\nprompts: []\nnext_step: Review the feedback\n"
        result.write_bytes(payload)
        result.with_suffix(".adapter").write_bytes(b"lavish\n")
        marker = result.with_suffix(".handled")
        endpoint = SupervisorEndpoint(host.publisher, SURFACE, host.origin, os.geteuid() + 1)
        request = {"origin": host.origin, "source": SOURCE, "sequence": 1, "inbox": str(inbox),
                   "digest": hashlib.sha256(b"lavish\n\0" + payload).hexdigest()}
        with self.assertRaises(Unavailable):
            endpoint.dispatch({"operation": "handled", **request})
        self.assertFalse(marker.exists())
        with closing(sqlite3.connect(host.publisher.ledger)) as ledger:
            self.assertEqual(ledger.execute("SELECT COUNT(*) FROM acknowledgements").fetchone(), (0,))

        output = subprocess.check_output(
            [ROOT / "bin/fm-procevent.sh", "handled", SOURCE, "1"],
            env={**os.environ, "FM_HOME": host.origin, "FM_STATE_OVERRIDE": str(inbox.parent),
                 "FM_PROCEVENT_CLAIM_ROOT": str(Path(host.origin) / "claims")},
            text=True,
        )
        self.assertEqual(output, f"handled: {SOURCE} 1\n")
        self.assertEqual(marker.read_bytes(), b"")
        with self.assertRaises(Unavailable):
            endpoint.dispatch({"operation": "is-handled", **request})


def isolated_principal_regression(directory):
    host = FixtureHost(directory)
    host.owner.parent.chmod(0o700)
    host.inbox.chmod(0o700)
    directory.chmod(0o711)
    request = host.preview()["request"]
    endpoint = SupervisorEndpoint(host.publisher, SURFACE, host.origin, supervisor_uid=1)
    publisher_uid = 2
    unrelated_uid = 3
    config = Path(host.origin) / "config"
    config.mkdir(parents=True)
    config.parent.chmod(0o755)
    config.chmod(0o755)
    host.capture_inbox.mkdir(parents=True)
    host.capture_inbox.parent.chmod(0o755)
    host.capture_inbox.chmod(0o755)
    manifest = config / "bearings-assignment-endpoint.json"
    record = {
        "schema": "fm-bearings-assignment-endpoint.v1", "origin": host.origin,
        "socket": str(directory / "supervisor.sock"), "uid": publisher_uid,
    }
    manifest.write_bytes(encode(record))
    manifest.chmod(0o644)
    client_script = directory / "assignment-client.py"
    shutil.copyfile(ROOT / "bin/fm-bearings-assignment.py", client_script)
    client_script.chmod(0o444)
    os.chdir(directory)
    with (socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener,
          socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as unrelated_listener,
          socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as publisher_listener):
        for sock, path, uid in ((listener, "supervisor.sock", 0),
                                (unrelated_listener, "unrelated.sock", unrelated_uid),
                                (publisher_listener, "publisher.sock", publisher_uid)):
            sock.bind(path)
            os.chmod(path, 0o666)
            os.setresuid(uid, uid, 0)
            try:
                sock.listen()
            finally:
                os.setresuid(0, 0, 0)
            sock.settimeout(10)
        actor = """
import json, os, socket, subprocess, sys
origin, request, mode, capture, inbox = sys.argv[1:]
def call(operation, **payload):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.connect("supervisor.sock")
        envelope = {"operation": operation, "origin": origin, **payload}
        client.sendall(json.dumps(envelope).encode() + b"\\n")
        return json.loads(client.makefile().readline())
def cli(*args):
    return subprocess.run([sys.executable, "-B", "assignment-client.py", *args],
                          env={**os.environ, "FM_HOME": origin}, capture_output=True, text=True)
if mode == "wrong-supervisor":
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.connect("supervisor.sock")
        reply = json.loads(client.makefile().readline())
    assert not reply["ok"] and reply["error"] == "the supervisor connection has the wrong principal", reply
    sys.exit(0)
assert os.geteuid() == 1
if mode == "wrong-publisher":
    result = cli("publish", request)
    assert result.returncode == 1 and "the connected publisher has the wrong principal" in result.stderr, result
    assert not result.stdout, result
    sys.exit(0)
for path in ("private/forged", "router/inbox/new/forged", "router/inbox/forged"):
    try:
        open(path, "w").close()
    except PermissionError:
        pass
    else:
        raise AssertionError("model wrote " + path)
try:
    open("owner/data/backlog.md").close()
except PermissionError:
    pass
else:
    raise AssertionError("the parent could read the owner directly")
if mode == "forge":
    for operation in ("record-human-decision", "publish"):
        assert not call(operation, request=request, decision="confirm",
                        principal="captain", source_label="trusted-chat")["ok"]
    assert not call("publish", request=request)["ok"]
    assert not call("status", request=request)["ok"]
else:
    published = cli("publish", request)
    assert published.returncode == 0, published
    assert json.loads(published.stdout)["message"] == "Published to Packet Router", published
    handled = cli("handled", "lavish-fixture", "1", capture, inbox)
    assert handled.returncode == 0 and handled.stdout == "handled\\n", handled
"""
        def run_model(listener, mode, connections, uid=1):
            command = ["setpriv", f"--reuid={uid}", f"--regid={uid}", "--clear-groups",
                       sys.executable, "-c", actor, host.origin, request]
            model = subprocess.Popen([*command, mode, host.capture_digest, str(host.capture_inbox)])
            try:
                for _ in range(connections):
                    connection, _ = listener.accept()
                    with connection:
                        if mode == "wrong-publisher":
                            connection.settimeout(10)
                            assert connection.recv(1) == b"", "the client sent a request to the wrong publisher"
                        else:
                            endpoint.serve(connection)
                assert model.wait(10) == 0
            finally:
                if model.poll() is None:
                    model.kill()
                    model.wait()

        run_model(listener, "forge", 4)
        assert not host.packets()
        host.decision(request)
        for uid in (0, unrelated_uid):
            run_model(listener, "wrong-supervisor", 1, uid=uid)
            assert not host.packets() and not host.marker.exists()
        for wrong_listener, path in ((listener, "supervisor.sock"), (unrelated_listener, "unrelated.sock")):
            record["socket"] = str(directory / path)
            manifest.write_bytes(encode(record))
            run_model(wrong_listener, "wrong-publisher", 1)
            assert not host.packets() and not host.marker.exists()
        record["socket"] = str(directory / "publisher.sock")
        manifest.write_bytes(encode(record))
        run_model(publisher_listener, "publish", 2)
    assert len(host.packets()) == 1
    assert host.marker.exists()
    print("ok - the client accepts the protected peer and separate principals refuse wrong peers and direct writes")


if __name__ == "__main__":
    if os.environ.get("FM_BEARINGS_PRINCIPAL_FIXTURE") == "1":
        isolated_principal_regression(TEMP)
    else:
        unittest.main(verbosity=2)
