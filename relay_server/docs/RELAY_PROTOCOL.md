# WCR1 relay protocol

The relay is a store-and-forward mailbox. It never sees plaintext: item contents, titles, attachment names and sizes are inside AES-256-GCM envelopes sealed on the device. It sees device ids (hashes of public keys), workspace ids, opaque item keys, envelope sizes (padded to 1 KiB steps) and timing.

Reference implementation: `src/client.ts` (TypeScript). Dart port: `lib/relay/`. Interop vectors: `vectors/relay_v1.json`, checked by `test/vectors.test.ts` and `test/relay/relay_crypto_test.dart`.

## Requests

All routes are under `/v1`. Every request except `GET /v1/health` and `POST /v1/enroll` carries:

| Header | Value |
|---|---|
| `X-WC-Device` | device id, `deviceIdFor(publicKey)` |
| `X-WC-Time` | unix milliseconds, accepted within ±120 s |
| `X-WC-Nonce` | 16–64 chars base64url, single use inside the skew window |
| `X-WC-Sig` | base64url Ed25519 signature |

Signed string: `"WCR1\n" + METHOD + "\n" + target + "\n" + time + "\n" + nonce + "\n" + hex(sha256(body))`, where `target` is the path plus query exactly as sent. A replayed nonce, a stale timestamp or a bad signature gives 401.

## Routes

| Route | Purpose |
|---|---|
| `GET /health` | liveness |
| `POST /enroll` | body `{token, publicKey, name, proof}`. One-time token (only its hash is stored) plus proof of possession of the private key |
| `PUT /ws/{id}` | create a workspace; the creator becomes its only member |
| `GET /ws/{id}` | members, `min_epoch`, usage |
| `PUT /ws/{id}/members/{device}` / `DELETE` | any member may add or remove |
| `POST /ws/{id}/epoch` | raise `min_epoch` (monotonic) |
| `POST /ws/{id}/push` | upsert entries `{k, e, d}` by key; each gets a new sequence number |
| `GET /ws/{id}/pull?after=N&limit=M` | entries with `seq > N`, paged |
| `POST /ws/{id}/entries/delete` | body `{keys: [...]}`, 1–200 keys; removes those entries (unknown keys ignored), answers `{deleted}` |
| `PUT/GET /ws/{id}/blobs/{blobId}/{part}` | attachment parts, ≤ 1 MiB each, ≤ 32 parts |

Non-members of a workspace, and workspaces that do not exist, both get the same 403. Pushing below `min_epoch` gives 409 `epoch_stale`. Exceeding the workspace quota gives 413. Row overhead (128 bytes) is counted against the quota.

## Client-side crypto

- `itemKey = b64url(HMAC-SHA256(indexKey, "item|" + itemId))`: the relay cannot link a key to an item id without the index key.
- Item envelope: `0x01 | epoch u32be | nonce12 | AES-256-GCM(len u32be | data | zero padding to a 1 KiB multiple) | tag16`. AAD: `"WCR1-ENV|" + ws + "|" + epoch + "|" + itemKey`.
- Blob part: `0x02 | epoch u32be | nonce12 | ciphertext | tag16`. AAD: `"WCR1-BLOB|" + ws + "|" + blobId + "|" + epoch + "|" + part + "|" + total`. Part 0 is sealed JSON metadata; parts 1..n are data.
- Relocating an envelope to another key, workspace or part fails authentication.

## Membership and revocation

Epoch keys are distributed device to device over the trusted direct sync session (`wskeys` message), never through the relay. Revoking a device rotates to a new epoch key locally, then the next relay sync removes the member and raises `min_epoch`, so a removed device cannot read anything written after that point. It keeps what it already downloaded.

## Limits

Per-IP and per-device token buckets, 256 concurrent connections, bodies capped while streaming, header size 8 KiB, header timeout 10 s, request timeout 30 s, enrollment capped per IP per hour.

## Not provided

No forward secrecy for already-stored envelopes within an epoch; the relay operator can see traffic metadata and can delete or withhold data (not forge or read it). The protocol has not been independently reviewed.
