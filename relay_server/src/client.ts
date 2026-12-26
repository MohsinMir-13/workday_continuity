// Reference client for the relay protocol. It is the executable specification
// the Dart client is checked against (see vectors/relay_v1.json), and it is
// what the end-to-end tests use. It never sends keys or plaintext to the server.
import { createCipheriv, createDecipheriv, createHmac, createPrivateKey, createPublicKey, randomBytes, sign, type KeyObject } from 'node:crypto';
import { canonicalRequest } from './auth.js';
import { b64uDecode, b64uEncode, deviceIdFor } from './encoding.js';

const PKCS8_ED25519_PREFIX = Buffer.from('302e020100300506032b657004220420', 'hex');
export const PAD_BLOCK = 1024;
export const BLOB_PLAIN_PART = 1024 * 1024;

export class DeviceIdentity {
  readonly publicKey: Buffer;
  readonly deviceId: string;
  private readonly privateKey: KeyObject;

  constructor(seed: Buffer) {
    if (seed.length !== 32) throw new Error('Ed25519 seed must be 32 bytes');
    this.privateKey = createPrivateKey({ key: Buffer.concat([PKCS8_ED25519_PREFIX, seed]), format: 'der', type: 'pkcs8' });
    this.publicKey = publicKeyFromSeed(this.privateKey);
    this.deviceId = deviceIdFor(this.publicKey);
  }

  sign(message: Uint8Array): Buffer {
    return sign(null, message, this.privateKey);
  }

  static random(): DeviceIdentity {
    return new DeviceIdentity(randomBytes(32));
  }
}

function publicKeyFromSeed(privateKey: KeyObject): Buffer {
  const spki = createPublicKey(privateKey).export({ format: 'der', type: 'spki' });
  return Buffer.from(spki.subarray(spki.length - 32));
}

export interface Response {
  status: number;
  json?: Record<string, unknown>;
  bytes?: Buffer;
}

export type Fetcher = (url: string, init: { method: string; headers: Record<string, string>; body?: Buffer }) => Promise<{
  status: number;
  headers: { get(name: string): string | null };
  arrayBuffer(): Promise<ArrayBuffer>;
}>;

export class RelayClient {
  constructor(
    readonly baseUrl: string,
    readonly identity: DeviceIdentity,
    private readonly options: { fetch?: Fetcher; now?: () => number; nonce?: () => Buffer } = {},
  ) {}

  /** Signs and sends one request. [target] is the exact path and query. */
  async request(method: string, target: string, body?: Buffer | Record<string, unknown>, deviceIdOverride?: string): Promise<Response> {
    const payload = body === undefined ? Buffer.alloc(0) : Buffer.isBuffer(body) ? body : Buffer.from(JSON.stringify(body));
    const time = String((this.options.now ?? Date.now)());
    const nonce = b64uEncode((this.options.nonce ?? (() => randomBytes(16)))());
    const signature = this.identity.sign(canonicalRequest(method, target, time, nonce, payload));
    const headers: Record<string, string> = {
      'X-WC-Device': deviceIdOverride ?? this.identity.deviceId,
      'X-WC-Time': time,
      'X-WC-Nonce': nonce,
      'X-WC-Sig': b64uEncode(signature),
    };
    if (payload.length > 0) headers['Content-Type'] = Buffer.isBuffer(body) ? 'application/octet-stream' : 'application/json';
    const doFetch: Fetcher = this.options.fetch ?? ((url, init) => fetch(url, { ...init, body: init.body ? new Uint8Array(init.body) : undefined }) as never);
    const res = await doFetch(this.baseUrl + target, { method, headers, body: payload.length > 0 ? payload : undefined });
    const bytes = Buffer.from(await res.arrayBuffer());
    const type = res.headers.get('content-type') ?? '';
    if (type.startsWith('application/json')) return { status: res.status, json: JSON.parse(bytes.toString('utf8')) as Record<string, unknown> };
    return { status: res.status, bytes };
  }

  enroll(token: string, name: string): Promise<Response> {
    return this.request('POST', '/v1/enroll', {
      token,
      deviceId: this.identity.deviceId,
      publicKey: b64uEncode(this.identity.publicKey),
      name,
    });
  }
  createWorkspace(ws: string) { return this.request('PUT', `/v1/ws/${ws}`, {}); }
  info(ws: string) { return this.request('GET', `/v1/ws/${ws}`); }
  addMember(ws: string, device: string) { return this.request('PUT', `/v1/ws/${ws}/members/${device}`, {}); }
  removeMember(ws: string, device: string) { return this.request('DELETE', `/v1/ws/${ws}/members/${device}`); }
  raiseEpoch(ws: string, epoch: number) { return this.request('POST', `/v1/ws/${ws}/epoch`, { epoch }); }
  push(ws: string, entries: Array<{ k: string; e: number; b: Buffer }>) {
    return this.request('POST', `/v1/ws/${ws}/push`, { entries: entries.map((x) => ({ k: x.k, e: x.e, b: b64uEncode(x.b) })) });
  }
  pull(ws: string, after: number, limit = 100) { return this.request('GET', `/v1/ws/${ws}/pull?after=${after}&limit=${limit}`); }
  putBlobPart(ws: string, id: string, part: number, data: Buffer) { return this.request('PUT', `/v1/ws/${ws}/blobs/${id}/${part}`, data); }
  getBlobPart(ws: string, id: string, part: number) { return this.request('GET', `/v1/ws/${ws}/blobs/${id}/${part}`); }
  blobInfo(ws: string, id: string) { return this.request('GET', `/v1/ws/${ws}/blobs/${id}`); }
  deleteEntries(ws: string, keys: string[]) { return this.request('POST', `/v1/ws/${ws}/entries/delete`, { keys }); }
}

/** The secret a workspace's members share. It never leaves member devices. */
export class WorkspaceKeys {
  constructor(
    readonly workspaceId: string,
    /** Constant pseudonymisation key for item and attachment ids. */
    readonly indexKey: Buffer,
    readonly epochs: Map<number, Buffer>,
  ) {}

  static generate(workspaceId: string): WorkspaceKeys {
    return new WorkspaceKeys(workspaceId, randomBytes(32), new Map([[0, randomBytes(32)]]));
  }

  get currentEpoch(): number {
    return Math.max(...this.epochs.keys());
  }

  /** Adds a fresh key and returns its epoch. Old keys stay so old data stays readable. */
  rotate(): number {
    const next = this.currentEpoch + 1;
    this.epochs.set(next, randomBytes(32));
    return next;
  }

  private tag(label: string, id: string): string {
    return b64uEncode(createHmac('sha256', this.indexKey).update(`${label}|${id}`).digest());
  }
  itemKey(itemId: string): string { return this.tag('item', itemId); }
  blobId(attachmentId: string): string { return this.tag('att', attachmentId); }

  private key(epoch: number): Buffer {
    const k = this.epochs.get(epoch);
    if (!k) throw new Error(`No key for epoch ${epoch}`);
    return k;
  }

  /** v1 | epoch u32be | nonce(12) | AES-256-GCM(len u32be | data | zero padding to 1 KiB) | tag */
  seal(epoch: number, itemKey: string, plaintext: Buffer, nonce: Buffer = randomBytes(12)): Buffer {
    const padded = Buffer.alloc(Math.ceil((4 + plaintext.length) / PAD_BLOCK) * PAD_BLOCK);
    padded.writeUInt32BE(plaintext.length, 0);
    plaintext.copy(padded, 4);
    const header = Buffer.alloc(5);
    header[0] = 1;
    header.writeUInt32BE(epoch, 1);
    const cipher = createCipheriv('aes-256-gcm', this.key(epoch), nonce);
    cipher.setAAD(Buffer.from(`WCR1-ENV|${this.workspaceId}|${epoch}|${itemKey}`));
    const ct = Buffer.concat([cipher.update(padded), cipher.final()]);
    return Buffer.concat([header, nonce, ct, cipher.getAuthTag()]);
  }

  open(blob: Buffer, itemKey: string): { epoch: number; plaintext: Buffer } {
    if (blob.length < 5 + 12 + 16 || blob[0] !== 1) throw new Error('bad envelope');
    const epoch = blob.readUInt32BE(1);
    const decipher = createDecipheriv('aes-256-gcm', this.key(epoch), blob.subarray(5, 17));
    decipher.setAAD(Buffer.from(`WCR1-ENV|${this.workspaceId}|${epoch}|${itemKey}`));
    decipher.setAuthTag(blob.subarray(blob.length - 16));
    const padded = Buffer.concat([decipher.update(blob.subarray(17, blob.length - 16)), decipher.final()]);
    const length = padded.readUInt32BE(0);
    if (length > padded.length - 4) throw new Error('bad padding');
    return { epoch, plaintext: padded.subarray(4, 4 + length) };
  }

  /** v2 | epoch u32be | nonce(12) | AES-256-GCM(part) | tag, bound to its position in the attachment. */
  sealBlobPart(epoch: number, blobId: string, part: number, total: number, data: Buffer, nonce: Buffer = randomBytes(12)): Buffer {
    const header = Buffer.alloc(5);
    header[0] = 2;
    header.writeUInt32BE(epoch, 1);
    const cipher = createCipheriv('aes-256-gcm', this.key(epoch), nonce);
    cipher.setAAD(Buffer.from(`WCR1-BLOB|${this.workspaceId}|${blobId}|${epoch}|${part}|${total}`));
    const ct = Buffer.concat([cipher.update(data), cipher.final()]);
    return Buffer.concat([header, nonce, ct, cipher.getAuthTag()]);
  }

  openBlobPart(blob: Buffer, blobId: string, part: number, total: number): Buffer {
    if (blob.length < 5 + 12 + 16 || blob[0] !== 2) throw new Error('bad blob part');
    const epoch = blob.readUInt32BE(1);
    const decipher = createDecipheriv('aes-256-gcm', this.key(epoch), blob.subarray(5, 17));
    decipher.setAAD(Buffer.from(`WCR1-BLOB|${this.workspaceId}|${blobId}|${epoch}|${part}|${total}`));
    decipher.setAuthTag(blob.subarray(blob.length - 16));
    return Buffer.concat([decipher.update(blob.subarray(17, blob.length - 16)), decipher.final()]);
  }

  /** Serialised form handed to another member over an already-trusted channel. */
  export(): { indexKey: string; epochs: Record<string, string> } {
    const epochs: Record<string, string> = {};
    for (const [n, k] of this.epochs) epochs[String(n)] = b64uEncode(k);
    return { indexKey: b64uEncode(this.indexKey), epochs };
  }

  static import(workspaceId: string, data: { indexKey: string; epochs: Record<string, string> }): WorkspaceKeys {
    const ik = b64uDecode(data.indexKey, 32);
    if (!ik) throw new Error('bad index key');
    const epochs = new Map<number, Buffer>();
    for (const [n, v] of Object.entries(data.epochs)) {
      const key = b64uDecode(v, 32);
      if (!key || !/^\d{1,9}$/.test(n)) throw new Error('bad epoch key');
      epochs.set(Number(n), key);
    }
    if (epochs.size === 0) throw new Error('no epochs');
    return new WorkspaceKeys(workspaceId, ik, epochs);
  }
}
