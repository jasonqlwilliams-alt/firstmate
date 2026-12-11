import { execFileSync } from "node:child_process";
import { statSync, watch, writeSync } from "node:fs";
import { readFile, stat } from "node:fs/promises";
import { basename, dirname, isAbsolute, join } from "node:path";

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

function watchWitness(witness, sample) {
  const directories = new Map();
  for (const [entry] of witness) {
    for (let path = entry, parent; (parent = dirname(path)) !== path; path = parent) {
      if (!directories.has(parent)) directories.set(parent, new Set());
      const children = directories.get(parent);
      const child = basename(path);
      if (children.has(child)) break;
      children.add(child);
    }
  }
  for (const [directory, children] of [...directories].sort(([a], [b]) => a.length - b.length)) {
    try {
      const watcher = watch(directory, { persistent: false }, (_event, name) => {
        if (!name || children.has(name)) sample.invalid = true;
      });
      watcher.on("error", () => { sample.invalid = true; });
      sample.watchers.push(watcher);
    } catch (error) {
      if (error.code !== "ENOENT") throw error;
    }
  }
}

function discard(sample) {
  sample.invalid = true;
  for (const watcher of sample.watchers) watcher.close();
  sample.watchers.length = 0;
}

async function confirm(sample) {
  try {
    const witness = JSON.parse(await readFile(sample.file, "utf8"));
    if (sample.invalid) return;
    watchWitness(witness, sample);
    for (const [path, previous] of witness) {
      if (sample.invalid) break;
      const current = await stat(path, { bigint: true }).catch((error) => {
        if (error.code === "ENOENT") return null;
        throw error;
      });
      if (statStamp(current) !== previous) {
        sample.invalid = true;
        break;
      }
    }
  } catch {
    sample.invalid = true;
  }
  if (sample.invalid) discard(sample);
}

async function confirmBatches(files, concurrency, deadline) {
  let accepted = [];
  for (let index = 0; index < files.length; index += concurrency) {
    const remaining = deadline - Number(process.hrtime.bigint() / 1000000n);
    if (remaining <= 0) return [];
    const batches = Math.ceil((files.length - index) / concurrency);
    const batch = files.slice(index, index + concurrency)
      .map(file => ({ file, invalid: false, watchers: [] }));
    let timer;
    const finished = await Promise.race([
      Promise.all(batch.map(confirm)).then(() => true),
      new Promise(resolve => { timer = setTimeout(() => resolve(false), Math.floor(remaining / batches)); }),
    ]);
    clearTimeout(timer);
    if (finished) {
      accepted.push(...batch);
    } else {
      for (const sample of [...accepted, ...batch]) discard(sample);
      accepted = [];
    }
  }
  await new Promise(resolve => setImmediate(() => setImmediate(resolve)));
  return accepted.filter(sample => !sample.invalid).map(sample => basename(sample.file, ".checkout.json"));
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
    const [concurrency, deadline, ...files] = args;
    const confirmed = await confirmBatches(files, Number(concurrency), Number(deadline));
    if (confirmed.length > 0) writeSync(1, `${confirmed.join("\n")}\n`);
    process.exit(0);
  }
} catch {
  process.exitCode = 1;
}
