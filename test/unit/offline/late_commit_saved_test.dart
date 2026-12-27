import 'dart:async';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';

import '../../mocks/mock_connection.dart';

class _MapDecoder extends RowDecoder<Map<String, dynamic>> {
  @override
  Map<String, dynamic> decode(BsatnDecoder decoder) => {};

  @override
  dynamic getPrimaryKey(Map<String, dynamic> row) => row['id'];

  @override
  bool get supportsJsonSerialization => true;

  @override
  Map<String, dynamic>? toJson(Map<String, dynamic> row) => row;

  @override
  Map<String, dynamic>? fromJson(Map<String, dynamic> json) => json;
}

TransactionResult _rejected(String reducerName, String error) {
  return TransactionResult(
    status: InternalError(error),
    timestamp: DateTime.now(),
    reducerName: reducerName,
  );
}

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _Harness {
  _Harness(this.send) {
    connection.setStateSilently(const Connected());
    cache.registerDecoder<Map<String, dynamic>>('note', _MapDecoder());
    noteTable = cache.getTableByTypedName<Map<String, dynamic>>('note');
    noteTable.markSubscribed();
    noteTable.insertServerOwnedRow({'id': 1, 'content': 'old'});
    optimisticState = OptimisticStateManager(cache);
    syncer = MutationSyncer(
      connection: connection,
      storage: storage,
      optimisticState: optimisticState,
      cache: cache,
      send: send,
    );
  }

  final MockConnection connection = MockConnection();
  final InMemoryOfflineStorage storage = InMemoryOfflineStorage();
  final ClientCache cache = ClientCache();
  late final TableCache<Map<String, dynamic>> noteTable;
  late final OptimisticStateManager optimisticState;
  late final MutationSyncer syncer;
  final SendReducer send;

  List<OptimisticChange> get changes => [
    OptimisticChange.update(
      'note',
      {'id': 1, 'content': 'old'},
      {'id': 1, 'content': 'merged'},
    ),
  ];

  Future<void> queueEdit() async {
    syncer.onOptimisticChanges('u1', changes);
    await storage.enqueueMutation(
      PendingMutation(
        requestId: 'u1',
        reducerName: 'update_note',
        encodedArgs: Uint8List(0),
        createdAt: DateTime.now(),
        optimisticChanges: changes,
      ),
    );
  }
}

void main() {
  group('saved resend on disk', () {
    test(
      'saved-resend-on-disk: a rejected resend the server saved is written to '
      'the offline copy',
      () async {
        var sends = 0;
        final harness = _Harness((name, args, {requestId}) async {
          sends++;
          if (sends == 1) {
            throw SpacetimeDbTimeoutException(
              'timed out',
              elapsed: const Duration(seconds: 10),
            );
          }
          throw SpacetimeDbReducerException(
            reducerName: name,
            message: 'duplicate request',
            result: _rejected(name, 'duplicate request'),
          );
        });
        harness.optimisticState.stashCommittedState('note', 1, {
          'id': 1,
          'content': 'a',
        });
        final changes = [
          OptimisticChange.update(
            'note',
            {'id': 1, 'content': 'old'},
            {'id': 1, 'content': 'a'},
          ),
        ];
        harness.syncer.onOptimisticChanges('u1', changes);
        await harness.storage.enqueueMutation(
          PendingMutation(
            requestId: 'u1',
            reducerName: 'update_note',
            encodedArgs: Uint8List(0),
            createdAt: DateTime.now(),
            optimisticChanges: changes,
          ),
        );

        await harness.syncer.syncPendingMutations();
        await harness.syncer.syncPendingMutations();
        await _settle();

        expect(await harness.storage.getPendingMutations(), isEmpty);
        final onDisk = await harness.storage.loadTableSnapshot('note');
        expect(onDisk?.map((row) => row['content']), contains('a'));
        harness.syncer.cancelRetry();
      },
    );
  });

  group('second edit waiting on the same note', () {
    test(
      'second-edit-waiting: a rejected resend the server saved counts as saved '
      'when the shown row holds a later edit',
      () async {
        var sends = 0;
        final harness = _Harness((name, args, {requestId}) async {
          sends++;
          if (sends == 1) {
            throw SpacetimeDbTimeoutException(
              'timed out',
              elapsed: const Duration(seconds: 10),
            );
          }
          if (sends == 2) {
            throw SpacetimeDbReducerException(
              reducerName: name,
              message: 'duplicate request',
              result: _rejected(name, 'duplicate request'),
            );
          }
          return TransactionResult(
            status: Committed(),
            timestamp: DateTime.now(),
            reducerName: name,
          );
        });
        harness.optimisticState.stashCommittedState('note', 1, {
          'id': 1,
          'content': 'a',
        });
        final first = [
          OptimisticChange.update(
            'note',
            {'id': 1, 'content': 'old'},
            {'id': 1, 'content': 'a'},
          ),
        ];
        final second = [
          OptimisticChange.update(
            'note',
            {'id': 1, 'content': 'a'},
            {'id': 1, 'content': 'b'},
          ),
        ];
        harness.syncer.onOptimisticChanges('u1', first);
        harness.syncer.onOptimisticChanges('u2', second);
        for (final entry in [('u1', first), ('u2', second)]) {
          await harness.storage.enqueueMutation(
            PendingMutation(
              requestId: entry.$1,
              reducerName: 'update_note',
              encodedArgs: Uint8List(0),
              createdAt: DateTime.now(),
              optimisticChanges: entry.$2,
            ),
          );
        }
        final results = <MutationSyncResult>[];
        final subscription = harness.syncer.onMutationSyncResult.listen(
          results.add,
        );

        await harness.syncer.syncPendingMutations();
        await harness.syncer.syncPendingMutations();
        await harness.syncer.syncPendingMutations();
        await _settle();
        await subscription.cancel();

        final firstResult = results.singleWhere((r) => r.requestId == 'u1');
        expect(firstResult.success, isTrue);
        expect(await harness.storage.getPendingMutations(), isEmpty);
        harness.syncer.cancelRetry();
      },
    );
  });

  group('a pending delete that times out', () {
    test('delete-sent-again: a delete whose row a live update took out of the '
        'open query stays queued and is sent again', () async {
      var sends = 0;
      final harness = _Harness((name, args, {requestId}) async {
        sends++;
        throw SpacetimeDbTimeoutException(
          'timed out',
          elapsed: const Duration(seconds: 10),
        );
      });
      final deleteChanges = [
        OptimisticChange.delete('note', {'id': 1, 'content': 'old'}),
      ];
      harness.syncer.onOptimisticChanges('d1', deleteChanges);
      await harness.storage.enqueueMutation(
        PendingMutation(
          requestId: 'd1',
          reducerName: 'delete_note',
          encodedArgs: Uint8List(0),
          createdAt: DateTime.now(),
          optimisticChanges: deleteChanges,
        ),
      );
      harness.noteTable.deleteRow(1);

      await harness.syncer.syncPendingMutations();
      await harness.syncer.syncPendingMutations();

      expect(sends, 2);
      expect(await harness.storage.getPendingMutations(), hasLength(1));
      harness.syncer.cancelRetry();
    });
  });

  group('late commit of a timed-out note edit', () {
    test(
      'late-commit-before-resend: the saved edit leaves the queue and is not '
      'sent again',
      () async {
        var sends = 0;
        final harness = _Harness((name, args, {requestId}) async {
          sends++;
          throw SpacetimeDbTimeoutException(
            'timed out',
            elapsed: const Duration(seconds: 10),
          );
        });
        await harness.queueEdit();
        await harness.syncer.syncPendingMutations();
        expect(sends, 1);

        harness.syncer.markLateCommitted('u1');
        await _settle();

        expect(sends, 1);
        expect(await harness.storage.getPendingMutations(), isEmpty);
        harness.syncer.cancelRetry();
      },
    );

    test('late-commit-after-resend: a resend rejected after the late commit '
        'counts as saved', () async {
      var sends = 0;
      final resendRejected = Completer<void>();
      final harness = _Harness((name, args, {requestId}) async {
        sends++;
        if (sends == 1) {
          throw SpacetimeDbTimeoutException(
            'timed out',
            elapsed: const Duration(seconds: 10),
          );
        }
        await resendRejected.future;
        throw SpacetimeDbReducerException(
          reducerName: name,
          message: 'duplicate request',
          result: _rejected(name, 'duplicate request'),
        );
      });
      await harness.queueEdit();
      await harness.syncer.syncPendingMutations();
      final resend = harness.syncer.syncPendingMutations();
      await _settle();
      expect(sends, 2);

      harness.syncer.markLateCommitted('u1');
      resendRejected.complete();
      await resend;
      await _settle();

      expect(await harness.storage.getPendingMutations(), isEmpty);
      harness.syncer.cancelRetry();
    });
  });
}
