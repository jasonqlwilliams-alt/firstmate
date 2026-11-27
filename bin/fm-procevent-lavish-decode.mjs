import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { basename, isAbsolute } from 'node:path';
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
function isOrdinaryLegacySource(decode, lines, path) {
  const source = /^(lavish-[a-f0-9]{16})\.\d+\.result$/.exec(basename(path))?.[1];
  if (!source) return true; // Custom Lavish registrations had no board identity.
  if (lines[0] !== 'session:' || !lines[1]?.startsWith('  file: ')) return false;
  try {
    const { file } = decode(lines.slice(0, 2).join('\n'), { strict: true }).session;
    return typeof file === 'string' && isAbsolute(file) && basename(file) !== 'bearings-board.html' &&
      `lavish-${createHash('sha256').update(file).digest('hex').slice(0, 16)}` === source;
  } catch {
    return false;
  }
}

function legacyProseOnly(kind, columns, line) {
  // Legacy feedback and message rows could print the prose without TOON
  // quoting. Only the known prose slot may have swallowed delimiters.
  return (kind === 'feedback' && columns === '{text}') ||
    (kind === 'prompts' && columns === '{uid,prompt,selector,tag,text}' &&
      /^  "",[^"].*,"",message,Freeform message$/.test(line));
}

function capturePrompts(toon, raw, tail, lifecycle, projection, path, result) {
  if (tail.startsWith('n')) {
    raw += '\n';
    tail = tail.slice(1);
  }
  const lines = raw.split(/\r?\n/);
  let partial = lines.pop();
  const forHandled = projection === 'assignments-for-handled' ||
    projection === 'legacy-assignments-for-handled';
  result.ordinary_legacy = projection === 'legacy-assignments-for-handled' &&
    isOrdinaryLegacySource(toon.decode, lines, path);
  const handledEof = forHandled && !result.truncated && partial === '';
  if (handledEof && (isPollError(toon.decode, lines) || isLegacyEmptyClose(toon.decode, lines))) {
    result.declared = 0;
    result.complete = true;
    return;
  }
  const framed = !result.truncated && partial === '' &&
    (!forHandled || lifecycle !== 'missing') && hasEndFrame(toon.decode, lines, lifecycle);
  if (!result.truncated && /^prompts(?:\[0\]:|: \[\]) *$/.test(partial)) {
    lines.push(partial);
    partial = '';
  }
  const promptEof = forHandled && !result.truncated && partial === '';

  const header = /^(?:(prompts|feedback)\[(\d+)\](\{[^}]+\})?:|prompts: \[\]) *$/;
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
      if (fields) {
        if (!result.truncated && /(?:^  |,)"(?:[^"\\]|\\.)*"$/.test(partial)) {
          item = [partial];
          record();
          if (forHandled) terminated = true;
        }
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

const [lavish, path, tail, lifecycle, projection] = process.argv.slice(2);
const result = { kind: null, declared: null, rows: [], malformed: 0, complete: false, truncated: !!tail };
let toon;
try {
  const modulePath = resolveInstalledToon(lavish);
  const codec = await import(pathToFileURL(modulePath).href);
  if (typeof codec.decode !== 'function' || typeof codec.encode !== 'function') throw new Error('Missing TOON codec');
  toon = codec;
} catch {
  result.error = 'cannot resolve @toon-format/toon from lavish-axi on PATH';
}
if (toon) capturePrompts(toon, readFileSync(path, 'utf8'), tail, lifecycle, projection, path, result);
process.stdout.write(JSON.stringify(result));
