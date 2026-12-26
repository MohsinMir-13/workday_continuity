enum WorkspaceMode { personal, shared }

class LocalProfile {
  const LocalProfile({
    required this.id,
    required this.displayName,
    required this.createdAt,
  });
  final String id;
  final String displayName;
  final DateTime createdAt;
}

/// A set of items that is replicated, end-to-end encrypted, between the
/// devices that were explicitly approved as members.
class Workspace {
  const Workspace({
    required this.id,
    required this.name,
    required this.mode,
    required this.createdAt,
    this.profileId,
  });
  final String id;
  final String name;
  final WorkspaceMode mode;
  final DateTime createdAt;

  /// Owning local profile for personal workspaces; null for shared ones.
  final String? profileId;
}

/// Default category tree offered on first run. Users can add their own.
const List<String> kDefaultCategories = [
  'Work',
  'Work/Projects',
  'Work/Tasks',
  'Work/Reports',
  'Groceries',
  'Groceries/Shopping lists',
  'Ideas',
  'Knowledge',
  'Knowledge/Notes',
  'Knowledge/Bookmarks',
  'Knowledge/Articles',
  'Personal',
  'Personal/Appointments',
  'Personal/Reminders',
];
