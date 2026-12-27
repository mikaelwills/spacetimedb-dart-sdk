import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';

import '../../generated/note.dart';
import '../../generated/note_status.dart';
import '../../mocks/mock_connection.dart';

Note _note(int id, String content) => Note(
  id: id,
  title: 'Note $id',
  content: content,
  timestamp: Int64(0),
  status: const NoteStatusDraft(),
);

const _keepFailures = OfflineQueuePolicy(
  maxMutationAge: Duration(minutes: 1),
  maxRetainedFailures: null,
);

PendingMutation _expiredEdit(int index) => PendingMutation(
  requestId: 'edit-$index',
  reducerName: 'update_note',
  encodedArgs: Uint8List(0),
  createdAt: DateTime.now().subtract(const Duration(minutes: 5)),
  optimisticChanges: [
    OptimisticChange.update(
      'note',
      _note(1, 'base').toJson(),
      _note(1, 'typed $index').toJson(),
    ),
  ],
);

({ClientCache cache, MutationSyncer syncer}) _syncerOver(
  InMemoryOfflineStorage storage,
  MockConnection connection,
) {
  final cache = ClientCache();
  cache.registerDecoder<Note>('note', NoteDecoder());
  final syncer = MutationSyncer(
    connection: connection,
    storage: storage,
    optimisticState: OptimisticStateManager(cache),
    cache: cache,
    send: (reducerName, args, {requestId}) async => TransactionResult(
      status: Committed(),
      timestamp: DateTime.now(),
      reducerName: reducerName,
    ),
    policy: _keepFailures,
  );
  return (cache: cache, syncer: syncer);
}

void main() {
  group('a refused edit keeps its failure until it is dismissed', () {
    test('21 refused edits are all saved, dequeued and reloaded', () async {
      final connection = MockConnection();
      connection.setStateSilently(const Connected());
      final storage = InMemoryOfflineStorage();
      for (var i = 1; i <= 21; i++) {
        await storage.enqueueMutation(_expiredEdit(i));
      }

      final first = _syncerOver(storage, connection);
      await first.syncer.syncPendingMutations();

      expect(await storage.getPendingMutations(), isEmpty);
      final saved = await storage.loadTableSnapshot(
        MutationSyncer.failuresSnapshotName,
      );
      expect(saved, hasLength(21));
      final texts = [
        for (final entry in saved!)
          MutationSyncResult.fromJson(entry)
              .optimisticChanges!
              .single
              .newRowJson!['content'],
      ];
      expect(texts, containsAll([for (var i = 1; i <= 21; i++) 'typed $i']));

      final restarted = _syncerOver(storage, connection);
      await restarted.syncer.loadFromOfflineCache();
      final state = restarted.syncer.syncState;
      expect(state.failedCount, equals(21));
      expect(state.recentFailures, hasLength(21));
      expect(state.hasError, isTrue);
    });

    test('a failure the person dismisses is gone after a restart', () async {
      final connection = MockConnection();
      connection.setStateSilently(const Connected());
      final storage = InMemoryOfflineStorage();
      await storage.enqueueMutation(_expiredEdit(1));
      await storage.enqueueMutation(_expiredEdit(2));

      final first = _syncerOver(storage, connection);
      await first.syncer.syncPendingMutations();
      await first.syncer.dismissFailures(['edit-1']);

      final restarted = _syncerOver(storage, connection);
      await restarted.syncer.loadFromOfflineCache();
      expect(restarted.syncer.syncState.failedCount, equals(1));
      expect(
        restarted.syncer.syncState.recentFailures.single.requestId,
        equals('edit-2'),
      );
    });

    test('a clean sync does not clear the failures', () async {
      final connection = MockConnection();
      connection.setStateSilently(const Connected());
      final storage = InMemoryOfflineStorage();
      await storage.enqueueMutation(_expiredEdit(1));

      final first = _syncerOver(storage, connection);
      await first.syncer.syncPendingMutations();
      await first.syncer.syncPendingMutations();

      expect(first.syncer.syncState.failedCount, equals(1));
    });

    test('a refused failures save keeps the edit queued', () async {
      final connection = MockConnection();
      connection.setStateSilently(const Connected());
      final storage = _RefusingStorage(refusedSaves: 1);
      await storage.enqueueMutation(_expiredEdit(1));

      final first = _syncerOver(storage, connection);
      await first.syncer.syncPendingMutations();

      expect(await storage.getPendingMutations(), hasLength(1));
      expect(first.syncer.syncState.hasError, isTrue);

      await first.syncer.syncPendingMutations();
      expect(await storage.getPendingMutations(), isEmpty);
      expect(first.syncer.syncState.failedCount, equals(1));
    });

    test('a failure is saved before its edit leaves the queue', () async {
      final connection = MockConnection();
      connection.setStateSilently(const Connected());
      final storage = _RefusingStorage(refusedSaves: 0);
      await storage.enqueueMutation(_expiredEdit(1));

      final first = _syncerOver(storage, connection);
      await first.syncer.syncPendingMutations();

      expect(storage.queueLengthAtFailuresSave, equals(1));
      expect(await storage.getPendingMutations(), isEmpty);
    });

    test('a refused dequeue leaves one card after a restart', () async {
      final connection = MockConnection();
      connection.setStateSilently(const Connected());
      final storage = _RefusingStorage(refusedDequeues: 1);
      await storage.enqueueMutation(_expiredEdit(1));

      final first = _syncerOver(storage, connection);
      await first.syncer.syncPendingMutations();
      expect(await storage.getPendingMutations(), hasLength(1));

      final restarted = _syncerOver(storage, connection);
      await restarted.syncer.loadFromOfflineCache();
      await restarted.syncer.syncPendingMutations();

      expect(await storage.getPendingMutations(), isEmpty);
      expect(restarted.syncer.syncState.failedCount, equals(1));
      expect(restarted.syncer.syncState.recentFailures, hasLength(1));
    });

    test(
      'one unreadable entry in the failures file does not hide the rest',
      () async {
        final connection = MockConnection();
        connection.setStateSilently(const Connected());
        final storage = InMemoryOfflineStorage();
        await storage.enqueueMutation(_expiredEdit(1));
        await storage.enqueueMutation(_expiredEdit(2));
        await storage.enqueueMutation(_expiredEdit(3));

        final first = _syncerOver(storage, connection);
        await first.syncer.syncPendingMutations();
        final saved = await storage.loadTableSnapshot(
          MutationSyncer.failuresSnapshotName,
        );
        await storage.saveTableSnapshot(MutationSyncer.failuresSnapshotName, [
          {'requestId': 42},
          ...saved!.take(2),
        ]);

        final restarted = _syncerOver(storage, connection);
        await restarted.syncer.loadFromOfflineCache();
        expect(restarted.syncer.syncState.recentFailures, hasLength(2));
      },
    );

    test(
      'Dismiss leaves a failure that arrived while the sheet was open',
      () async {
        final connection = MockConnection();
        connection.setStateSilently(const Connected());
        final storage = InMemoryOfflineStorage();
        await storage.enqueueMutation(_expiredEdit(1));

        final first = _syncerOver(storage, connection);
        await first.syncer.syncPendingMutations();

        await storage.enqueueMutation(_expiredEdit(2));
        await first.syncer.syncPendingMutations();
        await first.syncer.dismissFailures(['edit-1']);

        expect(
          first.syncer.syncState.recentFailures.map((f) => f.requestId),
          equals(['edit-2']),
        );
      },
    );
    test(
      'a dismiss still waiting on its save is left out of the handover',
      () async {
        final connection = MockConnection();
        connection.setStateSilently(const Connected());
        final storage = _RefusingStorage();
        await storage.enqueueMutation(_expiredEdit(1));
        await storage.enqueueMutation(_expiredEdit(2));

        final first = _syncerOver(storage, connection);
        await first.syncer.syncPendingMutations();

        storage.refusedSaves = 1;
        await first.syncer.dismissFailures(['edit-1']);

        final handover = first.syncer.snapshotForHandover();
        expect([
          for (final entry
              in handover[MutationSyncer.failuresSnapshotName] ??
                  const <Map<String, dynamic>>[])
            MutationSyncResult.fromJson(entry).requestId,
        ], equals(['edit-2']));
      },
    );

    test('a lane on the default policy writes no failures file, while an '
        'unlimited lane does', () async {
      final connection = MockConnection();
      connection.setStateSilently(const Connected());
      final limited = InMemoryOfflineStorage();
      final unlimited = InMemoryOfflineStorage();
      await limited.enqueueMutation(_expiredEdit(1));
      await unlimited.enqueueMutation(_expiredEdit(1));

      final cache = ClientCache();
      cache.registerDecoder<Note>('note', NoteDecoder());
      MutationSyncer syncerFor(
        InMemoryOfflineStorage storage,
        OfflineQueuePolicy policy,
      ) => MutationSyncer(
        connection: connection,
        storage: storage,
        optimisticState: OptimisticStateManager(cache),
        cache: cache,
        send: (reducerName, args, {requestId}) async => TransactionResult(
          status: Committed(),
          timestamp: DateTime.now(),
          reducerName: reducerName,
        ),
        policy: policy,
      );

      await syncerFor(
        limited,
        const OfflineQueuePolicy(maxMutationAge: Duration(minutes: 1)),
      ).syncPendingMutations();
      await syncerFor(unlimited, _keepFailures).syncPendingMutations();

      expect(
        await limited.loadTableSnapshot(MutationSyncer.failuresSnapshotName),
        isNull,
      );
      expect(
        await unlimited.loadTableSnapshot(MutationSyncer.failuresSnapshotName),
        hasLength(1),
      );
    });

    test('an unreadable failures file at start keeps the queue, and both '
        'old and new failures are on disk once it reads again', () async {
      final connection = MockConnection();
      connection.setStateSilently(const Connected());
      final storage = _UnreadableOnceStorage();
      await storage.enqueueMutation(_expiredEdit(1));
      final first = _syncerOver(storage, connection);
      await first.syncer.syncPendingMutations();

      storage.failNextFailuresRead = true;
      await storage.enqueueMutation(_expiredEdit(2));
      final restarted = _syncerOver(storage, connection);
      await restarted.syncer.loadFromOfflineCache();
      expect(await storage.getPendingMutations(), hasLength(1));

      await restarted.syncer.syncPendingMutations();

      final onDisk = await storage.loadTableSnapshot(
        MutationSyncer.failuresSnapshotName,
      );
      expect(
        onDisk!.map((e) => e['requestId']),
        unorderedEquals(['edit-1', 'edit-2']),
      );
    });
  });
}

class _UnreadableOnceStorage extends InMemoryOfflineStorage {
  bool failNextFailuresRead = false;

  @override
  Future<List<Map<String, dynamic>>?> loadTableSnapshot(
    String tableName,
  ) async {
    if (tableName == MutationSyncer.failuresSnapshotName &&
        failNextFailuresRead) {
      failNextFailuresRead = false;
      throw StateError('read refused');
    }
    return super.loadTableSnapshot(tableName);
  }
}

class _RefusingStorage extends InMemoryOfflineStorage {
  _RefusingStorage({this.refusedSaves = 0, this.refusedDequeues = 0});

  int refusedSaves;
  int refusedDequeues;
  int? queueLengthAtFailuresSave;

  @override
  Future<void> saveTableSnapshot(
    String tableName,
    List<Map<String, dynamic>> rows,
  ) async {
    if (tableName == MutationSyncer.failuresSnapshotName) {
      queueLengthAtFailuresSave = (await getPendingMutations()).length;
      if (refusedSaves > 0) {
        refusedSaves--;
        throw StateError('save refused');
      }
    }
    return super.saveTableSnapshot(tableName, rows);
  }

  @override
  Future<void> dequeueMutation(String requestId) async {
    if (refusedDequeues > 0) {
      refusedDequeues--;
      throw StateError('dequeue refused');
    }
    return super.dequeueMutation(requestId);
  }
}
