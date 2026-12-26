import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/domain/hlc.dart';

void main() {
  test('encode and parse round trip and keep ordering', () {
    const a = Hlc(1700000000000, 3, 'dev-a');
    final parsed = Hlc.parse(a.encode());
    expect(parsed, a);
    expect(
      Hlc.parse(const Hlc(1700000000001, 0, 'dev-a').encode()).compareTo(a),
      greaterThan(0),
    );
    expect(const Hlc(5, 1, 'a').compareTo(const Hlc(5, 1, 'b')), lessThan(0));
  });

  test('parse rejects malformed stamps', () {
    expect(() => Hlc.parse('nonsense'), throwsFormatException);
    expect(() => Hlc.parse('000000000001-0000-'), throwsFormatException);
  });

  test(
    'tick is strictly increasing even when the wall clock stalls or goes back',
    () {
      var now = 1000;
      final clock = HlcClock('dev', nowMs: () => now);
      final a = clock.tick();
      final b = clock.tick();
      now = 500; // clock moved backwards
      final c = clock.tick();
      expect(b.compareTo(a), greaterThan(0));
      expect(c.compareTo(b), greaterThan(0));
    },
  );

  test('observe moves the clock past a remote stamp', () {
    final clock = HlcClock('dev', nowMs: () => 1000);
    clock.observe(const Hlc(5000, 7, 'other'));
    expect(clock.tick().compareTo(const Hlc(5000, 7, 'other')), greaterThan(0));
  });

  test('a peer cannot drag the clock far into the future', () {
    final clock = HlcClock('dev', nowMs: () => 1000);
    expect(
      () => clock.observe(const Hlc(1000 + 48 * 3600 * 1000, 0, 'evil')),
      throwsFormatException,
    );
  });
}
