# Security notes and audit

**No one can promise that there are no security bugs.** This is what was checked, what was found, and what is still open. None of the Dart code has been compiled or run; the relay and extension have.

## Threat model

| Adversary | Intended protection |
|---|---|
| Someone with a copy of the database file or a backup | SQLCipher, random 256-bit key held in Keychain/Keystore; optional passphrase (Argon2id) |
| Network attacker on Wi-Fi/BLE | Signed pairing, encrypted session; manual sync only |
| Relay operator or whoever breaks into the relay | Sees metadata only; content is AES-256-GCM sealed on devices; cannot forge (authenticated, bound to workspace, key and epoch) but can delete or withhold |
| Malicious web page | Bridge rejects non-extension origins, checks Host, needs a token |
| Malicious file attachment | Preview caps, no HTML/SVG/script rendering, zip-bomb checks |
| Lost or stolen unlocked phone | Not protected; use the passphrase and auto-lock |
| Compromised OS, malware running as you | Not protected |

## Runaway loops and resource use

Every timer, listener and loop in Dart, TypeScript and the relay was reviewed.

| Place | Finding |
|---|---|
| App idle timer (10 s, only while a passphrase is set) | Cancelled on lock and dispose; cheap check |
| Settings pairing countdown (1 s) | Cancelled on dispose, on expiry and when the bridge is switched off (**fixed** the last case) |
| Direct sync manifest paging | A peer could answer "more" forever or repeat a cursor. **Fixed:** cursor must advance, at most 500 pages |
| Attachment download | Stops at declared size; zero-length chunk aborts |
| Relay sync | No timer, manual only. Pull ≤ 2000 pages, push batches ≤ 50 / 3 MiB, ≤ 200 blobs per run |
| BLE/TCP serve loops | Per-read 2-minute timeouts; one client; frame cap; closes on any error |
| Extension bridge (Dart) | **Fixed:** 15 s idle timeout, 10 s body read timeout, handler errors can no longer escape as unhandled exceptions |
| Extension queue flush | Stops when a batch makes no progress; items that are rejected move to a failed list instead of retrying forever; one alarm only (tested) |
| Extension dictation | Never auto-restarts; one session; transcript bounded |
| Relay server | One unref'd 60 s maintenance timer; header timeout 10 s, request timeout 30 s (**new test** with a stalled client); 256 connections; streaming body caps; token buckets with LRU eviction; systemd unit has restart limits and memory/task caps |

## Fixed during this milestone

- Relay: 500 on re-enrolling a revoked device or exceeding the device limit now return 409 / 429.
- Relay: row overhead counted against quota (tiny rows can no longer bypass it).
- Direct sync: unbounded manifest loop (above).
- Bridge: no idle or body timeouts; unhandled handler errors.

## Known limits (not fixed)

- **Biometric unlock is a convenience gate.** The secret it releases is stored in the OS keystore; it is not derived from your face or finger. Anyone able to read that keystore entry and bypass the OS prompt (rooted or jailbroken device, malware with the app's keychain access) can skip the biometric check. The passphrase remains the strong factor.
- The Dart bridge does not cap simultaneous connections and global pairing attempts are shared, so a local program can burn the five attempts of a pairing code (denial of service only; it cannot guess 10⁸ values in five tries). Loopback only, off by default.
- Bridge tokens are not rate-limited (256-bit random).
- Two devices that enable the relay independently pick the same key set deterministically, but entries pushed under the losing key stay on the relay as unreadable leftovers.
- A device keeps what it already received after it is revoked.
- The extension stores its bridge token unencrypted in `chrome.storage.local`.
- Dart cannot wipe secrets from memory.
- The relay re-sends a device's own pushed entries on its next pull (wasteful, harmless).
- PDF preview does not exist.
- The custom pairing, session, relay and bridge protocols have not been independently reviewed. Do not treat them as production-secure.

## Before relying on this

1. Run `flutter analyze` and `flutter test` and fix everything.
2. Run the physical-device checklists.
3. Have someone independent review `lib/security`, `lib/sync`, `lib/relay` and `relay_server/src`.
