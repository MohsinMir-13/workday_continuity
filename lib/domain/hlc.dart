/// Hybrid logical clock timestamp. Totally ordered by (wall time, counter,
/// device id), so concurrent writes from different devices always have a
/// deterministic winner on every replica.
class Hlc implements Comparable<Hlc> {
  const Hlc(this.wallMs, this.counter, this.deviceId);

  final int wallMs;
  final int counter;
  final String deviceId;

  static final RegExp _pattern = RegExp(
    r'^([0-9a-f]{12})-([0-9a-f]{4})-([0-9A-Za-z_\-]{1,64})$',
  );

  factory Hlc.parse(String text) {
    final match = _pattern.firstMatch(text);
    if (match == null) throw FormatException('Invalid logical timestamp.');
    return Hlc(
      int.parse(match.group(1)!, radix: 16),
      int.parse(match.group(2)!, radix: 16),
      match.group(3)!,
    );
  }

  String encode() =>
      '${wallMs.toRadixString(16).padLeft(12, '0')}-'
      '${counter.toRadixString(16).padLeft(4, '0')}-$deviceId';

  @override
  int compareTo(Hlc other) {
    final wall = wallMs.compareTo(other.wallMs);
    if (wall != 0) return wall;
    final count = counter.compareTo(other.counter);
    if (count != 0) return count;
    return deviceId.compareTo(other.deviceId);
  }

  @override
  bool operator ==(Object other) =>
      other is Hlc &&
      other.wallMs == wallMs &&
      other.counter == counter &&
      other.deviceId == deviceId;

  @override
  int get hashCode => Object.hash(wallMs, counter, deviceId);

  @override
  String toString() => encode();
}

/// Issues monotonically increasing timestamps for one device and absorbs
/// timestamps received from peers. A peer cannot push this device's clock more
/// than [maxDriftMs] into the future.
class HlcClock {
  HlcClock(
    this.deviceId, {
    int Function()? nowMs,
    this.maxDriftMs = 24 * 60 * 60 * 1000,
  }) : _nowMs = nowMs ?? (() => DateTime.now().toUtc().millisecondsSinceEpoch) {
    _last = Hlc(0, 0, deviceId);
  }

  final String deviceId;
  final int maxDriftMs;
  final int Function() _nowMs;
  late Hlc _last;

  Hlc tick() {
    final now = _nowMs();
    if (now > _last.wallMs) {
      _last = Hlc(now, 0, deviceId);
    } else if (_last.counter >= 0xFFFF) {
      _last = Hlc(_last.wallMs + 1, 0, deviceId);
    } else {
      _last = Hlc(_last.wallMs, _last.counter + 1, deviceId);
    }
    return _last;
  }

  /// Throws [FormatException] if [remote] is implausibly far in the future.
  void observe(Hlc remote) {
    if (remote.wallMs > _nowMs() + maxDriftMs) {
      throw const FormatException('Remote timestamp is too far in the future.');
    }
    final isAhead =
        remote.wallMs > _last.wallMs ||
        (remote.wallMs == _last.wallMs && remote.counter >= _last.counter);
    if (isAhead) {
      _last = Hlc(
        remote.wallMs,
        remote.counter >= 0xFFFF ? 0xFFFF : remote.counter,
        deviceId,
      );
    }
  }
}
