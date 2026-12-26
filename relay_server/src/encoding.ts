import { createHash } from 'node:crypto';

const B64U = /^[A-Za-z0-9_-]*$/;

/** Strict unpadded base64url: rejects anything Buffer.from would silently tolerate. */
export function b64uDecode(value: unknown, exactLength?: number, maxLength = 4_000_000): Buffer | undefined {
  if (typeof value !== 'string' || value.length > maxLength || !B64U.test(value)) return undefined;
  if (value.length % 4 === 1) return undefined;
  const bytes = Buffer.from(value, 'base64url');
  if (bytes.toString('base64url') !== value) return undefined; // non-canonical trailing bits
  if (exactLength !== undefined && bytes.length !== exactLength) return undefined;
  return bytes;
}

export const b64uEncode = (bytes: Uint8Array): string => Buffer.from(bytes).toString('base64url');

export const sha256 = (data: Uint8Array | string): Buffer => createHash('sha256').update(data).digest();
export const sha256Hex = (data: Uint8Array | string): string => sha256(data).toString('hex');

/** The app derives a device id as the first 32 hex characters of SHA-256(public key). */
export const deviceIdFor = (publicKey: Uint8Array): string => sha256Hex(publicKey).slice(0, 32);

export const ID_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;
export const KEY_PATTERN = /^[A-Za-z0-9_-]{16,64}$/;
export const DEVICE_PATTERN = /^[0-9a-f]{32}$/;
