import { execFile, execFileSync } from "node:child_process";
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

function proof() {
  return { complete: false, invalid: false, watchers: [] };
}

async function confirm(sample, readWitness) {
  try {
    const witness = await readWitness();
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
    sample.complete = !sample.invalid;
  } catch {
    sample.invalid = true;
  }
  if (sample.invalid) discard(sample);
}

function remainingTime(deadline) {
  return deadline - Number(process.hrtime.bigint() / 1000000n);
}

async function confirmBatches(files, concurrency, deadline) {
  const accepted = [];
  for (let index = 0; index < files.length; index += concurrency) {
    const remaining = remainingTime(deadline);
    if (remaining <= 0) break;
    const batches = Math.ceil((files.length - index) / concurrency);
    const batch = files.slice(index, index + concurrency)
      .map(file => ({ ...proof(), file }));
    let timer;
    await Promise.race([
      Promise.all(batch.map(sample => confirm(sample, async () => JSON.parse(await readFile(sample.file, "utf8"))))),
      new Promise(resolve => { timer = setTimeout(resolve, Math.floor(remaining / batches)); }),
    ]);
    clearTimeout(timer);
    for (const sample of batch) {
      if (sample.complete && !sample.invalid) accepted.push(sample);
      else discard(sample);
    }
  }
  return accepted;
}

async function drainChanges() {
  await new Promise(resolve => setImmediate(() => setImmediate(resolve)));
}

function watchMetadata(path) {
  const sample = proof();
  try {
    watchWitness([[path]], sample);
  } catch {
    discard(sample);
  }
  return sample;
}

function readMetadata(deadline, script, args) {
  const timeout = remainingTime(deadline);
  if (timeout <= 0) return Promise.resolve("");
  return new Promise(resolve => {
    execFile("bash", ["-c", script, "fm-report-metadata", ...args],
      { timeout, killSignal: "SIGKILL" }, (_error, output) => resolve(output));
  });
}

async function confirmSnapshot(concurrency, checkoutDeadline, metadataDeadline, rowsFile, captured, state, files) {
  const checkouts = await confirmBatches(files, concurrency, checkoutDeadline);
  const rows = (await readFile(rowsFile, "utf8")).trimEnd().split("\n").filter(Boolean);
  const metadata = new Map(rows.map(row => {
    const id = row.split("\t", 1)[0];
    return [id, watchMetadata(join(state, `${id}.meta`))];
  }));
  const verified = await readMetadata(metadataDeadline, `
    . "$1/fm-backend.sh"
    while IFS=$'\t' read -r id green _; do
      [ -n "$id" ] || continue
      sample=''
      if [ "$green" = true ]; then sample="$3/$id.final-meta"; fi
      if fm_backend_metadata_generation_is_current "$3/$id.meta" "$4/$id.meta" "$sample"; then
        pr=''
        if [ -n "$sample" ]; then pr=$(fm_meta_get "$sample" pr); fi
        printf '%s\t%s\n' "$id" "$pr"
      fi
    done < "$2"
  `, [dirname(process.argv[1]), rowsFile, captured, state]);
  await drainChanges();
  const registered = verified.split("\n").slice(0, -1).map(line => {
    const tab = line.indexOf("\t");
    return [line.slice(0, tab), line.slice(tab + 1)];
  }).filter(([id]) => metadata.has(id) && !metadata.get(id).invalid);
  return {
    checkouts: checkouts.filter(sample => !sample.invalid).map(sample => basename(sample.file, ".checkout.json")),
    metadata: Object.fromEntries(registered),
  };
}

async function confirmStandalone(deadline, worktree, branch, head, library, live, endpoint) {
  const checkout = proof();
  await confirm(checkout, () => observe(worktree, branch, head, library));
  const launch = watchMetadata(live);
  const verified = await readMetadata(deadline, `
    . "$1/fm-backend.sh"
    [ ! -L "$2" ] && [ -n "$3" ] && [ "$(fm_backend_endpoint_park_identity "$2")" = "$3" ] \
      && [ "$(fm_meta_get "$2" worktree)" = "$4" ] && printf '%s\n' current
  `, [dirname(library), live, endpoint, worktree]);
  await drainChanges();
  if (launch.invalid || verified !== "current\n") return "generation-unverified";
  return checkout.complete && !checkout.invalid ? "current" : "checkout-unverified";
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
    const [concurrency, checkoutDeadline, metadataDeadline, rows, captured, state, ...files] = args;
    const confirmed = await confirmSnapshot(Number(concurrency), Number(checkoutDeadline), Number(metadataDeadline),
      rows, captured, state, files);
    writeSync(1, JSON.stringify(confirmed) + "\n");
    process.exit(0);
  } else if (mode === "standalone") {
    const [deadline, ...checkout] = args;
    writeSync(1, await confirmStandalone(Number(deadline), ...checkout) + "\n");
  }
} catch {
  process.exitCode = 1;
}
