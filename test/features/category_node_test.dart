import 'package:flutter_test/flutter_test.dart';
import 'package:workday_continuity/data/content_repository.dart';
import 'package:workday_continuity/domain/content_item.dart';
import 'package:workday_continuity/domain/workspace_models.dart';
import 'package:workday_continuity/features/library/library_screen.dart';

import '../support/test_db.dart';

void main() {
  late TestDevice device;
  const ws = 'p-profile1';

  setUp(() async {
    device = await TestDevice.create('dev-a');
    device.repo.ensureWorkspace(
      id: ws,
      name: 'Personal',
      mode: WorkspaceMode.personal,
    );
  });
  tearDown(() => device.dispose());

  test('builds one level at a time, with totals and Unsorted last', () {
    final repo = device.repo;
    repo.create(
      workspaceId: ws,
      kind: ContentKind.note,
      title: 'a',
      category: 'Work/Reports',
    );
    repo.create(
      workspaceId: ws,
      kind: ContentKind.task,
      title: 'b',
      category: 'Work',
    );
    repo.create(workspaceId: ws, kind: ContentKind.idea, title: 'c');
    final root = CategoryNode.build(
      repo.categories(ws),
      repo.query(ItemQuery(workspaceId: ws)),
    );

    expect(root.items, isEmpty, reason: 'every item has a category');
    expect(root.children.last.path, kDefaultCategory);
    final work = root.find('Work')!;
    expect(work.items.map((i) => i.title), ['b']);
    expect(work.total, 2);
    expect(work.children.map((c) => c.name), contains('Reports'));
    expect(root.find('Work/Reports')!.items.single.title, 'a');
    expect(root.find('Nope'), isNull);
  });
}
