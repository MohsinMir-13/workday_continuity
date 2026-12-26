# Implementation notes

Milestone 2 turns the encrypted-storage and pairing foundation into the full app described in `IMPLEMENTATION_STATUS.md`: content model with CRDT merge, repository, sync over trusted sessions, passphrase/recovery/backup, capture and dictation, screens, and a TypeScript browser extension.

**Nothing is marked complete.** The Flutter source was written in an environment with no Flutter or Dart, so it has not been compiled, analyzed or tested. The TypeScript extension was compiled with `tsc --strict` and its 35 tests pass.

Design decisions worth knowing:
- Each field of an item is a last-writer-wins register stamped with a hybrid logical clock and a per-device edit counter. Merge compares counters first (did one side already see the other's edit?) and falls back to the clock for concurrent edits. Concurrent edits to title or body are also stored as a conflict so the user can choose.
- Item digests are hashes of the version vector, so two devices with equal digests hold identical state and sync can skip them.
- Trusted devices reconnect with a signed ephemeral-X25519 handshake checked against the key saved at pairing; the device must not be revoked. Workspace membership is re-checked on every sync request.
- The database key and identity seed never sit in the OS store unwrapped once a passphrase is set.
- The extension bridge is loopback-only, opt-in, desktop-only and authenticated with a paired token.
- Items are capped (100,000 characters of body, 20 MB per attachment) so a single item always fits one sync message.
