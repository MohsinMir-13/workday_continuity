#!/usr/bin/env node
import { readFileSync } from 'node:fs';
import { parseArgs } from 'node:util';
import { DEFAULT_CONFIG, createRelay } from './server.js';
import { Store } from './store.js';

const USAGE = `wc-relay: zero-knowledge relay for Workday Continuity

  wc-relay serve [--host 127.0.0.1] [--port 8787] [--db relay.db] [--tls-cert f --tls-key f] [--trust-proxy]
  wc-relay token create [--db relay.db] [--hours 24] [--label name]
  wc-relay device list|revoke <id> [--db relay.db]

Run it behind a TLS reverse proxy, or give it --tls-cert/--tls-key.
`;

function openStore(db: string): Store {
  return new Store(db, { ...DEFAULT_CONFIG, workspaceQuotaBytes: DEFAULT_CONFIG.workspaceQuotaBytes });
}

async function main(): Promise<void> {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      host: { type: 'string', default: '127.0.0.1' },
      port: { type: 'string', default: '8787' },
      db: { type: 'string', default: 'relay.db' },
      'tls-cert': { type: 'string' },
      'tls-key': { type: 'string' },
      'trust-proxy': { type: 'boolean', default: false },
      hours: { type: 'string', default: '24' },
      label: { type: 'string', default: 'device' },
    },
  });
  const [command, sub, arg] = positionals;

  if (command === 'serve') {
    const port = Number(values.port);
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Invalid --port');
    const cert = values['tls-cert'];
    const key = values['tls-key'];
    if (Boolean(cert) !== Boolean(key)) throw new Error('--tls-cert and --tls-key go together');
    const relay = createRelay({
      dbPath: values.db!,
      trustProxy: values['trust-proxy'],
      tls: cert && key ? { cert: readFileSync(cert, 'utf8'), key: readFileSync(key, 'utf8') } : undefined,
      log: (line) => process.stderr.write(`${new Date().toISOString()} ${line}\n`),
    });
    relay.server.listen(port, values.host, () => {
      process.stderr.write(`wc-relay listening on ${values.host}:${port} (${cert ? 'https' : 'http, use a TLS proxy'})\n`);
    });
    const stop = (): void => {
      void relay.close().then(() => process.exit(0));
      setTimeout(() => process.exit(1), 5000).unref();
    };
    process.on('SIGINT', stop);
    process.on('SIGTERM', stop);
    return;
  }

  if (command === 'token' && sub === 'create') {
    const hours = Number(values.hours);
    if (!Number.isFinite(hours) || hours <= 0 || hours > 24 * 30) throw new Error('Invalid --hours');
    const store = openStore(values.db!);
    const token = store.createEnrollToken(values.label!, hours * 3_600_000, Date.now());
    store.close();
    process.stdout.write(`${token}\n`);
    process.stderr.write(`Single-use enrollment token, valid for ${hours} h. Enter it in the app (Settings → Relay).\n`);
    return;
  }

  if (command === 'device' && sub === 'list') {
    const store = openStore(values.db!);
    for (const d of store.listDevices()) {
      process.stdout.write(`${d.id}  ${d.revokedAt ? 'REVOKED' : 'active '}  ${d.name}\n`);
    }
    store.close();
    return;
  }
  if (command === 'device' && sub === 'revoke' && arg) {
    const store = openStore(values.db!);
    const ok = store.revokeDevice(arg, Date.now());
    store.close();
    process.stdout.write(ok ? 'revoked\n' : 'no such active device\n');
    return;
  }
  process.stderr.write(USAGE);
  process.exitCode = 2;
}

main().catch((error: unknown) => {
  process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
  process.exitCode = 1;
});
