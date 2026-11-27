import { createHash } from 'node:crypto';
import { lstatSync, readFileSync } from 'node:fs';
import { basename, isAbsolute, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { resolveInstalledToon } from './fm-procevent-lavish-codec.mjs';

function recoverLegacyProse(line, fields, encode) {
  if (!/^  \S/.test(line)) return line;
  const tokens = [];
  const token = /"(?:[^"\\]|\\.)*"(?=,|$)|(?!")[^,]*/y;
  let offset = 2;
  do {
    token.lastIndex = offset;
    const match = token.exec(line);
    if (!match) return line;
    tokens.push(match[0]);
    offset = token.lastIndex + 1;
  } while (offset <= line.length);

  let index = fields.indexOf('prompt');
  if (index < 0) index = fields.indexOf('text');
  const overflow = tokens.length - fields.length;
  if (index < 0 || overflow < 0) return line;
  if (overflow > 0) {
    const parts = tokens.slice(index, index + overflow + 1);
    if (parts.some(part => part.startsWith('"'))) return line;
    tokens.splice(index, parts.length, parts.join(','));
  }
  const escapes = { n: '\n', t: '\t', r: '\r' };
  for (const [field, value] of tokens.entries()) {
    if (!['text', 'prompt'].includes(fields[field]) || value.startsWith('"')) continue;
    if ((overflow > 0 && field === index) || value.includes('\\') ||
        (fields.length === 1 && value.includes(':'))) {
      tokens[field] = encode(value.replace(/\\(.)/g, (_, escaped) => escapes[escaped] ?? escaped));
    }
  }
  return `  ${tokens.join(',')}`;
}

function decodePrompt(decode, header, item) {
  try {
    const row = decode(`${header}\n${item.join('\n')}`, { strict: true }).prompts[0];
    if (!row || typeof row !== 'object' || Array.isArray(row)) return null;
    const promptFields = ['uid', 'prompt', 'selector', 'tag', 'text'];
    const fields = {};
    for (const key of promptFields) {
      if (['string', 'number', 'boolean'].includes(typeof row[key])) fields[key] = String(row[key]);
    }
    if (!header.includes('{') && promptFields.some(key => !Object.hasOwn(fields, key))) return null;
    if (fields.tag === 'choice' && !Object.hasOwn(fields, 'text')) return null;
    return fields;
  } catch {
    return null;
  }
}

function hasEndFrame(decode, lines, lifecycle) {
  try {
    if (lifecycle === 'missing') {
      const response = decode(lines.join('\n'), { strict: true });
      return response.code === 'NOT_FOUND' && typeof response.error === 'string';
    }
    const start = lines.findIndex(line => line.startsWith('next_step: '));
    if (start < 0) return false;
    const footer = lines.slice(start);
    if (footer.length > 2 || (footer.length === 2 && !footer[1].startsWith('dom_snapshot: '))) return false;
    const response = decode(footer.join('\n'), { strict: true });
    return typeof response.next_step === 'string' &&
      (footer.length === 1 || typeof response.dom_snapshot === 'string');
  } catch {
    return false;
  }
}

function isPollError(decode, lines) {
  if (!lines[0]?.startsWith('error: ') || !/^code: [A-Z_]+$/.test(lines[1] ?? '')) return false;
  if (lines.length > 2 && !/^help\[\d+\]:/.test(lines[2])) return false;
  try {
    const response = decode(lines.join('\n'), { strict: true });
    const { error, code, help, ...extra } = response;
    return typeof error === 'string' && error.trim().length > 0 && typeof code === 'string' &&
      !Object.keys(extra).length && (lines.length === 2 ||
        (Array.isArray(help) && help.every(item => typeof item === 'string')));
  } catch {
    return false;
  }
}

function isLegacyEmptyClose(decode, lines) {
  if (lines.length !== 4 || lines[0] !== 'session:' || !lines[1].startsWith('  file: ') ||
      lines[2] !== '  status: ended' || lines[3] !== '  ended_by: user') return false;
  try {
    return typeof decode(lines.join('\n'), { strict: true }).session.file === 'string';
  } catch {
    return false;
  }
}

// A retained standard poll predates assignments=v1. Its file field binds it
// to its path-derived source, including after the board or registration is gone.
function ordinaryLegacySource(decode, lines, raw, path, registry, capability, truncated) {
  const source = /^(lavish-[a-f0-9]{16})\.\d+\.result$/.exec(basename(path))?.[1];
  if (!source) return { ordinary_legacy: true }; // Custom Lavish registrations had no board identity.
  const matchesSource = file => typeof file === 'string' && isAbsolute(file) &&
    `lavish-${createHash('sha256').update(file).digest('hex').slice(0, 16)}` === source;
  const legacyOrdinary = file => bearings && file !== bearings && matchesSource(file) && basename(file) !== 'bearings-board.html';
  try {
    if (lines[0] === 'session:' && lines[1]?.startsWith('  file: ')) {
      const { file } = decode(lines.slice(0, 2).join('\n'), { strict: true }).session;
      return { ordinary_legacy: capability === 'ordinary' ? matchesSource(file) : legacyOrdinary(file) };
    }
    if (!truncated) return {};
    if (capability === 'ordinary') return { ordinary_legacy: true };
    if (!bearings) return {};
    const stem = path.slice(0, -'.result'.length);
    const marker = `${stem}.handled`;
    const digest = () => createHash('sha256').update(basename(path)).update('\0')
      .update(readFileSync(`${stem}.adapter`)).update('\0').update(raw).digest('hex');
    if (lstatSync(marker, { throwIfNoEntry: false })?.isFile()) {
      const witness = /^ordinary-origin=v1\n([a-f0-9]{64})\n([^\n]+)\n$/.exec(readFileSync(marker, 'utf8'));
      if (witness && legacyOrdinary(witness[2]) && witness[1] === digest()) {
        return { ordinary_legacy: true };
      }
    }
    if (!registry || !lstatSync(registry, { throwIfNoEntry: false })?.isDirectory()) return {};
    const registration = join(registry, `${source}.source`);
    if (!lstatSync(registration).isFile()) return {};
    const prefix = `adapter=lavish\nargc=3\nargv:\n${adapter}\npoll\n`;
    const record = readFileSync(registration, 'utf8').replace(/^adapter=lavish\nassignments=ordinary\n/, 'adapter=lavish\n');
    const artifact = record.slice(prefix.length, -1);
    if (record === `${prefix}${artifact}\n` && !artifact.includes('\n') && legacyOrdinary(artifact)) {
      return { ordinary_legacy: true, registeredOrigin: `ordinary-origin=v1\n${digest()}\n${artifact}` };
    }
  } catch {}
  return {};
}

function legacyProseOnly(kind, columns, line) {
  // Legacy feedback and message rows could print the prose without TOON
  // quoting. Only the known prose slot may have swallowed delimiters.
  return (kind === 'feedback' && columns === '{text}') ||
    (kind === 'prompts' && columns === '{uid,prompt,selector,tag,text}' &&
      /^  "",[^"].*,"",message,Freeform message$/.test(line));
}

function captureLifecycle(lines) {
  const start = lines.indexOf('session:');
  if (start >= 0) {
    for (let index = start + 1; /^\s/.test(lines[index] ?? ''); index++) {
      const status = /^\s+status:\s*([A-Za-z_]+)\s*$/.exec(lines[index])?.[1];
      if (['feedback', 'ended', 'waiting'].includes(status)) return status;
      if (status) break;
    }
  }
  const error = /^error:\s*(.*)$/.exec(lines[0] ?? '')?.[1];
  if (error !== undefined && (error.startsWith('No active Lavish Editor session') ||
      /^code:\s*NOT_FOUND\s*$/.test(lines[1] ?? ''))) return 'missing';
  return 'unknown';
}

function capturePrompts(toon, raw, tail, projection, path, registry, capability, result) {
  let text = raw.toString('utf8');
  if (tail.startsWith('n')) {
    text += '\n';
    tail = tail.slice(1);
  }
  const lines = text.split(/\r?\n/);
  let partial = lines.pop();
  const lifecycle = captureLifecycle([...lines, partial]);
  const forHandled = projection === 'assignments-for-handled' ||
    projection === 'legacy-assignments-for-handled';
  if (projection === 'legacy-assignments-for-handled') {
    Object.assign(result, ordinaryLegacySource(toon.decode, lines, raw, path, registry, capability, result.truncated));
  }
  if (forHandled && !result.truncated) {
    const envelope = partial === '' ? lines : [...lines, partial];
    if (isPollError(toon.decode, envelope) || isLegacyEmptyClose(toon.decode, envelope)) {
      result.declared = 0;
      result.complete = true;
      return;
    }
  }
  const framed = !result.truncated && partial === '' &&
    (!forHandled || lifecycle !== 'missing') && hasEndFrame(toon.decode, lines, lifecycle);
  const header = /^(?:(prompts|feedback)\[(\d+)\](\{[^}]+\})?:|prompts: \[\]) *$/;
  const finalHeader = header.exec(partial);
  if (!result.truncated && finalHeader && (finalHeader[2] === '0' || finalHeader[1] === undefined) &&
      (forHandled || (finalHeader[1] !== 'feedback' && !finalHeader[3]))) {
    lines.push(partial);
    partial = '';
  }
  const promptEof = forHandled && !result.truncated && partial === '';

  const contentHeader = /^(?:prompts|feedback)(?:\[|:)/;
  if (forHandled && [...lines, partial].filter(line => contentHeader.test(line)).length > 1) {
    result.ordinary_legacy = false;
    return;
  }
  const topLevelField = /^[A-Za-z_][\w.-]*(?:\[\d+\](?:\{[^}]+\})?)?:/;
  let seen = 0;
  let terminated = false;
  for (const [index, line] of lines.entries()) {
    const match = header.exec(line);
    if (match && (match[1] !== 'feedback' || match[3])) {
      if (forHandled && match[1] === 'feedback' && match[3] !== '{text}') {
        result.ordinary_legacy = false;
        return;
      }
      const count = Number(match[2] ?? 0);
      if (!Number.isSafeInteger(count)) break;
      if (forHandled && count === 0 && match[3] && !/^\{[\w.-]+(?:,[\w.-]+)*\}$/.test(match[3])) {
        result.ordinary_legacy = false;
        return;
      }
      result.kind = match[1] ?? 'prompts';
      result.declared = count;
      const fields = match[3]?.slice(1, -1).split(',');
      const single = `prompts[1]${match[3] ?? ''}:`;
      let item = [];
      const record = () => {
        if (!item.length) return;
        const withinCount = ++seen <= count;
        const row = withinCount ? decodePrompt(toon.decode, single, item) : null;
        const recoverForHandled = forHandled && withinCount && fields &&
          legacyProseOnly(result.kind, match[3], item[0]);
        let recoveredRow;
        if (withinCount && fields && (projection === 'read' || (recoverForHandled && !row))) {
          const recovered = recoverLegacyProse(item[0], fields, toon.encode);
          if (recovered !== item[0]) recoveredRow = decodePrompt(toon.decode, single, [recovered]);
        }
        if (recoverForHandled && recoveredRow?.tag === 'choice') recoveredRow = null;
        if (!row && !(recoverForHandled && recoveredRow)) result.malformed++;
        const decoded = recoveredRow ?? row;
        if (decoded) result.rows.push(decoded);
        item = [];
      };

      let outerBoundary = false;
      for (let i = index + 1; i < lines.length; i++) {
        const body = lines[i];
        if (/^ *$/.test(body)) continue;
        if (!body.startsWith(' ')) {
          record();
          outerBoundary = true;
          terminated = topLevelField.test(body);
          break;
        }
        if (!fields && /^  -(?: |$)/.test(body)) record();
        item.push(body);
        if (fields) record();
      }
      if (outerBoundary) break;
      terminated = promptEof || /^\S/.test(partial) || (partial === '' && tail.startsWith('x'));
      const finalRow = forHandled && !result.truncated && /^ +\S/.test(partial);
      if (fields) {
        if (!result.truncated && (/(?:^  |,)"(?:[^"\\]|\\.)*"$/.test(partial) ||
            (finalRow && /^  \S/.test(partial)))) {
          item = [partial];
          record();
          if (forHandled) terminated = true;
        }
      } else if (finalRow) {
        if (/^  -(?: |$)/.test(partial)) record();
        item.push(partial);
        record();
        terminated = true;
      } else {
        const spaces = /^ */.exec(partial)[0].length;
        const boundary = 's'.repeat(Math.min(spaces, 3)) + (partial.length > spaces ? 'x' : tail);
        if (terminated || /^  -(?: |$)/.test(partial) ||
            (result.truncated && /^(?:ssx|$)/.test(boundary))) record();
      }
      break;
    }
  }
  if (result.declared === null && !result.truncated &&
      ['ended', 'waiting', 'missing'].includes(lifecycle) &&
      ![...lines, partial].some(line => /^(?:prompts|feedback)/.test(line))) result.declared = 0;
  const rowsComplete = seen === result.declared && !result.malformed;
  result.prompts_complete = result.kind !== null && terminated && rowsComplete;
  result.complete = framed && (result.kind === null ? rowsComplete : result.prompts_complete);
}

function decodeCapture(path, tail, projection, registry, capability) {
  const result = { kind: null, declared: null, rows: [], malformed: 0, complete: false, truncated: !!tail };
  if (!toon) result.error = 'cannot resolve @toon-format/toon from lavish-axi on PATH';
  else capturePrompts(toon, readFileSync(path), tail, projection, path, registry, capability, result);
  return result;
}

function assignmentsIn(capture) {
  const assignments = [];
  if (capture.kind !== 'prompts') return assignments;
  const slug = value => typeof value === 'string' && /^[A-Za-z0-9._-]{1,128}$/.test(value);
  for (const { tag, prompt } of capture.rows) {
    if (tag !== 'choice' || prompt === undefined) continue;
    const context = /^Context data:\p{White_Space}*(\{.*\})\p{White_Space}*$/su
      .exec(prompt.slice(prompt.lastIndexOf('\nContext data:') + 1));
    if (!context) continue;
    let data;
    try {
      data = JSON.parse(context[1]);
    } catch {
      continue;
    }
    const { schema, question, owner, agent } = data;
    if (schema === 'fm-bearings-assignment.v1' && slug(question) && slug(agent) &&
        typeof owner === 'string' && /[^\p{White_Space}]/u.test(owner)) {
      assignments.push({ question, owner, agent });
    }
  }
  return assignments;
}

function projectAssignments(path, capture, forHandled, batch = false) {
  if (capture.error) {
    if (!batch) process.stderr.write(`unreadable and incomplete Lavish prompt capture: ${path} (${capture.error})\n`);
    return 4;
  }
  const assignments = assignmentsIn(capture);
  if (!capture.complete && (!forHandled || assignments.length || !(capture.prompts_complete || capture.ordinary_legacy))) {
    const detail = !forHandled && capture.prompts_complete ? ' (prompt block complete)' : '';
    if (!batch) process.stderr.write(`incomplete Lavish prompt capture: ${path}${detail}\n`);
    if (forHandled) return 3;
  }
  if (batch) return assignments.length ? 1 : 0;
  if (recordOrigin === 'record-origin' && !assignments.length && capture.ordinary_legacy && capture.registeredOrigin) {
    process.stdout.write(`${capture.registeredOrigin}\n`);
  }
  for (const assignment of assignments) process.stdout.write(`${JSON.stringify(assignment)}\n`);
  return 0;
}

const [lavish, adapter, bearings, projection, path, tail, registry, capability, recordOrigin] = process.argv.slice(2);
let toon;
try {
  const modulePath = resolveInstalledToon(lavish);
  const codec = await import(pathToFileURL(modulePath).href);
  if (typeof codec.decode !== 'function' || typeof codec.encode !== 'function') throw new Error('Missing TOON codec');
  toon = codec;
} catch {}

if (projection === 'legacy-pending') {
  const records = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(readFileSync(0)).split('\0');
  if (!toon) process.exit(4);
  if (records.length % 3 !== 1 || records.at(-1) !== '') process.exit(1);
  for (let index = 0; index < records.length - 1; index += 3) {
    const [result, resultTail, capability] = records.slice(index, index + 3);
    const mode = ['v1', 'unknown'].includes(capability) ? 'assignments-for-handled' : 'legacy-assignments-for-handled';
    let verdict = 'pending';
    let origin = '';
    try {
      const capture = decodeCapture(result, resultTail, mode, registry, capability);
      const status = projectAssignments(result, capture, true, true);
      if (status === 0) {
        verdict = 'ordinary';
        origin = capture.registeredOrigin ?? '';
      } else if (status === 1) {
        verdict = 'assignment';
      }
    } catch {}
    process.stdout.write(`${result}\0${verdict}\0${origin}\0`);
  }
} else {
  const capture = decodeCapture(path, tail, projection, registry, capability);
  if (projection.endsWith('assignments-for-handled') || projection === 'assignments') {
    process.exitCode = projectAssignments(path, capture, projection !== 'assignments');
  } else {
    process.stdout.write(JSON.stringify(capture));
  }
}
