import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/capture/capture_parser.dart';
import 'package:workday_continuity/domain/content_item.dart';

void main() {
  // A Wednesday, so "tomorrow" and weekday arithmetic are unambiguous.
  final now = DateTime(2026, 12, 16, 9, 0);
  const projects = [
    ProjectRef('proj-construction', 'Construction project'),
    ProjectRef('proj-website', 'Website'),
  ];

  test(
    'the example from the product brief becomes a dated task in the project',
    () {
      final s = CaptureParser.parse(
        'Tomorrow, call the supplier about the delayed materials and add it to the construction project',
        now: now,
        projects: projects,
      );
      expect(s.kind, ContentKind.task);
      expect(s.projectId, 'proj-construction');
      expect(s.title, 'Call the supplier about the delayed materials');
      expect(s.dueAt, isNotNull);
      expect(
        DateTime(s.dueAt!.year, s.dueAt!.month, s.dueAt!.day),
        DateTime(2026, 12, 17),
      );
      expect(s.category, 'Work');
    },
  );

  test('a project that does not exist yet is reported, not guessed', () {
    final s = CaptureParser.parse(
      'Call the architect and add it to the harbour project',
      now: now,
      projects: projects,
    );
    expect(s.projectId, isNull);
    expect(s.unmatchedProject, 'harbour');
  });

  test('groceries are split into separate entries', () {
    final s = CaptureParser.parse('buy milk, eggs and bread', now: now);
    expect(s.kind, ContentKind.grocery);
    expect(s.groceryItems, ['Milk', 'Eggs', 'Bread']);
    expect(s.category, 'Groceries');
  });

  test('a bare link becomes a bookmark with the url kept', () {
    final s = CaptureParser.parse(
      'https://example.com/article #reading',
      now: now,
    );
    expect(s.kind, ContentKind.bookmark);
    expect(s.url, 'https://example.com/article');
    expect(s.tags, ['reading']);
  });

  test('explicit prefixes win over guessing', () {
    expect(
      CaptureParser.parse(
        'idea: a faster way to log site visits',
        now: now,
      ).kind,
      ContentKind.idea,
    );
    expect(
      CaptureParser.parse('note: supplier prefers email', now: now).kind,
      ContentKind.note,
    );
    expect(
      CaptureParser.parse('remind me to renew the insurance', now: now).kind,
      ContentKind.reminder,
    );
  });

  test('priority words are recognised', () {
    expect(
      CaptureParser.parse('Send the invoice asap', now: now).priority,
      Priority.urgent,
    );
    expect(
      CaptureParser.parse(
        'Review the contract, high priority',
        now: now,
      ).priority,
      Priority.high,
    );
    expect(
      CaptureParser.parse('Water the plants', now: now).priority,
      Priority.normal,
    );
  });

  test('plain text that is not an action stays a note', () {
    final s = CaptureParser.parse(
      'The supplier mentioned a new price list',
      now: now,
    );
    expect(s.kind, ContentKind.note);
    expect(s.dueAt, isNull);
  });

  test('empty and whitespace input is safe', () {
    expect(CaptureParser.parse('   ', now: now).title, '');
    expect(CaptureParser.parse('', now: now).kind, ContentKind.note);
  });

  test('a time of day is picked up', () {
    final s = CaptureParser.parse('Call Sam tomorrow at 3pm', now: now);
    expect(s.dueAt, isNotNull);
    expect(s.dueAt!.hour, 15);
    expect(s.dueAt!.day, 17);
  });
}
