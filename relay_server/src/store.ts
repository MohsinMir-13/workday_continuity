import { DatabaseSync, type StatementSync } from 'node:sqlite';
import { randomBytes } from 'node:crypto';
import { b64uEncode, sha256Hex } from './encoding.js';

export interface DeviceRow {
  id: string;
  publicKey: Buffer;
  name: string;
  createdAt: number;
  revokedAt: number | null;
}

export interface EntryRow {
  k: string;
  epoch: number;
  blob: Buffer;
  seq: number;
}

export interface Limits {
  workspaceQuotaBytes: number;
  maxWorkspacesPerDevice: number;
  maxMembersPerWorkspace: number;
  maxDevices: number;
}

export class StoreError extends Error {
  constructor(
    readonly code: 'forbidden' | 'not_found' | 'quota' | 'epoch_stale' | 'limit' | 'conflict' | 'bad_token',
    message?: string,
  ) {
    super(message ?? code);
  }
}

const SCHEMA_VERSION = 1;
/** Counted against the quota per stored row so tiny rows cannot bloat the database for free. */
const ROW_OVERHEAD = 128;

/**
 * SQLite persistence. Every statement is parameterised; every multi-step
 * change runs in one IMMEDIATE transaction so concurrent requests cannot
 * interleave between a check and its write.
 */
export class Store {
  readonly db: DatabaseSync;
  private readonly statements = new Map<string, StatementSync>();

  constructor(path: string, private readonly limits: Limits) {
    this.db = new DatabaseSync(path);
    this.db.exec('PRAGMA journal_mode = WAL');
    this.db.exec('PRAGMA synchronous = NORMAL');
    this.db.exec('PRAGMA foreign_keys = ON');
    this.db.exec('PRAGMA busy_timeout = 5000');
    this.migrate();
  }

  private migrate(): void {
    const version = (this.db.prepare('PRAGMA user_version').get() as { user_version: number }).user_version;
    if (version > SCHEMA_VERSION) throw new Error(`Database schema ${version} is newer than this server.`);
    if (version === SCHEMA_VERSION) return;
    this.db.exec(`
      CREATE TABLE devices (
        id TEXT PRIMARY KEY, public_key BLOB NOT NULL, name TEXT NOT NULL,
        created_at INTEGER NOT NULL, revoked_at INTEGER
      ) STRICT;
      CREATE TABLE enroll_tokens (
        hash TEXT PRIMARY KEY, label TEXT NOT NULL, created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL, used_at INTEGER, used_by TEXT
      ) STRICT;
      CREATE TABLE workspaces (
        id TEXT PRIMARY KEY, created_at INTEGER NOT NULL,
        min_epoch INTEGER NOT NULL DEFAULT 0, seq INTEGER NOT NULL DEFAULT 0, bytes INTEGER NOT NULL DEFAULT 0
      ) STRICT;
      CREATE TABLE members (
        ws TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
        device TEXT NOT NULL REFERENCES devices(id),
        added_at INTEGER NOT NULL, added_by TEXT NOT NULL,
        PRIMARY KEY (ws, device)
      ) STRICT;
      CREATE INDEX members_device ON members(device);
      CREATE TABLE entries (
        ws TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
        k TEXT NOT NULL, seq INTEGER NOT NULL, epoch INTEGER NOT NULL,
        blob BLOB NOT NULL, updated_by TEXT NOT NULL, updated_at INTEGER NOT NULL,
        PRIMARY KEY (ws, k)
      ) STRICT;
      CREATE INDEX entries_seq ON entries(ws, seq);
      CREATE TABLE blobs (
        ws TEXT NOT NULL REFERENCES workspaces(id) ON DELETE CASCADE,
        id TEXT NOT NULL, part INTEGER NOT NULL, data BLOB NOT NULL,
        PRIMARY KEY (ws, id, part)
      ) STRICT;
      CREATE TABLE nonces (
        device TEXT NOT NULL, nonce TEXT NOT NULL, expires_at INTEGER NOT NULL,
        PRIMARY KEY (device, nonce)
      ) STRICT;
      CREATE INDEX nonces_expiry ON nonces(expires_at);
      PRAGMA user_version = ${SCHEMA_VERSION};
    `);
  }

  private stmt(sql: string): StatementSync {
    let s = this.statements.get(sql);
    if (!s) {
      s = this.db.prepare(sql);
      this.statements.set(sql, s);
    }
    return s;
  }

  tx<T>(work: () => T): T {
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const result = work();
      this.db.exec('COMMIT');
      return result;
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }

  close(): void {
    this.statements.clear();
    this.db.close();
  }

  // --- replay protection -------------------------------------------------

  /** Records a nonce; returns false if it was already used (a replay). */
  useNonce(device: string, nonce: string, expiresAt: number): boolean {
    try {
      this.stmt('INSERT INTO nonces(device, nonce, expires_at) VALUES (?, ?, ?)').run(device, nonce, expiresAt);
      return true;
    } catch {
      return false;
    }
  }

  /** Removes a bounded batch of expired nonces. Returns how many were removed. */
  pruneNonces(now: number, batch = 1000): number {
    const result = this.stmt(
      'DELETE FROM nonces WHERE rowid IN (SELECT rowid FROM nonces WHERE expires_at < ? LIMIT ?)',
    ).run(now, batch);
    return Number(result.changes);
  }

  // --- devices and enrollment -------------------------------------------

  createEnrollToken(label: string, ttlMs: number, now: number): string {
    const token = b64uEncode(randomBytes(32));
    this.stmt('INSERT INTO enroll_tokens(hash, label, created_at, expires_at) VALUES (?, ?, ?, ?)').run(
      sha256Hex(token),
      label.slice(0, 80),
      now,
      now + ttlMs,
    );
    return token;
  }

  getDevice(id: string): DeviceRow | undefined {
    const row = this.stmt('SELECT id, public_key, name, created_at, revoked_at FROM devices WHERE id = ?').get(id) as
      | { id: string; public_key: Uint8Array; name: string; created_at: number; revoked_at: number | null }
      | undefined;
    if (!row) return undefined;
    return {
      id: row.id,
      publicKey: Buffer.from(row.public_key),
      name: row.name,
      createdAt: row.created_at,
      revokedAt: row.revoked_at,
    };
  }

  listDevices(): DeviceRow[] {
    const rows = this.stmt('SELECT id FROM devices ORDER BY created_at').all() as Array<{ id: string }>;
    return rows.map((r) => this.getDevice(r.id)!).filter(Boolean);
  }

  revokeDevice(id: string, now: number): boolean {
    return this.tx(() => {
      const changed = Number(
        this.stmt('UPDATE devices SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL').run(now, id).changes,
      );
      this.stmt('DELETE FROM members WHERE device = ?').run(id);
      return changed === 1;
    });
  }

  /**
   * Registers a device with a one-time token. Idempotent for the same key. The
   * token is consumed in the same transaction, so two racing requests cannot
   * both use it.
   */
  enroll(token: string, id: string, publicKey: Buffer, name: string, now: number): 'created' | 'exists' {
    return this.tx(() => {
      const existing = this.getDevice(id);
      if (existing) {
        if (!existing.publicKey.equals(publicKey) || existing.revokedAt !== null) throw new StoreError('conflict');
        return 'exists';
      }
      const deviceCount = (this.stmt('SELECT COUNT(*) AS n FROM devices').get() as { n: number }).n;
      if (deviceCount >= this.limits.maxDevices) throw new StoreError('limit');
      const used = this.stmt(
        'UPDATE enroll_tokens SET used_at = ?, used_by = ? WHERE hash = ? AND used_at IS NULL AND expires_at >= ?',
      ).run(now, id, sha256Hex(token), now);
      if (Number(used.changes) !== 1) throw new StoreError('bad_token');
      this.stmt('INSERT INTO devices(id, public_key, name, created_at) VALUES (?, ?, ?, ?)').run(
        id,
        publicKey,
        name.slice(0, 80),
        now,
      );
      return 'created';
    });
  }

  // --- workspaces and members -------------------------------------------

  isMember(ws: string, device: string): boolean {
    return this.stmt('SELECT 1 AS x FROM members WHERE ws = ? AND device = ?').get(ws, device) !== undefined;
  }

  createWorkspace(ws: string, device: string, now: number): 'created' | 'exists' {
    return this.tx(() => {
      const existing = this.stmt('SELECT id FROM workspaces WHERE id = ?').get(ws);
      if (existing) {
        if (!this.isMember(ws, device)) throw new StoreError('forbidden');
        return 'exists';
      }
      const owned = (this.stmt('SELECT COUNT(*) AS n FROM members WHERE device = ?').get(device) as { n: number }).n;
      if (owned >= this.limits.maxWorkspacesPerDevice) throw new StoreError('limit');
      this.stmt('INSERT INTO workspaces(id, created_at) VALUES (?, ?)').run(ws, now);
      this.stmt('INSERT INTO members(ws, device, added_at, added_by) VALUES (?, ?, ?, ?)').run(ws, device, now, device);
      return 'created';
    });
  }

  workspaceInfo(ws: string): { minEpoch: number; head: number; bytes: number; members: Array<{ id: string; name: string }> } {
    const row = this.stmt('SELECT min_epoch, seq, bytes FROM workspaces WHERE id = ?').get(ws) as
      | { min_epoch: number; seq: number; bytes: number }
      | undefined;
    if (!row) throw new StoreError('not_found');
    const members = this.stmt(
      'SELECT d.id AS id, d.name AS name FROM members m JOIN devices d ON d.id = m.device WHERE m.ws = ? ORDER BY m.added_at',
    ).all(ws) as Array<{ id: string; name: string }>;
    return { minEpoch: row.min_epoch, head: row.seq, bytes: row.bytes, members };
  }

  addMember(ws: string, target: string, by: string, now: number): void {
    this.tx(() => {
      const device = this.getDevice(target);
      if (!device || device.revokedAt !== null) throw new StoreError('not_found');
      if (this.isMember(ws, target)) return;
      const count = (this.stmt('SELECT COUNT(*) AS n FROM members WHERE ws = ?').get(ws) as { n: number }).n;
      if (count >= this.limits.maxMembersPerWorkspace) throw new StoreError('limit');
      this.stmt('INSERT INTO members(ws, device, added_at, added_by) VALUES (?, ?, ?, ?)').run(ws, target, now, by);
    });
  }

  /** Removes a member. If nobody is left the workspace and all its data are deleted. */
  removeMember(ws: string, target: string): void {
    this.tx(() => {
      this.stmt('DELETE FROM members WHERE ws = ? AND device = ?').run(ws, target);
      const left = (this.stmt('SELECT COUNT(*) AS n FROM members WHERE ws = ?').get(ws) as { n: number }).n;
      if (left === 0) this.stmt('DELETE FROM workspaces WHERE id = ?').run(ws);
    });
  }

  /** Raises the minimum accepted key epoch. Never lowers it. */
  raiseMinEpoch(ws: string, epoch: number): number {
    return this.tx(() => {
      this.stmt('UPDATE workspaces SET min_epoch = MAX(min_epoch, ?) WHERE id = ?').run(epoch, ws);
      return (this.stmt('SELECT min_epoch FROM workspaces WHERE id = ?').get(ws) as { min_epoch: number }).min_epoch;
    });
  }

  // --- mailbox -----------------------------------------------------------

  push(
    ws: string,
    device: string,
    entries: Array<{ k: string; epoch: number; blob: Buffer }>,
    now: number,
  ): { seqs: number[]; head: number } {
    return this.tx(() => {
      const w = this.stmt('SELECT min_epoch, seq, bytes FROM workspaces WHERE id = ?').get(ws) as
        | { min_epoch: number; seq: number; bytes: number }
        | undefined;
      if (!w) throw new StoreError('not_found');
      let seq = w.seq;
      let bytes = w.bytes;
      const seqs: number[] = [];
      for (const entry of entries) {
        if (entry.epoch < w.min_epoch) throw new StoreError('epoch_stale');
        const previous = this.stmt('SELECT length(blob) AS n FROM entries WHERE ws = ? AND k = ?').get(ws, entry.k) as
          | { n: number }
          | undefined;
        bytes += entry.blob.length + ROW_OVERHEAD - (previous ? previous.n + ROW_OVERHEAD : 0);
        if (bytes > this.limits.workspaceQuotaBytes) throw new StoreError('quota');
        seq += 1;
        this.stmt(
          `INSERT INTO entries(ws, k, seq, epoch, blob, updated_by, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)
           ON CONFLICT(ws, k) DO UPDATE SET seq = excluded.seq, epoch = excluded.epoch, blob = excluded.blob,
             updated_by = excluded.updated_by, updated_at = excluded.updated_at`,
        ).run(ws, entry.k, seq, entry.epoch, entry.blob, device, now);
        seqs.push(seq);
      }
      this.stmt('UPDATE workspaces SET seq = ?, bytes = ? WHERE id = ?').run(seq, bytes, ws);
      return { seqs, head: seq };
    });
  }

  pull(ws: string, after: number, limit: number, maxBytes: number): { entries: EntryRow[]; head: number; more: boolean } {
    const head = (this.stmt('SELECT seq FROM workspaces WHERE id = ?').get(ws) as { seq: number } | undefined)?.seq;
    if (head === undefined) throw new StoreError('not_found');
    const rows = this.stmt('SELECT k, epoch, blob, seq FROM entries WHERE ws = ? AND seq > ? ORDER BY seq LIMIT ?').all(
      ws,
      after,
      limit + 1,
    ) as Array<{ k: string; epoch: number; blob: Uint8Array; seq: number }>;
    const entries: EntryRow[] = [];
    let size = 0;
    let more = false;
    for (const row of rows) {
      if (entries.length >= limit || (entries.length > 0 && size + row.blob.length > maxBytes)) {
        more = true;
        break;
      }
      size += row.blob.length;
      entries.push({ k: row.k, epoch: row.epoch, blob: Buffer.from(row.blob), seq: row.seq });
    }
    return { entries, head, more };
  }

  // --- attachment blobs --------------------------------------------------

  putBlobPart(ws: string, id: string, part: number, data: Buffer): void {
    this.tx(() => {
      const w = this.stmt('SELECT bytes FROM workspaces WHERE id = ?').get(ws) as { bytes: number } | undefined;
      if (!w) throw new StoreError('not_found');
      const previous = this.stmt('SELECT length(data) AS n FROM blobs WHERE ws = ? AND id = ? AND part = ?').get(
        ws,
        id,
        part,
      ) as { n: number } | undefined;
      const bytes = w.bytes + data.length + ROW_OVERHEAD - (previous ? previous.n + ROW_OVERHEAD : 0);
      if (bytes > this.limits.workspaceQuotaBytes) throw new StoreError('quota');
      this.stmt('INSERT OR REPLACE INTO blobs(ws, id, part, data) VALUES (?, ?, ?, ?)').run(ws, id, part, data);
      this.stmt('UPDATE workspaces SET bytes = ? WHERE id = ?').run(bytes, ws);
    });
  }

  getBlobPart(ws: string, id: string, part: number): Buffer | undefined {
    const row = this.stmt('SELECT data FROM blobs WHERE ws = ? AND id = ? AND part = ?').get(ws, id, part) as
      | { data: Uint8Array }
      | undefined;
    return row ? Buffer.from(row.data) : undefined;
  }

  blobInfo(ws: string, id: string): { parts: number; bytes: number } {
    const row = this.stmt('SELECT COUNT(*) AS parts, COALESCE(SUM(length(data)), 0) AS bytes FROM blobs WHERE ws = ? AND id = ?').get(
      ws,
      id,
    ) as { parts: number; bytes: number };
    return row;
  }

  /**
   * Removes entries by key, for example ones written under an index key the
   * members no longer use. Unknown keys are ignored. Returns how many went.
   */
  deleteEntries(ws: string, keys: string[]): number {
    return this.tx(() => {
      if (!this.stmt('SELECT 1 AS x FROM workspaces WHERE id = ?').get(ws)) throw new StoreError('not_found');
      let deleted = 0;
      let freed = 0;
      for (const k of keys) {
        const row = this.stmt('SELECT length(blob) AS n FROM entries WHERE ws = ? AND k = ?').get(ws, k) as
          | { n: number }
          | undefined;
        if (!row) continue;
        this.stmt('DELETE FROM entries WHERE ws = ? AND k = ?').run(ws, k);
        freed += row.n + ROW_OVERHEAD;
        deleted++;
      }
      if (freed > 0) this.stmt('UPDATE workspaces SET bytes = MAX(0, bytes - ?) WHERE id = ?').run(freed, ws);
      return deleted;
    });
  }

  deleteBlob(ws: string, id: string): void {
    this.tx(() => {
      const stats = this.stmt('SELECT COALESCE(SUM(length(data)), 0) AS n, COUNT(*) AS c FROM blobs WHERE ws = ? AND id = ?').get(
        ws,
        id,
      ) as { n: number; c: number };
      const freed = stats.n + stats.c * ROW_OVERHEAD;
      this.stmt('DELETE FROM blobs WHERE ws = ? AND id = ?').run(ws, id);
      this.stmt('UPDATE workspaces SET bytes = MAX(0, bytes - ?) WHERE id = ?').run(freed, ws);
    });
  }
}
