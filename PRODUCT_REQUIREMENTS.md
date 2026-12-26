# Confirmed product requirements

## Appearance
- Support both light and dark themes.
- Include a System option that follows the operating system.
- Persist the selected theme locally.

## Users and workspaces
- Support multiple local profiles on one device.
- Support shared workspaces.
- Shared workspace membership is granted through a private QR-code or link invitation.
- No mandatory email, password, or cloud account.
- Each installation has a cryptographic device identity.
- Invitations must be short-lived, authenticated and explicitly approved.
- A shared workspace must encrypt content end-to-end for authorized member devices.

## Synchronization
- Manual only; no background or automatic synchronization.
- Any authorized device may initiate/host a sync session.
- Bluetooth LE and local Wi-Fi/hotspot transports.
- No internet or cloud dependency.
- Keep a durable local outbox while offline.
- Preserve conflicting edits for explicit user resolution.

## Important implementation boundary
Local profiles are separate data partitions on one installation. Shared workspaces are a separate feature that requires cryptographic membership and device-to-device transport. They must not be conflated: a profile's personal workspace is never shared, and a shared workspace belongs to no profile.
