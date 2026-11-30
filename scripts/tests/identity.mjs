import assert from 'node:assert/strict';
import test from 'node:test';

globalThis.window = globalThis;
const calls = [];
const docs = {
  'did:plc:known': { did: 'did:plc:known', handle: 'writer.example' },
  'did:plc:unverified': { did: 'did:plc:unverified', handle: 'handle.invalid' },
  'did:plc:mismatch': { did: 'did:plc:other', handle: 'other.example' },
};
globalThis.fetch = async (url) => {
  calls.push(url);
  const did = new URL(url).searchParams.get('identifier');
  if (did === 'did:plc:down') throw new Error('network');
  const doc = docs[did];
  return { ok: Boolean(doc), json: async () => doc };
};
await import('../../site/identity.js');
const { resolveHandles } = globalThis.LeafletIdentity;

test('a did with no profile resolves to its verified handle', async () => {
  const handles = await resolveHandles(['did:plc:known', 'did:plc:known']);
  assert.deepEqual([...handles], [['did:plc:known', 'writer.example']]);
});

test('unverified, mismatched, missing and failed lookups yield no handle', async () => {
  const handles = await resolveHandles(['did:plc:unverified', 'did:plc:mismatch', 'did:plc:gone', 'did:plc:down', '']);
  assert.equal(handles.size, 0);
});

test('a resolved handle is not fetched twice', async () => {
  const before = calls.length;
  const handles = await resolveHandles(['did:plc:known']);
  assert.equal(handles.get('did:plc:known'), 'writer.example');
  assert.equal(calls.length, before);
});
