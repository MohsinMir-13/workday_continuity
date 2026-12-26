enum TransportKind { bluetoothLe, localWifi, hotspot }

class PairedDevice {
  const PairedDevice({
    required this.id,
    required this.displayName,
    required this.publicKey,
    required this.addedAt,
    this.revokedAt,
  });
  final String id;
  final String displayName;
  final String publicKey;
  final DateTime addedAt;
  final DateTime? revokedAt;
  bool get trusted => revokedAt == null;

  /// Short, human-comparable fingerprint of the device identity.
  String get fingerprint => id.length >= 12
      ? id
            .substring(0, 12)
            .replaceAllMapped(RegExp(r'.{4}'), (m) => '${m[0]} ')
            .trim()
      : id;
}

class SyncSummary {
  const SyncSummary({
    required this.sent,
    required this.received,
    required this.conflicts,
    this.attachmentsSent = 0,
    this.attachmentsReceived = 0,
  });
  final int sent;
  final int received;
  final int conflicts;
  final int attachmentsSent;
  final int attachmentsReceived;

  SyncSummary operator +(SyncSummary other) => SyncSummary(
    sent: sent + other.sent,
    received: received + other.received,
    conflicts: conflicts + other.conflicts,
    attachmentsSent: attachmentsSent + other.attachmentsSent,
    attachmentsReceived: attachmentsReceived + other.attachmentsReceived,
  );

  static const empty = SyncSummary(sent: 0, received: 0, conflicts: 0);
}
