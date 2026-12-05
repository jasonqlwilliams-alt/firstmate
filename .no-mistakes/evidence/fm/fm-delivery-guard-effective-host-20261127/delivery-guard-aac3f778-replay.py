import contextlib
import http.client
import json
import os
from pathlib import Path
import shlex
import shutil
import socketserver
import ssl
import subprocess
import sys
import tarfile
import tempfile
import threading
from urllib.parse import urlsplit


ROOT = Path.cwd()
ENTERPRISE = "enterprise.example"
PUBLIC = "github.com"
HOSTS = {"api.github.com": PUBLIC, ENTERPRISE: ENTERPRISE}
APPROVED_REPO = "captain/widgets"
OTHER_REPO = "upstream/widgets"
PR_ARGS = ["--head", "topic", "--title", "Synthetic PR", "--body", "Synthetic body"]
BODY = b'{ "title": "Synthetic issue", "body": "Synthetic piped body" }\n'


class GithubProxy(socketserver.ThreadingTCPServer):
    block_on_close = True
    daemon_threads = False
    allow_reuse_address = True


class RequestHandler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(10)
        line = self.rfile.readline().decode("ascii")
        if not line:
            return
        method, connect, _ = line.split()
        http.client.parse_headers(self.rfile)
        host = HOSTS.get(connect.removesuffix(":443"))
        if method != "CONNECT" or not host:
            self.server.errors.append(f"unexpected proxy request {line.strip()}")
            self.wfile.write(b"HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n")
            return
        self.wfile.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        with self.server.tls.wrap_socket(self.request, server_side=True) as conn:
            with conn.makefile("rb") as stream:
                line = stream.readline().decode("ascii")
                if not line:
                    return
                method, endpoint, _ = line.split()
                headers = http.client.parse_headers(stream)
                if headers.get("Transfer-Encoding", "").lower() == "chunked":
                    chunks = []
                    while size := int(stream.readline().split(b";")[0], 16):
                        chunks.append(stream.read(size))
                        assert stream.read(2) == b"\r\n"
                    http.client.parse_headers(stream)
                    body = b"".join(chunks)
                else:
                    body = stream.read(int(headers.get("Content-Length", "0")))
            path = urlsplit(endpoint).path
            payload = json.loads(body) if body else None
            request = {"host": host, "method": method, "path": endpoint}
            token = headers.get("Authorization", "").split()[-1:]
            request["synthetic_credential_matches_host"] = token == [f"test-token-{host}"]
            status, reply = self.respond(host, method, path, payload, request)
            if body and "graphql_operation" not in request:
                request["body_bytes"] = body.decode()
            request["status"] = status
            self.server.requests.append(request)
            data = json.dumps(reply).encode()
            conn.sendall(
                f"HTTP/1.1 {status} Response\r\nContent-Type: application/json\r\n"
                f"Content-Length: {len(data)}\r\nConnection: close\r\n\r\n".encode()
                + (data if method != "HEAD" else b"")
            )

    def respond(self, host, method, path, payload, request):
        server = self.server
        route = path.removeprefix("/api/v3")
        if not request["synthetic_credential_matches_host"]:
            return 401, {"message": "Invalid synthetic credential"}
        if (method, route) == ("GET", "/user"):
            profile = server.profiles[host]
            request["login_returned"] = profile
            if server.on_account:
                action = server.on_account
                server.on_account = None
                action()
            return 200, {"login": profile}
        if route == "/meta":
            return 200, {"installed_version": "3.16.0"}
        if route in {"/api/graphql", "/graphql"}:
            operation = payload["query"].strip().splitlines()[0]
            variables = payload.get("variables", {})
            request.update(graphql_operation=operation, variables=variables)
            if "mutation PullRequestCreate" in operation:
                args = variables["input"]
                repo = {"SYNTHETIC_CAPTAIN_REPO": APPROVED_REPO, "SYNTHETIC_UPSTREAM_REPO": OTHER_REPO}[args["repositoryId"]]
                server.writes.append([host, "create PR", repo, args])
                return 200, {"data": {"createPullRequest": {"pullRequest": {
                    "url": f"https://{host}/{repo}/pull/7", "number": 7,
                }}}}
            if "Issue_fields" in operation:
                return 200, {"data": {"Issue": {"fields": []}}}
            if "PullRequestForBranch" in operation:
                return 200, {"data": {"repository": {"pullRequests": {"nodes": []}}}}
            if "owner" in variables and "name" in variables:
                owner, name = variables["owner"], variables["name"]
                return 200, {"data": {"repository": {
                    "id": f"SYNTHETIC_{owner.upper()}_REPO", "name": name,
                    "nameWithOwner": f"{owner}/{name}", "owner": {"login": owner},
                    "url": f"https://{host}/{owner}/{name}", "viewerPermission": "WRITE",
                    "defaultBranchRef": {"name": "main"},
                    "isFork": False, "hasIssuesEnabled": True,
                }}}
        if route.startswith("/repos/"):
            repo = "/".join(route.split("/")[2:4])
            if method == "GET":
                return 200, [{"title": "Filtered synthetic title", "body": "Unfiltered field"}]
            if method in {"PATCH", "POST"}:
                server.writes.append([host, method, repo, payload])
                return (201 if method == "POST" else 200), {"number": 7, **(payload or {})}
        server.errors.append(f"unhandled endpoint {request!r}")
        return 404, {"message": "Unimplemented loopback endpoint"}


def checked(argv, env, cwd):
    result = subprocess.run(argv, env=env, cwd=cwd, capture_output=True, text=True, timeout=25)
    if result.returncode:
        raise RuntimeError(f"{shlex.join(map(str, argv))} exited {result.returncode}: {result.stderr}")
    return result.stdout


class Fixture:
    def __init__(self, scratch, server):
        self.server = server
        self.tmp = scratch
        self.repo = scratch / "repo"
        self.trace = scratch / "trace.jsonl"
        self.gh_config = scratch / "gh-config"
        self.fm_home = scratch / "fm"
        self.base = scratch / "base"
        trace_bin = scratch / "trace-bin"
        for dest in (self.repo, self.gh_config, self.fm_home / "config", self.base,
                     trace_bin, scratch / "home", scratch / "tmp", scratch / "xdg"):
            dest.mkdir(parents=True)
        self.env = {
            "PATH": f"{trace_bin}:{os.environ['PATH']}", "HOME": str(scratch / "home"),
            "TMPDIR": str(scratch / "tmp"), "XDG_CONFIG_HOME": str(scratch / "xdg"),
            "GH_CONFIG_DIR": str(self.gh_config), "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
            "GH_NO_UPDATE_NOTIFIER": "1", "GH_PROMPT_DISABLED": "1", "LC_ALL": "C",
            "SSL_CERT_FILE": str(scratch / "certificate.pem"),
            "HTTPS_PROXY": f"http://127.0.0.1:{server.server_address[1]}",
            "FM_HOME": str(self.fm_home),
        }
        for tool in ("gh", "gh-axi", "git"):
            resolved = shutil.which(tool)
            if not resolved:
                raise RuntimeError(f"{tool} missing from PATH")
            tracer = trace_bin / tool
            if tool == "git":
                tracer.symlink_to(resolved)
                self.env["FM_REAL_GIT"] = resolved
                continue
            tracer.write_text(f"""#!{sys.executable}
import json, os, sys
with open({str(self.trace)!r}, 'a') as handle:
    handle.write(json.dumps(dict(tool={tool!r}, argv=sys.argv[1:],
                                GH_HOST=os.getenv('GH_HOST'), GH_REPO=os.getenv('GH_REPO'))) + '\\n')
os.execv({resolved!r}, [{resolved!r}, *sys.argv[1:]])
""")
            tracer.chmod(0o700)
            self.env[{"gh": "FM_REAL_GH", "gh-axi": "FM_REAL_GH_AXI"}[tool]] = str(tracer)
            print(checked([resolved, "--version"], self.env, self.repo).strip())
        git_archive = subprocess.run(
            ["git", "archive", "7b89380d01c2df782908261930d18d793aabb302", "bin"],
            cwd=ROOT, env=self.env, capture_output=True, check=True, timeout=25)
        archive_path = scratch / "base.tar"
        archive_path.write_bytes(git_archive.stdout)
        with tarfile.open(archive_path) as archive:
            archive.extractall(self.base, filter="data")
        self.policy(ENTERPRISE)
        self.hosts()
        self.git("init", "-q", "-b", "topic")
        self.git("-c", "user.name=Synthetic User", "-c", "user.email=fixture@example.invalid",
                 "commit", "--allow-empty", "-qm", "Synthetic commit")
        self.git("remote", "add", "origin", f"https://{ENTERPRISE}/{OTHER_REPO}.git")
        self.git("remote", "add", "fork", f"https://{ENTERPRISE}/{APPROVED_REPO}.git")
        self.select_default("fork")
        print(checked([ROOT / "bin/fm-delivery-guard.sh", "arm", "widgets", self.repo],
                      self.env, self.repo).strip())
        print(f"origin={OTHER_REPO} configured_default={APPROVED_REPO}")

    def git(self, *argv):
        return checked(["git", *argv], self.env, self.repo)

    def select_default(self, remote):
        for name in ("origin", "fork"):
            subprocess.run(["git", "config", "--unset-all", f"remote.{name}.gh-resolved"],
                           env=self.env, cwd=self.repo, capture_output=True, timeout=10)
        if remote:
            self.git("config", f"remote.{remote}.gh-resolved", "base")

    def policy(self, host):
        data = {"version": 1, "approvedOwners": ["captain"], "approvedAccounts": ["captain"],
                "repositories": {"widgets": {"upstreamFetchUrl": f"https://{host}/{OTHER_REPO}.git",
                                             "forkPushUrl": f"https://{host}/{APPROVED_REPO}.git",
                                             "defaultBranch": "main"}}}
        (self.fm_home / "config/repository-policy.json").write_text(json.dumps(data))

    def hosts(self, hosts=(ENTERPRISE,), extra=""):
        config = self.gh_config / "hosts.yml"
        config.write_text("".join(
            f"{host}:\n    user: fixture\n    oauth_token: test-token-{host}\n    git_protocol: https\n"
            + (extra if host == ENTERPRISE else "") for host in hosts))

    def call(self, *argv, selector=None, host=None, body=None, code=ROOT):
        tests = self.server
        before = len(tests.errors)
        tests.requests.clear()
        tests.writes.clear()
        self.trace.write_text("")
        env = dict(self.env, FM_DELIVERY_GUARD_ROOT=str(code or ROOT))
        if code:
            env["PATH"] = f"{code}/bin/fm-delivery-shims:{env['PATH']}"
        if code == self.base:
            # Provide an approved credential explicitly for the host the old guard checks.
            env["GH_TOKEN"] = f"test-token-{PUBLIC}"
        if selector is not None:
            env["GH_REPO"] = selector
        if host is not None:
            env["GH_HOST"] = host
        prefix = ("base " if code == self.base else "unguarded " if code is None else "")
        print(f"$ {prefix}GH_HOST={host or '<unset>'} GH_REPO={selector or '<unset>'} {shlex.join(argv)}")
        if body is not None:
            print(f"stdin bytes: {body!r}")
        result = subprocess.run(argv, cwd=self.repo, env=env, input=body if body is not None else b"",
                                capture_output=True, timeout=30)
        output = (result.stdout + result.stderr).decode(errors="replace").strip()
        traces = [json.loads(line) for line in self.trace.read_text().splitlines()]
        calls = [row for row in traces if row["argv"][:2] == ["pr", "create"] or
                 (row["argv"] and row["argv"][0] == "api" and
                  "--help" not in row["argv"] and "/user" not in row["argv"])]
        print(output)
        print(f"Exit: {result.returncode}")
        if not tests.requests:
            print("API requests: none")
        for request in tests.requests:
            print("API request:", json.dumps(request))
        for call in calls:
            print("Delegate:", json.dumps(call))
        for write in tests.writes:
            print("Persisted emulator write:", json.dumps(write))
        errors = tests.errors[before:]
        if errors:
            raise AssertionError(f"emulator setup needs correction: {errors}")
        return result.returncode, output, tests.requests[:], tests.writes[:], calls


def expect_write(result, host, method, payload=None):
    status, output, requests, writes, delegates = result
    account = [r for r in requests if r["path"].endswith("/user")]
    assert status == 0 and "DELIVERY TARGET" in output, "write was refused or authorization missing"
    assert account and all(r["login_returned"] == "captain" for r in account), "approved account was not verified"
    assert all(r["host"] == host and r["synthetic_credential_matches_host"] for r in requests), "host or credential drifted"
    assert len(writes) == 1 and writes[0][:3] == [host, method, APPROVED_REPO], "wrong destination or method"
    assert delegates and all(r["GH_HOST"] == host for r in delegates), "delegate host was not pinned"
    if payload is not None:
        assert writes[0][3] == payload, "payload changed"
    return writes[0][3], delegates


def expect_refusal(result, text, identity=None):
    status, output, requests, writes, delegates = result
    assert status != 0 and text in output, f"expected refusal containing {text!r}"
    assert not writes and not delegates, "refused mutation started delegation"
    if identity:
        assert requests and all(r["path"].endswith("/user") and
                                (r["host"], r["login_returned"]) == identity
                                for r in requests), "unexpected account lookup"
    else:
        assert not requests, "refused call reached emulator"


def run(fixture):
    f = fixture
    tools = ("gh", "gh-axi")
    route = f"/repos/{APPROVED_REPO}"
    pr = ["pr", "create", *PR_ARGS]
    results = {}

    @contextlib.contextmanager
    def scenario(name):
        print(f"\n## {name}")
        try:
            yield
        except AssertionError as exc:
            results[name] = "FAIL"
            print(f"FAIL: {exc}")
        else:
            results[name] = "PASS"
            print("PASS")
        finally:
            f.hosts()
            f.policy(ENTERPRISE)
            f.select_default("fork")
            f.server.profiles[ENTERPRISE] = "captain"
            f.server.on_account = None

    with scenario("Refuse the CLI's single Enterprise host when policy approves only GitHub.com"):
        f.policy(PUBLIC)
        status, output, requests, writes, _ = f.call("gh", "api", "-X", "PATCH", route, code=f.base)
        assert status == 0 and f"repository={PUBLIC}/{APPROVED_REPO}" in output, "base did not reproduce mismatched authorization"
        assert [r["host"] for r in requests] == [PUBLIC, ENTERPRISE] and writes[0][:3] == [ENTERPRISE, "PATCH", APPROVED_REPO]
        for tool, flags in zip(tools, [["-X", "PATCH"], ["-XPATCH"]]):
            expect_refusal(f.call(tool, "api", *flags, route), f"would write to {ENTERPRISE}/{APPROVED_REPO}")
            expect_refusal(f.call(tool, *pr, selector=APPROVED_REPO), f"would write to {ENTERPRISE}/{APPROVED_REPO}")

    with scenario("Pin the host for approved REST writes, including an explicit host override"):
        for tool, flags in zip(tools, [["-XPATCH"], ["PATCH"]]):
            expect_write(f.call(tool, "api", *flags, route), ENTERPRISE, "PATCH")
        f.policy(PUBLIC)
        f.hosts((ENTERPRISE, PUBLIC))
        expect_write(f.call("gh", "api", "-X", "PATCH", route, "--hostname", PUBLIC,
                            host=ENTERPRISE), PUBLIC, "PATCH")

    with scenario("Refuse a wrong account or alternate API transport before a repository write"):
        f.server.profiles[ENTERPRISE] = "different-account"
        for tool in tools:
            expect_refusal(f.call(tool, "api", "-X", "PATCH", route),
                           "authenticated GitHub account different-account",
                           (ENTERPRISE, "different-account"))
        f.server.profiles[ENTERPRISE] = "captain"
        f.hosts(extra="    api_host: rejected.example\n")
        for tool in tools:
            expect_refusal(f.call(tool, "api", "-X", "PATCH", route), "alternate GitHub API host")

    with scenario("Create a PR with its configured default and leave the repository selector unset"):
        for tool in tools:
            payload, calls = expect_write(f.call(tool, *pr), ENTERPRISE, "create PR")
            assert payload["headRefName"] == "topic" and payload["title"] == "Synthetic PR"
            assert all(row["GH_REPO"] is None and
                       not any(a.startswith(("-R", "--repo")) for a in row["argv"])
                       for row in calls if row["argv"][:2] == ["pr", "create"]), "repository selector injected"
        # Change only the configured default while the real CLI's account lookup is in flight.
        for tool in tools:
            f.select_default("fork")
            f.server.on_account = lambda: f.select_default("origin")
            expect_refusal(f.call(tool, *pr), "pull-request repository changed during authorization",
                           (ENTERPRISE, "captain"))

    with scenario("Refuse implicit creation without a configured default and accept an explicit repository"):
        f.select_default(None)
        f.git("remote", "remove", "origin")
        try:
            for tool in tools:
                expect_refusal(f.call(tool, *pr), "could not preserve the pull-request repository")
                _, calls = expect_write(f.call(tool, *pr, selector=APPROVED_REPO), ENTERPRISE, "create PR")
                assert all(row["GH_REPO"] == APPROVED_REPO for row in calls if row["argv"][:2] == ["pr", "create"])
        finally:
            f.git("remote", "add", "origin", f"https://{ENTERPRISE}/{OTHER_REPO}.git")

    with scenario("Write through both shims with GH_REPO and expand repository placeholders in the route and field"):
        placeholder = "/repos/{owner}/{repo}"
        field = "description=Owned by {owner}, project {repo}"
        status, output, requests, writes, _ = f.call("gh-axi", "api", "PATCH", placeholder,
                                                    "--field", field, selector=APPROVED_REPO, code=None)
        assert status and "unknown flag: --repo" in output and not requests and not writes, "legacy client regression not reproduced"
        for tool in tools:
            for flags in (["-X", "PATCH"], ["-XPATCH"]):
                _, calls = expect_write(f.call(tool, "api", *flags, placeholder, "--field", field,
                                              selector=APPROVED_REPO),
                                        ENTERPRISE, "PATCH", {"description": "Owned by captain, project widgets"})
                assert all(row["GH_REPO"] == APPROVED_REPO and "--repo" not in row["argv"] for row in calls)

    with scenario("Pipe a REST write body through each shim and preserve the original request bytes"):
        for tool, flags in zip(tools, [["-XPOST"], ["-X", "POST"]]):
            result = f.call(tool, "api", *flags, "/repos/{owner}/{repo}/issues",
                            "--input", "-", selector=APPROVED_REPO, body=BODY)
            expect_write(result, ENTERPRISE, "POST", json.loads(BODY))
            posts = [r for r in result[2] if r["method"] == "POST"]
            assert len(posts) == 1 and posts[0]["body_bytes"].encode() == BODY, "stdin bytes changed"

    with scenario("Read a repository outside write policy with output filtering, including a methodless pipe"):
        other_route = f"/repos/{OTHER_REPO}/issues"
        runs = [
            f.call("gh", "api", "-XGET", other_route, "--jq", ".[].title"),
            f.call("gh-axi", "api", "GET", other_route, "--jq", ".[].title"),
            f.call("gh-axi", "api", "/repos/{owner}/{repo}/issues", "--input", "-",
                   "--jq", ".[].title", selector=OTHER_REPO, body=BODY),
        ]
        for index, (status, output, requests, writes, _) in enumerate(runs):
            assert status == 0 and "Filtered synthetic title" in output and "Unfiltered field" not in output
            assert not writes and len(requests) == 1
            assert (requests[0]["host"], requests[0]["method"], requests[0]["path"]) == (
                ENTERPRISE, "GET", f"/api/v3{other_route}")
            if index == 2:
                assert requests[0]["body_bytes"].encode() == BODY

    with scenario("Refuse to publish a piped payload with a synthetic private marker"):
        for tool in tools:
            expect_refusal(f.call(tool, "api", "-X", "POST", f"{route}/issues", "--input", "-",
                                 selector=APPROVED_REPO, body=b'{"body":"synthetic corr=private-fixture"}\n'),
                           "contains private fleet internals")

    print("\n## Results")
    for name, outcome in results.items():
        print(f"{outcome} {name}")
    return 0 if all(outcome == "PASS" for outcome in results.values()) else 1


def main():
    print("Network namespace with loopback only. GitHub CLI and gh-axi exec unchanged after argument tracing.")
    print("The TLS proxy terminates every request locally. All repositories, accounts, credentials, and payloads are synthetic.")
    print("The assertions check the delivery policy, wire requests, and persisted emulator writes.")
    print("Git target:", subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip())
    with tempfile.TemporaryDirectory(prefix=".delivery-live.", dir=ROOT) as folder:
        scratch = Path(folder)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-days", "1", "-subj", "/CN=enterprise.example",
                        "-addext", "subjectAltName=DNS:enterprise.example,DNS:api.github.com",
                        "-keyout", scratch / "key.pem", "-out", scratch / "certificate.pem"],
                       check=True, capture_output=True, timeout=20)
        with GithubProxy(("127.0.0.1", 0), RequestHandler) as server:
            server.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            server.tls.load_cert_chain(scratch / "certificate.pem", scratch / "key.pem")
            server.requests, server.writes, server.errors = [], [], []
            server.profiles = {host: "captain" for host in (ENTERPRISE, PUBLIC)}
            server.on_account = None
            loop = threading.Thread(target=server.serve_forever)
            loop.start()
            try:
                return run(Fixture(scratch, server))
            finally:
                server.shutdown()
                loop.join()


if __name__ == "__main__":
    sys.exit(main())
