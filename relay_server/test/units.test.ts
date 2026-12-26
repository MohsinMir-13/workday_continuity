import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { randomBytes } from 'node:crypto';
import { canonicalRequest, verifyEd25519 } from '../src/auth.js';
import { DeviceIdentity } from '../src/client.js';
import { b64uDecode, b64uEncode, deviceIdFor } from '../src/encoding.js';
import { RateLimiter } from '../src/limits.js';

describe('base64url', () => {
  test('round trips and rejects anything non-canonical', () => {
    const data = randomBytes(33);
    assert.deepEqual(b64uDecode(b64uEncode(data)), data);
    for (const bad of ['a+b/', 'ab==', 'a b', 'a', 'AB\n', 123, null, {}]) assert.equal(b64uDecode(bad), undefined, String(bad));
    assert.equal(b64uDecode('AB'), undefined, 'non-canonical trailing bits');
    assert.equal(b64uDecode(b64uEncode(randomBytes(10)), 32), undefined);
    assert.equal(b64uDecode('A'.repeat(100), undefined, 10), undefined);
  });
});

describe('signatures', () => {
  test('verify only for the exact request', () => {
    const id = DeviceIdentity.random();
    const msg = canonicalRequest('POST', '/v1/x', '1000', 'nonce', Buffer.from('body'));
    const sig = id.sign(msg);
    assert.ok(verifyEd25519(id.publicKey, msg, sig));
    for (const other of [
      canonicalRequest('GET', '/v1/x', '1000', 'nonce', Buffer.from('body')),
      canonicalRequest('POST', '/v1/y', '1000', 'nonce', Buffer.from('body')),
      canonicalRequest('POST', '/v1/x', '1001', 'nonce', Buffer.from('body')),
      canonicalRequest('POST', '/v1/x', '1000', 'nonce2', Buffer.from('body')),
      canonicalRequest('POST', '/v1/x', '1000', 'nonce', Buffer.from('bodz')),
    ]) assert.equal(verifyEd25519(id.publicKey, other, sig), false);
    assert.equal(verifyEd25519(DeviceIdentity.random().publicKey, msg, sig), false);
  });
  test('malformed keys and signatures return false instead of throwing', () => {
    const msg = Buffer.from('x');
    assert.equal(verifyEd25519(Buffer.alloc(5), msg, Buffer.alloc(64)), false);
    assert.equal(verifyEd25519(Buffer.alloc(32), msg, Buffer.alloc(3)), false);
    assert.equal(verifyEd25519(Buffer.alloc(32, 0xff), msg, Buffer.alloc(64)), false);
  });
  test('device ids derive from the key', () => {
    const id = DeviceIdentity.random();
    assert.match(id.deviceId, /^[0-9a-f]{32}$/);
    assert.equal(deviceIdFor(id.publicKey), id.deviceId);
  });
});

describe('rate limiter', () => {
  test('allows a burst, then asks callers to wait, then refills', () => {
    const l = new RateLimiter(3, 1 / 1000);
    assert.equal(l.take('a', 0), 0); assert.equal(l.take('a', 0), 0); assert.equal(l.take('a', 0), 0);
    assert.ok(l.take('a', 0) > 0);
    assert.equal(l.take('b', 0), 0, 'keys are independent');
    assert.equal(l.take('a', 1500), 0);
  });
  test('memory is bounded under a flood of distinct keys', () => {
    const l = new RateLimiter(1, 0.001, 100);
    for (let i = 0; i < 10_000; i++) l.take(`k${i}`, i);
    assert.ok(l.size <= 100);
  });
});
