#!/usr/bin/env bash
# Exercise the merge freeze inventory with local Git fixtures and a fake run listing.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-freeze-check)
main=$tmp/main
mate=$tmp/mate
clone=$mate/projects/target
shared=$mate/projects/shared
unrelated=$mate/projects/unrelated
registry=$main/data/secondmates.md
checker=$ROOT/bin/fm-freeze-check.sh
export CALL_LOG=$tmp/calls
export PATH="$tmp/bin:$PATH"

make_checkout() {
  git init -q "$1"
  git -C "$1" remote add origin "$2"
}

mkdir -p "$main/data" "$mate/projects" "$tmp/bin"
make_checkout "$main" 'https://github.com/Example/Repo.git'
git -C "$main" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm base --allow-empty
git -C "$main" worktree add -q --detach "$shared"
make_checkout "$mate" 'https://github.com/example/home.git'
make_checkout "$clone" 'git@github.com:example/repo.git'
make_checkout "$unrelated" 'https://github.com/example/unrelated.git'
printf 'fixture\n' > "$mate/.fm-secondmate-home"
printf '%s\n' '# Secondmates' "- local-mate - Fixture (home: $mate; scope: fixture; projects: none; added 2026-01-01)" > "$registry"

cat > "$tmp/bin/no-mistakes" <<'FAKE'
#!/usr/bin/env bash
set -eu
printf '%s\n' "${PWD##*/}" >> "$CALL_LOG"
[ "$#" -eq 3 ] && [ "$1" = runs ] && [ "$2" = --limit ] || exit 90
case "$(cat .fixture-runs)" in
  old)
    for ((i=1; i<=260 && i<=$3; i++)); do
      printf '  completed recent-%d 12345678  2026-01-01  01:00\n' "$i"
    done
    if [ "$3" -gt 260 ]; then
      printf '  running older 01234567  2025-12-01  23:59  https://github.com/example/repo/pull/42\n'
    else
      printf '\n  (%d more runs, use --limit to see more)\n' "$((261 - $3))"
    fi
    ;;
  terminal)
    printf '  %s done 01234567  2026-01-01  00:00\n' completed failed cancelled handed_off
    ;;
  no-runs) printf '  no runs yet\n' ;;
  uninitialized) printf "repo not initialized (run 'no-mistakes init' first)\n" >&2; exit 1 ;;
  failure) printf 'backend unavailable\n' >&2; exit 9 ;;
  timeout) exit 124 ;;
  corrupt) printf 'unexpected reply\n' ;;
  incomplete) printf '  handed_off done 01234567  2026-01-01  00:00\n\n  (2 more runs, use --limit to see more)\n' ;;
  fixing) printf '  fixing repair 01234567  2026-01-01  00:00\n' ;;
  *) exit 91 ;;
esac
FAKE
chmod +x "$tmp/bin/no-mistakes"
printf 'uninitialized\n' > "$main/.fixture-runs"
printf 'old\n' > "$clone/.fixture-runs"

check() {
  local expected=$1
  shift
  code=0
  : > "$CALL_LOG"
  output=$(FM_HOME="${CHECK_HOME:-$main}" "$checker" "$@" 2>&1) || code=$?
  assert_equals "$expected" "$code" "$output"
}

check 1 example/repo
assert_contains "$output" 'Unfinished | home=local-mate | branch=older | status=running | head=01234567 | pr=https://github.com/example/repo/pull/42' 'find an old unfinished run in an independent secondmate clone'
assert_equals $'main\ntarget' "$(cat "$CALL_LOG")" 'linked worktree is deduplicated and unrelated checkouts are ignored'
pass 'find an old run across homes and query each matching Git repository once'

printf 'terminal\n' > "$clone/.fixture-runs"
check 0 example/repo
assert_contains "$output" "Inspected | home=main | $main | no runs" 'uninitialized checkout counts as empty'
assert_contains "$output" "Inspected | home=local-mate | $clone | 4 run(s)" 'terminal runs count as inspected'
assert_contains "$output" 'Clear | no unfinished runs found' 'complete clear coverage is explicit'
printf 'no-runs\n' > "$clone/.fixture-runs"
check 0 example/repo
assert_contains "$output" "Inspected | home=local-mate | $clone | no runs" 'empty initialized checkout counts as inspected'
pass 'report clear coverage for uninitialized, terminal and empty listings'

git -C "$mate" config url.https://github.com/example/repo.git.insteadOf 'https://github.com/example/home.git'
printf 'fixing\n' > "$mate/.fixture-runs"
check 1 example/repo
assert_contains "$output" 'Unfinished | home=local-mate | branch=repair | status=fixing | head=01234567 | pr=-' 'query the secondmate home checkout through its rewritten origin'
git -C "$mate" config --unset url.https://github.com/example/repo.git.insteadOf
pass 'query the home checkout and report unfinished runs without a PR URL'

cp "$registry" "$tmp/local-registry"
printf '%s\n' \
  "- remote-mate - Fixture (host: example.invalid; root: /opt/fixture; home: $clone; scope: fixture; projects: none; added 2026-01-01)" \
  "- missing-mate - Fixture (home: $tmp/missing; scope: fixture; projects: none; added 2026-01-01)" >> "$registry"
check 3 example/repo
assert_contains "$output" 'remote home (example.invalid)' 'report remote coverage gap'
assert_contains "$output" 'home is missing or inaccessible' 'report missing home'
assert_equals $'main\ntarget' "$(cat "$CALL_LOG")" 'remote route does not query even a locally existing path'
printf 'old\n' > "$clone/.fixture-runs"
check 1 example/repo
assert_contains "$output" 'Not inspected | home=remote-mate' 'show coverage gaps alongside unfinished runs'
cp "$tmp/local-registry" "$registry"
pass 'report local and remote coverage gaps even when an unfinished run is found'

for reason in failure timeout corrupt incomplete; do
  printf '%s\n' "$reason" > "$clone/.fixture-runs"
  check 3 example/repo
  case "$reason" in
    failure) diagnostic='run listing failed (exit 9): backend unavailable' ;;
    timeout) diagnostic='run listing timed out' ;;
    corrupt) diagnostic='unrecognized run listing output' ;;
    incomplete) diagnostic='run listing omitted rows' ;;
  esac
  assert_contains "$output" "Not inspected | home=local-mate | $clone | $diagnostic" "explain $reason"
done
pass 'fail closed for command errors, timeouts, unknown output and truncated listings'

CHECK_HOME=$mate check 2 example/repo
assert_contains "$output" 'from the main Firstmate home' 'secondmate cannot issue a fleet verdict'
assert_equals '' "$(cat "$CALL_LOG")" 'secondmate refusal precedes run queries'
check 2 invalid
assert_contains "$output" 'Usage:' 'bad use prints usage'
pass 'refuse secondmate home and invalid arguments'
