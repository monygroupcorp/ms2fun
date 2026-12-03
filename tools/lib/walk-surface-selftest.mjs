#!/usr/bin/env node
// Selftest for scanCallSites' owning-scope resolution: a setter named through a typed prop pairs
// with the abi its OWN component actually sends with, found by scope, not by which `abi:` happens
// to sit nearest in the file. Proven with two fixtures that differ only in which of two components
// comes first — moving a sibling component between them must not change the answer.
//
//   node tools/lib/walk-surface-selftest.mjs

import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { scanCallSites } from './walk-surface.mjs';

const GENERATED = `
export const fooAbi = [
  { type: 'function', name: 'setFoo', stateMutability: 'nonpayable', inputs: [], outputs: [] },
] as const
export const barAbi = [
  { type: 'function', name: 'setBar', stateMutability: 'nonpayable', inputs: [], outputs: [] },
] as const
`;

// AComponent pairs its write directly, the way most of the app does.
const A = `
function AComponent() {
  const tx = useTxAction()
  tx.send({ abi: fooAbi, functionName: 'setFoo' })
}
`;

// BComponent takes the function name as a typed prop and forwards it by shorthand — the shape
// `Erc404AdminPanel`'s `SetTimeRow` and `SetUriRow` use. The type carries no `abi:` of its own; the
// real pairing is this component's own `tx.send`.
const B = `
function BComponent({ functionName }: { functionName: 'setBar' }) {
  const tx = useTxAction()
  tx.send({ abi: barAbi, functionName })
}
`;

function fixture(order) {
  const root = mkdtempSync(join(tmpdir(), 'walk-surface-selftest-'));
  mkdirSync(join(root, 'app/src/generated'), { recursive: true });
  writeFileSync(join(root, 'app/src/generated/contracts.ts'), GENERATED);
  writeFileSync(join(root, 'app/src/Panel.tsx'), order === 'a-first' ? A + B : B + A);
  return root;
}

const claims = [];
const check = (ok, what) => {
  claims.push({ ok, what });
  if (!ok) console.log(`FAIL ${what}`);
};

for (const order of ['a-first', 'b-first']) {
  const root = fixture(order);
  try {
    const { sites, unresolved } = scanCallSites(root);
    const bar = sites.find((s) => s.fn === 'setBar');
    check(!!bar, `${order}: setBar resolves to a site at all`);
    check(
      bar?.abi === 'barAbi',
      `${order}: setBar resolves to barAbi, the abi its own component sends with (got ${bar?.abi ?? 'nothing'})`,
    );
    check(!unresolved.some((u) => u.fn === 'setBar'), `${order}: setBar is not left unresolved`);
    const foo = sites.find((s) => s.fn === 'setFoo');
    check(foo?.abi === 'fooAbi', `${order}: setFoo still resolves to fooAbi`);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

const failed = claims.filter((c) => !c.ok).length;
console.log(`${claims.length} claims about scope-resolved call sites · ${failed} failed`);
process.exit(failed ? 1 : 0);
