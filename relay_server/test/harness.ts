import { mkdtempSync, rmSync } from 'node:fs';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DeviceIdentity, RelayClient } from '../src/client.js';
import { createRelay, type Relay, type RelayConfig } from '../src/server.js';

export interface Harness {
  relay: Relay;
  base: string;
  newToken(): string;
  device(name?: string, options?: ConstructorParameters<typeof RelayClient>[2]): Promise<RelayClient>;
  close(): Promise<void>;
}

export async function boot(overrides: Partial<RelayConfig> = {}): Promise<Harness> {
  const dir = mkdtempSync(join(tmpdir(), 'wcr-'));
  const relay = createRelay({
    dbPath: join(dir, 'relay.db'),
    // Tests make many requests from one address; the limiter has its own tests.
    ipPerMinute: 10_000_000,
    devicePerMinute: 10_000_000,
    enrollPerHourPerIp: 10_000,
    ...overrides,
  });
  await new Promise<void>((resolve) => relay.server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${(relay.server.address() as AddressInfo).port}`;
  const newToken = (): string => relay.store.createEnrollToken('test', 3_600_000, Date.now());
  return {
    relay,
    base,
    newToken,
    async device(name = 'test device', options) {
      const client = new RelayClient(base, DeviceIdentity.random(), options);
      const res = await client.enroll(newToken(), name);
      if (res.status !== 200) throw new Error(`enroll failed: ${res.status} ${JSON.stringify(res.json)}`);
      return client;
    },
    async close() {
      await relay.close();
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

export const wsId = (n = 1): string => `ws_${n}_${'x'.repeat(20)}`;
