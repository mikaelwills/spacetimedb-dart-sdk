import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';

import '../../generated/folder.dart';
import '../../mocks/mock_connection.dart';

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> _waitUntil(Future<bool> Function() condition) async {
  for (var i = 0; i < 750; i++) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('condition not met in time');
}

Future<int> _sendAfter(MockConnection connection, int countBefore) async {
  await _waitUntil(() async => connection.sentMessages.length > countBefore);
  return connection.getSentRequestId(connection.sentMessages.length - 1);
}

void _writeFolderRowList(BsatnEncoder encoder, List<Folder> folders) {
  final encodedRows = folders.map((folder) {
    final rowEncoder = BsatnEncoder();
    folder.encodeBsatn(rowEncoder);
    return rowEncoder.toBytes();
  }).toList();

  final offsets = <int>[];
  var currentOffset = 0;
  for (final row in encodedRows) {
    offsets.add(currentOffset);
    currentOffset += row.length;
  }

  encoder.writeU8(1);
  encoder.writeU32(offsets.length);
  for (final offset in offsets) {
    encoder.writeU64(Int64(offset));
  }

  final combined = Uint8List(currentOffset);
  var writeOffset = 0;
  for (final row in encodedRows) {
    combined.setRange(writeOffset, writeOffset + row.length, row);
    writeOffset += row.length;
  }
  encoder.writeU32(combined.length);
  encoder.writeBytes(combined);
}

Uint8List _subscribeApplied({
  required int requestId,
  required int querySetId,
  Map<String, List<Folder>> rowsByTable = const {},
}) {
  final encoder = BsatnEncoder();
  encoder.writeU8(0);
  encoder.writeU8(1);
  encoder.writeU32(requestId);
  encoder.writeU32(querySetId);
  encoder.writeU32(rowsByTable.length);
  for (final entry in rowsByTable.entries) {
    encoder.writeString(entry.key);
    _writeFolderRowList(encoder, entry.value);
  }
  return encoder.toBytes();
}

Uint8List _unsubscribeApplied({
  required int requestId,
  required int querySetId,
}) {
  final encoder = BsatnEncoder();
  encoder.writeU8(0);
  encoder.writeU8(2);
  encoder.writeU32(requestId);
  encoder.writeU32(querySetId);
  encoder.writeU8(1);
  return encoder.toBytes();
}

Uint8List _reducerCommittedNoQuerySets({required int requestId}) {
  final encoder = BsatnEncoder();
  encoder.writeU8(0);
  encoder.writeU8(6);
  encoder.writeU32(requestId);
  encoder.writeU64(Int64(0));
  encoder.writeU8(0);
  encoder.writeU32(0);
  encoder.writeU32(0);
  return encoder.toBytes();
}

Uint8List _reducerFailed({required int requestId, required String message}) {
  final encoder = BsatnEncoder();
  encoder.writeU8(0);
  encoder.writeU8(6);
  encoder.writeU32(requestId);
  encoder.writeU64(Int64(0));
  encoder.writeU8(2);
  final messageBytes = Uint8List.fromList(message.codeUnits);
  encoder.writeU32(messageBytes.length);
  encoder.writeBytes(messageBytes);
  return encoder.toBytes();
}

Folder _folder(String path, String name) =>
    Folder(path: path, name: name, createdAt: Int64(0));

SubscriptionManager _manager(
  MockConnection connection,
  OfflineStorage storage, {
  bool retain = true,
}) {
  final manager = SubscriptionManager(
    connection,
    offlineStorage: storage,
    retainRowsOnUnsubscribe: retain,
  );
  manager.cache.registerDecoder<Folder>('folder', FolderDecoder());
  return manager;
}

MockConnection _connected() => MockConnection()..mockState = const Connected();

class _DequeueRecordingStorage extends JsonFileStorage {
  _DequeueRecordingStorage(String basePath) : super(basePath: basePath);

  final List<bool> tagsOnDiskAtDequeue = [];

  @override
  Future<void> dequeueMutation(String requestId) async {
    final tagRows = await loadTableSnapshot('__tags__folder') ?? const [];
    tagsOnDiskAtDequeue.add(
      tagRows.any((row) => (row['qtags'] as List).contains(-1)),
    );
    await super.dequeueMutation(requestId);
  }
}

Future<JsonFileStorage> _openStorage(String dir) async {
  final storage = JsonFileStorage(basePath: dir);
  await storage.initialize();
  return storage;
}

Future<SubscriptionManager> _restart(String dir) async {
  final restarted = _manager(_connected(), await _openStorage(dir));
  await restarted.loadFromOfflineCache();
  return restarted;
}

void _createOffline(SubscriptionManager manager, Folder row) {
  unawaited(
    manager.reducers.call(
      'create_folder',
      Uint8List(0),
      optimisticChanges: [OptimisticChange.insert('folder', row.toJson())],
    ),
  );
}

void _rename(
  SubscriptionManager manager, {
  required String path,
  required String from,
  required String to,
}) {
  unawaited(
    manager.reducers.call(
      'rename_folder',
      Uint8List(0),
      optimisticChanges: [
        OptimisticChange.update(
          'folder',
          _folder(path, from).toJson(),
          _folder(path, to).toJson(),
        ),
      ],
    ),
  );
}

Future<void> _subscribeEmpty(
  SubscriptionManager manager,
  MockConnection connection, {
  required int querySetId,
  required String query,
}) async {
  final subscribed = manager.subscribe([query]);
  connection.simulateIncoming(
    _subscribeApplied(requestId: 0, querySetId: querySetId),
  );
  await subscribed.timeout(const Duration(seconds: 2));
  await _settle();
}

Future<void> _syncAllNoQuerySets(
  SubscriptionManager manager,
  MockConnection connection,
  int count,
) async {
  unawaited(manager.syncPendingMutations());
  for (var i = 0; i < count; i++) {
    final sent = await _sendAfter(connection, i);
    connection.simulateIncoming(_reducerCommittedNoQuerySets(requestId: sent));
    await _settle();
  }
}

void main() {
  late Directory tempDir;
  late String dir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('keep_text_');
    dir = tempDir.path;
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('offline notes keep their text', () {
    test('D1: three notes made offline, the app reopened before they sync, '
        'synced, another note opened and its link lost: all three keep their '
        'text after an offline start', () async {
      final first = _connected();
      final sessionOne = _manager(first, await _openStorage(dir));
      for (var i = 1; i <= 3; i++) {
        _createOffline(sessionOne, _folder('/a/$i', 'note $i'));
      }
      await _settle();
      await sessionOne.dispose();

      final second = _connected();
      final sessionTwo = _manager(second, await _openStorage(dir));
      await sessionTwo.loadFromOfflineCache();
      await _syncAllNoQuerySets(sessionTwo, second, 3);

      await _subscribeEmpty(
        sessionTwo,
        second,
        querySetId: 1,
        query: "SELECT * FROM folder WHERE path = '/b'",
      );
      sessionTwo.unsubscribe(1);
      second.simulateIncoming(_unsubscribeApplied(requestId: 0, querySetId: 1));
      await _settle();
      await sessionTwo.dispose();

      final third = await _restart(dir);
      final table = third.cache.getTableByName('folder')!;
      for (var i = 1; i <= 3; i++) {
        expect(table.find('/a/$i'), isNotNull, reason: 'note $i after restart');
      }
      await third.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('D1: a note never opened after it was made, synced in the same '
        'session, keeps its text after another note is opened and closed and '
        'an offline start', () async {
      final connection = _connected();
      final manager = _manager(connection, await _openStorage(dir));
      _createOffline(manager, _folder('/a/9', 'never opened'));
      await _settle();
      await _syncAllNoQuerySets(manager, connection, 1);

      await _subscribeEmpty(
        manager,
        connection,
        querySetId: 1,
        query: "SELECT * FROM folder WHERE path = '/b'",
      );
      manager.unsubscribe(1);
      connection.simulateIncoming(
        _unsubscribeApplied(requestId: 0, querySetId: 1),
      );
      await _settle();
      await manager.dispose();

      final restarted = await _restart(dir);
      expect(restarted.cache.getTableByName('folder')!.find('/a/9'), isNotNull);
      await restarted.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test(
      'D2: a note made offline, the app reopened, then saved with an empty '
      'answer, keeps its text after an offline start and a rebuilt client',
      () async {
        final first = _connected();
        final sessionOne = _manager(first, await _openStorage(dir));
        _createOffline(sessionOne, _folder('/a/5', 'five'));
        await _settle();
        await sessionOne.dispose();

        final second = _connected();
        final sessionTwo = _manager(second, await _openStorage(dir));
        await sessionTwo.loadFromOfflineCache();
        await _syncAllNoQuerySets(sessionTwo, second, 1);
        await sessionTwo.dispose();

        final rebuilt = await _restart(dir);
        expect(rebuilt.cache.getTableByName('folder')!.find('/a/5'), isNotNull);
        await rebuilt.dispose();
        final onDisk = await (await _openStorage(dir))
            .loadTableSnapshot('folder');
        expect(onDisk?.map((row) => row['path']), contains('/a/5'));
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test('E1: the confirmed row and its tag are on disk before the save '
        'leaves the queue', () async {
      final connection = _connected();
      final storage = _DequeueRecordingStorage(dir);
      await storage.initialize();
      final manager = _manager(connection, storage);
      _createOffline(manager, _folder('/a/1', 'one'));
      await _settle();
      await _syncAllNoQuerySets(manager, connection, 1);
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isEmpty,
      );

      expect(storage.tagsOnDiskAtDequeue, [true]);
      await manager.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('E2: a note with a reserved tag and an edit waiting, deleted on the '
        'server: once the edit is refused the note is gone from screen and '
        'disk', () async {
      final connection = _connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      _createOffline(manager, _folder('/a/1', 'n1'));
      await _waitUntil(() async => connection.sentMessages.isNotEmpty);
      final created = connection.getLastSentRequestId();
      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: created),
      );
      await _settle();
      final beforeRename = connection.sentMessages.length;
      _rename(manager, path: '/a/1', from: 'n1', to: 'n2');
      final renameSent = await _sendAfter(connection, beforeRename);

      await _subscribeEmpty(
        manager,
        connection,
        querySetId: 1,
        query: "SELECT * FROM folder WHERE path = '/a/1'",
      );
      connection.simulateIncoming(
        _reducerFailed(requestId: renameSent, message: 'no'),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isEmpty,
      );
      await _settle();

      expect(manager.cache.getTableByName('folder')!.find('/a/1'), isNull);
      final onDisk = await storage.loadTableSnapshot('folder');
      expect(
        onDisk?.map((row) => row['path']) ?? const [],
        isNot(contains('/a/1')),
      );
      await manager.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('E4: an insert sent beside an update of an existing note gets no '
        'reserved tag, and a pure insert does', () async {
      final connection = _connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path = '/a/1'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/1', 'n1')],
          },
        ),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      final beforeCall = connection.sentMessages.length;
      unawaited(
        manager.reducers.call(
          'mixed_edit',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.update(
              'folder',
              _folder('/a/1', 'n1').toJson(),
              _folder('/a/1', 'n2').toJson(),
            ),
            OptimisticChange.insert('folder', _folder('/a/2', 'two').toJson()),
          ],
        ),
      );
      await _waitUntil(() async => connection.sentMessages.length > beforeCall);
      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(
          requestId: connection.getLastSentRequestId(),
        ),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isEmpty,
      );

      final table = manager.cache.getTableByName('folder')!;
      expect(table.retainedTagsFor('/a/2'), isEmpty);

      final beforeSecond = connection.sentMessages.length;
      _createOffline(manager, _folder('/a/3', 'three'));
      await _waitUntil(
        () async => connection.sentMessages.length > beforeSecond,
      );
      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(
          requestId: connection.getLastSentRequestId(),
        ),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isEmpty,
      );
      expect(table.retainedTagsFor('/a/3'), {-1});
      await manager.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('E5: a note whose save is on the way, opened before the answer, is '
        'kept with its reserved tag when the answer has no text', () async {
      final connection = _connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      _createOffline(manager, _folder('/a/1', 'one'));
      await _waitUntil(() async => connection.sentMessages.isNotEmpty);
      final created = connection.getLastSentRequestId();

      unawaited(
        manager.subscribe(["SELECT * FROM folder WHERE path = '/a/1'"]),
      );
      await _waitUntil(() async => connection.sentMessages.length > 1);
      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: created),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isEmpty,
      );

      final table = manager.cache.getTableByName('folder')!;
      expect(table.find('/a/1'), isNotNull);
      expect(table.retainedTagsFor('/a/1'), {-1});
      await manager.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('E6: a pure insert confirmed with an empty answer is never held in '
        'the retained list, and its tag is in the handover snapshot', () async {
      final connection = _connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      _createOffline(manager, _folder('/a/1', 'one'));
      await _waitUntil(() async => connection.sentMessages.isNotEmpty);
      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(
          requestId: connection.getLastSentRequestId(),
        ),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isEmpty,
      );

      expect(manager.retainedUnownedInsertCountFor('folder'), 0);
      final tagRows = manager.snapshotForHandover()['__tags__folder'] ?? [];
      expect(
        tagRows.any(
          (row) => row['pk'] == '/a/1' && (row['qtags'] as List).contains(-1),
        ),
        isTrue,
      );
      await manager.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));
  });
}
