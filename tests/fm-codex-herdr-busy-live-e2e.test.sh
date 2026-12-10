#!/usr/bin/env bash
# Live Codex/Herdr busy-state guard. The local Responses fixture holds one
# real Codex TUI turn open without credentials or model tokens.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
fm_live_gate default-on FM_CODEX_HERDR_BUSY_LIVE codex herdr jq python3
herdr_forget_inherited_pane

SCRATCH=$(fm_test_tmproot fm-codex-herdr-busy)
HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name "${FM_CODEX_HERDR_BUSY_LAB_LABEL:-codex-herdr-busy}")
ORIGINAL_PATH=$PATH
PROVIDER_PID=
cleanup() {
  local rc=$?
  trap - EXIT
  if [ -n "$PROVIDER_PID" ]; then kill "$PROVIDER_PID" 2>/dev/null || true; fi
  PATH="$ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || rc=1
  fm_test_cleanup_exit "$rc" fm_test_cleanup
}
trap cleanup EXIT
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION" || fail "could not provision Codex's isolated Herdr session"
lab() { PATH="$ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"; }

CODEX_VERSION=$(codex --version)
HERDR_VERSION=$(lab status --json | jq -er '.client.version')
version_fail() { fail "$CODEX_VERSION on Herdr $HERDR_VERSION: $*"; }
CODEX_BIN=$(command -v codex)
CODEX_DIR="$SCRATCH/codex"
WORKTREE="$SCRATCH/work"
FAKEBIN="$SCRATCH/bin"
export FM_HOME="$SCRATCH/home"
unset FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE
mkdir -p "$CODEX_DIR" "$WORKTREE" "$FAKEBIN" "$FM_HOME"/{state,data,config,projects}

export HERDR_LAB_HELPER HERDR_LAB_SESSION ORIGINAL_PATH
cat > "$FAKEBIN/herdr" <<'STUB'
#!/usr/bin/env bash
set -eu
args=("$@")
n=${#args[@]}
[ "$n" -ge 2 ] && [ "${args[n-2]}" = --session ] \
  && [ "${args[n-1]}" = "$HERDR_LAB_SESSION" ] || exit 98
exec env PATH="$ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "${args[@]:0:n-2}"
STUB
chmod +x "$FAKEBIN/herdr"
export PATH="$FAKEBIN:$PATH" HERDR_SESSION="$HERDR_LAB_SESSION"

python3 - "$SCRATCH" <<'PY' &
import http.server
import json
import pathlib
import sys
import time

scratch = pathlib.Path(sys.argv[1])


class Responses(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def emit(event, **payload):
            self.wfile.write(("data: " + json.dumps({"type": event, **payload}) + "\n\n").encode())
            self.wfile.flush()

        response = {"id": "resp_fixture", "object": "response", "created_at": 0,
                    "status": "in_progress", "output": [], "model": "fixture"}
        emit("response.created", response=response)
        (scratch / "request").touch()
        for _ in range(900):
            if (scratch / "release").exists():
                break
            time.sleep(0.1)

        item = {"id": "msg_fixture", "type": "message", "role": "assistant",
                "status": "in_progress", "content": []}
        part = {"type": "output_text", "text": "", "annotations": []}
        emit("response.output_item.added", output_index=0, item=item)
        emit("response.content_part.added", output_index=0, content_index=0, item_id=item["id"], part=part)
        part["text"] = "fixture"
        emit("response.output_text.delta", output_index=0, content_index=0, item_id=item["id"], delta=part["text"])
        emit("response.content_part.done", output_index=0, content_index=0, item_id=item["id"], part=part)
        item.update(status="completed", content=[part])
        emit("response.output_item.done", output_index=0, item=item)
        response.update(status="completed", output=[item], usage={
            "input_tokens": 1, "output_tokens": 1, "total_tokens": 2,
            "input_tokens_details": {"cached_tokens": 0},
            "output_tokens_details": {"reasoning_tokens": 0},
        })
        emit("response.completed", response=response)


with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Responses) as server:
    (scratch / "port").write_text(str(server.server_port))
    server.serve_forever()
PY
PROVIDER_PID=$!
for ((poll = 0; poll < 60; poll++)); do
  [ ! -s "$SCRATCH/port" ] || break
  sleep 0.1
done
[ -s "$SCRATCH/port" ] || version_fail "loopback provider failed to start"
cat > "$CODEX_DIR/config.toml" <<EOF
model = "fixture"
model_provider = "fixture"
check_for_update_on_startup = false

[model_providers.fixture]
name = "Local fixture"
base_url = "http://127.0.0.1:$(cat "$SCRATCH/port")/v1"
wire_api = "responses"
requires_openai_auth = false

[projects."$WORKTREE"]
trust_level = "trusted"
EOF

ws=$(lab workspace create --cwd "$WORKTREE" --label fm-codex-guard --no-focus)
pane=$(jq -er '.result.root_pane.pane_id' <<< "$ws")
terminal=$(lab pane get "$pane" | jq -er '.result.pane.terminal_id')
target="$HERDR_LAB_SESSION:$pane"
meta="$FM_HOME/state/codex-guard.meta"
fm_write_meta "$meta" "window=$target" "worktree=$WORKTREE" "kind=scout" "harness=codex" \
  "backend=herdr" "herdr_session=$HERDR_LAB_SESSION" "herdr_terminal_id=$terminal"
printf 'paused: previous wait ended\n' > "$FM_HOME/state/codex-guard.status"
cat > "$FM_HOME/data/backlog.md" <<'EOF'
## In flight
- [ ] codex-guard - Exercise active turn (repo: fixture) (kind: scout) (since 2026-01-01)

## Queued

## Done
EOF

# The shell persists after Codex exits, so dead and missing are distinct.
printf -v launch 'env -u OPENAI_API_KEY -u CODEX_API_KEY -u AZURE_OPENAI_API_KEY -u CODEX_THREAD_ID -u CODEX_SESSION_ID CODEX_HOME=%q %q --no-daemon -s read-only -a never %q' \
  "$CODEX_DIR" "$CODEX_BIN" 'Reply with exactly fixture.'
lab pane run "$pane" "$launch" >/dev/null

native_status() {
  lab agent get "$pane" 2>/dev/null | jq -r '.result.agent.agent_status // empty'
}
for ((poll = 0; poll < 100; poll++)); do
  raw=$(native_status || true)
  if [ -f "$SCRATCH/request" ] && [ "$raw" = working ]; then break; fi
  sleep 0.25
done
[ -f "$SCRATCH/request" ] && [ "$raw" = working ] || version_fail "native working was not observed"
out=$("$ROOT/bin/fm-crew-state.sh" codex-guard)
assert_contains "$out" 'state: working · source: pane · harness busy (herdr-native)' \
  "$CODEX_VERSION on Herdr $HERDR_VERSION: current-state read lost native working"
"$ROOT/bin/fm-home-summary-refresh.sh" || version_fail "active turn summary failed"
jq -e '.valid and .state == "active_child_work" and .invalidity.ids == []' \
  "$FM_HOME/state/home-summary.json" >/dev/null || version_fail "active turn summary was invalid"
pass "$CODEX_VERSION on Herdr $HERDR_VERSION: proven working makes the home summary valid"

touch "$SCRATCH/release"
for ((poll = 0; poll < 100; poll++)); do
  raw=$(native_status || true)
  case "$raw" in idle|done) break ;; esac
  sleep 0.25
done
case "$raw" in idle|done) ;; *) version_fail "native idle or done was not observed" ;; esac
out=$("$ROOT/bin/fm-crew-state.sh" codex-guard)
assert_contains "$out" 'harness state unavailable (unknown codex-unverified)' \
  "$CODEX_VERSION on Herdr $HERDR_VERSION: native idle alone must keep Codex state unverified"

# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
termination_state() {
  FM_BACKEND_HERDR_ENDPOINT_META="$meta" fm_backend_agent_state herdr "$target"
}
lab pane send-text "$pane" '/exit' >/dev/null
lab pane send-keys "$pane" Enter >/dev/null
for ((poll = 0; poll < 80; poll++)); do
  verdict=$(termination_state)
  [ "$verdict" != dead ] || break
  sleep 0.25
done
[ "$verdict" = dead ] || version_fail "pane after Codex exit read $verdict instead of dead"
lab pane close "$pane" >/dev/null
[ "$(termination_state)" = missing ] || version_fail "closed pane did not read missing"
pass "$CODEX_VERSION on Herdr $HERDR_VERSION: native idle stays unverified, and recovery still distinguishes dead and missing"
