# Firstmate delivery guard CLI transcript

Target 6db7804d33fd07a74f84c2a4a6f3baa39d739f9f.

The existing tests/fm-delivery-guard.test.sh suite ran the actual Firstmate gh and gh-axi shims through bin/fm-test-run.sh. Disposable GitHub CLI doubles recorded the arguments and environment across the delegation boundary. The suite made no real GitHub calls.

The excerpts show the executed shim commands, combined output and exit statuses from the suite trace. Fixture paths are abbreviated and fixture setup variables are omitted from the command lines. The notes summarize log and file assertions from the same run.

## Approved Enterprise host is used for authorization and delegation

```text
$ bin/fm-delivery-shims/gh-axi api POST /repos/captain/widgets/pulls --hostname github.com
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
delegated to github.com
GH_HOST=github.com
GH_REPO=captain/widgets
arg=api
arg=--method
arg=POST
arg=/repos/captain/widgets/pulls
arg=--hostname
arg=github.com
[exit 0, suite line 2111]

$ bin/fm-delivery-shims/gh api -XPOST /repos/captain/widgets/pulls --raw-field title=safe
DELIVERY TARGET: project=widgets action=pull-request repository=enterprise.example/captain/widgets account=captain
delegated to enterprise.example
GH_HOST=enterprise.example
GH_REPO=captain/widgets
arg=api
arg=-XPOST
arg=/repos/captain/widgets/pulls
arg=--raw-field
arg=title=safe
[exit 0, suite line 2121]

$ bin/fm-delivery-shims/gh-axi api -XPOST /repos/captain/widgets/pulls --raw-field title=safe
DELIVERY TARGET: project=widgets action=pull-request repository=enterprise.example/captain/widgets account=captain
delegated to enterprise.example
GH_HOST=enterprise.example
GH_REPO=captain/widgets
arg=api
arg=-XPOST
arg=/repos/captain/widgets/pulls
arg=--raw-field
arg=title=safe
[exit 0, suite line 2121]
```

- Account host recorded by the fixture — enterprise.example on both calls (suite line 2123).

## Unapproved Enterprise destinations are refused

```text
$ bin/fm-delivery-shims/gh pr create --head topic --title safe --body safe
REFUSED: pull-request would write to enterprise.example/upstream/widgets, but project widgets permits only github.com/captain/widgets.
[exit 1, suite line 738]

$ bin/fm-delivery-shims/gh-axi pr create --head topic --title safe --body safe
REFUSED: pull-request would write to enterprise.example/upstream/widgets, but project widgets permits only github.com/captain/widgets.
[exit 1, suite line 738]

$ bin/fm-delivery-shims/gh api -X POST /repos/captain/widgets/pulls
REFUSED: pull-request would write to enterprise.example/captain/widgets, but project widgets permits only github.com/captain/widgets.
[exit 1, suite line 1044]

$ bin/fm-delivery-shims/gh-axi api POST /repos/captain/widgets/pulls
REFUSED: pull-request would write to enterprise.example/captain/widgets, but project widgets permits only github.com/captain/widgets.
[exit 1, suite line 1044]
```

- PR write delegate log — empty (suite line 741).
- REST account-lookup log — absent (suite line 1048).

## Implicit PR creation binds the verified fork

```text
$ env -u GH_REPO bin/fm-delivery-shims/gh-axi pr create --head topic --title safe --body safe
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
[exit 0, suite line 591]

$ env -u GH_REPO bin/fm-delivery-shims/gh-axi pr create --title safe --body safe
REFUSED: gh-axi needs an explicit pull-request head or repository to bind creation.
[exit 1, suite line 601]

$ env -u GH_REPO bin/fm-delivery-shims/gh-axi pr create --head topic --title safe --body safe
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
[exit 0, suite line 672]

$ env -u GH_HOST -u GH_REPO bin/fm-delivery-shims/gh pr create --head topic --title safe --body safe
REFUSED: pull-request would write to github.com/upstream/widgets, but project widgets permits only github.com/captain/widgets.
[exit 1, suite line 687]

$ env -u GH_HOST -u GH_REPO bin/fm-delivery-shims/gh pr new --head topic --title safe --body safe
REFUSED: pull-request would write to github.com/upstream/widgets, but project widgets permits only github.com/captain/widgets.
[exit 1, suite line 687]

$ env -u GH_HOST -u GH_REPO bin/fm-delivery-shims/gh-axi pr create --head topic --title safe --body safe
REFUSED: pull-request would write to github.com/upstream/widgets, but project widgets permits only github.com/captain/widgets.
[exit 1, suite line 687]

$ python3 - bin/fm-delivery-shims/gh pr create --head topic --title safe --body safe
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
[exit 0, suite line 724]

$ python3 - bin/fm-delivery-shims/gh pr create --head topic --title safe -f
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
[exit 0, suite line 724]

$ python3 - bin/fm-delivery-shims/gh pr create --head topic --title safe --web --template local.md
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
[exit 0, suite line 724]

$ bin/fm-delivery-shims/gh -Rcaptain/widgets --body safe pr comment 7
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
delegated to github.com
GH_HOST=github.com
GH_REPO=captain/widgets
arg=pr
arg=comment
arg=-Rcaptain/widgets
arg=--body
arg=safe
arg=7
[exit 0, suite line 1086]
```

- Delegate environment with no configured default — GH_REPO=captain/widgets (suite line 596).
- Delegate environment with the approved configured default — GH_REPO=captain/widgets (suite line 674).
- Write delegate log with the unapproved configured default — empty (suite line 691).

## Repository and account changes stop PR writes

```text
$ env -u GH_HOST -u GH_REPO bin/fm-delivery-shims/gh pr comment 1 --body safe
REFUSED: gh pull-request repository changed during authorization.
[exit 1, suite line 628]

$ env -u GH_HOST -u GH_REPO bin/fm-delivery-shims/gh pr comment 1 --body safe
REFUSED: authenticated GitHub account intruder is not captain-approved in <fixture>/pr-shim/home/config/repository-policy.json; pull-request would target github.com/captain/widgets.
[exit 1, suite line 636]

$ env -u GH_HOST -u GH_REPO bin/fm-delivery-shims/gh-axi pr comment 1 --body safe
REFUSED: gh-axi pull-request repository changed during authorization.
[exit 1, suite line 628]

$ env -u GH_HOST -u GH_REPO bin/fm-delivery-shims/gh-axi pr comment 1 --body safe
REFUSED: authenticated GitHub account intruder is not captain-approved in <fixture>/pr-shim/home/config/repository-policy.json; pull-request would target github.com/captain/widgets.
[exit 1, suite line 636]
```

- Write delegate log after the default changes — empty (suite line 631).
- Write delegate log after the account changes — empty (suite line 639).

## REST method forms and placeholders survive exported GH_REPO

```text
$ bin/fm-delivery-shims/gh-axi api -XPOST '/repos/{owner}/{repo}/pulls' --field 'title={owner}/{repo}'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
delegated to github.com
GH_HOST=github.com
GH_REPO=captain/widgets
arg=api
arg=-XPOST
arg=/repos/captain/widgets/pulls
arg=--field
arg=title=captain/widgets
[exit 0, suite line 1112]

$ bin/fm-delivery-shims/gh-axi api -X=POST '/repos/{owner}/{repo}/pulls' --field 'title={owner}/{repo}'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
delegated to github.com
GH_HOST=github.com
GH_REPO=captain/widgets
arg=api
arg=-X=POST
arg=/repos/captain/widgets/pulls
arg=--field
arg=title=captain/widgets
[exit 0, suite line 1112]

$ bin/fm-delivery-shims/gh-axi api -X POST '/repos/{owner}/{repo}/pulls' --field 'title={owner}/{repo}'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
delegated to github.com
GH_HOST=github.com
GH_REPO=captain/widgets
arg=api
arg=-X
arg=POST
arg=/repos/captain/widgets/pulls
arg=--field
arg=title=captain/widgets
[exit 0, suite line 1112]

$ bin/fm-delivery-shims/gh-axi api -X PATCH /repos/captain/widgets/pulls/7 --field 'title={owner}/{repo}'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
wrapper API: api -X PATCH /repos/captain/widgets/pulls/7 --field title=captain/widgets
wrapper GH_REPO=captain/widgets
[exit 0, suite line 1448]

$ bin/fm-delivery-shims/gh-axi api -X=PATCH /repos/captain/widgets/pulls/7 --field 'title={owner}/{repo}'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
wrapper API: api -X=PATCH /repos/captain/widgets/pulls/7 --field title=captain/widgets
wrapper GH_REPO=captain/widgets
[exit 0, suite line 1448]

$ bin/fm-delivery-shims/gh-axi api -XPATCH /repos/captain/widgets/pulls/7 --field 'title={owner}/{repo}'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
wrapper API: api -X=PATCH /repos/captain/widgets/pulls/7 --field title=captain/widgets
wrapper GH_REPO=captain/widgets
[exit 0, suite line 1448]

$ bin/fm-delivery-shims/gh-axi api -X=PATCH /repos/captain/widgets/pulls/7 --field 'title={owner}/{repo}'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
delegated to github.com
GH_HOST=github.com
GH_REPO=captain/widgets
arg=api
arg=-X=PATCH
arg=/repos/captain/widgets/pulls/7
arg=--field
arg=title=captain/widgets
[exit 0, suite line 1472]
```

## Safe piped REST JSON reaches the write delegate

```text
$ bin/fm-delivery-shims/gh-axi api POST /repos/captain/widgets/pulls --input -
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
delegated to github.com
GH_HOST=github.com
GH_REPO=captain/widgets
arg=api
arg=--method
arg=POST
arg=/repos/captain/widgets/pulls
arg=--input
arg=-
{"body":"safe stdin"}
[exit 0, suite line 1213]

$ bin/fm-delivery-shims/gh-axi api -X PATCH /repos/captain/widgets/pulls/7 --field 'title={owner}/{repo}' --input -
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
wrapper API: api -X PATCH /repos/captain/widgets/pulls/7 --field title=captain/widgets --input -
wrapper GH_REPO=captain/widgets
{"body":"modern input"}
[exit 0, suite line 1448]

$ bin/fm-delivery-shims/gh-axi api -X=PATCH /repos/captain/widgets/pulls/7 --field 'title={owner}/{repo}' --input -
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
wrapper API: api -X=PATCH /repos/captain/widgets/pulls/7 --field title=captain/widgets --input -
wrapper GH_REPO=captain/widgets
{"body":"modern input"}
[exit 0, suite line 1448]

$ bin/fm-delivery-shims/gh-axi api -XPATCH /repos/captain/widgets/pulls/7 --field 'title={owner}/{repo}' --input -
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
wrapper API: api -X=PATCH /repos/captain/widgets/pulls/7 --field title=captain/widgets --input -
wrapper GH_REPO=captain/widgets
{"body":"modern input"}
[exit 0, suite line 1448]
```

## Private text in piped REST JSON is refused

```text
$ bin/fm-delivery-shims/gh api -XPOST /repos/captain/widgets/pulls --input -
REFUSED: pull-request body contains private fleet internals or local paths (routing marker [fm-from-firstmate], correlation token (corr=...), local absolute path)
[exit 1, suite line 1958]

$ bin/fm-delivery-shims/gh-axi api -XPOST /repos/captain/widgets/pulls --input -
REFUSED: pull-request body contains private fleet internals or local paths (routing marker [fm-from-firstmate], correlation token (corr=...), local absolute path)
[exit 1, suite line 1958]
```

## Filtered REST reads preserve method and projection

```text
$ bin/fm-delivery-shims/gh api /repos/upstream/widgets/pulls -it POST
delegated to enterprise.example
GH_HOST=<unset>
GH_REPO=captain/widgets
arg=api
arg=/repos/upstream/widgets/pulls
arg=-it
arg=POST
[exit 0, suite line 1221]

$ env -u GH_REPO bin/fm-delivery-shims/gh-axi api GET /repos/upstream/widgets/issues --jq '.[].body' --full
upstream issue body
[exit 0, suite line 1230]

$ env -u GH_REPO bin/fm-delivery-shims/gh-axi api -X GET /repos/upstream/widgets/issues --input - --jq '.[].body' --full
upstream issue body
[exit 0, suite line 1315]

$ env -u GH_REPO bin/fm-delivery-shims/gh-axi api -X=GET /repos/upstream/widgets/issues --input - --jq '.[].body' --full
upstream issue body
[exit 0, suite line 1315]

$ env -u GH_REPO bin/fm-delivery-shims/gh-axi api -XGET /repos/upstream/widgets/issues --input - --jq '.[].body' --full
upstream issue body
[exit 0, suite line 1315]

$ bin/fm-delivery-shims/gh-axi api /repos/upstream/widgets/issues/7/comments --input - --jq '.[].body'
legacy comment body
[exit 0, suite line 1346]

$ bin/fm-delivery-shims/gh-axi api '/repos/{owner}/{repo}/issues' --input=- --jq '.[].body'
captain issue body
[exit 0, suite line 1365]

$ bin/fm-delivery-shims/gh-axi api GET '/repos/{owner}/{repo}/issues' --input=- --jq '.[].body'
captain issue body
[exit 0, suite line 1365]

$ bin/fm-delivery-shims/gh-axi api -XgEt '/repos/{owner}/{repo}/issues' --input=- --jq '.[].body'
captain issue body
[exit 0, suite line 1365]
```

- Native read account-lookup log — absent (suite line 1226).
- Current wrapper delegate recorded — GET /repos/upstream/widgets/issues (suite line 1318).
- Legacy methodless read account-lookup log — absent (suite line 1351).
- Legacy piped placeholder read delegate recorded — GET /repos/{owner}/{repo}/issues (suite line 1368).
- Legacy piped placeholder read account-lookup log — absent (suite line 1369).

## Unverified API transports stop writes

```text
$ bin/fm-delivery-shims/gh-axi pr comment 7 --body safe
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
REFUSED: cannot write using an alternate GitHub API host.
[exit 1, suite line 1601]

$ bin/fm-delivery-shims/gh-axi pr comment 7 --body safe
REFUSED: cannot authorize GitHub delivery using an HTTP Unix socket.
[exit 1, suite line 1609]

$ bin/fm-delivery-shims/gh-axi pr comment 7 --body safe
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
REFUSED: cannot authorize GitHub delivery using an HTTP Unix socket.
[exit 1, suite line 1614]

$ bin/fm-delivery-shims/gh-axi api -XPOST /repos/captain/widgets/pulls
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
REFUSED: cannot write using an alternate GitHub API host.
[exit 1, suite line 1601]

$ bin/fm-delivery-shims/gh-axi api -XPOST /repos/captain/widgets/pulls
REFUSED: cannot authorize GitHub delivery using an HTTP Unix socket.
[exit 1, suite line 1609]

$ bin/fm-delivery-shims/gh-axi api -XPOST /repos/captain/widgets/pulls
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
REFUSED: cannot authorize GitHub delivery using an HTTP Unix socket.
[exit 1, suite line 1614]
```

- Wrapper delegate log after an API host change — absent (suite line 1606).
- Account log with a configured Unix socket — absent (suite line 1612).
- Wrapper delegate log after a socket is configured during lookup — absent (suite line 1619).

## PR attachment capture preserves Git status and relative links

```text
$ bin/fm-delivery-shims/gh pr create --title safe --body-file=docs/pr.md --attach 'docs/preview.png#Before state' '--attach=docs/after.png#After state'
REFUSED: native PR attachment body capture requires a source directory outside a Git worktree or already ignored by Git. Pipe the body with --body-file - and make its links relative to the working directory.
[exit 1, suite line 3154]

$ bin/fm-delivery-shims/gh pr create --title safe --body-file=ignored-bodies/pr.md --attach 'ignored-bodies/preview.png#Before state' '--attach=ignored-bodies/after.png#After state'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
https://github.com/captain/widgets/pull/1
[exit 0, suite line 3171]

$ bin/fm-delivery-shims/gh pr create --title safe --body-file=<fixture>/pr-body-shims/home/external-bodies/pr.md --attach '<fixture>/pr-body-shims/home/external-bodies/preview.png#Before state' '--attach=<fixture>/pr-body-shims/home/external-bodies/after.png#After state'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
https://github.com/captain/widgets/pull/1
[exit 0, suite line 3171]

$ bin/fm-delivery-shims/gh pr edit 7 -F <fixture>/pr-body-shims/repo/docs/pr.md --attach 'docs/preview.png#Before state' '--attach=docs/after.png#After state'
REFUSED: native PR attachment body capture requires a source directory outside a Git worktree or already ignored by Git. Pipe the body with --body-file - and make its links relative to the working directory.
[exit 1, suite line 3154]

$ bin/fm-delivery-shims/gh pr edit 7 -F ignored-bodies/pr.md --attach 'ignored-bodies/preview.png#Before state' '--attach=ignored-bodies/after.png#After state'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
https://github.com/captain/widgets/pull/1
[exit 0, suite line 3171]

$ bin/fm-delivery-shims/gh pr edit 7 -F <fixture>/pr-body-shims/home/external-bodies/pr.md --attach '<fixture>/pr-body-shims/home/external-bodies/preview.png#Before state' '--attach=<fixture>/pr-body-shims/home/external-bodies/after.png#After state'
DELIVERY TARGET: project=widgets action=pull-request repository=github.com/captain/widgets account=captain
https://github.com/captain/widgets/pull/1
[exit 0, suite line 3171]
```

- Write delegate log with a Git-visible body directory — empty (suite line 3157).
- Matching attachment links in the captured Markdown — preview.png and after.png (suite line 3177).
- Git status recorded during delegation — clean (suite line 3179).

