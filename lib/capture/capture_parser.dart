import '../domain/content_item.dart';

class ProjectRef {
  const ProjectRef(this.id, this.title);
  final String id;
  final String title;
}

/// What the quick-capture box understood from free text or dictation. Every
/// field is only a suggestion that the user can change before saving.
class CaptureSuggestion {
  const CaptureSuggestion({
    required this.kind,
    required this.title,
    required this.category,
    this.dueAt,
    this.projectId,
    this.unmatchedProject,
    this.tags = const [],
    this.priority = Priority.normal,
    this.groceryItems = const [],
    this.url,
  });

  final ContentKind kind;
  final String title;
  final String category;
  final DateTime? dueAt;
  final String? projectId;

  /// A project the text mentioned that does not exist yet.
  final String? unmatchedProject;
  final List<String> tags;
  final Priority priority;

  /// For [ContentKind.grocery], the individual list entries.
  final List<String> groceryItems;
  final String? url;
}

/// Small deterministic parser (no network, no model) for English phrases such
/// as "Tomorrow, call the supplier about the delayed materials and add it to
/// the construction project."
class CaptureParser {
  static const _weekdays = {
    'monday': DateTime.monday,
    'tuesday': DateTime.tuesday,
    'wednesday': DateTime.wednesday,
    'thursday': DateTime.thursday,
    'friday': DateTime.friday,
    'saturday': DateTime.saturday,
    'sunday': DateTime.sunday,
  };
  static const _months = {
    'jan': 1,
    'feb': 2,
    'mar': 3,
    'apr': 4,
    'may': 5,
    'jun': 6,
    'jul': 7,
    'aug': 8,
    'sep': 9,
    'oct': 10,
    'nov': 11,
    'dec': 12,
  };
  static const _taskVerbs = {
    'call',
    'email',
    'send',
    'finish',
    'review',
    'schedule',
    'write',
    'pay',
    'book',
    'fix',
    'check',
    'prepare',
    'update',
    'submit',
    'order',
    'follow',
    'contact',
    'draft',
    'plan',
    'organize',
    'complete',
    'ask',
    'buy',
    'reply',
    'renew',
    'cancel',
    'confirm',
    'print',
    'sign',
    'file',
    'arrange',
  };

  static String defaultCategoryFor(ContentKind kind) => switch (kind) {
    ContentKind.grocery => 'Groceries',
    ContentKind.idea => 'Ideas',
    ContentKind.bookmark => 'Knowledge/Bookmarks',
    ContentKind.note || ContentKind.voiceNote => 'Knowledge/Notes',
    ContentKind.document => 'Knowledge',
    ContentKind.reminder => 'Personal/Reminders',
    ContentKind.project => 'Work/Projects',
    ContentKind.task || ContentKind.dailyLog => 'Work',
  };

  static CaptureSuggestion parse(
    String input, {
    DateTime? now,
    List<ProjectRef> projects = const [],
  }) {
    final current = now ?? DateTime.now();
    var text = input.trim().replaceAll(RegExp(r'[ \t]+'), ' ');
    if (text.isEmpty) {
      return CaptureSuggestion(
        kind: ContentKind.note,
        title: '',
        category: defaultCategoryFor(ContentKind.note),
      );
    }

    // Tags: #word
    final tags = <String>[];
    text = text.replaceAllMapped(RegExp(r'(?:^|\s)#([A-Za-z0-9][\w\-]*)'), (m) {
      tags.add(m.group(1)!);
      return ' ';
    });

    // URL
    String? url;
    final urlMatch = RegExp(
      r'https?://[^\s<>"]+',
      caseSensitive: false,
    ).firstMatch(text);
    if (urlMatch != null) {
      url = urlMatch.group(0)!.replaceAll(RegExp(r'[.,;:!?)\]]+$'), '');
      text = text.replaceFirst(urlMatch.group(0)!, ' ');
    }

    // Explicit kind prefix.
    ContentKind? explicit;
    final prefix = RegExp(
      r'^\s*(task|todo|to-do|note|idea|bookmark|reminder|remind me to|remind me|log|groceries|grocery|shopping|buy)\b\s*[:\-]?\s*',
      caseSensitive: false,
    ).firstMatch(text);
    if (prefix != null) {
      final word = prefix.group(1)!.toLowerCase();
      explicit = switch (word) {
        'task' || 'todo' || 'to-do' => ContentKind.task,
        'note' => ContentKind.note,
        'idea' => ContentKind.idea,
        'bookmark' => ContentKind.bookmark,
        'reminder' || 'remind me to' || 'remind me' => ContentKind.reminder,
        'log' => ContentKind.dailyLog,
        _ => ContentKind.grocery,
      };
      text = text.substring(prefix.end);
    }

    // "... and add it to the X project"
    String? projectName;
    final projectMatch = RegExp(
      r'[,;]?\s*(?:and\s+)?(?:please\s+)?(?:add|put|file|assign|link)\s+(?:it|this|that)\s+(?:to|in|into|under)\s+(?:the\s+)?(.+?)\s+project\b[.!]?',
      caseSensitive: false,
    ).firstMatch(text);
    final forProject =
        projectMatch ??
        RegExp(
          r'\b(?:for|in)\s+the\s+(.+?)\s+project\b[.!]?',
          caseSensitive: false,
        ).firstMatch(text);
    if (forProject != null) {
      projectName = forProject.group(1)!.trim();
      text = text.replaceRange(forProject.start, forProject.end, ' ');
    }
    String? projectId;
    String? unmatched;
    if (projectName != null) {
      final wanted = projectName.toLowerCase();
      for (final project in projects) {
        final title = project.title.toLowerCase();
        if (title == wanted ||
            title.contains(wanted) ||
            wanted.contains(title)) {
          projectId = project.id;
          break;
        }
      }
      if (projectId == null) unmatched = projectName;
    }

    // Priority words (kept in the text; they are part of its meaning).
    var priority = Priority.normal;
    final lower = text.toLowerCase();
    if (RegExp(r'\b(urgent|asap|critical|immediately)\b').hasMatch(lower)) {
      priority = Priority.urgent;
    } else if (RegExp(r'\b(important|high priority)\b').hasMatch(lower)) {
      priority = Priority.high;
    } else if (RegExp(r'\blow priority\b').hasMatch(lower)) {
      priority = Priority.low;
    }

    // Dates and times.
    final dated = _extractDate(text, current);
    text = dated.$1;
    final due = dated.$2;

    // Clean up what is left.
    text = text
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceFirst(RegExp(r'^[\s,;:\-–—]+'), '')
        .replaceFirst(RegExp(r'[\s,;:\-–—.]+$'), '')
        .replaceFirst(RegExp(r'^(?:and|then|to)\s+', caseSensitive: false), '')
        .trim();

    // Decide the kind.
    var kind = explicit;
    if (kind == null) {
      final words = text.isEmpty ? <String>[] : text.split(' ');
      final first = words.isEmpty ? '' : words.first.toLowerCase();
      if (url != null && words.length <= 10) {
        kind = ContentKind.bookmark;
      } else if (due != null || _taskVerbs.contains(first)) {
        kind = ContentKind.task;
      } else {
        kind = ContentKind.note;
      }
    }

    var groceryItems = <String>[];
    if (kind == ContentKind.grocery) {
      groceryItems = text
          .split(RegExp(r'\n|,|;|\band\b', caseSensitive: false))
          .map((part) => part.trim().replaceFirst(RegExp(r'[.]+$'), ''))
          .where((part) => part.isNotEmpty)
          .map(_capitalize)
          .toList();
    }
    var title = _capitalize(text);
    if (title.isEmpty && url != null) {
      title = Uri.tryParse(url)?.host ?? url;
    }
    return CaptureSuggestion(
      kind: kind,
      title: title,
      category: defaultCategoryFor(kind),
      dueAt: due,
      projectId: projectId,
      unmatchedProject: unmatched,
      tags: tags,
      priority: priority,
      groceryItems: groceryItems,
      url: url,
    );
  }

  static String _capitalize(String value) =>
      value.isEmpty ? value : value[0].toUpperCase() + value.substring(1);

  /// Returns the text with the date/time phrase removed, and the due time.
  static (String, DateTime?) _extractDate(String text, DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    DateTime? day;
    var hour = -1;
    var minute = 0;
    var result = text;

    String? removeFirst(RegExp pattern, void Function(RegExpMatch m) onMatch) {
      final match = pattern.firstMatch(result);
      if (match == null) return null;
      onMatch(match);
      result = result.replaceRange(match.start, match.end, ' ');
      return match.group(0);
    }

    removeFirst(RegExp(r'\b(today|tonight|tomorrow)\b', caseSensitive: false), (
      m,
    ) {
      final word = m.group(1)!.toLowerCase();
      day = word == 'tomorrow' ? today.add(const Duration(days: 1)) : today;
      if (word == 'tonight') hour = 20;
    });

    if (day == null) {
      removeFirst(
        RegExp(
          r'\bnext\s+(week|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b',
          caseSensitive: false,
        ),
        (m) {
          final word = m.group(1)!.toLowerCase();
          if (word == 'week') {
            day = _nextWeekday(today, DateTime.monday, strictlyAfter: true);
          } else {
            var target = _nextWeekday(
              today,
              _weekdays[word]!,
              strictlyAfter: true,
            );
            // "next friday" said on a Monday means the coming Friday.
            if (target.difference(today).inDays > 7) {
              target = target.subtract(const Duration(days: 7));
            }
            day = target;
          }
        },
      );
    }
    if (day == null) {
      removeFirst(
        RegExp(
          r'\b(?:on\s+)?(monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b',
          caseSensitive: false,
        ),
        (m) => day = _nextWeekday(
          today,
          _weekdays[m.group(1)!.toLowerCase()]!,
          strictlyAfter: false,
        ),
      );
    }
    if (day == null) {
      removeFirst(
        RegExp(
          r'\bin\s+(\d{1,3})\s+(minute|hour|day|week|month)s?\b',
          caseSensitive: false,
        ),
        (m) {
          final amount = int.parse(m.group(1)!);
          final unit = m.group(2)!.toLowerCase();
          switch (unit) {
            case 'minute':
              final due = now.add(Duration(minutes: amount));
              day = DateTime(due.year, due.month, due.day);
              hour = due.hour;
              minute = due.minute;
            case 'hour':
              final due = now.add(Duration(hours: amount));
              day = DateTime(due.year, due.month, due.day);
              hour = due.hour;
              minute = due.minute;
            case 'day':
              day = today.add(Duration(days: amount));
            case 'week':
              day = today.add(Duration(days: 7 * amount));
            default:
              day = DateTime(today.year, today.month + amount, today.day);
          }
        },
      );
    }
    if (day == null) {
      removeFirst(RegExp(r'\b(\d{4})-(\d{2})-(\d{2})\b'), (m) {
        final y = int.parse(m.group(1)!);
        final mo = int.parse(m.group(2)!);
        final d = int.parse(m.group(3)!);
        if (mo >= 1 && mo <= 12 && d >= 1 && d <= 31) day = DateTime(y, mo, d);
      });
    }
    if (day == null) {
      removeFirst(
        RegExp(
          r'\b(?:on\s+)?(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+(\d{1,2})(?:st|nd|rd|th)?\b',
          caseSensitive: false,
        ),
        (m) {
          final month = _months[m.group(1)!.toLowerCase().substring(0, 3)]!;
          final dayOfMonth = int.parse(m.group(2)!);
          if (dayOfMonth < 1 || dayOfMonth > 31) return;
          var candidate = DateTime(now.year, month, dayOfMonth);
          if (candidate.isBefore(today)) {
            candidate = DateTime(now.year + 1, month, dayOfMonth);
          }
          day = candidate;
        },
      );
    }

    // Time of day.
    if (hour < 0) {
      removeFirst(
        RegExp(
          r'\b(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b',
          caseSensitive: false,
        ),
        (m) {
          var h = int.parse(m.group(1)!);
          final suffix = m.group(3)!.toLowerCase();
          if (h < 1 || h > 12) return;
          if (suffix == 'pm' && h != 12) h += 12;
          if (suffix == 'am' && h == 12) h = 0;
          hour = h;
          minute = int.tryParse(m.group(2) ?? '0') ?? 0;
        },
      );
    }
    if (hour < 0) {
      removeFirst(RegExp(r'\bat\s+(\d{1,2}):(\d{2})\b', caseSensitive: false), (
        m,
      ) {
        final h = int.parse(m.group(1)!);
        final mi = int.parse(m.group(2)!);
        if (h < 24 && mi < 60) {
          hour = h;
          minute = mi;
        }
      });
    }

    final base = day;
    if (base == null && hour < 0) return (result, null);
    var date = base ?? today;
    final h = hour < 0 ? 9 : hour;
    var due = DateTime(date.year, date.month, date.day, h, minute);
    if (base == null && due.isBefore(now)) {
      // A bare time that has already passed today means tomorrow.
      date = today.add(const Duration(days: 1));
      due = DateTime(date.year, date.month, date.day, h, minute);
    }
    return (result, due);
  }

  static DateTime _nextWeekday(
    DateTime today,
    int weekday, {
    required bool strictlyAfter,
  }) {
    var delta = (weekday - today.weekday) % 7;
    if (delta == 0 && strictlyAfter) delta = 7;
    if (delta == 0 && !strictlyAfter) delta = 7; // "on Monday" said on Monday
    return today.add(Duration(days: delta));
  }
}
