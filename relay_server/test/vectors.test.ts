import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { WorkspaceKeys } from '../src/client.js';
import { buildVectors } from '../scripts/vectors.js';

test('committed vectors match the reference implementation', () => {
  const committed = JSON.parse(readFileSync(new URL('../../vectors/relay_v1.json', import.meta.url), 'utf8')) as unknown;
  assert.deepEqual(committed, buildVectors(), 'run `npm run vectors` and commit the result if the protocol changed on purpose');
});

test('vectors decrypt with an independent key import', () => {
  const v = buildVectors() as { workspace: any; envelopes: any[] };
  const keys = WorkspaceKeys.import(v.workspace.id, {
    indexKey: Buffer.from(v.workspace.indexKeyHex, 'hex').toString('base64url'),
    epochs: Object.fromEntries(Object.entries(v.workspace.epochKeysHex as Record<string, string>).map(([k, x]) => [k, Buffer.from(x, 'hex').toString('base64url')])),
  });
  for (const e of v.envelopes) {
    assert.equal(keys.open(Buffer.from(e.envelopeHex, 'hex'), v.workspace.itemKey).plaintext.toString(), e.plaintextUtf8);
  }
});
