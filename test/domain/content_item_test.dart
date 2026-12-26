import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/domain/content_item.dart';
import 'package:workday_continuity/domain/hlc.dart';

ContentItem _base(HlcClock clock) => ContentItem.create(
  id: 'item-1',
  workspaceId: 'ws-1',
  stamp: clock.tick(),
  kind: ContentKind.task,
  title: 'Call supplier',
  body: 'Ask about delays',
  category: 'Work',
  tags: const ['supplier'],
  state: TaskState.pending,
);

ContentItem _copy(ContentItem item) => ContentItem.fromJson(item.toJson());

void main() {
  test('edits to different fields on two devices merge without conflict', () {
    final a = HlcClock('dev-a', nowMs: () => 1000);
    final b = HlcClock('dev-b', nowMs: () => 1000);
    final original = _base(a);
    final onA = original.edit({'state': 'done'}, stamp: a.tick());
    final onB = _copy(original).edit({'priority': 'high'}, stamp: b.tick());

    final atA = ContentItem.merge(onA, onB);
    final atB = ContentItem.merge(onB, onA);

    expect(atA.conflicts, isEmpty);
    expect(atA.item.state, TaskState.done);
    expect(atA.item.priority, Priority.high);
    expect(
      atA.item.digest,
      atB.item.digest,
      reason: 'both replicas must converge',
    );
  });

  test(
    'concurrent edits of the title converge and are reported as a conflict',
    () {
      final a = HlcClock('dev-a', nowMs: () => 1000);
      final b = HlcClock('dev-b', nowMs: () => 2000);
      final original = _base(a);
      final onA = original.edit({'title': 'Call Acme'}, stamp: a.tick());
      final onB = _copy(
        original,
      ).edit({'title': 'Call Globex'}, stamp: b.tick());

      final atA = ContentItem.merge(onA, onB);
      final atB = ContentItem.merge(onB, onA);

      expect(atA.item.title, atB.item.title);
      expect(atA.item.title, 'Call Globex'); // later HLC wins deterministically
      expect(atA.conflicts, hasLength(1));
      expect(atA.conflicts.single.field, 'title');
      expect(atA.conflicts.single.discardedValue, 'Call Acme');
      expect(atB.conflicts, hasLength(1));
      expect(atB.conflicts.single.discardedValue, 'Call Acme');
    },
  );

  test(
    'a later edit by a device that saw the earlier one is not a conflict',
    () {
      final a = HlcClock('dev-a', nowMs: () => 1000);
      final b = HlcClock('dev-b', nowMs: () => 1001);
      final original = _base(a);
      final onA = original.edit({'title': 'First'}, stamp: a.tick());
      // B receives A's edit, then edits.
      final received = ContentItem.merge(_copy(original), onA).item;
      b.observe(onA.register('title')!.stamp);
      final onB = received.edit({'title': 'Second'}, stamp: b.tick());

      final result = ContentItem.merge(onA, onB);
      expect(result.item.title, 'Second');
      expect(result.conflicts, isEmpty);
    },
  );

  test('merge is idempotent and commutative', () {
    final a = HlcClock('dev-a', nowMs: () => 1000);
    final b = HlcClock('dev-b', nowMs: () => 1000);
    final original = _base(a);
    final onA = original.edit({
      'body': 'x',
      'tags': ['a', 'b'],
    }, stamp: a.tick());
    final onB = _copy(original).edit({'category': 'Ideas'}, stamp: b.tick());

    final once = ContentItem.merge(onA, onB).item;
    final twice = ContentItem.merge(once, onB);
    expect(twice.changed, isFalse);
    expect(twice.item.digest, once.digest);
    expect(ContentItem.merge(onB, onA).item.digest, once.digest);
  });

  test('three replicas converge regardless of merge order', () {
    final clocks = [
      for (final d in ['a', 'b', 'c']) HlcClock('dev-$d', nowMs: () => 1000),
    ];
    final origin = _base(clocks[0]);
    final r = [
      origin.edit({'title': 'A'}, stamp: clocks[0].tick()),
      _copy(
        origin,
      ).edit({'title': 'B', 'priority': 'low'}, stamp: clocks[1].tick()),
      _copy(
        origin,
      ).edit({'title': 'C', 'state': 'done'}, stamp: clocks[2].tick()),
    ];
    String fold(List<int> order) {
      var acc = r[order[0]];
      for (final i in order.skip(1)) {
        acc = ContentItem.merge(acc, r[i]).item;
      }
      return '${acc.digest}|${acc.title}|${acc.priority.name}|${acc.state.name}';
    }

    final results = {
      fold([0, 1, 2]),
      fold([2, 1, 0]),
      fold([1, 0, 2]),
      fold([2, 0, 1]),
    };
    expect(results, hasLength(1));
  });

  test('JSON round trip preserves the digest', () {
    final item = _base(HlcClock('dev-a', nowMs: () => 1000));
    expect(_copy(item).digest, item.digest);
    expect(_copy(item).title, 'Call supplier');
  });

  test('fromJson rejects hostile input', () {
    final good = _base(HlcClock('dev-a', nowMs: () => 1000)).toJson();
    expect(() => ContentItem.fromJson('not a map'), throwsA(anything));
    final tooLong = Map<String, Object?>.from(good);
    final fields = Map<String, Object?>.from(good['f']! as Map);
    fields['body'] = {
      ...Map<String, Object?>.from(fields['body']! as Map),
      'v': 'x' * (kMaxBodyLength + 1),
    };
    tooLong['f'] = fields;
    expect(() => ContentItem.fromJson(tooLong), throwsA(anything));
    expect(
      () => ContentItem.fromJson({...good, 'id': '../../etc/passwd'}),
      throwsA(anything),
    );
  });

  test('tags and categories are normalised', () {
    final clock = HlcClock('dev-a', nowMs: () => 1000);
    final item = _base(clock).edit({
      'tags': ['  Urgent ', 'urgent', '#Supplier'],
      'category': ' /Work//Suppliers/ ',
    }, stamp: clock.tick());
    expect(item.tags, ['urgent', 'supplier']);
    expect(item.category, 'Work/Suppliers');
  });
}
