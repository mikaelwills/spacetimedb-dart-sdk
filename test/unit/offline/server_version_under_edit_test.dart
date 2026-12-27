import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';
import 'package:spacetimedb_sdk/protocol.dart';

import 'package:spacetimedb_sdk/src/subscription/query_set_tags.dart';

import '../../generated/note.dart';
import '../../generated/note_status.dart';

Note _note(int id, String content) => Note(
  id: id,
  title: 't$id',
  content: content,
  timestamp: Int64(0),
  status: const NoteStatusDraft(),
);

BsatnRowList _rows(List<Note> notes) {
  if (notes.isEmpty) return BsatnRowList.empty();
  final encoded = notes.map((n) {
    final e = BsatnEncoder();
    n.encodeBsatn(e);
    return e.toBytes();
  }).toList();
  final offsets = <int>[];
  var cursor = 0;
  for (final row in encoded) {
    offsets.add(cursor);
    cursor += row.length;
  }
  final combined = Uint8List(cursor);
  var write = 0;
  for (final row in encoded) {
    combined.setRange(write, write + row.length, row);
    write += row.length;
  }
  return BsatnRowList(
    sizeHint: RowSizeHint.rowOffsets(offsets),
    rowsData: combined,
  );
}

OptimisticChange _update(int id, String from, String to) =>
    OptimisticChange.update(
      'note',
      _note(id, from).toJson(),
      _note(id, to).toJson(),
    );

OptimisticChange _insert(int id, String content) =>
    OptimisticChange.insert('note', _note(id, content).toJson());

EventContext get _ctx => EventContext.optimistic(requestId: 'test');

void main() {
  late ClientCache cache;
  late OptimisticStateManager manager;
  late TableCache<Note> table;

  setUp(() {
    cache = ClientCache();
    cache.registerDecoder<Note>('note', NoteDecoder());
    table = cache.getTableByTypedName<Note>('note');
    manager = OptimisticStateManager(cache);
  });

  tearDown(() => table.dispose());

  test('other-query-holds: a note still held by query 2 survives a reject', () {
    table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
    table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 2);
    manager.applyOptimisticChanges('m', [_update(1, 'old', 'local')]);

    table.applyServerDelta(
      _rows([_note(1, 'old')]),
      _rows([_note(1, 'server')]),
      _ctx,
      querySetId: 2,
      protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
      reconcile: true,
      onProtectedKeyCommitted: (pk, json) =>
          manager.stashCommittedState('note', pk, json),
    );
    table.applyServerDelta(
      _rows([_note(1, 'old')]),
      BsatnRowList.empty(),
      _ctx,
      querySetId: 1,
      protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
      reconcile: true,
      onProtectedKeyCommitted: (pk, json) =>
          manager.stashCommittedState('note', pk, json),
    );
    manager.rollbackOptimisticChanges('m');

    expect(table.find(1)?.content, 'server');
  });

  test('errored-and-answered: a row held by an errored set stays when an '
      'answered set drops it by a live update', () {
    table.applySnapshot(_rows([_note(1, 'x')]), _ctx, querySetId: 1);
    table.applySnapshot(_rows([_note(1, 'x')]), _ctx, querySetId: 2);
    table.beginReconnectGeneration();
    table.applySnapshot(
      _rows([_note(1, 'x')]),
      _ctx,
      querySetId: 2,
      reconnectInFlight: true,
    );
    table.applyServerDelta(
      _rows([_note(1, 'x')]),
      BsatnRowList.empty(),
      _ctx,
      querySetId: 2,
    );

    expect(table.find(1)?.content, 'x');
  });

  test('errored-set-delete: a note held by an errored set, deleted through an '
      'answered set while an edit waits, is removed by a reject', () {
    table.applySnapshot(_rows([_note(1, 'x')]), _ctx, querySetId: 1);
    table.applySnapshot(_rows([_note(1, 'x')]), _ctx, querySetId: 2);
    table.beginReconnectGeneration();
    table.applySnapshot(
      _rows([_note(1, 'x')]),
      _ctx,
      querySetId: 2,
      reconnectInFlight: true,
    );
    manager.applyOptimisticChanges('m', [_update(1, 'x', 'local')]);

    table.applyServerDelta(
      _rows([_note(1, 'x')]),
      BsatnRowList.empty(),
      _ctx,
      querySetId: 2,
      protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
      reconcile: true,
      onProtectedKeyCommitted: (pk, json) =>
          manager.stashCommittedState('note', pk, json),
    );
    manager.rollbackOptimisticChanges('m');

    expect(table.find(1), isNull);
  });

  test('errored set rows survive the next snapshot of the same table', () {
    table.applySnapshot(
      _rows([_note(1, 'x'), _note(2, 'y')]),
      _ctx,
      querySetId: 5,
    );
    table.applySnapshot(_rows([_note(2, 'y')]), _ctx, querySetId: 3);
    table.beginReconnectGeneration();
    table.applySnapshot(
      BsatnRowList.empty(),
      _ctx,
      querySetId: 3,
      reconnectInFlight: true,
    );
    table.finalizeReconnectGeneration(
      retainWhere: (owners) => !owners.contains(3),
      carryWhere: (owners) => owners.contains(5),
    );
    table.applySnapshot(BsatnRowList.empty(), _ctx, querySetId: 9);

    expect(table.primaryKeys, {1, 2});
  });

  test('errored-set-answered: a carried row goes when its errored set is '
      'answered without it', () {
    table.applySnapshot(
      _rows([_note(1, 'x'), _note(2, 'y')]),
      _ctx,
      querySetId: 5,
    );
    table.beginReconnectGeneration();
    table.finalizeReconnectGeneration(
      carryWhere: (owners) => owners.contains(5),
    );
    table.applySnapshot(_rows([_note(2, 'y')]), _ctx, querySetId: 5);

    expect(table.find(1), isNull);
    expect(table.find(2)?.content, 'y');
  });

  test('unseen-new-note: a new note the server has not seen stays through a '
      'snapshot that lacks it', () {
    manager.applyOptimisticChanges('new', [_insert(7, 'draft')]);
    table.applySnapshot(
      BsatnRowList.empty(),
      _ctx,
      querySetId: 1,
      protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
    );

    expect(table.find(7)?.content, 'draft');
  });

  test('closed-query-confirm: a confirmed edit with no reported row keeps its '
      'text when a later edit is rejected', () {
    table.insertRow(_note(1, 'old'));
    manager.applyOptimisticChanges('A', [_update(1, 'old', 'a')]);
    manager.applyOptimisticChanges('B', [_update(1, 'a', 'b')]);
    manager.confirmOptimisticChange('A');
    manager.rollbackOptimisticChanges('B');

    expect(table.find(1)?.content, 'a');
  });

  test('settle-event: rejecting an edit whose reported text differs fires one '
      'update with that text, not marked optimistic', () async {
    table.insertRow(_note(1, 'old'));
    manager.applyOptimisticChanges('A', [_update(1, 'old', 'local')]);
    manager.stashCommittedState('note', 1, _note(1, 'server').toJson());
    final events = <dynamic>[];
    final subscription = table.onUpdate.listen(events.add);

    manager.rollbackOptimisticChanges('A');
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();

    expect(events, hasLength(1));
    expect(events.single.newRow.content, 'server');
    expect(events.single.context.isOptimistic, isFalse);
  });

  test(
    'moved-into-query: a row kept by a retained tag, moved by a pending edit, '
    'shows the server version when the edit is rejected',
    () {
      table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
      manager.applyOptimisticChanges('m', [_update(1, 'old', 'local')]);
      table.dropQuerySet(
        1,
        protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
        retainTags: () =>
            QuerySetTags.forTable(['SELECT * FROM note WHERE id = 1'], 'note'),
      );
      table.applySnapshot(
        _rows([]),
        _ctx,
        querySetId: 2,
        protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
        claimsRow: (json) => json['content'] == 'local',
        onProtectedKeyCommitted: (pk, json) =>
            manager.stashCommittedState('note', pk, json),
      );
      manager.rollbackOptimisticChanges('m');

      expect(table.find(1)?.content, 'old');
    },
  );

  test(
    'errored-query-save (confirm half): an edit confirmed with no reply rows '
    'shows the version the server reported during the edit',
    () {
      table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
      manager.applyOptimisticChanges('A', [_update(1, 'old', 'local')]);
      manager.stashCommittedState('note', 1, _note(1, 'server').toJson());

      manager.confirmOptimisticChange('A');
      manager.showReportedAfterConfirm('A', const {});

      expect(table.find(1)?.content, 'server');
    },
  );

  test('errored-query-save (no live owner): a reported version held only by an '
      'errored set is not shown at confirm', () {
    table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
    table.beginReconnectGeneration();
    manager.applyOptimisticChanges('A', [_update(1, 'old', 'local')]);
    manager.stashCommittedState('note', 1, _note(1, 'server').toJson());

    manager.confirmOptimisticChange('A');
    manager.showReportedAfterConfirm('A', const {});

    expect(table.find(1)?.content, 'local');
  });

  test('errored-set-delete (confirm half): a note held by an errored set and '
      'deleted through an answered set keeps the confirmed text', () {
    table.applySnapshot(_rows([_note(1, 'x')]), _ctx, querySetId: 1);
    table.applySnapshot(_rows([_note(1, 'x')]), _ctx, querySetId: 2);
    table.beginReconnectGeneration();
    table.applySnapshot(
      _rows([_note(1, 'x')]),
      _ctx,
      querySetId: 2,
      reconnectInFlight: true,
    );
    manager.applyOptimisticChanges('m', [_update(1, 'x', 'local')]);

    table.applyServerDelta(
      _rows([_note(1, 'x')]),
      BsatnRowList.empty(),
      _ctx,
      querySetId: 2,
      protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
      reconcile: true,
      onProtectedKeyCommitted: (pk, json) =>
          manager.stashCommittedState('note', pk, json),
    );
    manager.confirmOptimisticChange('m');
    manager.showReportedAfterConfirm('m', const {});

    expect(table.find(1)?.content, 'local');
  });

  test('second-edit-tag: a new note confirmed while a second edit waits keeps '
      'its tag and survives the next snapshot', () {
    manager.applyOptimisticChanges('N', [
      OptimisticChange.insert('note', _note(5, 'n').toJson()),
    ]);
    manager.applyOptimisticChanges('E', [
      OptimisticChange.update(
        'note',
        _note(5, 'n').toJson(),
        _note(5, 'm').toJson(),
      ),
    ]);

    final confirmed = manager.confirmOptimisticChange('N');
    manager.settleConfirmedInserts(
      'N',
      confirmed,
      ConfirmedRowFacts(
        answerHasQuerySets: false,
        answerInsertedKeys: (_) => const {},
        answerHasRows: (_) => false,
        openSetClaims: (_, _) => false,
        closedSetTags: (_, _) => {7},
      ),
    );
    manager.confirmOptimisticChange('E');
    table.applySnapshot(_rows([]), _ctx, querySetId: 9);

    expect(table.find(5)?.content, 'm');
  });

  test(
    'edit-during-confirm: an edit a listener makes while the reply is applied, '
    'then rejected, shows the reply text',
    () {
      table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
      manager.applyOptimisticChanges('A', [_update(1, 'old', 'local')]);
      manager.stashCommittedState('note', 1, _note(1, 'server').toJson());
      manager.confirmOptimisticChange('A');

      var fired = false;
      table.rowNotifier(1).addListener(() {
        if (fired) return;
        fired = true;
        manager.applyOptimisticChanges('B', [_update(1, 'reply', 'b')]);
      });
      table.applyServerDelta(
        _rows([_note(1, 'reply')]),
        BsatnRowList.empty(),
        _ctx,
        querySetId: 1,
        reconcile: true,
      );
      manager.showReportedAfterConfirm('A', {
        'note': {1},
      });
      manager.rollbackOptimisticChanges('B');

      expect(table.find(1)?.content, 'reply');
    },
  );

  test(
    'moved-into-query (kept version): a snapshot judges the claim on the kept '
    'server version, not the edited row',
    () {
      table.insertRow(_note(1, 'old'));
      manager.applyOptimisticChanges('m', [_update(1, 'old', 'local')]);

      table.applySnapshot(
        _rows([]),
        _ctx,
        querySetId: 2,
        protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
        claimsRow: (json) => json['content'] == 'local',
        committedRowJsonFor: (pk) =>
            manager.committedStateFor('note', pk)?.rowJson,
        onProtectedKeyCommitted: (pk, json) =>
            manager.stashCommittedState('note', pk, json),
      );
      manager.rollbackOptimisticChanges('m');

      expect(table.find(1)?.content, 'old');
    },
  );

  test('new-note-later-reject: a new note confirmed with no rows stays when a '
      'later edit on it is rejected', () {
    manager.applyOptimisticChanges('A', [_insert(1, 'new')]);
    manager.confirmOptimisticChange('A');
    manager.applyOptimisticChanges('B', [_update(1, 'new', 'x')]);
    manager.rollbackOptimisticChanges('B');

    expect(table.find(1)?.content, 'new');
  });

  test('quiet-first-settle: settling the first of two waiting edits tells a '
      'row listener nothing', () {
    table.insertRow(_note(1, 'old'));
    manager.applyOptimisticChanges('A', [_update(1, 'old', 'a')]);
    manager.applyOptimisticChanges('B', [_update(1, 'a', 'b')]);
    var calls = 0;
    table.rowNotifier(1).addListener(() => calls++);

    manager.rollbackOptimisticChanges('A');

    expect(calls, 0);
    expect(table.find(1)?.content, 'b');
  });

  test(
    'forgotten-set (owner check): a version reported for a row whose only '
    'owner set is no longer open is not shown when the edit is confirmed',
    () {
      final closedOwner = OptimisticStateManager(
        cache,
        isQuerySetOpen: (querySetId) => querySetId != 1,
      );
      table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
      closedOwner.applyOptimisticChanges('A', [_update(1, 'old', 'local')]);
      closedOwner.stashCommittedState('note', 1, _note(1, 'server').toJson());

      closedOwner.confirmOptimisticChange('A');
      closedOwner.showReportedAfterConfirm('A', const {});

      expect(table.find(1)?.content, 'local');
    },
  );

  test(
    'reported absence ends when the server sends the note again while an edit '
    'waits: it is no longer left out of the offline copy',
    () {
      table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
      manager.applyOptimisticChanges('A', [_update(1, 'old', 'a')]);
      table.applyServerDelta(
        _rows([_note(1, 'old')]),
        BsatnRowList.empty(),
        _ctx,
        querySetId: 1,
        protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
        reconcile: true,
        onProtectedKeyCommitted: (pk, json) =>
            manager.stashCommittedState('note', pk, json),
      );
      expect(manager.reportedAbsentPrimaryKeysForTable('note'), [1]);

      table.applySnapshot(
        _rows([_note(1, 'server')]),
        _ctx,
        querySetId: 2,
        protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
        onProtectedKeyCommitted: (pk, json) =>
            manager.stashCommittedState('note', pk, json),
      );

      expect(manager.reportedAbsentPrimaryKeysForTable('note'), isEmpty);
    },
  );

  test(
    'reported-gone confirm (D2): a note the server reported deleted leaves the '
    'list when its edit is confirmed with no rows, and is no longer left out '
    'of the offline copy',
    () {
      table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
      manager.applyOptimisticChanges('A', [_update(1, 'old', 'a')]);
      table.applyServerDelta(
        _rows([_note(1, 'old')]),
        BsatnRowList.empty(),
        _ctx,
        querySetId: 1,
        protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
        reconcile: true,
        onProtectedKeyCommitted: (pk, json) =>
            manager.stashCommittedState('note', pk, json),
      );

      manager.confirmOptimisticChange('A');
      manager.showReportedAfterConfirm('A', const {});

      expect(table.find(1), isNull);
      expect(manager.reportedAbsentPrimaryKeysForTable('note'), isEmpty);
    },
  );

  test('open note after a merged save (D3): the merged text is shown with an '
      'update event when the edit is confirmed with no rows', () async {
    table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
    manager.applyOptimisticChanges('A', [_update(1, 'old', 'local')]);
    table.applyServerDelta(
      _rows([_note(1, 'old')]),
      _rows([_note(1, 'merged')]),
      _ctx,
      querySetId: 1,
      protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
      reconcile: true,
      onProtectedKeyCommitted: (pk, json) =>
          manager.stashCommittedState('note', pk, json),
    );
    final updates = <Object>[];
    final subscription = table.onUpdate.listen(updates.add);

    manager.confirmOptimisticChange('A');
    manager.showReportedAfterConfirm('A', const {});
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();

    expect(table.find(1)?.content, 'merged');
    expect(updates, isNotEmpty);
  });

  test(
    'snapshot half of F12 (D4): a second snapshot of a set that answered with '
    'the note, without it, leaves that set holding nothing',
    () {
      table.applySnapshot(_rows([_note(1, 'x')]), _ctx, querySetId: 1);
      table.applySnapshot(_rows([_note(1, 'x')]), _ctx, querySetId: 2);
      table.beginReconnectGeneration();
      table.applySnapshot(
        _rows([_note(1, 'x')]),
        _ctx,
        querySetId: 2,
        reconnectInFlight: true,
      );
      table.applySnapshot(
        _rows([]),
        _ctx,
        querySetId: 2,
        reconnectInFlight: true,
      );
      table.finalizeReconnectGeneration(
        carryWhere: (owners) => owners.contains(2),
        context: _ctx,
      );

      expect(table.find(1), isNull);
    },
  );

  test('reconnect finalize reports a pending row the replayed query no longer '
      'delivers: rejecting the edit does not bring the row back', () {
    table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
    manager.applyOptimisticChanges('A', [_update(1, 'old', 'a')]);

    table.beginReconnectGeneration();
    table.finalizeReconnectGeneration(
      retainWhere: (owners) => false,
      protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
      context: _ctx,
      onProtectedKeyCommitted: (pk, json) =>
          manager.stashCommittedState('note', pk, json),
    );
    expect(manager.reportedAbsentPrimaryKeysForTable('note'), [1]);

    manager.rollbackOptimisticChanges('A');

    expect(table.find(1), isNull);
  });

  test(
    'quiet-first-settle (reported version): with the server reported old and '
    'two edits waiting, rejecting the first never shows old',
    () {
      table.insertRow(_note(1, 'old'));
      manager.applyOptimisticChanges('A', [_update(1, 'old', 'a')]);
      manager.applyOptimisticChanges('B', [_update(1, 'a', 'b')]);
      manager.stashCommittedState('note', 1, _note(1, 'old').toJson());
      final shown = <String>[];
      table
          .rowNotifier(1)
          .addListener(() => shown.add(table.find(1)?.content ?? 'null'));

      manager.rollbackOptimisticChanges('A');

      expect(shown, isEmpty);
      expect(table.find(1)?.content, 'b');
    },
  );

  test(
    'quiet-first-settle (reported absence): the server deleted the note while '
    'two edits waited, rejecting the first tells a listener nothing',
    () {
      table.applySnapshot(_rows([_note(1, 'old')]), _ctx, querySetId: 1);
      manager.applyOptimisticChanges('A', [_update(1, 'old', 'a')]);
      manager.applyOptimisticChanges('B', [_update(1, 'a', 'b')]);
      table.applyServerDelta(
        _rows([_note(1, 'old')]),
        BsatnRowList.empty(),
        _ctx,
        querySetId: 1,
        protectedKeys: manager.optimisticPrimaryKeysForTable('note'),
        reconcile: true,
        onProtectedKeyCommitted: (pk, json) =>
            manager.stashCommittedState('note', pk, json),
      );
      final shown = <String>[];
      table
          .rowNotifier(1)
          .addListener(() => shown.add(table.find(1)?.content ?? 'null'));

      manager.rollbackOptimisticChanges('A');

      expect(shown, isEmpty);
      expect(table.find(1)?.content, 'b');
    },
  );
}
