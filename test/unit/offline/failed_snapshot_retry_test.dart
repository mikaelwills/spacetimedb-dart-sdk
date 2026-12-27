import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';
import 'package:spacetimedb_sdk/src/cache/client_cache.dart';
import 'package:spacetimedb_sdk/src/offline/mutation_syncer.dart';
import 'package:spacetimedb_sdk/src/offline/optimistic_state_manager.dart';

import '../../mocks/mock_connection.dart';

class _FlakyStorage extends InMemoryOfflineStorage {
  _FlakyStorage({this.failuresLeft = 0});

  int failuresLeft;
  final List<Duration> attemptTimes = [];
  final Map<String, List<Map<String, dynamic>>> saved = {};
  late FakeAsync clock;

  @override
  Future<void> saveTableSnapshot(
    String tableName,
    List<Map<String, dynamic>> rows,
  ) async {
    if (tableName == 'a') attemptTimes.add(clock.elapsed);
    if (tableName == 'a' && failuresLeft > 0) {
      failuresLeft--;
      throw const FileSystemException('disk full');
    }
    await super.saveTableSnapshot(tableName, rows);
    saved[tableName] = rows;
  }
}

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

MutationSyncer _syncer(_FlakyStorage storage) {
  final cache = ClientCache();
  cache.registerDecoder<Map<String, dynamic>>('a', _MapDecoder());
  return MutationSyncer(
    connection: MockConnection(),
    storage: storage,
    optimisticState: OptimisticStateManager(cache),
    cache: cache,
    send: (reducerName, args, {requestId}) async =>
        throw StateError('not used'),
  );
}

Duration _gap(List<Duration> times, int i) => times[i + 1] - times[i];

void main() {
  test('a table whose save failed once is saved again by itself', () {
    fakeAsync((async) {
      final storage = _FlakyStorage(failuresLeft: 1)..clock = async;
      final syncer = _syncer(storage);
      syncer.markSnapshotsDirty({'a'});
      async.elapse(const Duration(seconds: 2));
      expect(storage.attemptTimes, [const Duration(seconds: 2)]);
      expect(storage.saved, isNot(contains('a')));

      async.elapse(const Duration(seconds: 30));
      expect(storage.attemptTimes, hasLength(2));
      expect(storage.saved['a'], isNotNull);
      unawaited(syncer.dispose());
      async.flushMicrotasks();
    });
  });

  test('a disk that keeps refusing saves is tried at growing intervals up to '
      'a limit', () {
    fakeAsync((async) {
      final storage = _FlakyStorage(failuresLeft: 1 << 30)..clock = async;
      final syncer = _syncer(storage);
      syncer.markSnapshotsDirty({'a'});
      async.elapse(const Duration(minutes: 10));

      final times = storage.attemptTimes;
      expect(times.length, lessThan(15), reason: 'no busy loop');
      final gaps = [for (var i = 0; i < times.length - 1; i++) _gap(times, i)];
      expect(gaps.take(6).toList(), const [
        Duration(seconds: 5),
        Duration(seconds: 10),
        Duration(seconds: 20),
        Duration(seconds: 40),
        Duration(seconds: 60),
        Duration(seconds: 60),
      ]);

      storage.failuresLeft = 0;
      async.elapse(const Duration(minutes: 2));
      expect(storage.saved['a'], isNotNull);
      final attemptsAfterSuccess = storage.attemptTimes.length;
      async.elapse(const Duration(minutes: 5));
      expect(storage.attemptTimes.length, attemptsAfterSuccess);
      unawaited(syncer.dispose());
      async.flushMicrotasks();
    });
  });

  test('closing a client with a failed save waiting writes it and leaves no '
      'timer running', () {
    fakeAsync((async) {
      final storage = _FlakyStorage(failuresLeft: 1)..clock = async;
      final syncer = _syncer(storage);
      syncer.markSnapshotsDirty({'a'});
      async.elapse(const Duration(seconds: 2));
      expect(storage.saved, isNot(contains('a')));

      unawaited(syncer.dispose());
      async.flushMicrotasks();
      expect(storage.saved['a'], isNotNull);
      expect(async.pendingTimers, isEmpty);
    });
  });
}
