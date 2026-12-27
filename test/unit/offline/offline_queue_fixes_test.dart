import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';
import 'package:spacetimedb_sdk/protocol.dart';
import 'package:spacetimedb_sdk/src/connection/spacetimedb_connection.dart';

import '../../generated/folder.dart';
import '../../helpers/reconnect_replay.dart';
import '../../mocks/mock_connection.dart';

const _shortWait = Duration(milliseconds: 20);

Future<void> pumpEventQueue() => _settle();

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

Uint8List _reducerCommitted({
  required int requestId,
  required int querySetId,
  required String tableName,
  List<Folder> inserts = const [],
}) {
  final encoder = BsatnEncoder();
  encoder.writeU8(0);
  encoder.writeU8(6);
  encoder.writeU32(requestId);
  encoder.writeU64(Int64(0));
  encoder.writeU8(0);
  encoder.writeU32(0);
  encoder.writeU32(1);
  encoder.writeU32(querySetId);
  encoder.writeU32(1);
  encoder.writeString(tableName);
  encoder.writeU32(1);
  encoder.writeU8(0);
  _writeFolderRowList(encoder, inserts);
  _writeFolderRowList(encoder, const []);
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

Uint8List _subscriptionErrorFrame({
  required int querySetId,
  required String error,
}) {
  final encoder = BsatnEncoder()
    ..writeU8(0)
    ..writeU8(3);
  encoder.writeOption<int>(null, (v) => encoder.writeU32(v));
  encoder.writeU32(querySetId);
  encoder.writeString(error);
  return encoder.toBytes();
}

Folder _folder(String path, String name) =>
    Folder(path: path, name: name, createdAt: Int64(0));

Uint8List _folderBytes(Folder folder) {
  final encoder = BsatnEncoder();
  folder.encodeBsatn(encoder);
  return encoder.toBytes();
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(_shortWait);
  }
}

Future<void> _waitUntil(Future<bool> Function() condition) async {
  for (var i = 0; i < 750; i++) {
    if (await condition()) return;
    await Future<void>.delayed(_shortWait);
  }
  fail('condition not met in time');
}

final List<SubscriptionManager> _openManagers = [];

SubscriptionManager _manager(
  MockConnection connection,
  JsonFileStorage storage, {
  bool retain = true,
}) {
  final manager = SubscriptionManager(
    connection,
    offlineStorage: storage,
    retainRowsOnUnsubscribe: retain,
  );
  manager.cache.registerDecoder<Folder>('folder', FolderDecoder());
  _openManagers.add(manager);
  return manager;
}

Future<JsonFileStorage> _openStorage(String dir) async {
  final storage = JsonFileStorage(basePath: dir);
  await storage.initialize();
  return storage;
}

void main() {
  late Directory tempDir;
  late String dir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('offline_fixes_');
    dir = tempDir.path;
  });

  tearDown(() async {
    for (final manager in _openManagers) {
      await manager.dispose();
    }
    _openManagers.clear();
    await _settle();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('E3: a server without batch replies', () {
    test('a row of an answered set that the reconnect no longer delivers is '
        'evicted, while the errored set keeps its rows', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      setSubscribeBatchUnsupported(connection, true);
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'old')],
          },
        ),
      );
      await subscribeA.timeout(const Duration(seconds: 2));
      final subscribeB = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/b/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 2,
          rowsByTable: {
            'folder': [_folder('/b/y', 'other')],
          },
        ),
      );
      await subscribeB.timeout(const Duration(seconds: 2));

      await connection.disconnect();
      await pumpEventQueue();
      await connection.connect();
      await pumpEventQueue();
      connection.simulateIncoming(
        _subscriptionErrorFrame(querySetId: 1, error: 'server exploded'),
      );
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 2),
      );
      await _settle();

      final table = manager.cache.getTableByName('folder')!;
      expect(table.find('/b/y'), isNull);
      expect(table.find('/a/x')?.name, equals('old'));
      await manager.dispose();
    });

    test('an errored set keeps its rows through the reconnect', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      setSubscribeBatchUnsupported(connection, true);
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'old')],
          },
        ),
      );
      await subscribeA.timeout(const Duration(seconds: 2));

      await connection.disconnect();
      await pumpEventQueue();
      await connection.connect();
      await pumpEventQueue();
      connection.simulateIncoming(
        _subscriptionErrorFrame(querySetId: 1, error: 'server exploded'),
      );
      await _settle();

      expect(
        manager.cache.getTableByName('folder')!.find('/a/x')?.name,
        equals('old'),
      );
      await manager.dispose();
    });
  });

  group('E3: a query opened during the reconnect replay', () {
    test('the deletion is still reported, so a rejected edit leaves the file '
        'gone', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      await connection.connect();

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'old')],
          },
        ),
      );
      await subscribeA.timeout(const Duration(seconds: 2));

      unawaited(
        manager.reducers.call(
          'rename_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.update(
              'folder',
              _folder('/a/x', 'old').toJson(),
              _folder('/a/x', 'new').toJson(),
            ),
          ],
        ),
      );
      await pumpEventQueue();

      await connection.disconnect();
      await pumpEventQueue();
      await connection.connect();
      await pumpEventQueue();

      final replayAnswerForA = reconnectReplayFrames(
        connection.sentMessages,
        applied: {1: queryRows({})},
      );
      final subscribeB = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/b/%'",
      ]);
      await pumpEventQueue();
      for (final frame in replayAnswerForA) {
        connection.simulateIncoming(frame);
      }
      await _settle();
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: connection.getLastSentRequestId(),
          querySetId: 2,
          rowsByTable: {
            'folder': [_folder('/b/y', 'other')],
          },
        ),
      );
      await subscribeB.timeout(const Duration(seconds: 2));
      await pumpEventQueue();

      final resentRequestId = connection.getLastSentRequestId();
      connection.simulateIncoming(
        _reducerFailed(requestId: resentRequestId, message: 'no'),
      );
      await _settle();

      expect(manager.cache.getTableByName('folder')!.find('/a/x'), isNull);
      await manager.dispose();
    });
  });

  group('E6: a new note with a second edit waiting', () {
    test('second-edit-tag offline copy: the note is in the offline copy after '
        'both edits are confirmed', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribeA.timeout(const Duration(seconds: 2));

      unawaited(
        manager.reducers.call(
          'create_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.insert('folder', _folder('/n/new', 'n').toJson()),
          ],
        ),
      );
      await pumpEventQueue();
      final createId = connection.getLastSentRequestId();

      unawaited(
        manager.reducers.call(
          'rename_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.update(
              'folder',
              _folder('/n/new', 'n').toJson(),
              _folder('/n/new', 'm').toJson(),
            ),
          ],
        ),
      );
      await pumpEventQueue();
      final editId = connection.getLastSentRequestId();

      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: createId),
      );
      await _settle();
      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: editId),
      );
      await _settle();
      await manager.dispose();

      final restartedConnection = MockConnection();
      restartedConnection.mockState = const Connected();
      final restarted = _manager(restartedConnection, await _openStorage(dir));
      await restarted.loadFromOfflineCache();
      expect(
        restarted.cache.getTableByName('folder')!.find('/n/new')?.name,
        equals('m'),
      );
      await restarted.dispose();
    });
  });

  group('new-note-late-save: a new note saved after the timeout', () {
    test('a new folder whose insert times out and whose late reply arrives is '
        'still shown', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribeA.timeout(const Duration(seconds: 2));

      unawaited(
        manager.reducers
            .call(
              'create_folder',
              Uint8List(0),
              timeout: const Duration(milliseconds: 1),
              optimisticChanges: [
                OptimisticChange.insert(
                  'folder',
                  _folder('/a/new', 'n').toJson(),
                ),
              ],
            )
            .then<void>((_) {}, onError: (Object _) {}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final requestId = connection.getLastSentRequestId();

      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: requestId),
      );
      await _waitUntil(
        () async =>
            manager.cache.getTableByName('folder')!.find('/a/new')?.name ==
                'n' &&
            (await storage.getPendingMutations()).isEmpty,
      );

      expect(
        manager.cache.getTableByName('folder')!.find('/a/new')?.name,
        equals('n'),
      );
      expect(await storage.getPendingMutations(), isEmpty);
      await manager.dispose();
    });

    test('a new folder whose insert times out, is saved late, and whose resend '
        'is rejected is still shown and leaves the queue', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      manager.reducers.defaultTimeout = const Duration(milliseconds: 100);

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribeA.timeout(const Duration(seconds: 2));

      unawaited(
        manager.reducers
            .call(
              'create_folder',
              Uint8List(0),
              optimisticChanges: [
                OptimisticChange.insert(
                  'folder',
                  _folder('/a/new', 'n').toJson(),
                ),
              ],
            )
            .then<void>((_) {}, onError: (Object _) {}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final firstRequestId = connection.getLastSentRequestId();

      await Future<void>.delayed(const Duration(milliseconds: 300));
      final beforeResend = connection.sentMessages.length;
      manager.reducers.defaultTimeout = const Duration(seconds: 10);
      unawaited(manager.syncPendingMutations());
      await _waitUntil(
        () async => connection.sentMessages.length > beforeResend,
      );
      final resendId = connection.getSentRequestId(
        connection.sentMessages.length - 1,
      );

      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: firstRequestId),
      );
      connection.simulateIncoming(
        _reducerFailed(requestId: resendId, message: 'no'),
      );
      await _waitUntil(
        () async =>
            manager.cache.getTableByName('folder')!.find('/a/new')?.name ==
                'n' &&
            (await storage.getPendingMutations()).isEmpty,
      );

      expect(
        manager.cache.getTableByName('folder')!.find('/a/new')?.name,
        equals('n'),
      );
      expect(await storage.getPendingMutations(), isEmpty);
      await manager.dispose();
    });

    test('a new folder whose insert and whose resend both time out, then the '
        'late commit of the insert and the rejection of the resend: the new '
        'folder is still shown and leaves the queue', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      manager.reducers.defaultTimeout = const Duration(milliseconds: 100);

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribeA.timeout(const Duration(seconds: 2));

      unawaited(
        manager.reducers
            .call(
              'create_folder',
              Uint8List(0),
              optimisticChanges: [
                OptimisticChange.insert(
                  'folder',
                  _folder('/a/new', 'n').toJson(),
                ),
              ],
            )
            .then<void>((_) {}, onError: (Object _) {}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final firstRequestId = connection.getLastSentRequestId();
      await Future<void>.delayed(const Duration(milliseconds: 300));

      unawaited(manager.syncPendingMutations());
      await _waitUntil(() async => connection.sentMessages.length > 1);
      final resendId = connection.getLastSentRequestId();
      await Future<void>.delayed(const Duration(milliseconds: 300));

      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: firstRequestId),
      );
      connection.simulateIncoming(
        _reducerFailed(requestId: resendId, message: 'no'),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isEmpty,
      );

      expect(
        manager.cache.getTableByName('folder')!.find('/a/new')?.name,
        equals('n'),
      );
      await manager.dispose();
    });
  });

  group('E1: a late reply carrying the server row', () {
    test(
      'a late committed reply with the server row shows the server row',
      () async {
        final connection = MockConnection();
        connection.mockState = const Connected();
        final storage = await _openStorage(dir);
        final manager = _manager(connection, storage);

        final subscribeA = manager.subscribe([
          "SELECT * FROM folder WHERE path LIKE '/a/%'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subscribeA.timeout(const Duration(seconds: 2));

        unawaited(
          manager.reducers
              .call(
                'rename_folder',
                Uint8List(0),
                timeout: const Duration(milliseconds: 1),
                optimisticChanges: [
                  OptimisticChange.update(
                    'folder',
                    _folder('/a/x', 'old').toJson(),
                    _folder('/a/x', 'local').toJson(),
                  ),
                ],
              )
              .then<void>((_) {}, onError: (Object _) {}),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final requestId = connection.getLastSentRequestId();

        connection.simulateIncoming(
          _reducerCommitted(
            requestId: requestId,
            querySetId: 1,
            tableName: 'folder',
            inserts: [_folder('/a/x', 'merged')],
          ),
        );
        await _waitUntil(
          () async =>
              manager.cache.getTableByName('folder')!.find('/a/x')?.name ==
                  'merged' &&
              (await storage.getPendingMutations()).isEmpty,
        );

        expect(
          manager.cache.getTableByName('folder')!.find('/a/x')?.name,
          equals('merged'),
        );
        expect(await storage.getPendingMutations(), isEmpty);
        await manager.dispose();
      },
    );
  });

  group('D3: a timed-out edit the server saved', () {
    test('a late committed reply through the wire counts the edit as saved and '
        'shows the new text', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'old')],
          },
        ),
      );
      await subscribeA.timeout(const Duration(seconds: 2));

      unawaited(
        manager.reducers
            .call(
              'rename_folder',
              Uint8List(0),
              timeout: const Duration(milliseconds: 1),
              optimisticChanges: [
                OptimisticChange.update(
                  'folder',
                  _folder('/a/x', 'old').toJson(),
                  _folder('/a/x', 'new').toJson(),
                ),
              ],
            )
            .then<void>((_) {}, onError: (Object _) {}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final requestId = connection.getLastSentRequestId();

      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: requestId),
      );
      await _waitUntil(
        () async =>
            manager.cache.getTableByName('folder')!.find('/a/x')?.name ==
                'new' &&
            (await storage.getPendingMutations()).isEmpty,
      );

      expect(
        manager.cache.getTableByName('folder')!.find('/a/x')?.name,
        equals('new'),
      );
      expect(await storage.getPendingMutations(), isEmpty);
      await manager.dispose();
    });

    test(
      'a late committed reply for the first send, after its resend went out, '
      'then the resend rejected: the edit counts as saved and the server row '
      'shows',
      () async {
        final connection = MockConnection();
        connection.mockState = const Connected();
        final storage = await _openStorage(dir);
        final manager = _manager(connection, storage);
        manager.reducers.defaultTimeout = const Duration(milliseconds: 100);

        final subscribeA = manager.subscribe([
          "SELECT * FROM folder WHERE path LIKE '/a/%'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subscribeA.timeout(const Duration(seconds: 2));

        unawaited(
          manager.reducers
              .call(
                'rename_folder',
                Uint8List(0),
                optimisticChanges: [
                  OptimisticChange.update(
                    'folder',
                    _folder('/a/x', 'old').toJson(),
                    _folder('/a/x', 'local').toJson(),
                  ),
                ],
              )
              .then<void>((_) {}, onError: (Object _) {}),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final firstRequestId = connection.getLastSentRequestId();

        await Future<void>.delayed(const Duration(milliseconds: 300));
        final beforeResend = connection.sentMessages.length;
        unawaited(manager.syncPendingMutations());
        await _waitUntil(
          () async => connection.sentMessages.length > beforeResend,
        );
        final resendId = connection.getSentRequestId(
          connection.sentMessages.length - 1,
        );

        connection.simulateIncoming(
          _reducerCommitted(
            requestId: firstRequestId,
            querySetId: 1,
            tableName: 'folder',
            inserts: [_folder('/a/x', 'merged')],
          ),
        );
        connection.simulateIncoming(
          _reducerFailed(requestId: resendId, message: 'no'),
        );
        await _waitUntil(
          () async =>
              manager.cache.getTableByName('folder')!.find('/a/x')?.name ==
                  'merged' &&
              (await storage.getPendingMutations()).isEmpty,
        );

        expect(
          manager.cache.getTableByName('folder')!.find('/a/x')?.name,
          equals('merged'),
        );
        expect(await storage.getPendingMutations(), isEmpty);
        await manager.dispose();
      },
    );
  });

  group('D1: a merged file after a reconnect', () {
    test('the reconnect snapshot shows the merged text when the resend gets an '
        'empty commit', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      await connection.connect();

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'old')],
          },
        ),
      );
      await subscribeA.timeout(const Duration(seconds: 2));

      unawaited(
        manager.reducers.call(
          'rename_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.update(
              'folder',
              _folder('/a/x', 'old').toJson(),
              _folder('/a/x', 'local').toJson(),
            ),
          ],
        ),
      );
      await pumpEventQueue();

      await connection.disconnect();
      await pumpEventQueue();
      await connection.connect();
      await pumpEventQueue();
      answerReconnectReplay(
        connection,
        applied: {
          1: queryRows({
            'folder': [_folderBytes(_folder('/a/x', 'merged'))],
          }),
        },
      );
      await pumpEventQueue();

      final resentRequestId = connection.getLastSentRequestId();
      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: resentRequestId),
      );
      await _settle();

      expect(
        manager.cache.getTableByName('folder')!.find('/a/x')?.name,
        equals('merged'),
      );
      await manager.dispose();
    });
  });

  group('D2: a file deleted on the server while its edit waits', () {
    test(
      'a reconnect snapshot without the file, then a reject, leaves the file '
      'gone',
      () async {
        final connection = MockConnection();
        connection.mockState = const Connected();
        final storage = await _openStorage(dir);
        final manager = _manager(connection, storage);
        await connection.connect();

        final subscribeA = manager.subscribe([
          "SELECT * FROM folder WHERE path LIKE '/a/%'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subscribeA.timeout(const Duration(seconds: 2));

        unawaited(
          manager.reducers.call(
            'rename_folder',
            Uint8List(0),
            optimisticChanges: [
              OptimisticChange.update(
                'folder',
                _folder('/a/x', 'old').toJson(),
                _folder('/a/x', 'new').toJson(),
              ),
            ],
          ),
        );
        await pumpEventQueue();
        final requestId = connection.getLastSentRequestId();

        await connection.disconnect();
        await pumpEventQueue();
        await connection.connect();
        await pumpEventQueue();
        answerReconnectReplay(connection, applied: {1: queryRows({})});
        await pumpEventQueue();

        final resentRequestId = connection.getLastSentRequestId();
        expect(resentRequestId, isNot(equals(requestId)));
        connection.simulateIncoming(
          _reducerFailed(requestId: resentRequestId, message: 'no'),
        );
        await _settle();

        expect(manager.cache.getTableByName('folder')!.find('/a/x'), isNull);
        await manager.dispose();
      },
    );
  });

  group('E7: a set forgotten without keeping rows', () {
    test(
      'forgotten-set: an edit confirmed with an empty commit keeps its edited '
      'text',
      () async {
        final connection = MockConnection();
        connection.mockState = const Connected();
        final storage = await _openStorage(dir);
        final manager = _manager(connection, storage, retain: false);

        final subscribeA = manager.subscribe([
          "SELECT * FROM folder WHERE path LIKE '/a/%'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subscribeA.timeout(const Duration(seconds: 2));

        unawaited(
          manager.reducers.call(
            'rename_folder',
            Uint8List(0),
            optimisticChanges: [
              OptimisticChange.update(
                'folder',
                _folder('/a/x', 'old').toJson(),
                _folder('/a/x', 'new').toJson(),
              ),
            ],
          ),
        );
        await pumpEventQueue();
        final requestId = connection.getLastSentRequestId();

        manager.forgetQuerySet(1);
        await pumpEventQueue();

        connection.simulateIncoming(
          _reducerCommittedNoQuerySets(requestId: requestId),
        );
        await _settle();

        expect(
          manager.cache.getTableByName('folder')!.find('/a/x')?.name,
          equals('new'),
        );
        await manager.dispose();
      },
    );
  });

  group('D1: a closed note keeps its offline copy', () {
    for (final closeWith in ['unsubscribe', 'forgetQuerySet']) {
      test('a row with a pending edit survives $closeWith, another query and '
          'an offline restart', () async {
        final connection = MockConnection();
        connection.mockState = const Connected();
        final storage = await _openStorage(dir);
        final manager = _manager(connection, storage);

        final subscribeA = manager.subscribe([
          "SELECT * FROM folder WHERE path LIKE '/a/%'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subscribeA.timeout(const Duration(seconds: 2));

        unawaited(
          manager.reducers.call(
            'rename_folder',
            Uint8List(0),
            optimisticChanges: [
              OptimisticChange.update(
                'folder',
                _folder('/a/x', 'old').toJson(),
                _folder('/a/x', 'new').toJson(),
              ),
            ],
          ),
        );
        await pumpEventQueue();
        final requestId = connection.getLastSentRequestId();

        if (closeWith == 'unsubscribe') {
          manager.unsubscribe(1);
          connection.simulateIncoming(
            _unsubscribeApplied(requestId: 0, querySetId: 1),
          );
        } else {
          manager.forgetQuerySet(1);
        }
        await pumpEventQueue();

        connection.simulateIncoming(
          _reducerCommittedNoQuerySets(requestId: requestId),
        );
        await _settle();

        final subscribeB = manager.subscribe([
          "SELECT * FROM folder WHERE path LIKE '/b/%'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 2,
            rowsByTable: {
              'folder': [_folder('/b/y', 'other')],
            },
          ),
        );
        await subscribeB.timeout(const Duration(seconds: 2));
        await pumpEventQueue();

        expect(
          manager.cache.getTableByName('folder')!.find('/a/x')?.name,
          equals('new'),
        );

        await manager.dispose();

        final restartedConnection = MockConnection();
        restartedConnection.mockState = const Connected();
        final restarted = _manager(
          restartedConnection,
          await _openStorage(dir),
        );
        await restarted.loadFromOfflineCache();
        expect(
          restarted.cache.getTableByName('folder')!.find('/a/x')?.name,
          equals('new'),
        );
        await restarted.dispose();
      });
    }

    test('a new note closed before the server confirms it keeps its offline '
        'copy after another query and an offline restart', () async {
      final connection = MockConnection();
      connection.mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);

      final subscribeA = manager.subscribe([
        "SELECT * FROM folder WHERE path = '/a/new'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribeA.timeout(const Duration(seconds: 2));

      unawaited(
        manager.reducers.call(
          'create_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.insert(
              'folder',
              _folder('/a/new', 'fresh').toJson(),
            ),
          ],
        ),
      );
      await pumpEventQueue();
      final requestId = connection.getLastSentRequestId();

      manager.unsubscribe(1);
      connection.simulateIncoming(
        _unsubscribeApplied(requestId: 0, querySetId: 1),
      );
      await pumpEventQueue();

      connection.simulateIncoming(
        _reducerCommitted(
          requestId: requestId,
          querySetId: 99,
          tableName: 'other',
        ),
      );
      await _settle();

      final subscribeB = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/b/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 2,
          rowsByTable: {
            'folder': [_folder('/b/y', 'other')],
          },
        ),
      );
      await subscribeB.timeout(const Duration(seconds: 2));
      await pumpEventQueue();

      expect(manager.cache.getTableByName('folder')!.find('/a/new'), isNotNull);

      await manager.dispose();

      final restartedConnection = MockConnection();
      restartedConnection.mockState = const Connected();
      final restarted = _manager(restartedConnection, await _openStorage(dir));
      await restarted.loadFromOfflineCache();
      expect(
        restarted.cache.getTableByName('folder')!.find('/a/new')?.name,
        equals('fresh'),
      );
      await restarted.dispose();
    });
  });

  test('D2: a rejected edit is not in the offline copy after a restart, even '
      'when the app is killed right after the rejection', () async {
    final connection = MockConnection();
    connection.mockState = const Connected();
    final storage = await _openStorage(dir);
    final manager = _manager(connection, storage);

    final subscribeA = manager.subscribe([
      "SELECT * FROM folder WHERE path LIKE '/a/%'",
    ]);
    connection.simulateIncoming(
      _subscribeApplied(
        requestId: 0,
        querySetId: 1,
        rowsByTable: {
          'folder': [_folder('/a/x', 'old')],
        },
      ),
    );
    await subscribeA.timeout(const Duration(seconds: 2));

    unawaited(
      manager.reducers.call(
        'rename_folder',
        Uint8List(0),
        optimisticChanges: [
          OptimisticChange.update(
            'folder',
            _folder('/a/x', 'old').toJson(),
            _folder('/a/x', 'rejected').toJson(),
          ),
        ],
      ),
    );
    await _waitUntil(
      () async => (await storage.getPendingMutations()).isNotEmpty,
    );
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    final requestId = connection.getLastSentRequestId();

    connection.simulateIncoming(
      _reducerFailed(requestId: requestId, message: 'no'),
    );
    await _waitUntil(() async => (await storage.getPendingMutations()).isEmpty);

    expect(
      manager.cache.getTableByName('folder')!.find('/a/x')?.name,
      equals('old'),
    );

    final killed = await _openStorage(dir);
    final onDisk = await killed.loadTableSnapshot('folder');
    expect(onDisk, isNotNull);
    expect(onDisk!.map((row) => row['name']), isNot(contains('rejected')));
    expect(await killed.getPendingMutations(), isEmpty);
    await manager.dispose();
  });

  test('D3: an edit made while another is sending is sent when that one '
      'finishes, not after the retry delay', () async {
    final connection = MockConnection();
    connection.mockState = const Connected();
    final sent = <String>[];
    final firstReply = Completer<TransactionResult>();
    final storage = InMemoryOfflineStorage();
    final cache = ClientCache();
    cache.registerDecoder<Folder>('folder', FolderDecoder());
    final syncer = MutationSyncer(
      connection: connection,
      storage: storage,
      optimisticState: OptimisticStateManager(cache),
      cache: cache,
      send: (reducerName, args, {requestId}) {
        sent.add(requestId!);
        if (sent.length == 1) return firstReply.future;
        return Future.value(
          TransactionResult(
            status: Committed(),
            timestamp: DateTime.now(),
            reducerName: reducerName,
          ),
        );
      },
    );

    PendingMutation mutation(String id) => PendingMutation(
      requestId: id,
      reducerName: 'touch',
      encodedArgs: Uint8List(0),
      createdAt: DateTime.now(),
    );

    await storage.enqueueMutation(mutation('r1'));
    unawaited(syncer.syncPendingMutations());
    await _settle();
    expect(sent, equals(['r1']));

    await storage.enqueueMutation(mutation('r2'));
    syncer.trySyncNow();
    firstReply.complete(
      TransactionResult(
        status: Committed(),
        timestamp: DateTime.now(),
        reducerName: 'touch',
      ),
    );
    await _settle();

    expect(sent, equals(['r1', 'r2']));
    syncer.cancelRetry();
    await syncer.dispose();
  });

  test('D4: a row that cannot be read costs only itself; the other tables and '
      'the pending edits load', () async {
    final storage = await _openStorage(dir);
    await storage.saveTableSnapshot('folder', [
      _folder('/a/ok', 'readable').toJson(),
      {'path': 1, 'name': 2},
    ]);
    await storage.saveTableSnapshot('other', [
      {'id': 'o1', 'name': 'kept'},
    ]);
    await storage.enqueueMutation(
      PendingMutation(
        requestId: 'e1',
        reducerName: 'rename_folder',
        encodedArgs: Uint8List(0),
        createdAt: DateTime.now(),
        optimisticChanges: [
          OptimisticChange.update(
            'folder',
            _folder('/a/ok', 'readable').toJson(),
            _folder('/a/ok', 'edited').toJson(),
          ),
        ],
      ),
    );

    final connection = MockConnection();
    connection.mockState = const Connected();
    final restarted = SubscriptionManager(
      connection,
      offlineStorage: await _openStorage(dir),
    );
    restarted.cache.registerDecoder<Folder>('folder', FolderDecoder());
    restarted.cache.registerDecoder<Map<String, dynamic>>(
      'other',
      _MapDecoder(),
    );
    await restarted.loadFromOfflineCache();

    expect(
      restarted.cache.getTableByName('other')!.iter().map((row) => row['name']),
      equals(['kept']),
    );
    expect(
      restarted.cache.getTableByName('folder')!.find('/a/ok')?.name,
      equals('edited'),
    );
    await restarted.dispose();
  });

  test(
    'D4: a queue journal cut inside a character costs only its line',
    () async {
      final storage = await _openStorage(dir);
      final first = PendingMutation(
        requestId: 'q1',
        reducerName: 'touch',
        encodedArgs: Uint8List(0),
        createdAt: DateTime.now(),
      );
      await storage.enqueueMutation(first);
      final journal = File('$dir/pending_mutations.jsonl');
      final cut = <int>[0xC3];
      await journal.writeAsBytes([
        ...await journal.readAsBytes(),
        ...'{"op":"enqueue","mutation":{"requestId":"'.codeUnits,
        ...cut,
      ]);

      final reopened = await _openStorage(dir);
      final pending = await reopened.getPendingMutations();
      expect(pending.map((m) => m.requestId), equals(['q1']));
      await reopened.enqueueMutation(
        PendingMutation(
          requestId: 'q2',
          reducerName: 'touch',
          encodedArgs: Uint8List(0),
          createdAt: DateTime.now(),
        ),
      );
      expect(
        (await reopened.getPendingMutations()).map((m) => m.requestId),
        equals(['q1', 'q2']),
      );
    },
  );

  test('D5: a table whose save fails does not stop the other tables, and is '
      'saved with the next save', () async {
    final storage = _FailingStorage();
    final cache = ClientCache();
    for (final name in ['a', 'b', 'c']) {
      cache.registerDecoder<Map<String, dynamic>>(name, _MapDecoder());
    }
    final syncer = MutationSyncer(
      connection: MockConnection(),
      storage: storage,
      optimisticState: OptimisticStateManager(cache),
      cache: cache,
      send: (reducerName, args, {requestId}) async =>
          throw StateError('not used'),
    );

    storage.failing = true;
    await syncer.persistTableSnapshots(onlyTables: {'a', 'b'});
    await _settle();
    storage.failing = false;
    expect(await storage.loadTableSnapshot('b'), isNotNull);
    expect(await storage.loadTableSnapshot('a'), isNull);

    await syncer.persistTableSnapshots(onlyTables: {'c'});
    await _settle();
    expect(await storage.loadTableSnapshot('c'), isNotNull);
    expect(await storage.loadTableSnapshot('a'), isNotNull);
    await syncer.dispose();
  });

  group('edge cases of the offline copy', () {
    for (final restartBetween in [false, true]) {
      test('stacked edits, all rejected (restart between: $restartBetween): '
          'the screen and the offline copy hold the server text', () async {
        var connection = MockConnection()..mockState = const Connected();
        var storage = await _openStorage(dir);
        var manager = _manager(connection, storage);
        final subscribed = manager.subscribe([
          "SELECT * FROM folder WHERE path LIKE '/a/%'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'server')],
            },
          ),
        );
        await subscribed.timeout(const Duration(seconds: 2));

        var count = connection.sentMessages.length;
        _renameX(manager, 'server', 'a1');
        final first = await _sendAfter(connection, count);
        _renameX(manager, 'a1', 'b1');
        _renameX(manager, 'b1', 'c1');
        await pumpEventQueue();
        connection.simulateIncoming(
          _reducerFailed(requestId: first, message: 'no'),
        );

        if (restartBetween) {
          await _waitUntil(
            () async => (await storage.getPendingMutations()).length == 2,
          );
          await manager.dispose();
          connection = MockConnection()..mockState = const Connected();
          storage = await _openStorage(dir);
          manager = _manager(connection, storage);
          await manager.loadFromOfflineCache();
          unawaited(manager.syncPendingMutations());
        }

        count = connection.sentMessages.length;
        final second = await _sendAfter(connection, count);
        connection.simulateIncoming(
          _reducerFailed(requestId: second, message: 'no'),
        );
        count = connection.sentMessages.length;
        final third = await _sendAfter(connection, count);
        connection.simulateIncoming(
          _reducerFailed(requestId: third, message: 'no'),
        );
        await _waitUntil(
          () async => (await storage.getPendingMutations()).isEmpty,
        );
        await pumpEventQueue();

        expect(
          manager.cache.getTableByName('folder')!.find('/a/x')?.name,
          equals('server'),
        );
        await manager.dispose();

        final reopened = _manager(
          MockConnection()..mockState = const Connected(),
          await _openStorage(dir),
        );
        await reopened.loadFromOfflineCache();
        expect(
          reopened.cache.getTableByName('folder')!.find('/a/x')?.name,
          equals('server'),
        );
        await reopened.dispose();
      });
    }

    test('after the first of two edits on a closed note is confirmed and the '
        'second is rejected, the first text stays', () async {
      final connection = MockConnection()..mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'server')],
          },
        ),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      var count = connection.sentMessages.length;
      _renameX(manager, 'server', 'a1');
      final first = await _sendAfter(connection, count);
      _renameX(manager, 'a1', 'b1');
      manager.unsubscribe(1);
      connection.simulateIncoming(
        _unsubscribeApplied(requestId: 0, querySetId: 1),
      );
      await pumpEventQueue();
      count = connection.sentMessages.length;
      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: first),
      );
      await _settle();

      final second = await _sendAfter(connection, count);
      connection.simulateIncoming(
        _reducerFailed(requestId: second, message: 'no'),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isEmpty,
      );
      await pumpEventQueue();

      expect(
        manager.cache.getTableByName('folder')!.find('/a/x')?.name,
        equals('a1'),
      );
      await manager.dispose();

      final reopened = _manager(
        MockConnection()..mockState = const Connected(),
        await _openStorage(dir),
      );
      await reopened.loadFromOfflineCache();
      expect(
        reopened.cache.getTableByName('folder')!.find('/a/x')?.name,
        equals('a1'),
      );
      await reopened.dispose();
    });

    test('a rejected edit that leaves a later edit queued on the same row '
        'corrects that later edit to the server version', () async {
      final connection = MockConnection()..mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'server')],
          },
        ),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      final count = connection.sentMessages.length;
      _renameX(manager, 'server', 'a1');
      final first = await _sendAfter(connection, count);
      _renameX(manager, 'a1', 'b1');
      await pumpEventQueue();
      connection.simulateIncoming(
        _reducerFailed(requestId: first, message: 'no'),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).length == 1,
      );

      final later = (await storage.getPendingMutations()).single;
      expect(
        later.optimisticChanges!.single.oldRowJson,
        equals(_folder('/a/x', 'server').toJson()),
      );
      await manager.dispose();
    });

    test('a new note rejected with a later edit on it, then the app is killed: '
        'neither shows after an offline restart', () async {
      final connection = MockConnection()..mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      final count = connection.sentMessages.length;
      unawaited(
        manager.reducers.call(
          'create_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.insert('folder', _folder('/a/new', 'n1').toJson()),
          ],
        ),
      );
      final created = await _sendAfter(connection, count);
      unawaited(
        manager.reducers.call(
          'rename_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.update(
              'folder',
              _folder('/a/new', 'n1').toJson(),
              _folder('/a/new', 'n2').toJson(),
            ),
          ],
        ),
      );
      await pumpEventQueue();
      connection.simulateIncoming(
        _reducerFailed(requestId: created, message: 'no'),
      );
      await pumpEventQueue();
      await manager.dispose();

      final reopened = _manager(
        MockConnection()..mockState = const Connected(),
        await _openStorage(dir),
      );
      await reopened.loadFromOfflineCache();
      expect(reopened.cache.getTableByName('folder')!.find('/a/new'), isNull);
      await reopened.dispose();
    });

    test(
      'an edit rejected after an offline restart, when the server row has '
      'changed or is gone, leaves the server version on screen and on disk',
      () async {
        for (final serverRows in [
          [_folder('/a/x', 'changed')],
          <Folder>[],
        ]) {
          final connection = MockConnection()..mockState = const Connected();
          final storage = await _openStorage(dir);
          final manager = _manager(connection, storage);
          final subscribed = manager.subscribe([
            "SELECT * FROM folder WHERE path LIKE '/a/%'",
          ]);
          connection.simulateIncoming(
            _subscribeApplied(
              requestId: 0,
              querySetId: 1,
              rowsByTable: {
                'folder': [_folder('/a/x', 'server')],
              },
            ),
          );
          await subscribed.timeout(const Duration(seconds: 2));
          _renameX(manager, 'server', 'edited');
          await _waitUntil(
            () async => (await storage.getPendingMutations()).isNotEmpty,
          );
          await manager.dispose();

          final restartedConnection = MockConnection()
            ..mockState = const Connected();
          final restarted = _manager(
            restartedConnection,
            await _openStorage(dir),
          );
          await restarted.loadFromOfflineCache();
          final resubscribed = restarted.subscribe([
            "SELECT * FROM folder WHERE path LIKE '/a/%'",
          ]);
          final beforeSend = restartedConnection.sentMessages.length;
          restartedConnection.simulateIncoming(
            _subscribeApplied(
              requestId: 0,
              querySetId: 1,
              rowsByTable: {'folder': serverRows},
            ),
          );
          await resubscribed.timeout(const Duration(seconds: 2));
          await pumpEventQueue();

          if (restartedConnection.sentMessages.length == beforeSend) {
            unawaited(restarted.syncPendingMutations());
          }
          final rid = await _sendAfter(restartedConnection, beforeSend);
          restartedConnection.simulateIncoming(
            _reducerFailed(requestId: rid, message: 'no'),
          );
          await _waitUntil(
            () async => (await restarted.getPendingMutations()).isEmpty,
          );
          await pumpEventQueue();

          final expected = serverRows.isEmpty ? null : 'changed';
          expect(
            restarted.cache.getTableByName('folder')!.find('/a/x')?.name,
            expected,
          );
          await restarted.dispose();

          final onDisk = await (await _openStorage(dir))
              .loadTableSnapshot('folder');
          final diskNames = [
            for (final row in onDisk ?? const <Map<String, dynamic>>[])
              if (row['path'] == '/a/x') row['name'],
          ];
          expect(diskNames, expected == null ? isEmpty : equals([expected]));

          await tempDir.delete(recursive: true);
          tempDir = await Directory.systemTemp.createTemp('offline_fixes_');
          dir = tempDir.path;
        }
      },
    );

    test(
      'a new note closed by forgetQuerySet before the server confirms it stays '
      'after another query and an offline restart',
      () async {
        final connection = MockConnection()..mockState = const Connected();
        final storage = await _openStorage(dir);
        final manager = _manager(connection, storage);
        final subscribed = manager.subscribe([
          "SELECT * FROM folder WHERE path = '/a/new'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(requestId: 0, querySetId: 1),
        );
        await subscribed.timeout(const Duration(seconds: 2));

        final count = connection.sentMessages.length;
        unawaited(
          manager.reducers.call(
            'create_folder',
            Uint8List(0),
            optimisticChanges: [
              OptimisticChange.insert(
                'folder',
                _folder('/a/new', 'fresh').toJson(),
              ),
            ],
          ),
        );
        final requestId = await _sendAfter(connection, count);
        manager.forgetQuerySet(1);
        await pumpEventQueue();
        connection.simulateIncoming(
          _reducerCommittedNoQuerySets(requestId: requestId),
        );
        await _settle();

        final subscribeB = manager.subscribe([
          "SELECT * FROM folder WHERE path LIKE '/b/%'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 2,
            rowsByTable: {
              'folder': [_folder('/b/y', 'other')],
            },
          ),
        );
        await subscribeB.timeout(const Duration(seconds: 2));
        await pumpEventQueue();
        expect(
          manager.cache.getTableByName('folder')!.find('/a/new'),
          isNotNull,
        );
        await manager.dispose();

        final reopened = _manager(
          MockConnection()..mockState = const Connected(),
          await _openStorage(dir),
        );
        await reopened.loadFromOfflineCache();
        expect(
          reopened.cache.getTableByName('folder')!.find('/a/new')?.name,
          equals('fresh'),
        );
        await reopened.dispose();
      },
    );

    test('a new note made and closed while offline is still there after an '
        'offline restart', () async {
      final connection = MockConnection()..mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      connection.mockState = const Disconnected();
      unawaited(
        manager.reducers.call(
          'create_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.insert(
              'folder',
              _folder('/a/offline', 'made').toJson(),
            ),
          ],
        ),
      );
      await pumpEventQueue();
      manager.unsubscribe(1);
      await pumpEventQueue();
      await manager.dispose();

      final reopened = _manager(
        MockConnection()..mockState = const Connected(),
        await _openStorage(dir),
      );
      await reopened.loadFromOfflineCache();
      expect(
        reopened.cache.getTableByName('folder')!.find('/a/offline')?.name,
        equals('made'),
      );
      await reopened.dispose();
    });

    test('a new note whose server answer picked another key loses the guessed '
        'row after another query', () async {
      final connection = MockConnection()..mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      final count = connection.sentMessages.length;
      unawaited(
        manager.reducers.call(
          'create_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.insert(
              'folder',
              _folder('/a/guess', 'guessed').toJson(),
            ),
          ],
        ),
      );
      final requestId = await _sendAfter(connection, count);
      manager.unsubscribe(1);
      connection.simulateIncoming(
        _unsubscribeApplied(requestId: 0, querySetId: 1),
      );
      await pumpEventQueue();
      connection.simulateIncoming(
        _reducerCommitted(
          requestId: requestId,
          querySetId: 99,
          tableName: 'folder',
          inserts: [_folder('/a/picked', 'picked')],
        ),
      );
      await _settle();

      final subscribeB = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/b/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 2,
          rowsByTable: {
            'folder': [_folder('/b/y', 'other')],
          },
        ),
      );
      await subscribeB.timeout(const Duration(seconds: 2));
      await pumpEventQueue();

      expect(manager.cache.getTableByName('folder')!.find('/a/guess'), isNull);
      await manager.dispose();
    });

    test('a journal write cut short, or with its last newline missing, costs '
        'only its own line after a restart', () async {
      for (final cutShort in [true, false]) {
        final storage = await _openStorage(dir);
        await storage.enqueueMutation(_touch('q1'));
        final journal = File('$dir/pending_mutations.jsonl');
        if (cutShort) {
          await journal.writeAsString(
            '{"op":"enqueue","mutation":{"requestId":"q2',
            mode: FileMode.append,
          );
        } else {
          final text = await journal.readAsString();
          await journal.writeAsString(text.substring(0, text.length - 1));
        }

        final reopened = await _openStorage(dir);
        expect(
          (await reopened.getPendingMutations()).map((m) => m.requestId),
          equals(['q1']),
        );
        await reopened.enqueueMutation(_touch('q3'));

        final again = await _openStorage(dir);
        expect(
          (await again.getPendingMutations()).map((m) => m.requestId),
          equals(['q1', 'q3']),
        );

        await tempDir.delete(recursive: true);
        tempDir = await Directory.systemTemp.createTemp('offline_fixes_');
        dir = tempDir.path;
      }
    });

    test('a cut journal that cannot be rewritten still shows its readable '
        'edits and takes a new edit', () async {
      final storage = await _openStorage(dir);
      await storage.enqueueMutation(_touch('q1'));
      final journal = File('$dir/pending_mutations.jsonl');
      await journal.writeAsString(
        '{"op":"enqueue","mutation":{"requestId":"q2',
        mode: FileMode.append,
      );
      await Directory('${journal.path}.tmp').create();

      final reopened = await _openStorage(dir);
      expect(
        (await reopened.getPendingMutations()).map((m) => m.requestId),
        equals(['q1']),
      );
      await reopened.enqueueMutation(_touch('q3'));
      final again = await _openStorage(dir);
      expect(
        (await again.getPendingMutations()).map((m) => m.requestId),
        equals(['q1', 'q3']),
      );
    });

    test('a note rejected while someone types six times is sent once and stays '
        'queued, and an edit on another note goes out', () async {
      final connection = MockConnection()..mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      var count = connection.sentMessages.length;
      unawaited(
        manager.reducers.call(
          'create_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.insert('folder', _folder('/a/new', 'n0').toJson()),
          ],
        ),
      );
      final created = await _sendAfter(connection, count);
      connection.simulateIncoming(
        _reducerFailed(requestId: created, message: 'no'),
      );
      await pumpEventQueue();

      var name = 'n0';
      for (var i = 1; i <= 6; i++) {
        final next = 'n$i';
        unawaited(
          manager.reducers.call(
            'rename_folder',
            Uint8List(0),
            optimisticChanges: [
              OptimisticChange.update(
                'folder',
                _folder('/a/new', name).toJson(),
                _folder('/a/new', next).toJson(),
              ),
            ],
          ),
        );
        name = next;
        await pumpEventQueue();
      }

      count = connection.sentMessages.length;
      unawaited(
        manager.reducers.call(
          'create_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.insert(
              'folder',
              _folder('/a/other', 'o1').toJson(),
            ),
          ],
        ),
      );
      await _sendAfter(connection, count);
      await pumpEventQueue();

      expect(connection.sentMessages.length, equals(count + 1));
      final pending = await storage.getPendingMutations();
      expect(
        pending
            .where(
              (m) => m.optimisticChanges!.first.newRowJson?['path'] == '/a/new',
            )
            .length,
        equals(7),
      );
      await manager.dispose();
    });

    test('a send that times out, with another edit made meanwhile, sends '
        'nothing before the retry delay', () async {
      final connection = MockConnection()..mockState = const Connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      manager.reducers.defaultTimeout = const Duration(milliseconds: 100);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'server')],
          },
        ),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      _renameX(manager, 'server', 'a1');
      await _sendAfter(connection, 0);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final sentAtTimeout = connection.sentMessages.length;
      _renameX(manager, 'a1', 'b1');
      final clock = Stopwatch()..start();
      await Future<void>.delayed(const Duration(milliseconds: 2000));
      expect(connection.sentMessages.length, equals(sentAtTimeout));

      await _waitUntil(
        () async => connection.sentMessages.length > sentAtTimeout,
      );
      expect(clock.elapsed, greaterThanOrEqualTo(const Duration(seconds: 3)));
      await manager.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('a table whose rows cannot be read keeps them and their tags at the '
        'next save', () async {
      final storage = await _openStorage(dir);
      await storage.saveTableSnapshot('folder', [
        _folder('/a/ok', 'readable').toJson(),
        {'path': 1, 'name': 2},
      ]);
      await storage.saveTableSnapshot(
        MutationSyncer.tagSnapshotName('folder'),
        [
          {
            'pk': '/a/ok',
            'qtags': [1],
          },
          {
            'pk': '/a/ghost',
            'qtags': [2],
          },
        ],
      );

      final syncer = _tableSyncer(storage);
      await syncer.loadFromOfflineCache();
      await syncer.persistTableSnapshots(onlyTables: {'folder'});

      final rows = await storage.loadTableSnapshot('folder');
      expect(rows, contains(equals({'path': 1, 'name': 2})));
      final tags = await storage.loadTableSnapshot(
        MutationSyncer.tagSnapshotName('folder'),
      );
      expect(
        tags,
        contains(
          equals({
            'pk': '/a/ghost',
            'qtags': [2],
          }),
        ),
      );
      await syncer.dispose();
    });

    test(
      'a table whose file cannot be read is not overwritten by the next save',
      () async {
        final storage = await _openStorage(dir);
        await storage.saveTableSnapshot('folder', [
          _folder('/a/ok', 'readable').toJson(),
        ]);
        final file = File('$dir/table_folder.json');
        final original = await file.readAsString();
        await Process.run('chmod', ['000', file.path]);
        addTearDown(() => Process.run('chmod', ['644', file.path]));

        final syncer = _tableSyncer(storage);
        await syncer.loadFromOfflineCache();
        await syncer.persistTableSnapshots(onlyTables: {'folder'});

        await Process.run('chmod', ['644', file.path]);
        expect(await file.readAsString(), equals(original));
        await syncer.dispose();
      },
    );

    test('a table that cannot be converted is not tried again until it '
        'changes', () async {
      final storage = InMemoryOfflineStorage();
      final cache = ClientCache();
      final broken = _ConvertFailingDecoder();
      cache.registerDecoder<Map<String, dynamic>>('bad', broken);
      cache.getTableByName('bad')!.loadFromSerializable([
        {'id': 'a'},
      ]);
      final syncer = MutationSyncer(
        connection: MockConnection(),
        storage: storage,
        optimisticState: OptimisticStateManager(cache),
        cache: cache,
        send: (reducerName, args, {requestId}) async =>
            throw StateError('not used'),
      );
      syncer.markSnapshotsDirty({'bad'});
      await syncer.flushPendingSnapshots();
      final attempts = broken.toJsonCalls;
      expect(attempts, greaterThan(0));

      await syncer.persistTableSnapshots(onlyTables: {'other'});
      await syncer.flushPendingSnapshots();
      expect(broken.toJsonCalls, equals(attempts));

      syncer.markSnapshotsDirty({'bad'});
      await syncer.flushPendingSnapshots();
      expect(broken.toJsonCalls, greaterThan(attempts));
      await syncer.dispose();
    });

    test(
      '50 unreadable rows log one line, without the text of a row',
      () async {
        final lines = <String>[];
        final previous = SdkLogger.onLog;
        SdkLogger.onLog = (level, message) {
          if (level == 'E') lines.add(message);
        };
        addTearDown(() => SdkLogger.onLog = previous);

        final cache = ClientCache();
        cache.registerDecoder<Folder>('folder', FolderDecoder());
        final table = cache.getTableByName('folder')!;
        table.loadFromSerializable([
          for (var i = 0; i < 50; i++) {'path': 1, 'name': 'secret-row-$i'},
        ]);

        final unreadable = lines.where(
          (line) => line.contains('cannot be read'),
        );
        expect(unreadable.length, equals(1));
        expect(lines.any((line) => line.contains('secret-row')), isFalse);
      },
    );
  });
}

Future<int> _sendAfter(MockConnection connection, int countBefore) async {
  await _waitUntil(() async => connection.sentMessages.length > countBefore);
  return connection.getSentRequestId(connection.sentMessages.length - 1);
}

void _renameX(SubscriptionManager manager, String from, String to) {
  unawaited(
    manager.reducers.call(
      'rename_folder',
      Uint8List(0),
      optimisticChanges: [
        OptimisticChange.update(
          'folder',
          _folder('/a/x', from).toJson(),
          _folder('/a/x', to).toJson(),
        ),
      ],
    ),
  );
}

PendingMutation _touch(String requestId) => PendingMutation(
  requestId: requestId,
  reducerName: 'touch',
  encodedArgs: Uint8List(0),
  createdAt: DateTime.now(),
);

MutationSyncer _tableSyncer(OfflineStorage storage) {
  final cache = ClientCache();
  cache.registerDecoder<Folder>('folder', FolderDecoder());
  final syncer = MutationSyncer(
    connection: MockConnection(),
    storage: storage,
    optimisticState: OptimisticStateManager(cache),
    cache: cache,
    send: (reducerName, args, {requestId}) async =>
        throw StateError('not used'),
  );
  syncer.querySetTagResolver = (querySetId, tableName) => null;
  return syncer;
}

class _ConvertFailingDecoder extends RowDecoder<Map<String, dynamic>> {
  int toJsonCalls = 0;

  @override
  Map<String, dynamic> decode(BsatnDecoder decoder) => {};

  @override
  dynamic getPrimaryKey(Map<String, dynamic> row) => row['id'];

  @override
  bool get supportsJsonSerialization => true;

  @override
  Map<String, dynamic>? toJson(Map<String, dynamic> row) {
    toJsonCalls++;
    throw StateError('cannot convert');
  }

  @override
  Map<String, dynamic>? fromJson(Map<String, dynamic> json) => json;
}

class _FailingStorage extends InMemoryOfflineStorage {
  bool failing = false;

  @override
  Future<void> saveTableSnapshot(
    String tableName,
    List<Map<String, dynamic>> rows,
  ) async {
    if (failing && tableName == 'a') {
      throw const FileSystemException('disk full');
    }
    return super.saveTableSnapshot(tableName, rows);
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
