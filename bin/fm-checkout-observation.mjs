import { execFileSync } from "node:child_process";
import { readFileSync, statSync } from "node:fs";
import { readFile, stat } from "node:fs/promises";
import { isAbsolute, join } from "node:path";

function statStamp(stat) {
  if (!stat) return null;
  const fields = [stat.dev, stat.ino];
  if (!stat.isDirectory()) fields.push(stat.size, stat.mtimeNs, stat.ctimeNs);
  return fields.join(":");
}

function stamp(path) {
  return statStamp(statSync(path, { bigint: true, throwIfNoEntry: false }));
}

function unchanged(witness) {
  return witness.every(([path, previous]) => stamp(path) === previous);
}

async function confirm(file) {
  try {
    const { id, witness } = JSON.parse(await readFile(file, "utf8"));
    for (const [path, previous] of witness) {
      const current = await stat(path, { bigint: true }).catch((error) => {
        if (error.code === "ENOENT") return null;
        throw error;
      });
      if (statStamp(current) !== previous) return;
    }
    process.stdout.write(`${id}\n`);
  } catch {
    return;
  }
}

function observe(worktree, branch, head, library) {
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
      join(commonDir, "packed-refs"), join(commonDir, "config"), join(gitDir, "config.worktree")]
      .map((path) => [path, stamp(path)]),
  ];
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
    const [file, id] = args;
    const witness = JSON.parse(readFileSync(file, "utf8"));
    if (unchanged(witness)) process.stdout.write(JSON.stringify({ id, witness }));
  } else if (mode === "confirm") {
    await Promise.all(args.map(confirm));
  }
} catch {
  process.exitCode = 1;
}
