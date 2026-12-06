"""Protected Bearings assignment state machine for a trusted host and owner.

The host supplies immutable captures and verified surface/owner bindings.
It alone calls record_human_decision from an authenticated UI event. The
supervisor API exposes preview, publish, and capture acknowledgement.
See docs/configuration.md for the deployment guarantees this module requires.
"""

import fcntl
import hashlib
import json
import os
import re
import socket
import sqlite3
import stat
import struct
import subprocess
import tempfile
import time
from contextlib import closing, contextmanager
from datetime import datetime, timezone
from pathlib import Path


REGRESSIONS = frozenset({
    "confirmation", "exact-request", "owner-barrier", "publication", "handled",
})
TERMINAL = frozenset({"published", "declined", "stale"})
DIFFERENT_REQUEST_SCOPE = "request belongs to a different surface or originating home"
HOLD_EXPIRED = "The confirmed hold has expired."
HEX_DIGEST = re.compile(r"[0-9a-f]{64}\Z")
ROLE = re.compile(r"[A-Za-z0-9._-]{1,128}\Z")


class Unavailable(Exception):
    """The host cannot prove the authority or the state this operation needs."""


class PreinstallRefused(Unavailable):
    pass


def has_dated_hold(snapshot):
    return any(gate.get("until", "-") != "-" for gate in snapshot["prerequisite"])


def hold_expired(draft, current):
    return (draft["generation"] == current["generation"]
            and has_dated_hold(draft) and not has_dated_hold(current))


def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def digest(value):
    return hashlib.sha256(encode(value)).hexdigest()


def approval_time():
    return datetime.now(timezone.utc).isoformat()


def require_private_directory(path):
    info = path.stat()
    if (path.resolve() != path or not stat.S_ISDIR(info.st_mode)
            or info.st_uid != os.geteuid() or info.st_mode & 0o077):
        raise Unavailable("the publisher requires a private directory")


class LavishCaptures:
    """Read the runner's existing durable capture using its own decoder."""

    def __init__(self, origin, inbox, decoder, private_directory):
        self.origin = origin
        self.inbox = Path(inbox)
        self.decoder = decoder
        self.private_directory = Path(private_directory)
        require_private_directory(self.private_directory)
        if self.inbox.resolve() != self.inbox:
            raise Unavailable("capture inbox is not canonical")

    @staticmethod
    def read(path, maximum=None):
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise Unavailable("the durable board capture is unavailable")
            data = stream.read() if maximum is None else stream.read(maximum + 1)
        if maximum is not None and len(data) > maximum:
            raise Unavailable("the durable board capture exceeds the supported size")
        return data

    def capture(self, origin, source, sequence):
        if origin != self.origin:
            raise Unavailable("capture belongs to another originating home")
        if not ROLE.fullmatch(source):
            raise Unavailable("invalid capture source")
        if type(sequence) is not int or sequence < 0:
            raise Unavailable("invalid capture sequence")
        stem = f"{source}.{sequence}"
        adapter = self.read(self.inbox / (stem + ".adapter"), 64)
        result = self.read(self.inbox / (stem + ".result"))
        if not re.fullmatch(rb"lavish\n(?:assignments=(?:v1|ordinary|unknown)\n)?(?:capture-tail=[nsx]{1,4}\n)?", adapter):
            raise Unavailable("the durable capture is not owned by Lavish")
        with tempfile.TemporaryDirectory(dir=self.private_directory) as snapshot:
            copy = Path(snapshot) / "snapshot.result"
            copy.write_bytes(result)
            copy.with_suffix(".adapter").write_bytes(adapter)
            projection = subprocess.run(
                [self.decoder, "assignments-for-handled", copy],
                timeout=5, capture_output=True, check=False,
            )
            if projection.returncode != 0:
                raise Unavailable("the durable board capture could not be decoded")
        records = projection.stdout.removesuffix(b"\n").split(b"\n") if projection.stdout else []
        return {
            "origin": origin, "source": source, "sequence": sequence,
            "inbox": str(self.inbox),
            "digest": hashlib.sha256(adapter + b"\x00" + result).hexdigest(),
            "assignments": [json.loads(record) for record in records],
            "complete": True,
        }

    def commit_handled(self, capture, previously_acknowledged):
        """Install the marker under the host's process-event source lock."""
        stem = f"{capture['source']}.{capture['sequence']}"
        marker = self.inbox / (stem + ".handled")
        payload = (capture["digest"] + "\n").encode()
        try:
            current = self.read(marker, 65536)
        except FileNotFoundError:
            current = None
        if current == payload and previously_acknowledged:
            return "already-handled"
        with tempfile.NamedTemporaryFile(dir=self.inbox, prefix=".assignment-handled-", delete=False) as stage:
            staged = Path(stage.name)
            try:
                stage.write(payload)
                stage.flush()
                os.fsync(stage.fileno())
                os.replace(staged, marker)
                directory = os.open(self.inbox, os.O_DIRECTORY | os.O_NOFOLLOW)
                try:
                    os.fsync(directory)
                finally:
                    os.close(directory)
            finally:
                staged.unlink(missing_ok=True)
        return "handled"


class EnablementStore:
    """Read operator-installed verification records within the protected host.

    Bindings live at bindings/<hash of [surface,origin,owner]>.json. Their
    surface_evidence and owner_evidence maps name each required regression
    and the SHA-256 of its record in evidence/<sha256>.json. An evidence
    record identifies its axis, exact scope, property, and successful result.
    """

    def __init__(self, directory):
        self.directory = Path(directory)
        require_private_directory(self.directory)

    def read(self, name, key):
        require_private_directory(self.directory / name)
        path = self.directory / name / (key + ".json")
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream:
            info = os.fstat(stream.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or info.st_mode & 0o022):
                raise Unavailable("verification record is not protected")
            contents = stream.read(65537)
        if len(contents) > 65536:
            raise Unavailable("verification record exceeds the supported size")
        return json.loads(contents), hashlib.sha256(contents).hexdigest()

    def binding(self, surface, origin, owner):
        try:
            record, _ = self.read("bindings", digest([surface, origin, owner]))
        except FileNotFoundError:
            return None
        if record.get("schema") != "fm-bearings-assignment-enablement.v1":
            raise Unavailable("assignment enablement has an unsupported schema")
        return record

    def verification_evidence(self, axis, binding, property_name, expected):
        try:
            record, observed = self.read("evidence", expected)
        except FileNotFoundError:
            return False
        scope = {field: binding[field] for field in ("surface", "origin", "owner")}
        return (observed == expected
                and record.get("schema") == "fm-bearings-assignment-verification.v1"
                and record.get("scope") == scope and record.get("axis") == axis
                and record.get("property") == property_name and record.get("passed") is True)


class Publisher:
    """Methods run in the protected process, serialized by a private ledger."""

    def __init__(self, ledger, host):
        self.ledger = Path(ledger)
        require_private_directory(self.ledger.parent)
        if self.ledger.is_symlink():
            raise Unavailable("the publisher ledger must not be a symlink")
        self.host = host
        with closing(self.connect()) as db:
            db.executescript("""
                BEGIN IMMEDIATE;
                CREATE TABLE IF NOT EXISTS requests (
                    id TEXT PRIMARY KEY,
                    slot TEXT NOT NULL,
                    draft TEXT NOT NULL,
                    outcome TEXT NOT NULL,
                    decision TEXT,
                    attempt TEXT,
                    receipt TEXT,
                    reason TEXT
                );
                CREATE INDEX IF NOT EXISTS requests_slot ON requests (slot);
                CREATE TABLE IF NOT EXISTS current_requests (
                    slot TEXT PRIMARY KEY,
                    id TEXT NOT NULL REFERENCES requests (id)
                );
                CREATE TABLE IF NOT EXISTS interactions (
                    surface TEXT NOT NULL,
                    interaction TEXT NOT NULL,
                    PRIMARY KEY (surface, interaction)
                );
                CREATE TABLE IF NOT EXISTS acknowledgements (
                    capture TEXT PRIMARY KEY,
                    surface TEXT
                );
            """)
            if "surface" not in {column["name"] for column in db.execute("PRAGMA table_info(acknowledgements)")}:
                db.execute("ALTER TABLE acknowledgements ADD COLUMN surface TEXT")
            db.commit()

    def connect(self):
        db = sqlite3.connect(self.ledger, isolation_level=None)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys = ON")
        db.execute("PRAGMA synchronous = FULL")
        return db

    def capture(self, origin, source, sequence, *, inbox=None):
        capture = self.host.capture(origin, source, sequence)
        if ((capture["origin"], capture["source"], capture["sequence"])
                != (origin, source, sequence) or not HEX_DIGEST.fullmatch(capture["digest"])):
            raise Unavailable("capture identity could not be verified")
        if inbox is not None and capture["inbox"] != inbox:
            raise Unavailable("the protected publisher uses a different capture inbox")
        if not capture["complete"]:
            raise Unavailable("assignment capture is incomplete")
        if not capture["assignments"]:
            raise Unavailable("capture has no helper requests")
        return capture

    @staticmethod
    def capture_key(capture):
        return {field: capture[field] for field in ("origin", "inbox", "source", "sequence", "digest")}

    @classmethod
    def slot(cls, capture, position):
        return digest({"version": 1, **cls.capture_key(capture), "position": position})

    def binding(self, surface, origin, owner):
        binding = self.host.binding(surface, origin, owner)
        if binding is None:
            raise Unavailable("assignment routing is unavailable for this surface and owner")
        if (binding["surface"], binding["origin"], binding["owner"]) != (surface, origin, owner):
            raise Unavailable("assignment enablement has the wrong scope")
        for axis in ("surface_evidence", "owner_evidence"):
            proof = binding.get(axis, {})
            if not isinstance(proof, dict) or set(proof) != REGRESSIONS or any(
                not isinstance(value, str) or not HEX_DIGEST.fullmatch(value)
                or not self.host.verification_evidence(axis, binding, name, value)
                for name, value in proof.items()
            ):
                raise Unavailable("assignment verification evidence is incomplete")
        return binding

    def checked_binding(self, db, surface, origin, owner, *, expected=None):
        observed = None
        try:
            binding = self.binding(surface, origin, owner)
            observed = digest(binding)
            if expected is None or observed == expected:
                return binding
            raise Unavailable("enablement changed after preview")
        except (Unavailable, OSError, ValueError, TypeError, AttributeError, KeyError) as error:
            db.execute(
                """UPDATE requests SET outcome = 'superseded'
                   WHERE outcome IN ('awaiting-confirmation', 'confirmed') AND attempt IS NULL
                     AND json_extract(CAST(draft AS TEXT), '$.surface') = ?
                     AND json_extract(CAST(draft AS TEXT), '$.origin') = ?
                     AND json_extract(CAST(draft AS TEXT), '$.owner') = ?
                     AND json_extract(CAST(draft AS TEXT), '$.enablement') IS NOT ?""",
                (surface, origin, owner, observed),
            )
            db.commit()
            raise Unavailable(str(error)) from error

    def preview(self, surface, origin, source, sequence, position, *, inbox):
        capture = self.capture(origin, source, sequence, inbox=inbox)
        if type(position) is not int or not 1 <= position <= len(capture["assignments"]):
            raise Unavailable("assignment position does not occur in this capture")
        choice = capture["assignments"][position - 1]
        owner = choice["owner"]
        role = choice["agent"]
        task = choice["question"]
        if not ROLE.fullmatch(role) or not ROLE.fullmatch(task):
            raise Unavailable("capture has an invalid task or role")
        slot = self.slot(capture, position)
        with closing(self.connect()) as db:
            db.execute("BEGIN IMMEDIATE")
            binding = self.checked_binding(db, surface, origin, owner)
            proof = self.acknowledgement(db, capture)
            if proof is not None:
                if proof["surface"] is not None and proof["surface"] == surface:
                    raise Unavailable("capture is already acknowledged")
                raise Unavailable(DIFFERENT_REQUEST_SCOPE)
            if self.has_foreign_settlement(db, slot, surface):
                raise Unavailable(DIFFERENT_REQUEST_SCOPE)
            current = self.current(db, slot)
            if current is not None and (current["attempt"] or current["outcome"] in {"published", "declined"}):
                return self.request_status(current)
            with self.host.owning_backlog(binding) as backlog:
                draft = self.draft(surface, capture, position, binding, backlog)
                self.checked_binding(db, surface, origin, owner, expected=draft["enablement"])
            if current is not None and current["outcome"] != "superseded":
                previous = json.loads(current["draft"])
                previous.pop("preview")
                if draft == previous and (current["outcome"] != "stale" or not draft["eligibility"]):
                    return self.request_status(current)
            draft["preview"] = os.urandom(16).hex()
            request = digest(draft)
            outcome = "awaiting-confirmation" if draft["eligibility"] else "stale"
            db.execute(
                """INSERT INTO requests(id, slot, draft, outcome) VALUES (?, ?, ?, ?)
                   ON CONFLICT(id) DO NOTHING""",
                (request, slot, encode(draft), outcome),
            )
            db.execute(
                """INSERT INTO current_requests(slot, id) VALUES (?, ?)
                   ON CONFLICT(slot) DO UPDATE SET id = excluded.id""",
                (slot, request),
            )
            result = self.request_status(self.current(db, slot))
            db.commit()
            return result

    @classmethod
    def draft(cls, surface, capture, position, binding, backlog):
        choice = capture["assignments"][position - 1]
        snapshot = backlog.read(choice["question"], choice["agent"])
        if snapshot is None:
            raise Unavailable("the backlog or destination could not be verified")
        note = (
            f"{snapshot['note']}\n\n"
            f"Owner: {choice['owner']}\n"
            f"Bearings request: {capture['source']} / {capture['sequence']} / {position}"
        )
        return {
            "version": 1, **cls.capture_key(capture), "position": position,
            "surface": surface, "owner": choice["owner"], "task": choice["question"],
            "role": choice["agent"], "enablement": digest(binding),
            "generation": snapshot["generation"], "destination": snapshot["destination"],
            "prerequisite": snapshot["prerequisite"],
            "prerequisite_digest": digest(snapshot["prerequisite"]),
            "note": note, "note_digest": hashlib.sha256(note.encode()).hexdigest(),
            "eligibility": snapshot["eligible"], "reason": snapshot["reason"],
        }

    @staticmethod
    def current(db, slot):
        return db.execute(
            """SELECT requests.* FROM requests JOIN current_requests
               ON current_requests.id = requests.id WHERE requests.slot = ?""",
            (slot,),
        ).fetchone()

    @staticmethod
    def has_foreign_settlement(db, slot, surface):
        rows = db.execute("SELECT outcome, attempt, draft FROM requests WHERE slot = ?", (slot,))
        return any(
            (row["outcome"] in TERMINAL or row["attempt"])
            and json.loads(row["draft"]).get("surface") != surface
            for row in rows
        )

    @staticmethod
    def lookup(db, request):
        row = db.execute("SELECT * FROM requests WHERE id = ?", (request,)).fetchone()
        if row is None:
            raise Unavailable("unknown assignment request")
        return row

    @staticmethod
    def scoped_draft(row, surface, origin):
        draft = json.loads(row["draft"])
        if (draft["surface"], draft["origin"]) != (surface, origin):
            raise Unavailable(DIFFERENT_REQUEST_SCOPE)
        return draft

    def authorized_request(self, db, request, surface, origin):
        row = self.lookup(db, request)
        draft = self.scoped_draft(row, surface, origin)
        if row["outcome"] == "superseded" or self.current(db, row["slot"])["id"] != request:
            raise Unavailable("preview was superseded")
        return row, draft

    @staticmethod
    def supersede(db, request, message):
        db.execute("UPDATE requests SET outcome = 'superseded' WHERE id = ?", (request,))
        db.commit()
        raise Unavailable(message)

    def record_human_decision(self, event):
        """Trusted host ingress only. Its adapter authenticates the human UI event."""
        if event["decision"] not in {"confirm", "decline"} or not all(
            isinstance(event[field], str) and event[field]
            for field in ("principal", "interaction", "surface", "origin", "request", "draft_digest")
        ):
            raise Unavailable("an explicit authenticated interaction is required")
        request = event["request"]
        with closing(self.connect()) as db:
            db.execute("BEGIN IMMEDIATE")
            row, draft = self.authorized_request(db, request, event["surface"], event["origin"])
            if request != event["draft_digest"] or row["outcome"] != "awaiting-confirmation":
                raise Unavailable("the displayed draft is no longer awaiting this decision")
            scope = (draft["surface"], draft["origin"], draft["owner"])
            binding = self.checked_binding(db, *scope, expected=draft["enablement"])
            capture = self.capture(draft["origin"], draft["source"], draft["sequence"])
            if self.capture_key(capture) != self.capture_key(draft):
                self.supersede(db, request, "capture changed after preview")
            with self.host.owning_backlog(binding) as backlog:
                current = self.draft(draft["surface"], capture, draft["position"], binding, backlog)
                self.checked_binding(db, *scope, expected=draft["enablement"])
                if hold_expired(draft, current):
                    return self.stale(db, request, HOLD_EXPIRED)
                if {**current, "preview": draft["preview"]} != draft:
                    self.supersede(db, request, "the disclosed request changed after preview")
                try:
                    db.execute("INSERT INTO interactions VALUES (?, ?)", (event["surface"], event["interaction"]))
                except sqlite3.IntegrityError as error:
                    raise Unavailable("human interaction was already used") from error
                outcome = "confirmed" if event["decision"] == "confirm" else "declined"
                db.execute("UPDATE requests SET decision = ?, outcome = ? WHERE id = ?",
                           (encode({**event, "time": approval_time()}), outcome, request))
                db.commit()
            return self.result(self.lookup(db, request))

    def display_preview(self, surface, origin, request):
        """Read the stored proposal for the human-facing action renderer."""
        with closing(self.connect()) as db:
            db.execute("BEGIN IMMEDIATE")
            row, draft = self.authorized_request(db, request, surface, origin)
            if row["outcome"] not in TERMINAL and not row["attempt"]:
                self.checked_binding(db, surface, origin, draft["owner"], expected=draft["enablement"])
            capture = self.capture(origin, draft["source"], draft["sequence"])
            if self.capture_key(capture) != self.capture_key(draft):
                raise Unavailable("capture changed after preview")
            return self.result(row, include_draft=True)

    def publish(self, surface, origin, request):
        lock = self.ledger.with_suffix(".publish-lock")
        with closing(os.fdopen(os.open(lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600))) as stream:
            fcntl.flock(stream, fcntl.LOCK_EX)
            return self.publish_locked(surface, origin, request)

    def publish_locked(self, surface, origin, request):
        with closing(self.connect()) as db:
            db.execute("BEGIN IMMEDIATE")
            row, draft = self.authorized_request(db, request, surface, origin)
            if row["outcome"] in TERMINAL:
                return self.result(row)
            if row["attempt"]:
                return self.recover(db, row, draft)
            binding = self.checked_binding(db, surface, origin, draft["owner"], expected=draft["enablement"])
            if row["outcome"] != "confirmed":
                raise Unavailable("the exact draft has no trusted confirmation")
            with self.host.owning_backlog(binding) as backlog:
                self.checked_binding(db, surface, origin, draft["owner"], expected=draft["enablement"])
                capture = self.capture(origin, draft["source"], draft["sequence"])
                if self.capture_key(capture) != self.capture_key(draft):
                    return self.stale(db, request)
                current = self.draft(surface, capture, draft["position"], binding, backlog)
                reason = self.stale_reason(draft, current)
                if reason:
                    return self.stale(db, request, reason)
                return self.install(db, backlog, request, draft, capture, binding)

    @staticmethod
    def stale_reason(draft, current):
        if hold_expired(draft, current):
            return HOLD_EXPIRED
        if {**current, "preview": draft["preview"]} != draft:
            return current["reason"] or "The disclosed request changed."

    def stale(self, db, request, reason="The capture changed."):
        db.execute("UPDATE requests SET outcome = 'stale', reason = ?, attempt = NULL WHERE id = ?",
                   (reason, request))
        db.commit()
        return self.result(self.lookup(db, request))

    @staticmethod
    def packet(request, draft):
        packet_id = "pkt-bearings-" + request
        fields = {
            "type": "continuum-packet", "schema": "packet-router/v1", "kind": "note",
            "id": packet_id, "from": "firstmate", "role_target": draft["role"],
            "ask_of": draft["role"], "dedupe_key": "fm:bearings:" + request,
            "priority": "normal", "status": "new", "read_only": True,
        }
        headers = "\n".join(f"{key}: {json.dumps(value)}" for key, value in fields.items())
        return packet_id, f"---\n{headers}\n---\n\n{draft['note']}\n".encode()

    def install(self, db, backlog, request, draft, capture, binding):
        packet_id, packet = self.packet(request, draft)
        packet_digest = hashlib.sha256(packet).hexdigest()
        # The owner holds its write barrier across this entire operation.
        attempt = {
            "request": request, "draft_digest": request, "packet_id": packet_id,
            "packet_digest": packet_digest, "destination": draft["destination"],
        }

        try:
            with backlog.destination(draft["destination"]) as destination:
                with destination.stage(packet) as staged:
                    reason = None
                    if has_dated_hold(draft):
                        current = self.draft(draft["surface"], capture, draft["position"], binding, backlog)
                        reason = self.stale_reason(draft, current)
                    self.checked_binding(db, draft["surface"], draft["origin"], draft["owner"],
                                         expected=draft["enablement"])
                    if reason:
                        return self.stale(db, request, reason)
                    db.execute("UPDATE requests SET attempt = ? WHERE id = ?", (encode(attempt), request))
                    db.commit()
                    destination.install(staged, packet_id)
                    return self.receipt(db, attempt)
        except PreinstallRefused as error:
            return self.stale(db, request, str(error))

    def recover(self, db, row, draft):
        attempt = json.loads(row["attempt"])
        try:
            with self.host.committed_destination(draft["destination"]) as destination:
                committed = destination.committed(attempt["packet_id"], attempt["packet_digest"])
        except (OSError, Unavailable):
            committed = False
        if committed:
            return self.receipt(db, attempt)
        return {**self.result(row), "outcome": "indeterminate"}

    def receipt(self, db, attempt):
        db.execute("UPDATE requests SET receipt = ?, outcome = 'published' WHERE id = ?",
                   (encode(attempt), attempt["request"]))
        db.commit()
        return self.result(self.lookup(db, attempt["request"]))

    @staticmethod
    def request_status(row):
        outcome = "indeterminate" if row["attempt"] and not row["receipt"] else row["outcome"]
        return {"request": row["id"], "outcome": outcome}

    @classmethod
    def result(cls, row, include_draft=False):
        result = cls.request_status(row)
        if row["receipt"]:
            result["receipt"] = json.loads(row["receipt"])
            result["message"] = "Published to Packet Router"
        draft = json.loads(row["draft"])
        if include_draft:
            result["draft"] = draft
        if row["outcome"] == "stale":
            result["reason"] = row["reason"] or draft["reason"]
        return result

    def all_settled(self, db, capture, surface):
        """Every request is settled, and through this surface's authenticated identity."""
        for position in range(1, len(capture["assignments"]) + 1):
            slot = self.slot(capture, position)
            row = self.current(db, slot)
            if row is None or row["outcome"] not in TERMINAL:
                return False
            if self.has_foreign_settlement(db, slot, surface):
                return False
            if row["outcome"] == "published" and not row["receipt"]:
                return False
            if row["outcome"] == "declined" and not row["decision"]:
                return False
        return True

    def acknowledgement(self, db, capture):
        return db.execute(
            "SELECT surface FROM acknowledgements WHERE capture = ?", (digest(self.capture_key(capture)),)
        ).fetchone()

    def acknowledge(self, surface, origin, source, sequence, capture_digest, *, inbox):
        """Take the same source lock the runner uses to retain the capture."""
        with self.host.source_lock(origin, source):
            return self.acknowledge_locked(surface, origin, source, sequence, capture_digest, inbox)

    def acknowledge_locked(self, surface, origin, source, sequence, capture_digest, inbox):
        capture = self.capture(origin, source, sequence, inbox=inbox)
        with closing(self.connect()) as db:
            db.execute("BEGIN IMMEDIATE")
            if capture["digest"] != capture_digest or not self.all_settled(db, capture, surface):
                raise Unavailable("assignment capture still lacks protected outcomes from this surface")
            proof = self.acknowledgement(db, capture)
            if proof is not None and (proof["surface"] is None or proof["surface"] != surface):
                raise Unavailable("the capture acknowledgement is not bound to this surface")
            marker = self.host.commit_handled(capture, proof is not None)
            if marker not in {"handled", "already-handled"}:
                raise Unavailable("the handled marker could not be committed")
            db.execute("INSERT OR IGNORE INTO acknowledgements(capture, surface) VALUES (?, ?)",
                       (digest(self.capture_key(capture)), surface))
            db.commit()
        return {"marker": marker, "message": "Board feedback acknowledged"}

    def acknowledged(self, surface, origin, source, sequence, capture_digest, *, inbox):
        capture = self.capture(origin, source, sequence, inbox=inbox)
        with closing(self.connect()) as db:
            proof = self.acknowledgement(db, capture)
            return (capture["digest"] == capture_digest and proof is not None
                    and proof["surface"] is not None and proof["surface"] == surface)


class SupervisorEndpoint:
    """Serve one connection on the model's socket, never on the host UI ingress."""

    def __init__(self, publisher, surface, origin, supervisor_uid):
        if supervisor_uid == os.geteuid() or supervisor_uid <= 0:
            raise Unavailable("the supervisor must run under a separate unprivileged principal")
        self.publisher = publisher
        self.surface = surface
        self.origin = origin
        self.supervisor_uid = supervisor_uid

    def serve(self, connection):
        try:
            _, uid, _ = struct.unpack("3i", connection.getsockopt(
                socket.SOL_SOCKET, socket.SO_PEERCRED, 12,
            ))
            if uid != self.supervisor_uid:
                raise Unavailable("the supervisor connection has the wrong principal")
            connection.settimeout(15)
            with connection.makefile("rb") as stream:
                request = json.loads(stream.readline(16384))
            response = {"ok": True, **self.dispatch(request)}
        except (AttributeError, KeyError, OSError, TypeError, ValueError, Unavailable,
                sqlite3.Error, subprocess.SubprocessError) as error:
            response = {"ok": False, "error": str(error)}
        connection.sendall(encode(response) + b"\n")

    def dispatch(self, request):
        operation = request["operation"]
        fields = {
            "publish": {"request"},
            "preview": {"inbox", "source", "sequence", "position"},
            "handled": {"inbox", "source", "sequence", "digest"},
            "is-handled": {"inbox", "source", "sequence", "digest"},
        }
        if operation not in fields or set(request) != fields[operation] | {"operation", "origin"}:
            raise Unavailable("invalid supervisor operation or fields")
        if request["origin"] != self.origin:
            raise Unavailable("the connected supervisor does not own this capture")
        if operation == "publish":
            request_id = request["request"]
            if not HEX_DIGEST.fullmatch(request_id):
                raise Unavailable("invalid request id")
            return self.publisher.publish(self.surface, self.origin, request_id)
        source, sequence = request["source"], request["sequence"]
        if not ROLE.fullmatch(source) or type(sequence) is not int or sequence < 0:
            raise Unavailable("invalid capture coordinates")
        inbox = request["inbox"]
        if not isinstance(inbox, str) or not Path(inbox).is_absolute():
            raise Unavailable("invalid capture inbox")
        if operation == "preview":
            return self.publisher.preview(self.surface, self.origin, source, sequence, request["position"], inbox=inbox)
        capture_digest = request["digest"]
        if not HEX_DIGEST.fullmatch(capture_digest):
            raise Unavailable("invalid capture digest")
        if operation == "handled":
            return self.publisher.acknowledge(self.surface, self.origin, source, sequence, capture_digest, inbox=inbox)
        if self.publisher.acknowledged(self.surface, self.origin, source, sequence, capture_digest, inbox=inbox):
            return {"marker": "already-handled"}
        raise Unavailable("protected acknowledgement is pending")


@contextmanager
def open_destination(path, expected):
    """Pin a verified Packet Router directory across staging and installation."""
    try:
        directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except (FileNotFoundError, NotADirectoryError) as error:
        raise PreinstallRefused("the confirmed inbox is unavailable") from error
    try:
        info = os.fstat(directory)
        if Path(path).resolve() != Path(path) or [str(path), info.st_dev, info.st_ino] != expected:
            raise PreinstallRefused("the confirmed inbox is unavailable")
        yield PacketDirectory(directory, path, info)
    finally:
        os.close(directory)


class PacketDirectory:
    def __init__(self, directory, path, identity):
        self.directory = directory
        self.path = path
        self.identity = identity

    @contextmanager
    def stage(self, payload):
        name = ".bearings-" + os.urandom(16).hex()
        descriptor = os.open(
            name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=self.directory,
        )
        try:
            with os.fdopen(descriptor, "wb") as packet:
                packet.write(payload)
                packet.flush()
                os.fsync(packet.fileno())
            yield name
        finally:
            os.unlink(name, dir_fd=self.directory)

    def install(self, staged, packet_id):
        try:
            current = os.stat(self.path, follow_symlinks=False)
        except (FileNotFoundError, NotADirectoryError) as error:
            raise PreinstallRefused("the confirmed inbox changed during publication") from error
        if not os.path.samestat(self.identity, current):
            raise PreinstallRefused("the confirmed inbox changed during publication")
        os.link(staged, packet_id + ".md", src_dir_fd=self.directory, dst_dir_fd=self.directory)
        os.fsync(self.directory)

    def committed(self, packet_id, expected_digest):
        descriptor = os.open(
            packet_id + ".md", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=self.directory,
        )
        with os.fdopen(descriptor, "rb") as packet:
            if not stat.S_ISREG(os.fstat(packet.fileno()).st_mode):
                return False
            packet_digest = hashlib.sha256()
            while chunk := packet.read(2**20):
                packet_digest.update(chunk)
        if packet_digest.hexdigest() != expected_digest:
            return False
        os.fsync(self.directory)
        return True


@contextmanager
def tasks_axi_barrier(backlog):
    """Join the Markdown writer's exclusive-create lock for a canonical store."""
    backlog = Path(backlog)
    if backlog.resolve() != backlog or not stat.S_ISREG(backlog.lstat().st_mode):
        raise Unavailable("the authoritative Markdown backlog is unavailable")
    lock = backlog.with_name(backlog.name + ".lock")
    deadline = time.monotonic() + 2
    while True:
        try:
            recovery = os.open(f"{lock}-recovery",
                               os.O_RDONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o666)
            try:
                if not stat.S_ISREG(os.fstat(recovery).st_mode):
                    raise Unavailable("the authoritative backlog recovery guard is unavailable")
                fcntl.flock(recovery, fcntl.LOCK_EX | fcntl.LOCK_NB)
                descriptor = os.open(lock, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            finally:
                os.close(recovery)
            break
        except (BlockingIOError, FileExistsError) as error:
            if time.monotonic() >= deadline:
                raise Unavailable("the authoritative backlog write barrier is busy") from error
            time.sleep(0.025)
    lock_identity = os.fstat(descriptor)
    try:
        with os.fdopen(descriptor, "w") as token:
            nonce = "fm-bearings-" + os.urandom(16).hex()
            token.write(f"{os.getpid()}:{nonce}:{time.time_ns() // 10**6}:0\n")
            token.flush()
            yield
    finally:
        if os.path.samestat(lock_identity, lock.lstat()):
            lock.unlink()


class TasksAxiBacklog:
    """Read one owner-local Markdown store using its installed structured reader.

    Construct only for a verified owner. The deployment proves that all
    writers use this barrier and that the routing adapter keeps the verified
    roster and destination stable for the whole context.
    """

    def __init__(self, backlog, tasks_axi, routing):
        self.backlog = Path(backlog)
        self.tasks_axi = tasks_axi
        self.routing = routing

    def row(self, task):
        result = subprocess.run(
            [self.tasks_axi, "show", task, "--full", "--backend", "markdown",
             "--file", str(self.backlog)],
            cwd=self.backlog.parent, capture_output=True, text=True, timeout=5, check=False,
        )
        lines = result.stdout.split("\n")
        if result.returncode:
            if "code: NOT_FOUND" in lines or "code: NOT_FOUND" in result.stderr.split("\n"):
                return None
            raise Unavailable("the authoritative task could not be read")
        if lines[0] != "task:":
            raise Unavailable("the authoritative task response is unrecognized")
        row = {}
        for line in lines[1:]:
            if not line.startswith("  "):
                break
            key, separator, value = line[2:].partition(": ")
            if not separator or key not in {
                "id", "title", "state", "blocked", "blocked_by", "held",
                "hold_kind", "hold_reason", "hold_until",
            }:
                continue
            row[key] = json.loads(value) if value.startswith('"') else value
        if (row.get("id") != task or row.get("state") not in {"queued", "in_flight", "done"}
                or not row.get("title") or row.get("held") not in {"yes", "no"}
                or row.get("blocked") not in {"yes", "no"}):
            raise Unavailable("the authoritative task response is incomplete")
        return row

    def read(self, task, role):
        identity = self.backlog.stat()
        row = self.row(task)
        permitted, destination = self.routing.read(role)
        prerequisites = []
        reason = ""
        title = task
        if row is None or row["state"] != "queued":
            reason = "The exact task is no longer queued."
        else:
            title = row["title"]
            if row["blocked"] == "yes":
                blockers = row.get("blocked_by", "").split(",")
                for blocker in map(str.strip, blockers):
                    if not ROLE.fullmatch(blocker):
                        raise Unavailable("a blocker could not be identified")
                    blocker_row = self.row(blocker)
                    if blocker_row is None:
                        raise Unavailable("a blocker could not be read")
                    prerequisites.append({"id": blocker, "title": blocker_row["title"],
                                          "state": blocker_row["state"]})
            if row["held"] == "yes":
                prerequisites.append({"kind": row["hold_kind"], "reason": row["hold_reason"],
                                      "until": row["hold_until"]})
            if not prerequisites:
                reason = "The task has no current unmet start condition."
        if not permitted:
            reason = "The role is no longer eligible at this inbox."
        prerequisite_text = "\n".join(
            "- " + gate["title"] + " (" + gate["id"] + ")" if "id" in gate
            else "- " + gate["reason"] + (f" (until {gate['until']})" if gate["until"] != "-" else "")
            for gate in prerequisites
        )
        note = (f"Could you help with the start conditions for {title} ({task})?\n\n"
                + prerequisite_text + "\n\nPlease return evidence or recommendations to Firstmate.")
        return {
            "generation": [identity.st_dev, identity.st_ino, identity.st_ctime_ns],
            "prerequisite": prerequisites, "destination": destination, "note": note,
            "eligible": not reason, "reason": reason,
        }

    def destination(self, identity):
        return self.routing.destination(identity)
