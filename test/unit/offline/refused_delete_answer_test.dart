import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';

import '../../generated/note.dart';
import '../../generated/note_status.dart';

Note createNote(int id, String title) => Note(
  id: id,
  title: title,
  content: '',
  timestamp: Int64(0),
  status: const NoteStatusDraft(),
);

void main() {
  group('refused delete waits for the answer of a set that claims the row', () {
    late ClientCache clientCache;
    late TableCache<Note> table;
    late Set<int> settledSets;
    late OptimisticStateManager optimistic;
    final server = createNote(1, 'gone-or-not');

    setUp(() {
      clientCache = ClientCache();
      clientCache.registerDecoder<Note>('note', NoteDecoder());
      table = clientCache.getTableByTypedName<Note>('note');
      settledSets = {};
      optimistic = OptimisticStateManager(
        clientCache,
        isQuerySetOpen: (_) => true,
        isQuerySetSettled: settledSets.contains,
        openSetClaims: (tableName, rowJson) =>
            tableName == 'note' && rowJson['id'] == 1 ? {7} : const {},
      );
      table.insertRow(server);
      optimistic.applyOptimisticChanges('d1', [
        OptimisticChange.delete('note', server.toJson()),
      ]);
      expect(table.find(1), isNull);
    });

    tearDown(() => table.dispose());

    test('a rollback while the answer is still to come restores the row', () {
      optimistic.rollbackOptimisticChanges('d1');

      expect(table.find(1), isNotNull);
    });

    test(
      'a refused delete of a row the answered set reports gone stays out',
      () {
        settledSets.add(7);
        optimistic.rollbackOptimisticChanges('d1');

        expect(table.find(1), isNull);
      },
    );

    test('a refused delete with no claiming set restores the row', () {
      optimistic = OptimisticStateManager(clientCache);
      table.insertRow(server);
      optimistic.applyOptimisticChanges('d2', [
        OptimisticChange.delete('note', server.toJson()),
      ]);
      optimistic.rollbackOptimisticChanges('d2');

      expect(table.find(1), isNotNull);
    });
  });
}
