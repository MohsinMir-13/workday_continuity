import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../domain/content_item.dart';

IconData iconForKind(ContentKind kind) => switch (kind) {
  ContentKind.task => Icons.check_circle_outline,
  ContentKind.note => Icons.sticky_note_2_outlined,
  ContentKind.grocery => Icons.shopping_cart_outlined,
  ContentKind.idea => Icons.lightbulb_outline,
  ContentKind.bookmark => Icons.bookmark_border,
  ContentKind.document => Icons.description_outlined,
  ContentKind.voiceNote => Icons.mic_none,
  ContentKind.reminder => Icons.alarm,
  ContentKind.dailyLog => Icons.event_note_outlined,
  ContentKind.project => Icons.folder_outlined,
};

String labelForKind(ContentKind kind) => switch (kind) {
  ContentKind.task => 'Task',
  ContentKind.note => 'Note',
  ContentKind.grocery => 'Grocery',
  ContentKind.idea => 'Idea',
  ContentKind.bookmark => 'Bookmark',
  ContentKind.document => 'Document',
  ContentKind.voiceNote => 'Voice note',
  ContentKind.reminder => 'Reminder',
  ContentKind.dailyLog => 'Work log',
  ContentKind.project => 'Project',
};

String labelForPriority(Priority p) => switch (p) {
  Priority.low => 'Low',
  Priority.normal => 'Normal',
  Priority.high => 'High',
  Priority.urgent => 'Urgent',
};

String labelForState(TaskState s) => switch (s) {
  TaskState.inbox => 'Inbox',
  TaskState.pending => 'To do',
  TaskState.inProgress => 'In progress',
  TaskState.done => 'Done',
  TaskState.archived => 'Archived',
};

String formatDue(DateTime due) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(due.year, due.month, due.day);
  final diff = day.difference(today).inDays;
  final time = DateFormat.jm().format(due);
  final hasTime = due.hour != 9 || due.minute != 0;
  final label = switch (diff) {
    0 => 'Today',
    1 => 'Tomorrow',
    -1 => 'Yesterday',
    _ => DateFormat.MMMd().format(due),
  };
  return hasTime ? '$label $time' : label;
}

Future<DateTime?> pickDateTime(
  BuildContext context, {
  DateTime? initial,
}) async {
  final base = initial ?? DateTime.now();
  final date = await showDatePicker(
    context: context,
    initialDate: base,
    firstDate: DateTime(2000),
    lastDate: DateTime(2100),
  );
  if (date == null || !context.mounted) return null;
  final time = await showTimePicker(
    context: context,
    initialTime: TimeOfDay(
      hour: initial?.hour ?? 9,
      minute: initial?.minute ?? 0,
    ),
  );
  if (time == null) return DateTime(date.year, date.month, date.day, 9);
  return DateTime(date.year, date.month, date.day, time.hour, time.minute);
}

/// Autocomplete text field for a category path such as `Work/Reports`.
class CategoryField extends StatelessWidget {
  const CategoryField({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final String value;
  final List<String> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => Autocomplete<String>(
    initialValue: TextEditingValue(text: value),
    optionsBuilder: (text) {
      final query = text.text.toLowerCase();
      return options.where((o) => o.toLowerCase().contains(query));
    },
    onSelected: onChanged,
    fieldViewBuilder: (context, controller, focus, submit) => TextField(
      controller: controller,
      focusNode: focus,
      decoration: const InputDecoration(
        labelText: 'Category',
        helperText: 'Use / for subcategories, e.g. Work/Reports',
        prefixIcon: Icon(Icons.folder_open),
      ),
      onChanged: onChanged,
    ),
  );
}
