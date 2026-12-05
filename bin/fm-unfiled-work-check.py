from datetime import datetime
import json
import os
from pathlib import Path, PurePosixPath
from posixpath import normpath
import re
import stat
import subprocess
import sys
from tempfile import NamedTemporaryFile


SYSTEM_ENTRIES = {
    "backlog.md", "done-archive.md", "captain.md", "captain-shared.md",
    "learnings.md", "memory-archive.md", "charter.md", "projects.md",
    "secondmates.md", "system-state.md", "extensions", "handoff",
    "remote-secondmates", "session-handoffs",
}
GRACE_SECONDS = 30 * 60
ROW = re.compile(r"^- \[[ x]\] +([A-Za-z0-9._-]+) - .+")
TOON_CELL = r'("(?:[^"\\]|\\.)*"|[^,"]*)'
TOON_ROW = re.compile(",".join([TOON_CELL] * 7))
MARKDOWN_KEY = r"""(?:markdown|"markdown"|'markdown')"""
ARCHIVE_KEY = r"""(?:archive|"archive"|'archive')"""
ARCHIVE_VALUE = re.compile(
    r"""("(?:[^"\\]|\\(?:["\\btnfr]|u[0-9A-Fa-f]{4}|U[0-9A-Fa-f]{8}))*"|'[^']*')\s*(?:#.*)?"""
)


def read_local(path, home, optional=False):
    if home not in path.parents:
        raise ValueError(f"Record is outside the home: {path}")
    try:
        info = path.lstat()
    except FileNotFoundError:
        if optional:
            return ""
        raise
    if not stat.S_ISREG(info.st_mode) or path.resolve(strict=True) != path:
        raise ValueError(f"Unsafe record: {path}")
    return path.read_text(encoding="utf-8")


def markdown_archive(data, home):
    root = data.parent
    config = read_local(root / ".tasks.toml", home, optional=True)
    in_root = True
    in_markdown = False
    archive = ""
    for line in config.splitlines():
        line = line.strip()
        if line.startswith("["):
            in_root = False
            in_markdown = re.fullmatch(rf"\[\s*{MARKDOWN_KEY}\s*\]\s*(?:#.*)?", line) is not None
            continue
        key = ARCHIVE_KEY if in_markdown else rf"{MARKDOWN_KEY}\s*\.\s*{ARCHIVE_KEY}"
        field = re.fullmatch(rf"{key}\s*=\s*(.*)", line) if in_markdown or in_root else None
        if not field:
            continue
        value = ARCHIVE_VALUE.fullmatch(field[1])
        if not value:
            raise ValueError("Invalid Markdown archive path")
        quoted = value[1]
        archive = quoted[1:-1]
        if quoted[0] == '"':
            archive = archive.encode("raw_unicode_escape").decode("unicode_escape")
        if any(ord(char) < 32 or ord(char) == 127 or 0xD800 <= ord(char) <= 0xDFFF for char in archive):
            raise ValueError("Invalid Markdown archive path")
    return Path(os.path.abspath(root / archive)) if archive else data / "done-archive.md"


def markdown_rows(text):
    in_row = False
    for line in text.splitlines():
        header = ROW.fullmatch(line)
        if header:
            in_row = True
            yield header[1], line
        elif in_row and line.startswith("  "):
            yield "", line
        elif line.strip():
            in_row = False


def adapter_rows(wrapper):
    result = subprocess.run(
        ["bash", str(wrapper), "list", "--limit", "1000000", "--fields", "body,links"],
        check=True, capture_output=True, text=True, encoding="utf-8", timeout=10,
    )
    lines = result.stdout.splitlines()
    count = re.fullmatch(r"count: (\d+)", lines[0] if lines else "")
    if not count:
        raise ValueError("Incomplete backlog listing")
    count = int(count[1])
    if not count:
        return []
    if lines[1:2] != [f"tasks[{count}]{{id,state,kind,repo,title,body,links}}:"]:
        raise ValueError("Missing backlog table")
    rows = []
    for line in lines[2:count + 2]:
        row = TOON_ROW.fullmatch(line[2:]) if line.startswith("  ") else None
        if not row:
            raise ValueError("Invalid backlog row")
        task_id, _, _, _, title, body, links = (
            json.loads(cell) if cell.startswith('"') else cell for cell in row.groups()
        )
        rows.append((task_id, "\n".join((title, body, links))))
    if len(rows) != count:
        raise ValueError("Incomplete backlog table")
    return rows


def eligible_entries(data, state, home, archive, secondmates):
    for path in sorted(data.iterdir()):
        name = path.name
        if (name.startswith(".") or path.is_symlink() or name in SYSTEM_ENTRIES
                or path == archive or re.fullmatch(r"status-report-\d{4}-\d{2}-\d{2}\.md", name)):
            continue
        directory = path.is_dir()
        if not directory and (path.suffix != ".md" or not path.is_file()):
            continue
        task_id = name if directory else path.stem
        if task_id in secondmates:
            continue
        meta = read_local(state / f"{task_id}.meta", home, optional=True)
        kinds = re.findall(r"^kind=(.*)$", meta, re.MULTILINE)
        if kinds and kinds[-1] == "secondmate":
            continue
        brief = path / "brief.md"
        if directory and brief.is_file() and not brief.is_symlink():
            with brief.open(encoding="utf-8", errors="replace") as stream:
                if stream.readline().startswith("You are a persistent second mate managed by the main firstmate."):
                    continue
        yield path, task_id, directory


def referenced_paths(text, data, home):
    roots = {"data", data.relative_to(home).as_posix(), data.as_posix()}
    root = "|".join(re.escape(name) for name in sorted(roots))
    start = rf"(?:\./)?(?:{root})/"
    pattern = re.compile(
        rf"(?<!\x60)(?P<ticks>\x60+)(?P<code>{start}[^\r\n]*?)(?P=ticks)(?!\x60)"
        rf"|<(?P<angle>{start}[^<>\r\n]+)>"
        rf'|"(?P<double>{start}[^"\r\n]+)"'
        rf"|'(?P<single>{start}[^'\r\n]+)'"
        rf"""|(?P<bare>(?<![\w/%.-]){start}[^\s\x60<>()\[\]"',;!?]+)"""
    )
    paths = set()
    for match in pattern.finditer(text):
        if match["bare"]:
            path = match["bare"].rstrip(".")
        else:
            path = match["code"] or match["angle"] or match["double"] or match["single"]
        paths.add(normpath(path))
    return paths


def append_alert(log, now, path, first_seen):
    try:
        if log.is_symlink():
            return False
        fd = os.open(log, os.O_RDWR | os.O_APPEND | os.O_CREAT
                     | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0), 0o600)
        with os.fdopen(fd, "a+", encoding="utf-8", errors="surrogateescape") as stream:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                return False
            if hasattr(os, "fchmod"):
                os.fchmod(fd, 0o600)
            else:
                log.chmod(0o600)
            prefix = f"unfiled-work: path={json.dumps(path)} first_seen={first_seen} age="
            stream.seek(0)
            for line in stream:
                _, _, record = line.partition("] ")
                if record.startswith(prefix) and re.fullmatch(r"\d+s\n", record[len(prefix):]):
                    return True
            stamp = datetime.fromtimestamp(now).astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")
            stream.write(f"[{stamp}] {prefix}{now - first_seen}s\n")
        return True
    except OSError:
        return False


def run(state, now, backend, backlog_bound, secondmates):
    home = Path(os.environ["FM_HOME"])
    data = Path(os.environ["FM_DATA_OVERRIDE"])
    ledger = state / ".unfiled-work-seen"
    log = state / "turn-gap.log"
    old = json.loads(read_local(ledger, home, optional=True) or "{}")
    archive = markdown_archive(data, home) if backend == "markdown" else None
    entries = list(eligible_entries(data, state, home, archive, secondmates))
    new = {}

    rows = None
    if backlog_bound and entries:
        try:
            if backend == "markdown":
                rows = list(markdown_rows(read_local(data / "backlog.md", home)))
                for source in dict.fromkeys((data / "done-archive.md", archive)):
                    rows.extend(markdown_rows(read_local(source, home, optional=True)))
            else:
                rows = adapter_rows(Path(__file__).with_name("fm-tasks-axi.sh"))
        except (OSError, ValueError, subprocess.SubprocessError):
            rows = None
    if rows is not None:
        ids = {task_id for task_id, _ in rows if task_id}
        references = referenced_paths("\n".join(content for _, content in rows), data, home)
        parents = {parent.as_posix() for reference in references for parent in PurePosixPath(reference).parents}
    for path, task_id, directory in entries:
        key = path.relative_to(home).as_posix()
        if rows is None:
            if key in old:
                new[key] = old[key]
            continue
        aliases = {key, path.as_posix(), f"data/{path.name}"}
        if task_id in ids or aliases & references or (directory and aliases & parents):
            continue
        first_seen, logged = old.get(key, [now, False])
        if not logged and now - first_seen >= GRACE_SECONDS:
            logged = append_alert(log, now, key, first_seen)
        new[key] = [first_seen, logged]
    if new == old:
        return
    if not new:
        ledger.unlink()
        return
    with NamedTemporaryFile(mode="w", dir=state, prefix=ledger.name + ".", delete=False) as stream:
        tmp = Path(stream.name)
        try:
            json.dump(new, stream)
            stream.close()
            tmp.replace(ledger)
        finally:
            if tmp.exists():
                tmp.unlink()


if __name__ == "__main__":
    state, now, backend, backlog_bound, secondmates = sys.argv[1:]
    try:
        run(Path(state), int(now), backend, backlog_bound == "1",
            set(secondmates.splitlines()))
    except (OSError, ValueError):
        pass
