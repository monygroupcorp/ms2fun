#!/usr/bin/env node
// Publication guard: names this repository is not cleared to publish yet stay out of it.
// Read-only, no network, no key, no model.
//
//   node tools/forbidden-mentions.mjs                  # exit 1 on any finding, with where it was found
//   node tools/forbidden-mentions.mjs --self-test      # exit 1 if the matcher stopped meaning what it says
//   node tools/forbidden-mentions.mjs --hash <name>    # print the HELD entry for a new name
//
// Some work this repository will integrate belongs to people who have not published it yet. Until
// they do, its name must not appear here: not in a file, not in a path, not in a commit message,
// not in a branch name or a pull request. A name in the published history cannot be taken back by
// a later commit, so the check covers every commit reachable from HEAD, not only the tree.
//
// The list of held names cannot itself be written here in plain text, or the guard would publish
// what it guards. Each entry is the SHA-256 of a fixed salt and the normalised name, with the
// name's length so only windows of that length are hashed. This hides a name from a reader of
// the file; it is not encryption, and a short name can be recovered by anyone who guesses it and
// hashes the guess. It keeps a name out of search results and diffs, which is the job.
//
// Matching. Text is lowercased and split into runs of letters, digits, `_` and `-`; the `_` and `-`
// are then dropped, so a held name is found in `Name`, `name_v2`, `IName`, `na-me` and inside a
// longer identifier alike. A name broken by a space or other punctuation is not found; nor is
// one spelled out in words. Held names are therefore normalised the same way: letters and digits
// only.
//
// When every held name is public, empty HELD. The check then passes and says it holds nothing.
//
// Binary files (detected by a NUL byte) are skipped. This file holds no plain names, so it is
// scanned like any other.

import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const SALT = '3e27a6daaf1012cf09a62dce82bf12ab';

// [length, sha256(SALT + name)] per held name. Add one with --hash.
const HELD = [
  [5, '9de2eae7d07e7a63759213f2983016f80da0254aea7eb8664b5bc016b25d65c1'],
  [6, '8b619f9f63572464a484b71de178282aaf4069a307edd38f6c564b61b827eb62'],
];

// A name as it is compared: lowercase letters and digits.
export function normalise(name) {
  return name.toLowerCase().replace(/[^a-z0-9]/g, '');
}

export function entryFor(name, salt = SALT) {
  const n = normalise(name);
  return [n.length, createHash('sha256').update(salt + n).digest('hex')];
}

// A matcher over one held list: (text) => [{ line, entry }], where entry is the index in the list
// that matched. Tokens repeat heavily across a tree, so each is decided once and cached.
export function makeMatcher(held, salt = SALT) {
  const byLength = new Map();
  held.forEach(([len, hash], i) => {
    if (!byLength.has(len)) byLength.set(len, new Map());
    byLength.get(len).set(hash, i);
  });
  const seen = new Map();

  function tokenHits(token) {
    let hit = seen.get(token);
    if (hit !== undefined) return hit;
    hit = -1;
    for (const [len, hashes] of byLength) {
      for (let i = 0; i + len <= token.length && hit < 0; i++) {
        const h = createHash('sha256').update(salt + token.slice(i, i + len)).digest('hex');
        if (hashes.has(h)) hit = hashes.get(h);
      }
      if (hit >= 0) break;
    }
    seen.set(token, hit);
    return hit;
  }

  return function match(text) {
    const findings = [];
    if (byLength.size === 0) return findings;
    const lines = text.toLowerCase().split('\n');
    for (let i = 0; i < lines.length; i++) {
      for (const m of lines[i].matchAll(/[a-z0-9_-]+/g)) {
        const entry = tokenHits(m[0].replace(/[_-]/g, ''));
        if (entry >= 0) findings.push({ line: i + 1, entry });
      }
    }
    return findings;
  };
}

function git(root, args) {
  return execFileSync('git', ['-C', root, ...args], { encoding: 'utf8', maxBuffer: 512 * 1024 * 1024 });
}

// The pull request's own title, body and head branch, when running in a pull_request workflow.
function pullRequestTexts() {
  const path = process.env.GITHUB_EVENT_PATH;
  if (!path) return [];
  let event;
  try { event = JSON.parse(readFileSync(path, 'utf8')); } catch { return []; }
  const pr = event.pull_request;
  if (!pr) return [];
  return [
    ['pull request title', pr.title ?? ''],
    ['pull request body', pr.body ?? ''],
    ['pull request branch', pr.head?.ref ?? ''],
  ];
}

// Every place a held name could be published from this checkout, as [where, text].
function* sources(root) {
  const files = git(root, ['ls-files', '-z']).split('\0').filter(Boolean);
  yield ['tracked paths', files.join('\n')];
  for (const file of files) {
    let buf;
    try { buf = readFileSync(resolve(root, file)); } catch { continue; }
    if (buf.includes(0)) continue;
    yield [file, buf.toString('utf8')];
  }

  const log = git(root, ['log', '--format=%H%x00%B%x00']).split('\0');
  for (let i = 0; i + 1 < log.length; i += 2) {
    yield [`commit ${log[i].trim().slice(0, 12)} message`, log[i + 1]];
  }

  const branch = process.env.GITHUB_HEAD_REF || process.env.GITHUB_REF_NAME
    || git(root, ['rev-parse', '--abbrev-ref', 'HEAD']).trim();
  yield ['branch name', branch];

  yield* pullRequestTexts();
}

export function scan(root, held = HELD) {
  const match = makeMatcher(held);
  const findings = [];
  for (const [where, text] of sources(root)) {
    for (const f of match(text)) findings.push({ where, ...f });
  }
  return findings;
}

// The matcher, pinned to named cases against a list built here from a stand-in name. The real list
// cannot be tested by name without publishing it, so its entries are checked for shape instead.
const STAND_IN = 'quill7';
const SELF_TEST = [
  ['the name alone', 'quill7', 1],
  ['capitalised', 'Quill7 launches', 1],
  ['inside identifiers', 'contract Quill7Instance is IQuill7 {', 2],
  ['with an underscore', 'quill_7_factory', 1],
  ['with a hyphen, as a branch would', 'feat/quill-7-bonding', 1],
  ['twice on one line', 'quill7 and QUILL7', 2],
  ['on the third line', 'a\nb\nsee quill7', 1],

  ['a prefix of the name', 'quill', 0],
  ['split by a space', 'quill 7', 0],
  ['split by a dot', 'quill.7', 0],
  ['an unrelated identifier', 'ERC404BondingInstance', 0],
];

function selfTest() {
  const failures = [];
  const match = makeMatcher([entryFor(STAND_IN)]);
  for (const [name, text, want] of SELF_TEST) {
    const got = match(text);
    if (got.length !== want) failures.push(`${name}: expected ${want} finding(s), got ${got.length} — ${text}`);
  }
  const third = match('a\nb\nsee quill7');
  if (third[0]?.line !== 3) failures.push(`line numbers: expected line 3, got ${third[0]?.line}`);
  if (makeMatcher([])('quill7').length !== 0) failures.push('an empty list must hold nothing');

  HELD.forEach(([len, hash], i) => {
    if (!Number.isInteger(len) || len < 1 || !/^[0-9a-f]{64}$/.test(hash)) {
      failures.push(`HELD entry ${i} is not [length, sha256 hex]`);
    }
  });

  for (const f of failures) console.error(f);
  const total = SELF_TEST.length + 2 + HELD.length;
  if (failures.length) {
    console.error(`\n${failures.length} of ${total} case(s) failed: the matcher no longer finds what it says it finds.`);
    return 1;
  }
  console.log(`${total} case(s) pass: the matcher finds what its comment claims, and every held entry is well formed.`);
  return 0;
}

if (process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url))) {
  if (process.argv.includes('--self-test')) process.exit(selfTest());

  const hashAt = process.argv.indexOf('--hash');
  if (hashAt >= 0) {
    const name = process.argv[hashAt + 1];
    if (!name || !normalise(name)) {
      console.error('usage: node tools/forbidden-mentions.mjs --hash <name>');
      process.exit(2);
    }
    const [len, hash] = entryFor(name);
    console.log(`  [${len}, '${hash}'],`);
    process.exit(0);
  }

  if (HELD.length === 0) {
    console.log('No names are held: nothing to check.');
    process.exit(0);
  }

  const root = execFileSync('git', ['rev-parse', '--show-toplevel'], { encoding: 'utf8' }).trim();
  const findings = scan(root);
  for (const f of findings) console.error(`${f.where}:${f.line}: names held entry ${f.entry}, which is not cleared for publication`);
  if (findings.length) {
    console.error(`\n${findings.length} finding(s). This repository is public, and a push publishes it permanently.`);
    process.exit(1);
  }
  console.log(`${HELD.length} held name(s): none found in the tree, its paths, its history or this branch.`);
}
