import { execFileSync } from "node:child_process";
import { statSync } from "node:fs";
import { readFile, stat } from "node:fs/promises";
import { basename, isAbsolute, join } from "node:path";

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
    const witness = JSON.parse(await readFile(file, "utf8"));
    for (const [path, previous] of witness) {
      const current = await stat(path, { bigint: true }).catch((error) => {
        if (error.code === "ENOENT") return null;
        throw error;
      });
      if (statStamp(current) !== previous) return null;
    }
    return basename(file, ".checkout.json");
  } catch {
    return null;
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
  } else if (mode === "confirm") {
    const confirmed = (await Promise.all(args.map(confirm))).filter(id => id !== null);
    if (confirmed.length > 0) process.stdout.write(`${confirmed.join("\n")}\n`);
  }
} catch {
  process.exitCode = 1;
}
