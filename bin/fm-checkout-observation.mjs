import { execFileSync } from "node:child_process";
import { readFileSync, readdirSync, statSync } from "node:fs";
import { isAbsolute, join } from "node:path";

function stamp(path) {
  const stat = statSync(path, { bigint: true, throwIfNoEntry: false });
  if (!stat) return null;
  const fields = [stat.dev, stat.ino];
  if (!stat.isDirectory()) fields.push(stat.size, stat.mtimeNs, stat.ctimeNs);
  return fields.join(":");
}

function unchanged(witness) {
  return witness.every(([path, previous]) => stamp(path) === previous);
}

function observe(worktree, branch, head, meta, library) {
  const git = (...args) => execFileSync("git", ["-C", worktree, ...args], { encoding: "utf8" }).trimEnd();
  const entry = join(worktree, ".git");
  const entryStamp = stamp(entry);
  const gitDir = git("rev-parse", "--absolute-git-dir");
  const commonLink = join(gitDir, "commondir");
  const linkStamp = stamp(commonLink);
  const commonDir = git("rev-parse", "--path-format=absolute", "--git-common-dir");
  if (![gitDir, commonDir].every(isAbsolute) || entryStamp === null) return null;
  const localHead = join(gitDir, "HEAD");
  const branchRef = join(commonDir, "refs", "heads", branch);
  const tables = join(commonDir, "reftable", "tables.list");
  const witness = [
    [entry, entryStamp], [commonLink, linkStamp],
    ...[localHead, branchRef, tables, join(gitDir, "reftable", "tables.list"),
      join(commonDir, "packed-refs"), join(commonDir, "config"), join(gitDir, "config.worktree"), meta]
      .map((path) => [path, stamp(path)]),
  ];
  if (git("symbolic-ref", "--no-recurse", "HEAD") !== `refs/heads/${branch}`) return null;
  if (stamp(branchRef) !== null && readFileSync(branchRef, "utf8").trimEnd() !== head) return null;
  execFileSync("bash", ["-c", '. "$1"; fm_nm_worktree_checkout_matches "$2" "$3" "$4"',
    "fm-checkout", library, worktree, branch, head]);
  return unchanged(witness) ? witness : null;
}

const [mode, ...args] = process.argv.slice(2);
try {
  if (mode === "observe") {
    const witness = observe(...args);
    if (witness) process.stdout.write(JSON.stringify(witness));
  } else if (mode === "accept") {
    const [dir] = args;
    const suffix = ".checkout.json";
    const observations = readdirSync(dir).filter((file) => file.endsWith(suffix)).flatMap((file) => {
      try {
        return [[file.slice(0, -suffix.length), JSON.parse(readFileSync(join(dir, file), "utf8"))]];
      } catch {
        return [];
      }
    });
    const accepted = observations.flatMap(([id, witness]) => {
      try {
        return unchanged(witness) ? [id] : [];
      } catch {
        return [];
      }
    });
    process.stdout.write(JSON.stringify(accepted));
  }
} catch {
  process.exitCode = 1;
}
