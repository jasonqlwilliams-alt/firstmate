import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { resolveInstalledToon } from './fm-procevent-lavish-codec.mjs';

function unescapeLegacyProse(value) {
  const escapes = { n: '\n', t: '\t', r: '\r' };
  return value.replace(/\\(.)/g, (_, escaped) => escapes[escaped] ?? escaped);
}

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
  for (const [field, value] of tokens.entries()) {
    if (!['text', 'prompt'].includes(fields[field]) || value.startsWith('"')) continue;
    if ((overflow > 0 && field === index) || value.includes('\\') ||
        (fields.length === 1 && value.includes(':'))) {
      tokens[field] = encode(unescapeLegacyProse(value));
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

function capturePrompts(toon, text, tail, projection, lifecycle, result) {
  const forHandled = projection === 'assignments-for-handled';
  const forRead = projection === 'read';
  const inspectRows = forRead || forHandled || projection === 'assignments';
  if (tail.startsWith('n')) {
    text += '\n';
    tail = tail.slice(1);
  }
  const lines = text.split(/\r?\n/);
  let partial = lines.pop();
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
  const lineEof = !result.truncated && partial === '';
  const lastContentLine = lineEof ? lines.findLastIndex(line => !/^ *$/.test(line)) : -1;

  const contentHeader = /^(?:prompts|feedback)(?:\[|:)/;
  if (forHandled && [...lines, partial].filter(line => contentHeader.test(line)).length > 1) {
    return;
  }
  const topLevelField = /^[A-Za-z_][\w.-]*(?:\[\d+\](?:\{[^}]+\})?)?:/;
  const closedQuotes = /^(?:[^"\\]|\\.|"(?:[^"\\]|\\.)*")*\\?$/;
  const unquotedProse = /^(?:[^"\\]|\\.)*\\?$/;
  let seen = 0;
  let terminated = false;
  for (const [index, line] of lines.entries()) {
    const match = header.exec(line);
    if (match && (match[1] !== 'feedback' || match[3])) {
      if (forHandled && match[1] === 'feedback' && match[3] !== '{text}') {
        return;
      }
      const count = Number(match[2] ?? 0);
      if (!Number.isSafeInteger(count)) break;
      if (forHandled && count === 0 && match[3] && !/^\{[\w.-]+(?:,[\w.-]+)*\}$/.test(match[3])) {
        return;
      }
      result.kind = match[1] ?? 'prompts';
      result.declared = count;
      const fields = match[3]?.slice(1, -1).split(',');
      const textOnly = match[3] === '{text}';
      const single = `prompts[1]${match[3] ?? ''}:`;
      let item = [];
      const record = (atEof = false) => {
        if (!item.length) return;
        const legacyMessage = inspectRows && match[3] === '{uid,prompt,selector,tag,text}' &&
          /^  "",([^"].*),"",message,Freeform message$/.exec(item[0]);
        const recoverLegacyRow = inspectRows && (textOnly || (legacyMessage && unquotedProse.test(legacyMessage[1])));
        const checkQuotes = inspectRows && (atEof || textOnly);
        const canDecode = ++seen <= count &&
          (!legacyMessage || recoverLegacyRow || forRead) &&
          (!checkQuotes || item.every(line => closedQuotes.test(line)));
        const row = canDecode ? decodePrompt(toon.decode, single, item) : null;
        let recoveredRow;
        if (canDecode && (recoverLegacyRow || (forRead && fields))) {
          const recovered = recoverLegacyProse(item[0], fields, toon.encode);
          if (recovered !== item[0]) recoveredRow = decodePrompt(toon.decode, single, [recovered]);
        }
        if (canDecode && recoverLegacyRow && textOnly && !row && !recoveredRow && /^  \S/.test(item[0])) {
          recoveredRow = { text: unescapeLegacyProse(item[0].slice(2)) };
        }
        if (!forRead && recoveredRow?.tag === 'choice') recoveredRow = null;
        if (!row && !(forHandled && recoveredRow)) result.malformed++;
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
        const atEof = i === lastContentLine;
        if (fields || atEof) record(atEof);
      }
      if (outerBoundary) break;
      terminated = (forHandled && lineEof) || /^\S/.test(partial) || (partial === '' && tail.startsWith('x'));
      const finalRow = inspectRows && !result.truncated && /^ +\S/.test(partial);
      if (fields) {
        if (!result.truncated && (/(?:^  |,)"(?:[^"\\]|\\.)*"$/.test(partial) ||
            (finalRow && /^  \S/.test(partial)))) {
          item = [partial];
          record(true);
          if (forHandled) terminated = true;
        }
      } else if (finalRow) {
        if (/^  -(?: |$)/.test(partial)) record();
        item.push(partial);
        record(true);
        if (forHandled) terminated = true;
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
  const ordinaryFrameAtEof = result.kind === null && result.declared === 0 && !result.truncated &&
    /^(?:next_step|dom_snapshot): "(?:[^"\\]|\\.)*" *$/.test(partial) &&
    hasEndFrame(toon.decode, [...lines, partial], lifecycle);
  result.complete = (framed || ordinaryFrameAtEof) &&
    (result.kind === null ? rowsComplete : result.prompts_complete);
}

function decodeCapture(path, tail, projection, lifecycle) {
  const result = { kind: null, declared: null, rows: [], malformed: 0, complete: false,
    truncated: !!tail && tail !== 'n' };
  if (!toon) result.error = 'cannot resolve @toon-format/toon from lavish-axi on PATH';
  else capturePrompts(toon, readFileSync(path, 'utf8'), tail, projection, lifecycle, result);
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

function projectAssignments(path, capture, projection, batch = false) {
  if (capture.error) {
    if (!batch) process.stderr.write(`unreadable and incomplete Lavish prompt capture: ${path} (${capture.error})\n`);
    return 4;
  }
  const assignments = assignmentsIn(capture);
  const forInspection = projection === 'assignments';
  const forHandled = projection === 'assignments-for-handled';
  if (!capture.complete && (forInspection || !capture.prompts_complete || (forHandled && assignments.length))) {
    const detail = forInspection && capture.prompts_complete ? ' (prompt block complete)' : '';
    if (!batch) process.stderr.write(`incomplete Lavish prompt capture: ${path}${detail}\n`);
    if (!forInspection) return 3;
  }
  if (batch) return assignments.length ? 1 : 0;
  for (const assignment of assignments) process.stdout.write(`${JSON.stringify(assignment)}\n`);
  return 0;
}

const [lavish, projection, path, tail, lifecycle] = process.argv.slice(2);
let toon;
try {
  const modulePath = resolveInstalledToon(lavish);
  const codec = await import(pathToFileURL(modulePath).href);
  if (typeof codec.decode !== 'function' || typeof codec.encode !== 'function') throw new Error('Missing TOON codec');
  toon = codec;
} catch {}

if (projection === 'pending-batch') {
  const records = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(readFileSync(0)).split('\0');
  if (!toon) process.exit(4);
  if (records.length % 3 !== 1 || records.at(-1) !== '') process.exit(1);
  for (let index = 0; index < records.length - 1; index += 3) {
    const [result, resultTail, resultLifecycle] = records.slice(index, index + 3);
    let verdict = 'pending';
    try {
      const capture = decodeCapture(result, resultTail, 'assignments-for-handled', resultLifecycle);
      const status = projectAssignments(result, capture, 'assignments-for-handled', true);
      if (status === 0) verdict = 'ordinary';
      if (status === 1) verdict = 'assignment';
    } catch {}
    process.stdout.write(`${result}\0${verdict}\0`);
  }
} else {
  const captureProjection = projection === 'assignments-for-retirement' ? 'assignments-for-handled' : projection;
  const capture = decodeCapture(path, tail, captureProjection, lifecycle);
  if (captureProjection === 'assignments-for-handled' || projection === 'assignments') {
    process.exitCode = projectAssignments(path, capture, projection);
  } else {
    process.stdout.write(JSON.stringify(capture));
  }
}
