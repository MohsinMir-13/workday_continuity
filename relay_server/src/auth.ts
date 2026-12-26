import { createPublicKey, verify, type KeyObject } from 'node:crypto';
import { sha256Hex } from './encoding.js';

export const PROTOCOL_TAG = 'WCR1';

/**
 * The exact byte string a device signs. It binds the method, the full request
 * target (path and query), a timestamp, a single-use nonce and the body, so a
 * captured request can be neither altered nor replayed.
 */
export function canonicalRequest(
  method: string,
  target: string,
  timeMs: string,
  nonce: string,
  body: Uint8Array,
): Buffer {
  return Buffer.from(`${PROTOCOL_TAG}\n${method}\n${target}\n${timeMs}\n${nonce}\n${sha256Hex(body)}`, 'utf8');
}

const SPKI_ED25519_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');

const keyCache = new Map<string, KeyObject>();
const KEY_CACHE_MAX = 512;

export function ed25519PublicKey(raw: Buffer): KeyObject {
  const cacheKey = raw.toString('hex');
  const cached = keyCache.get(cacheKey);
  if (cached) return cached;
  const key = createPublicKey({ key: Buffer.concat([SPKI_ED25519_PREFIX, raw]), format: 'der', type: 'spki' });
  if (keyCache.size >= KEY_CACHE_MAX) {
    const oldest = keyCache.keys().next().value;
    if (oldest !== undefined) keyCache.delete(oldest);
  }
  keyCache.set(cacheKey, key);
  return key;
}

export function verifyEd25519(publicKey: Buffer, message: Uint8Array, signature: Buffer): boolean {
  if (publicKey.length !== 32 || signature.length !== 64) return false;
  try {
    return verify(null, message, ed25519PublicKey(publicKey), signature);
  } catch {
    return false;
  }
}
