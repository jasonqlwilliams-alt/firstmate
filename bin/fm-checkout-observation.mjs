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

async function readStamp(path) {
  const current = await stat(path, { bigint: true }).catch(error => {
    if (error.code === "ENOENT") return null;
    throw error;
  });
  return statStamp(current);
}

function watchWitness(witness, sample) {
  const directories = new Map();
  const exactParents = new Set(witness.map(([entry]) => dirname(entry)));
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
      if (error.code === "EACCES" && !exactParents.has(directory)) continue;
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
      if (await readStamp(path) !== previous) {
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

async function confirmBatches(samples, concurrency, deadline, verify) {
  const accepted = [];
  for (let index = 0; index < samples.length; index += concurrency) {
    const remaining = remainingTime(deadline);
    if (remaining <= 0) break;
    const budget = Math.floor(remaining / Math.ceil((samples.length - index) / concurrency));
    const batch = samples.slice(index, index + concurrency);
    let timer;
    await Promise.race([
      Promise.all(batch.map(sample => verify(sample, budget))),
      new Promise(resolve => { timer = setTimeout(resolve, budget); }),
    ]);
    clearTimeout(timer);
    for (const sample of batch) {
      if (sample.complete) accepted.push(sample);
      else discard(sample);
    }
  }
  return accepted;
}

async function drainChanges() {
  await new Promise(resolve => setImmediate(() => setImmediate(resolve)));
}

function readMetadata(timeout, library, script, args) {
  if (timeout <= 0) return Promise.resolve(null);
  return new Promise(resolve => {
    execFile("bash", ["-c", `
      . "$1/fm-timeout-lib.sh"
      seconds=$(fm_timeout_seconds "$2")
      shift 2
      fm_run_timed --kill "$seconds" bash -c "$@"
    `, "fm-report-metadata", library, String(timeout), script, "fm-report-metadata", library, ...args],
    (error, stdout) => {
      if (!error && stdout === "current\n") resolve({ state: "current" });
      else if (error?.code === 1) resolve({ state: "replaced" });
      else if (error?.code === 3) resolve({ state: "refused" });
      else resolve(null);
    });
  });
}

async function verifyMetadata(samples, concurrency, deadline, library, script, readBacklog) {
  const verify = async (sample, budget) => {
    try {
      watchWitness([[sample.path]], sample);
    } catch {
      discard(sample);
      return;
    }
    sample.result = await readMetadata(Math.max(0, budget - 20), library, script, sample.args);
    sample.complete = sample.result !== null;
  };
  const firstDeadline = deadline - Math.min(125, Math.floor(Math.max(0, remainingTime(deadline)) / 3));
  const first = await confirmBatches(samples, concurrency, firstDeadline, verify);
  if (readBacklog) {
    const beforeBacklog = remainingTime(deadline);
    await readBacklog();
    deadline += beforeBacklog - remainingTime(deadline);
  }
  await drainChanges();
  const changed = first.filter(sample => sample.invalid);
  const refreshed = await confirmBatches(changed.map(sample => {
    discard(sample);
    return { ...proof(), path: sample.path, id: sample.id, args: sample.args };
  }), concurrency, deadline, verify);
  return [...first, ...refreshed];
}

async function confirmSnapshot(concurrency, checkoutDeadline, metadataDeadline, rowsFile, captured, state, backlogFile, files) {
  const checkouts = await confirmBatches(files.map(file => ({ ...proof(), file })), concurrency, checkoutDeadline,
    sample => confirm(sample, async () => JSON.parse(await readFile(sample.file, "utf8"))));
  const rows = (await readFile(rowsFile, "utf8")).trimEnd().split("\n").filter(Boolean);
  const samples = rows.map(row => {
    const [id] = row.split("\t");
    const path = join(state, `${id}.meta`);
    return { ...proof(), path, id, args: [join(captured, `${id}.meta`), path] };
  });
  const backlogPaths = [process.env.BACKLOG, dirname(process.env.BACKLOG)];
  let backlogBefore;
  const metadata = await verifyMetadata(samples, concurrency, metadataDeadline, dirname(process.argv[1]), `
    . "$1/fm-backend.sh"
    fm_backend_metadata_generation_is_current "$2" "$3" || exit "$?"
    printf 'current\n'
  `, async () => {
    backlogBefore = await Promise.all(backlogPaths.map(readStamp));
    await new Promise((resolve, reject) => {
      execFile("bash", ["-c", 'backlog_json > "$1"', "fm-report-backlog", backlogFile],
        error => error ? reject(error) : resolve());
    });
  });
  const backlogAfter = await Promise.all(backlogPaths.map(readStamp));
  await drainChanges();
  return {
    backlogChanged: backlogAfter.some((observed, index) => observed !== backlogBefore[index]),
    checkouts: checkouts.filter(sample => !sample.invalid).map(sample => basename(sample.file, ".checkout.json")),
    metadata: Object.fromEntries(metadata.filter(sample => !sample.invalid).map(sample => [sample.id, sample.result])),
  };
}

async function confirmStandalone(deadline, worktree, branch, head, library, live, endpoint) {
  const checkout = proof();
  await confirm(checkout, () => observe(worktree, branch, head, library));
  const sample = { ...proof(), path: live, args: [live, endpoint, worktree] };
  const observations = await verifyMetadata([sample],
    1, deadline, dirname(library), `
    . "$1/fm-backend.sh"
    if fm_backend_metadata_is_refused "$2"; then exit 3; fi
    [ -n "$3" ] && fm_backend_metadata_parent_is_observable "$2" || exit 2
    [ -e "$2" ] || exit 1
    [ -f "$2" ] && [ -r "$2" ] || exit 2
    identity=$(fm_backend_endpoint_park_identity "$2") || exit 2
    [ "$identity" = "$3" ] && [ "$(fm_meta_get "$2" worktree)" = "$4" ] || exit 1
    printf 'current\n'
  `);
  await drainChanges();
  const launch = observations.find(observation => !observation.invalid);
  if (!launch) return "generation-unverified";
  if (launch.result.state === "refused") return "metadata-refused";
  if (launch.result.state === "replaced") return "generation-replaced";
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
    const [concurrency, checkoutDeadline, metadataDeadline, rows, captured, state, backlogFile, ...files] = args;
    const confirmed = await confirmSnapshot(Number(concurrency), Number(checkoutDeadline), Number(metadataDeadline),
      rows, captured, state, backlogFile, files);
    writeSync(1, JSON.stringify(confirmed) + "\n");
    process.exit(0);
  } else if (mode === "standalone") {
    const [deadline, ...checkout] = args;
    writeSync(1, await confirmStandalone(Number(deadline), ...checkout) + "\n");
  }
} catch {
  process.exitCode = 1;
}
