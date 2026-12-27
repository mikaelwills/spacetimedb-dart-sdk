import 'dart:async';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';

import '../../generated/folder.dart';
import '../../generated/note.dart';
import '../../generated/note_status.dart';
import '../../mocks/mock_connection.dart';

const _timeout = Duration(seconds: 2);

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

Uint8List _reducerResultFailed({
  required int requestId,
  required String message,
}) {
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

Uint8List _subscriptionError({required int querySetId}) {
  final encoder = BsatnEncoder();
  encoder.writeU8(0);
  encoder.writeU8(3);
  encoder.writeOption<int>(0, (v) => encoder.writeU32(v));
  encoder.writeU32(querySetId);
  encoder.writeString('boom');
  return encoder.toBytes();
}

Uint8List _transactionUpdate({
  required int querySetId,
  required String tableName,
  List<Folder> deletes = const [],
}) {
  final encoder = BsatnEncoder();
  encoder.writeU8(0);
  encoder.writeU8(4);
  encoder.writeU32(1);
  encoder.writeU32(querySetId);
  encoder.writeU32(1);
  encoder.writeString(tableName);
  encoder.writeU32(1);
  encoder.writeU8(0);
  _writeFolderRowList(encoder, const []);
  _writeFolderRowList(encoder, deletes);
  return encoder.toBytes();
}

Folder _folder(String path) =>
    Folder(path: path, name: path, createdAt: Int64(0));

class _FailingEnqueueStorage extends InMemoryOfflineStorage {
  @override
  Future<void> enqueueMutation(PendingMutation mutation) async {
    throw Exception('disk full');
  }
}

void main() {
  late MockConnection connection;
  late SubscriptionManager manager;
  late InMemoryOfflineStorage storage;
  final managers = <SubscriptionManager>[];
  final f = _folder('A');
  final other = _folder('B');

  SubscriptionManager newManager(MockConnection c) {
    final m = SubscriptionManager(c, offlineStorage: storage);
    m.cache.registerDecoder<Folder>('folder', FolderDecoder());
    m.cache.registerDecoder<Note>('note', NoteDecoder());
    managers.add(m);
    return m;
  }

  setUp(() {
    storage = InMemoryOfflineStorage();
    connection = MockConnection();
    manager = newManager(connection);
  });

  tearDown(() async {
    for (final m in managers) {
      await m.dispose();
    }
    managers.clear();
  });

  TableCache<Folder> table(SubscriptionManager m) =>
      m.cache.getTableByTypedName<Folder>('folder');

  Future<void> subscribeWith(
    SubscriptionManager m,
    MockConnection c,
    List<Folder> rows, {
    String query = 'SELECT * FROM folder',
  }) async {
    c.mockState = const Connected();
    final subscribed = m.subscribe([query]);
    c.simulateIncoming(
      _subscribeApplied(
        requestId: 0,
        querySetId: 1,
        rowsByTable: {'folder': rows},
      ),
    );
    await subscribed.timeout(_timeout);
    await pumpEventQueue();
  }

  Future<void> queueDeleteOffline(
    SubscriptionManager m,
    MockConnection c, {
    bool laterInsert = false,
  }) async {
    c.setStateSilently(const Disconnected());
    await m.reducers.call(
      'delete_folder',
      Uint8List(0),
      optimisticChanges: [OptimisticChange.delete('folder', f.toJson())],
    );
    if (laterInsert) {
      await m.reducers.call(
        'create_folder',
        Uint8List(0),
        optimisticChanges: [
          OptimisticChange.insert('folder', _folder('C').toJson()),
        ],
      );
    }
  }

  Future<(SubscriptionManager, MockConnection)> restart({
    bool laterInsert = false,
  }) async {
    await subscribeWith(manager, connection, [f, other]);
    await queueDeleteOffline(manager, connection, laterInsert: laterInsert);
    await manager.flushOfflineSnapshots();
    await manager.dispose();
    final c2 = MockConnection();
    final m2 = newManager(c2);
    await m2.loadFromOfflineCache();
    return (m2, c2);
  }

  Future<void> refuse(MockConnection c, String message) async {
    c.simulateIncoming(
      _reducerResultFailed(
        requestId: c.getLastSentRequestId(),
        message: message,
      ),
    );
    await pumpEventQueue();
  }

  test('a restarted delete waits for the answer and a real refusal brings the '
      'row back', () async {
    final (m, c) = await restart();
    expect(table(m).find('A'), isNull);
    c.mockState = const Connected();
    final subscribed = m.subscribe(['SELECT * FROM folder']);
    c.clearSent();
    unawaited(m.syncPendingMutations());
    await pumpEventQueue();
    expect(c.sentMessages, isEmpty, reason: 'nothing sent before the answer');

    c.simulateIncoming(
      _subscribeApplied(
        requestId: 0,
        querySetId: 1,
        rowsByTable: {
          'folder': [f, other],
        },
      ),
    );
    await subscribed.timeout(_timeout);
    await pumpEventQueue();
    expect(c.sentMessages, isNotEmpty, reason: 'sent after the answer');

    await refuse(c, 'permission denied');
    expect(table(m).find('A'), isNotNull);
    expect(m.syncState.recentFailures, hasLength(1));
    expect(await storage.getPendingMutations(), isEmpty);
  });

  test('a restarted delete of a row the server dropped stays away and a '
      'refusal records no failure', () async {
    final (m, c) = await restart();
    c.mockState = const Connected();
    final subscribed = m.subscribe(['SELECT * FROM folder']);
    c.clearSent();
    c.simulateIncoming(
      _subscribeApplied(
        requestId: 0,
        querySetId: 1,
        rowsByTable: {
          'folder': [other],
        },
      ),
    );
    await subscribed.timeout(_timeout);
    await pumpEventQueue();
    expect(c.sentMessages, isNotEmpty);

    final listedAfterRefusal = <bool>[];
    table(m).rows.addListener(() {
      listedAfterRefusal.add(table(m).find('A') != null);
    });
    await refuse(c, 'Folder not found');
    expect(table(m).find('A'), isNull);
    expect(listedAfterRefusal, everyElement(isFalse));
    expect(m.syncState.recentFailures, isEmpty);
    expect(await storage.getPendingMutations(), isEmpty);
  });

  test('a queued delete is held while its set is unanswered and sent once it '
      'answers', () async {
    final (m, c) = await restart(laterInsert: true);
    c.mockState = const Connected();
    final subscribed = m.subscribe(['SELECT * FROM folder']);
    c.clearSent();
    unawaited(m.syncPendingMutations());
    await pumpEventQueue();
    expect(c.sentMessages, isEmpty, reason: 'the whole queue waits');

    c.simulateIncoming(
      _subscribeApplied(
        requestId: 0,
        querySetId: 1,
        rowsByTable: {
          'folder': [other],
        },
      ),
    );
    await subscribed.timeout(_timeout);
    await pumpEventQueue();
    expect(c.sentMessages, isNotEmpty);
  });

  test('a delete of a row another device already deleted, refused for not '
      'found, records no failure', () async {
    await subscribeWith(manager, connection, [f, other]);
    await queueDeleteOffline(manager, connection);
    connection.setStateSilently(const Connected());
    connection.simulateIncoming(
      _transactionUpdate(querySetId: 1, tableName: 'folder', deletes: [f]),
    );
    await pumpEventQueue();
    connection.clearSent();
    unawaited(manager.syncPendingMutations());
    await pumpEventQueue();
    expect(connection.sentMessages, hasLength(1));

    await refuse(connection, 'Folder not found');
    expect(table(manager).find('A'), isNull);
    expect(manager.syncState.recentFailures, isEmpty);
  });

  test('a delete whose row no set can test, refused for not found, records no '
      'failure', () async {
    await subscribeWith(manager, connection, [
      f,
      other,
    ], query: 'SELECT * FROM folder WHERE name = 0xAB');
    await queueDeleteOffline(manager, connection);
    connection.setStateSilently(const Connected());
    connection.simulateIncoming(
      _transactionUpdate(querySetId: 1, tableName: 'folder', deletes: [f]),
    );
    await pumpEventQueue();
    connection.clearSent();
    unawaited(manager.syncPendingMutations());
    await pumpEventQueue();
    expect(connection.sentMessages, hasLength(1));

    await refuse(connection, 'Folder not found');
    expect(table(manager).find('A'), isNull);
    expect(manager.syncState.recentFailures, isEmpty);
  });

  test(
    'a real refusal of a live-owned row brings the row back at once',
    () async {
      await subscribeWith(manager, connection, [f, other]);
      await queueDeleteOffline(manager, connection);
      connection.setStateSilently(const Connected());
      connection.clearSent();
      unawaited(manager.syncPendingMutations());
      await pumpEventQueue();
      expect(connection.sentMessages, hasLength(1));

      await refuse(connection, 'permission denied');
      expect(table(manager).find('A'), isNotNull);
      expect(manager.syncState.recentFailures, hasLength(1));
    },
  );

  test('a delete refused while its claiming set is unanswered restores the '
      'row, and the row stays listed when that set then errors', () async {
    final (m, c) = await restart();
    c.mockState = const Connected();
    c.clearSent();
    unawaited(m.syncPendingMutations());
    await pumpEventQueue();
    expect(c.sentMessages, hasLength(1));
    final requestId = c.getLastSentRequestId();
    unawaited(m.subscribe(['SELECT * FROM folder']));
    c.simulateIncoming(
      _reducerResultFailed(requestId: requestId, message: 'denied'),
    );
    await pumpEventQueue();
    expect(table(m).find('A'), isNotNull);
    expect(m.syncState.recentFailures, hasLength(1));

    c.simulateIncoming(_subscriptionError(querySetId: 1));
    await pumpEventQueue();
    await m.flushOfflineSnapshots();
    final saved = await storage.loadTableSnapshot('folder');
    expect(table(m).find('A'), isNotNull);
    expect(saved?.map((row) => row['path']), contains('A'));
  });

  test('a refused delete of a folder and of a cached note body that no open '
      'set claims records no failure', () async {
    final body = Note(
      id: 7,
      title: 'body',
      content: '',
      timestamp: Int64(0),
      status: NoteStatusDraft(),
    ).toJson();
    await storage.saveTableSnapshot('note', [body]);
    await manager.loadFromOfflineCache();
    await subscribeWith(manager, connection, [f, other]);
    connection.setStateSilently(const Disconnected());
    await manager.reducers.call(
      'delete_folder',
      Uint8List(0),
      optimisticChanges: [
        OptimisticChange.delete('folder', f.toJson()),
        OptimisticChange.delete('note', body),
      ],
    );
    await manager.flushOfflineSnapshots();
    await manager.dispose();

    final c2 = MockConnection();
    final m2 = newManager(c2);
    await m2.loadFromOfflineCache();
    c2.mockState = const Connected();
    final subscribed = m2.subscribe(['SELECT * FROM folder']);
    c2.clearSent();
    unawaited(m2.syncPendingMutations());
    await pumpEventQueue();
    c2.simulateIncoming(
      _subscribeApplied(
        requestId: 0,
        querySetId: 1,
        rowsByTable: {
          'folder': [other],
        },
      ),
    );
    await subscribed.timeout(_timeout);
    await pumpEventQueue();
    expect(c2.sentMessages, hasLength(1));

    await refuse(c2, 'Folder not found');
    expect(table(m2).find('A'), isNull);
    expect(
      m2.cache.getTableByTypedName<Note>('note').find(7),
      isNotNull,
      reason: 'the body is restored, no set can ever report it gone',
    );
    expect(m2.syncState.recentFailures, isEmpty);
  });

  test(
    'a change queued after a waiting delete goes out after the answer, and a '
    'real refusal leaves the saved copy with the row',
    () async {
      final (m, c) = await restart(laterInsert: true);
      c.mockState = const Connected();
      final subscribed = m.subscribe(['SELECT * FROM folder']);
      c.clearSent();
      unawaited(m.syncPendingMutations());
      await pumpEventQueue();
      expect(c.sentMessages, isEmpty);

      c.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [f, other],
          },
        ),
      );
      await subscribed.timeout(_timeout);
      await pumpEventQueue();
      expect(
        c.sentMessages,
        hasLength(1),
        reason: 'only the delete goes first',
      );

      await refuse(c, 'permission denied');
      unawaited(m.syncPendingMutations());
      await pumpEventQueue();
      expect(c.sentMessages, hasLength(2), reason: 'the insert follows');
      expect(table(m).find('A'), isNotNull);
      await m.flushOfflineSnapshots();
      final saved = await storage.loadTableSnapshot('folder');
      expect(saved?.map((row) => row['path']), containsAll(['A', 'B']));
    },
  );

  test('a waiting delete whose first connection drops before the answer never '
      'lists the row once the reconnect leaves it out', () async {
    final (m, c) = await restart();
    c.mockState = const Connected();
    unawaited(
      m.subscribe(['SELECT * FROM folder']).then((_) {}, onError: (_) {}),
    );
    await pumpEventQueue();
    c.clearSent();
    unawaited(m.syncPendingMutations());
    await pumpEventQueue();
    expect(c.sentMessages, isEmpty);

    c.setStateSilently(const Disconnected());
    await pumpEventQueue();
    c.mockState = const Connected();
    final listedAfterRefusal = <bool>[];
    table(m).rows.addListener(() {
      listedAfterRefusal.add(table(m).find('A') != null);
    });
    c.clearSent();
    c.simulateIncoming(
      _subscribeApplied(
        requestId: 0,
        querySetId: 1,
        rowsByTable: {
          'folder': [other],
        },
      ),
    );
    await pumpEventQueue();
    unawaited(m.syncPendingMutations());
    await pumpEventQueue();
    expect(
      c.sentMessages,
      isNotEmpty,
      reason: 'the delete goes after the answer',
    );

    await refuse(c, 'Folder not found');
    expect(table(m).find('A'), isNull);
    expect(listedAfterRefusal, everyElement(isFalse));
    expect(m.syncState.recentFailures, isEmpty);
  });

  test('a delete whose queue save fails after a drop during a reconnect brings '
      'the row back at once', () async {
    final failing = _FailingEnqueueStorage();
    final c = MockConnection();
    final m = SubscriptionManager(c, offlineStorage: failing);
    m.cache.registerDecoder<Folder>('folder', FolderDecoder());
    managers.add(m);
    await subscribeWith(m, c, [f, other]);
    c.setStateSilently(const Disconnected());
    await pumpEventQueue();
    c.mockState = const Connected();
    c.setStateSilently(const Disconnected());

    await expectLater(
      m.reducers.call(
        'delete_folder',
        Uint8List(0),
        optimisticChanges: [OptimisticChange.delete('folder', f.toJson())],
      ),
      throwsA(isA<Exception>()),
    );
    expect(table(m).find('A'), isNotNull);
    expect(m.syncState.recentFailures, isEmpty);
  });

  test('a real refusal with no set open brings the row back and records one '
      'failure', () async {
    final (m, c) = await restart();
    c.mockState = const Connected();
    c.clearSent();
    unawaited(m.syncPendingMutations());
    await pumpEventQueue();
    await refuse(c, 'permission denied');
    expect(table(m).find('A'), isNotNull);
    expect(m.syncState.recentFailures, hasLength(1));
  });

  test('a real refusal after the claiming set errored brings the row back and '
      'records one failure', () async {
    final (m, c) = await restart();
    c.mockState = const Connected();
    unawaited(
      m.subscribe(['SELECT * FROM folder']).then((_) {}, onError: (_) {}),
    );
    c.simulateIncoming(_subscriptionError(querySetId: 1));
    await pumpEventQueue();
    c.clearSent();
    unawaited(m.syncPendingMutations());
    await pumpEventQueue();
    expect(c.sentMessages, hasLength(1));
    await refuse(c, 'permission denied');
    expect(table(m).find('A'), isNotNull);
    expect(m.syncState.recentFailures, hasLength(1));
  });

  test('a real refusal of a row that no testable set claims brings the row '
      'back and records one failure', () async {
    await subscribeWith(manager, connection, [
      f,
      other,
    ], query: 'SELECT * FROM folder WHERE name = 0xAB');
    await queueDeleteOffline(manager, connection);
    connection.setStateSilently(const Connected());
    connection.clearSent();
    unawaited(manager.syncPendingMutations());
    await pumpEventQueue();
    await refuse(connection, 'permission denied');
    expect(table(manager).find('A'), isNotNull);
    expect(manager.syncState.recentFailures, hasLength(1));
  });
}
