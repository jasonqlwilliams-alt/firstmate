#!/usr/bin/env bash
# Exercise the merge freeze inventory with local Git fixtures and a fake run listing.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_NO_UPDATE_CHECK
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
if [ "$#" -eq 1 ] && [ "$1" = status ]; then
  [ -f .fixture-pr-remote ] || exit 8
  printf '  remote:  %s\n    fork:  https://github.com/synthetic/push-fork\n' "$(cat .fixture-pr-remote)"
  exit 0
fi
printf '%s\n' "${PWD##*/}" >> "$CALL_LOG"
[ "$#" -eq 3 ] && [ "$1" = runs ] && [ "$2" = --limit ] || exit 90
if [ "${ANNOUNCE_UPDATE:-0}" -eq 1 ] && [ "${NO_MISTAKES_NO_UPDATE_CHECK:-0}" != 1 ]; then
  printf '%s\n' 'A new version of no-mistakes is available: v1.46.0 -> v1.47.0' 'Run "no-mistakes update" to update' >&2
fi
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
    if [ "${CLICOLOR_FORCE:-0}" = 1 ]; then
      printf '  \033[32mcompleted\033[0m done 01234567  2026-01-01  00:00\n'
      exit 0
    fi
    printf '  %s done 01234567  2026-01-01  00:00\n' completed failed cancelled handed_off checks_passed ci_monitor_interrupted
    printf 'CLI diagnostic\n' >&2
    ;;
  no-runs) printf '  no runs yet\n' ;;
  no-runs-help) printf '\n  \t\n  no runs yet. Push through the gate to start a pipeline:\n    git push gate HEAD\n' ;;
  fork-prs)
    printf '  running fork-pr 01234567  2026-01-01  00:00  https://github.com/Example/RePo/pull/12\n'
    printf '  running similar-repo 01234567  2026-01-01  00:00  https://github.com/example/repo-next/pull/13\n'
    ;;
  gitlab-mr) printf '  running gitlab-mr 01234567  2026-01-01  00:00  https://gitlab.example.invalid/example/subgroup/repo/-/merge_requests/14\n' ;;
  trailing-slash-pr) printf '  running trailing-slash 01234567  2026-01-01  00:00  https://github.com/example/repo/pull/15/\n' ;;
  uninitialized) printf "repo not initialized (run 'no-mistakes init' first)\n" >&2; exit 1 ;;
  short-uninitialized) printf 'repo not initialized\n' >&2; exit 1 ;;
  prefixed-uninitialized) printf 'Error: repo not initialized\n' >&2; exit 1 ;;
  failure) printf 'backend unavailable\n' >&2; exit 9 ;;
  timeout) exit 124 ;;
  corrupt) printf 'unexpected reply\n' ;;
  incomplete) printf '  handed_off done 01234567  2026-01-01  00:00\n\n  (2 more runs, use --limit to see more)\n' ;;
  fixing) printf '  fixing repair 01234567  2026-01-01  00:00\n' ;;
  worker-run) printf '  future_status pooled-worker 01234567  2026-01-01  00:00\n' ;;
  *) exit 91 ;;
esac
FAKE
chmod +x "$tmp/bin/no-mistakes"
printf 'uninitialized\n' > "$main/.fixture-runs"
printf 'old\n' > "$clone/.fixture-runs"
printf 'no-runs\n' > "$mate/.fixture-runs"
printf 'no-runs\n' > "$unrelated/.fixture-runs"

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
assert_equals $'main\nmate\ntarget\nunrelated' "$(cat "$CALL_LOG")" 'each clone is queried and the linked worktree is deduplicated'
pass 'find an old run across homes and query each Git repository once'

printf 'terminal\n' > "$clone/.fixture-runs"
CLICOLOR_FORCE=1 check 0 example/repo
assert_contains "$output" "Inspected | home=main | $main | no runs" 'uninitialized checkout counts as empty'
assert_contains "$output" "Inspected | home=local-mate | $clone | 6 run(s)" 'terminal runs, including finished CI monitors, count as inspected with inherited forced color'
assert_contains "$output" 'Clear | no unfinished runs found' 'complete clear coverage is explicit'
printf 'no-runs\n' > "$clone/.fixture-runs"
check 0 example/repo
assert_contains "$output" "Inspected | home=local-mate | $clone | no runs" 'empty initialized checkout counts as inspected'
pass 'report clear coverage for uninitialized, terminal and empty listings'

git -C "$clone" remote add no-mistakes "$tmp/previous-gate.git"
printf 'uninitialized\n' > "$clone/.fixture-runs"
check 3 example/repo
assert_contains "$output" "Not inspected | home=local-mate | $clone | cannot rule out a configured no-mistakes gate" 'a moved clone with a gate still needs an inventory'
pass 'report a configured gate whose checkout registration cannot be found'

printf 'no-runs-help\n' > "$clone/.fixture-runs"
check 0 example/repo
assert_contains "$output" "Inspected | home=local-mate | $clone | no runs" 'the CLI empty inventory may include a gate hint after its first nonblank line'
git -C "$clone" remote remove no-mistakes
pass 'accept a successful empty listing with gate help'

printf 'terminal\n' > "$clone/.fixture-runs"
ANNOUNCE_UPDATE=1 check 0 example/repo
assert_contains "$output" "Inspected | home=main | $main | no runs" 'suppress the full update notice to recognize an uninitialized clone'
assert_contains "$output" "Inspected | home=local-mate | $clone | 6 run(s)" 'a stderr diagnostic does not corrupt terminal rows on stdout'
printf 'failure\n' > "$clone/.fixture-runs"
ANNOUNCE_UPDATE=1 check 3 example/repo
assert_contains "$output" 'run listing failed (exit 9): backend unavailable' 'a stderr notice does not replace the failure diagnostic'
printf 'no-runs\n' > "$clone/.fixture-runs"
pass 'ignore CLI update notices across run listing outcomes'

printf 'git@github.com:example/repo.git\n' > "$mate/.fixture-pr-remote"
printf 'fixing\n' > "$mate/.fixture-runs"
check 1 example/repo
assert_contains "$output" 'Unfinished | home=local-mate | branch=repair | status=fixing | head=01234567 | pr=-' 'use the registered PR destination before a PR exists'
printf 'https://github.com/example/home.git\n' > "$mate/.fixture-pr-remote"
git -C "$mate" config url.https://github.com/example/repo.git.insteadOf 'https://github.com/example/home.git'
check 0 example/repo
assert_not_contains "$output" 'branch=repair' 'a rewritten origin is not the registered PR destination'
git -C "$mate" config --unset url.https://github.com/example/repo.git.insteadOf
printf 'git@work-github:example/repo.git\n' > "$mate/.fixture-pr-remote"
check 3 example/repo
assert_contains "$output" "Not inspected | home=local-mate | $mate | cannot resolve registered pull-request repository" 'an SSH alias may point to the target even when its literal hostname differs'
rm "$mate/.fixture-pr-remote"
check 3 example/repo
assert_contains "$output" 'cannot resolve registered pull-request repository' 'an unfinished run with no verifiable PR destination leaves coverage incomplete'
printf 'no-runs\n' > "$mate/.fixture-runs"
pass 'require the registered PR destination for unfinished runs without a PR URL'

cp "$registry" "$tmp/local-registry"
printf '%s\n' \
  "- remote-mate - Fixture (host: example.invalid; root: /opt/fixture; home: $clone; scope: fixture; projects: none; added 2026-01-01)" \
  "- missing-mate - Fixture (home: $tmp/missing; scope: fixture; projects: none; added 2026-01-01)" >> "$registry"
check 3 example/repo
assert_contains "$output" 'remote home (example.invalid)' 'report remote coverage gap'
assert_contains "$output" 'home is missing or inaccessible' 'report missing home'
assert_equals $'main\nmate\ntarget\nunrelated' "$(cat "$CALL_LOG")" 'remote route does not query even a locally existing path'
printf 'old\n' > "$clone/.fixture-runs"
check 1 example/repo
assert_contains "$output" 'Not inspected | home=remote-mate' 'show coverage gaps alongside unfinished runs'
cp "$tmp/local-registry" "$registry"
pass 'report local and remote coverage gaps even when an unfinished run is found'

for reason in failure timeout corrupt incomplete short-uninitialized prefixed-uninitialized; do
  printf '%s\n' "$reason" > "$clone/.fixture-runs"
  check 3 example/repo
  case "$reason" in
    failure) diagnostic='run listing failed (exit 9): backend unavailable' ;;
    timeout) diagnostic='run listing timed out' ;;
    corrupt) diagnostic='unrecognized run listing output' ;;
    incomplete) diagnostic='run listing omitted rows' ;;
    short-uninitialized) diagnostic='run listing failed (exit 1): repo not initialized' ;;
    prefixed-uninitialized) diagnostic='run listing failed (exit 1): Error: repo not initialized' ;;
  esac
  assert_contains "$output" "Not inspected | home=local-mate | $clone | $diagnostic" "explain $reason"
done
pass 'fail closed for command errors, timeouts, unknown output and truncated listings'

printf 'no-runs\n' > "$clone/.fixture-runs"
printf 'fork-prs\n' > "$unrelated/.fixture-runs"
check 1 example/repo
assert_contains "$output" 'branch=fork-pr | status=running | head=01234567 | pr=https://github.com/Example/RePo/pull/12' 'a fork can deliver a PR to the target regardless of case'
assert_not_contains "$output" 'branch=similar-repo' 'a repository name prefix does not match'
git -C "$unrelated" remote set-url origin 'https://github.com/example/repo.git'
check 1 example/repo
assert_not_contains "$output" 'branch=similar-repo' 'a matching origin does not override the recorded PR repository'
git -C "$unrelated" remote remove origin
check 1 Example/Repo
assert_contains "$output" 'branch=fork-pr' 'a missing origin does not rule out a PR to the target'
printf 'no-runs\n' > "$unrelated/.fixture-runs"
pass 'match unfinished runs by exact PR destination across origins'

printf 'gitlab-mr\n' > "$clone/.fixture-runs"
check 0 example/repo
assert_contains "$output" "Inspected | home=local-mate | $clone | 1 run(s)" 'a GitLab subgroup MR is classifiable without a registration'
printf 'https://github.com/example/repo.git\n' > "$clone/.fixture-pr-remote"
check 0 example/repo
assert_contains "$output" 'Clear | no unfinished runs found' 'a matching GitHub registration cannot override a canonical GitLab MR'
rm "$clone/.fixture-pr-remote"
pass 'use the recorded GitLab MR destination before considering registration'

printf 'trailing-slash-pr\n' > "$clone/.fixture-runs"
check 3 example/repo
assert_contains "$output" 'cannot resolve registered pull-request repository' 'a noncanonical PR URL without a usable fallback leaves coverage incomplete'
printf 'ssh://git@work-github/example/repo.git\n' > "$clone/.fixture-pr-remote"
check 3 example/repo
assert_contains "$output" "Not inspected | home=local-mate | $clone | cannot resolve registered pull-request repository" 'an unrecognized PR URL cannot establish a destination through an SSH alias'
printf 'https://github.com/example/repo.git\n' > "$clone/.fixture-pr-remote"
check 1 example/repo
assert_contains "$output" 'branch=trailing-slash | status=running' 'a noncanonical PR URL can use the registered repository'
printf 'no-runs\n' > "$clone/.fixture-runs"
pass 'fall back to the registered repository for a noncanonical PR URL'

mkdir -p "$tmp/custom-data" "$tmp/custom-projects" "$tmp/custom-state" "$mate/state"
printf '%s\n' "- override-mate - Fixture (home: $mate; scope: fixture; projects: none; added 2026-01-01)" > "$tmp/custom-data/secondmates.md"
make_checkout "$tmp/custom-projects/override" 'https://github.com/example/repo.git'
make_checkout "$tmp/main extra" 'https://github.com/example/repo.git'
make_checkout "$tmp/mate-extra" 'https://github.com/example/repo.git'
printf 'fixing\n' > "$tmp/custom-projects/override/.fixture-runs"
printf 'fixing\n' > "$tmp/main extra/.fixture-runs"
printf 'fixing\n' > "$tmp/mate-extra/.fixture-runs"
for repo in "$tmp/custom-projects/override" "$tmp/main extra" "$tmp/mate-extra"; do
  printf 'https://github.com/example/repo.git\n' > "$repo/.fixture-pr-remote"
done
printf 'project=%s' "$tmp/main extra" > "$tmp/custom-state/main.meta"
printf 'project=%s\n' "$tmp/custom-projects/override" > "$tmp/custom-state/duplicate.meta"
printf 'project=%s\n' "$tmp/mate-extra" > "$mate/state/mate.meta"
printf 'project=%s\n' "$tmp/missing-project" > "$mate/state/stale.meta"
FM_DATA_OVERRIDE=$tmp/custom-data FM_PROJECTS_OVERRIDE=$tmp/custom-projects FM_STATE_OVERRIDE=$tmp/custom-state check 1 example/repo
assert_equals $'main\noverride\nmain extra\nmate\ntarget\nunrelated\nmate-extra' "$(cat "$CALL_LOG")" 'visit effective main directories and the mate state paths once each'
assert_contains "$output" "Inspected | home=override-mate | $tmp/mate-extra | 1 run(s)" 'discover the mate in the effective registry and query its recorded project'
assert_not_contains "$output" 'Not inspected' 'a stale project record leaves no coverage gap'
pass 'honor main overrides and discover external projects recorded by each home'

printf 'no-runs\n' > "$tmp/mate-extra/.fixture-runs"
older_clone=$tmp/older-clone
worker=$tmp/reused-slot
make_checkout "$older_clone" 'https://github.com/example/repo.git'
git -C "$older_clone" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm base --allow-empty
git -C "$older_clone" worktree add -q --detach "$worker"
printf 'worker-run\n' > "$worker/.fixture-runs"
printf 'https://github.com/example/repo.git\n' > "$worker/.fixture-pr-remote"
printf 'project=%s\nworktree=%s\n' "$clone" "$worker" > "$mate/state/reused.meta"
printf 'worktree=%s\n' "$worker" > "$mate/state/worktree-alias.meta"
printf 'worktree=%s\n' "$tmp/missing-slot" > "$mate/state/stale-worktree.meta"
check 1 example/repo
assert_contains "$output" 'Unfinished | home=local-mate | branch=pooled-worker | status=future_status' 'surface an unfinished run from the older clone behind a reused worktree, even with an unknown status'
assert_equals $'main\nmate\ntarget\nunrelated\nmate-extra\nreused-slot' "$(cat "$CALL_LOG")" 'query the older clone once through its recorded worktree'
assert_not_contains "$output" 'Not inspected' 'a removed slot leaves no coverage gap'
pass 'query a recorded worker slot with a separate Git common directory'

printf 'no-runs\n' > "$worker/.fixture-runs"
ln -s "$tmp/missing-slot" "$tmp/broken-slot"
printf 'worktree=%s\n' "$tmp/broken-slot" > "$mate/state/broken.meta"
check 3 example/repo
assert_contains "$output" "Not inspected | home=local-mate | $tmp/broken-slot |" 'a broken recorded worktree link leaves coverage incomplete'
rm "$mate/state/broken.meta"

mkdir -p "$tmp/locked/checkout"
printf 'worktree=%s\n' "$tmp/locked/checkout" > "$mate/state/locked.meta"
chmod 600 "$tmp/locked"
if [ ! -x "$tmp/locked" ]; then
  code=0
  output=$(FM_HOME="$main" "$checker" example/repo 2>&1) || code=$?
  chmod 700 "$tmp/locked"
  assert_equals 3 "$code" "$output"
  assert_contains "$output" "Not inspected | home=local-mate | $tmp/locked/checkout |" 'a recorded checkout beneath an inaccessible directory leaves coverage incomplete'
else
  chmod 700 "$tmp/locked"
fi
pass 'report unreadable recorded checkout paths'

CHECK_HOME=$mate check 2 example/repo
assert_contains "$output" 'from the main Firstmate home' 'secondmate cannot issue a fleet verdict'
assert_equals '' "$(cat "$CALL_LOG")" 'secondmate refusal precedes run queries'
check 2 invalid
assert_contains "$output" 'Usage:' 'bad use prints usage'
pass 'refuse secondmate home and invalid arguments'
