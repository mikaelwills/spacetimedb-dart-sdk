import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';

import '../../generated/folder.dart';
import '../../generated/note.dart';
import '../../generated/note_status.dart';
import '../../mocks/mock_connection.dart';

const _shortWait = Duration(milliseconds: 20);

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(_shortWait);
  }
}

Future<void> _waitUntil(
  Future<bool> Function() condition, {
  int attempts = 300,
}) async {
  for (var i = 0; i < attempts; i++) {
    if (await condition()) return;
    await Future<void>.delayed(_shortWait);
  }
  fail('condition not met in time');
}

Future<int> _sendAfter(MockConnection connection, int countBefore) async {
  await _waitUntil(() async => connection.sentMessages.length > countBefore);
  return connection.getSentRequestId(connection.sentMessages.length - 1);
}

void _writeFolderRowList(BsatnEncoder encoder, List<Object> folders) {
  final encodedRows = folders.map((folder) {
    final rowEncoder = BsatnEncoder();
    if (folder is Folder) {
      folder.encodeBsatn(rowEncoder);
    } else {
      (folder as Note).encodeBsatn(rowEncoder);
    }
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
  Map<String, List<Object>> rowsByTable = const {},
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

Uint8List _reducerCommittedDeleting({
  required int requestId,
  required int querySetId,
  required String tableName,
  required List<Object> deletes,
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
  _writeFolderRowList(encoder, const []);
  _writeFolderRowList(encoder, deletes);
  return encoder.toBytes();
}

Note _note(int id, String content) => Note(
  id: id,
  title: 't$id',
  content: content,
  timestamp: Int64(0),
  status: const NoteStatusDraft(),
);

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
  manager.cache.registerDecoder<Note>('note', NoteDecoder());
  return manager;
}

MockConnection _connected() => MockConnection()..mockState = const Connected();

class _GatedStorage extends JsonFileStorage {
  _GatedStorage(String basePath) : super(basePath: basePath);

  final Completer<String> started = Completer<String>();
  Completer<void>? gate;
  bool _held = false;

  @override
  Future<void> saveTableSnapshot(
    String tableName,
    List<Map<String, dynamic>> rows,
  ) async {
    final gate = this.gate;
    if (gate != null && !_held) {
      _held = true;
      started.complete(tableName);
      await gate.future;
    }
    await super.saveTableSnapshot(tableName, rows);
  }
}

class _TagsUnreadableStorage extends JsonFileStorage {
  _TagsUnreadableStorage(String basePath) : super(basePath: basePath);

  @override
  Future<List<Map<String, dynamic>>?> loadTableSnapshot(String tableName) {
    if (tableName.startsWith('__tags__')) {
      throw StateError('tags file cannot be read');
    }
    return super.loadTableSnapshot(tableName);
  }
}

Future<JsonFileStorage> _openStorage(String dir) async {
  final storage = JsonFileStorage(basePath: dir);
  await storage.initialize();
  return storage;
}

Future<int> _insertThenClose(
  SubscriptionManager manager,
  MockConnection connection, {
  required String path,
  required String name,
}) async {
  final subscribed = manager.subscribe([
    "SELECT * FROM folder WHERE path = '$path'",
  ]);
  connection.simulateIncoming(_subscribeApplied(requestId: 0, querySetId: 1));
  await subscribed.timeout(const Duration(seconds: 2));

  unawaited(
    manager.reducers.call(
      'create_folder',
      Uint8List(0),
      optimisticChanges: [
        OptimisticChange.insert('folder', _folder(path, name).toJson()),
      ],
    ),
  );
  await _settle();
  final requestId = connection.getLastSentRequestId();

  manager.unsubscribe(1);
  connection.simulateIncoming(_unsubscribeApplied(requestId: 0, querySetId: 1));
  await _settle();
  return requestId;
}

Future<void> _subscribeOther(
  SubscriptionManager manager,
  MockConnection connection, {
  required int querySetId,
  required String query,
  List<Folder> rows = const [],
}) async {
  final subscribed = manager.subscribe([query]);
  connection.simulateIncoming(
    _subscribeApplied(
      requestId: 0,
      querySetId: querySetId,
      rowsByTable: {'folder': rows},
    ),
  );
  await subscribed.timeout(const Duration(seconds: 2));
  await _settle();
}

Future<SubscriptionManager> _restart(String dir) async {
  final restarted = _manager(_connected(), await _openStorage(dir));
  await restarted.loadFromOfflineCache();
  return restarted;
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

void main() {
  late Directory tempDir;
  late String dir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('offline_attack_');
    dir = tempDir.path;
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('closed-new-note', () {
    test('with no query sets in the answer, the closed note is still there '
        'after another query and a restart', () async {
      final connection = _connected();
      final manager = _manager(connection, await _openStorage(dir));
      final requestId = await _insertThenClose(
        manager,
        connection,
        path: '/a/new',
        name: 'fresh',
      );

      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: requestId),
      );
      await _settle();
      await _subscribeOther(
        manager,
        connection,
        querySetId: 2,
        query: "SELECT * FROM folder WHERE path LIKE '/b/%'",
        rows: [_folder('/b/y', 'other')],
      );
      expect(manager.cache.getTableByName('folder')!.find('/a/new'), isNotNull);

      await manager.dispose();
      final restarted = await _restart(dir);
      expect(
        restarted.cache.getTableByName('folder')!.find('/a/new')?.name,
        equals('fresh'),
      );
      await restarted.dispose();
    });

    test('when the answer holds the note for the closed set, the note is '
        'still there after another query and a restart', () async {
      final connection = _connected();
      final manager = _manager(connection, await _openStorage(dir));
      final requestId = await _insertThenClose(
        manager,
        connection,
        path: '/a/new',
        name: 'fresh',
      );

      connection.simulateIncoming(
        _reducerCommitted(
          requestId: requestId,
          querySetId: 1,
          tableName: 'folder',
          inserts: [_folder('/a/new', 'fresh')],
        ),
      );
      await _settle();
      await _subscribeOther(
        manager,
        connection,
        querySetId: 2,
        query: "SELECT * FROM folder WHERE path LIKE '/b/%'",
        rows: [_folder('/b/y', 'other')],
      );
      expect(manager.cache.getTableByName('folder')!.find('/a/new'), isNotNull);

      await manager.dispose();
      final restarted = await _restart(dir);
      expect(
        restarted.cache.getTableByName('folder')!.find('/a/new')?.name,
        equals('fresh'),
      );
      await restarted.dispose();
    });

    test('when the answer holds the note for the closed set, with another '
        'open query on the table, the note is still there after another '
        'query and a restart', () async {
      final connection = _connected();
      final manager = _manager(connection, await _openStorage(dir));
      final requestId = await _insertThenClose(
        manager,
        connection,
        path: '/a/new',
        name: 'fresh',
      );
      await _subscribeOther(
        manager,
        connection,
        querySetId: 2,
        query: "SELECT * FROM folder WHERE path LIKE '/b/%'",
        rows: [_folder('/b/y', 'other')],
      );

      connection.simulateIncoming(
        _reducerCommitted(
          requestId: requestId,
          querySetId: 1,
          tableName: 'folder',
          inserts: [_folder('/a/new', 'fresh')],
        ),
      );
      await _settle();
      await _subscribeOther(
        manager,
        connection,
        querySetId: 3,
        query: "SELECT * FROM folder WHERE path LIKE '/c/%'",
        rows: [_folder('/c/z', 'third')],
      );
      expect(manager.cache.getTableByName('folder')!.find('/a/new'), isNotNull);

      await manager.dispose();
      final restarted = await _restart(dir);
      expect(
        restarted.cache.getTableByName('folder')!.find('/a/new')?.name,
        equals('fresh'),
      );
      await restarted.dispose();
    });

    test('when the answer holds the note for the closed set, and a later '
        'edit on the note was waiting, the note is still there after another '
        'query and a restart', () async {
      final connection = _connected();
      final manager = _manager(connection, await _openStorage(dir));
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path = '/a/new'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribed.timeout(const Duration(seconds: 2));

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
      await _settle();
      final requestId = connection.getLastSentRequestId();
      _rename(manager, path: '/a/new', from: 'fresh', to: 'later');
      manager.unsubscribe(1);
      connection.simulateIncoming(
        _unsubscribeApplied(requestId: 0, querySetId: 1),
      );
      await _settle();

      connection.simulateIncoming(
        _reducerCommitted(
          requestId: requestId,
          querySetId: 1,
          tableName: 'folder',
          inserts: [_folder('/a/new', 'fresh')],
        ),
      );
      await _settle();
      final laterEdit = connection.getLastSentRequestId();
      connection.simulateIncoming(
        _reducerCommittedNoQuerySets(requestId: laterEdit),
      );
      await _settle();
      await _subscribeOther(
        manager,
        connection,
        querySetId: 2,
        query: "SELECT * FROM folder WHERE path LIKE '/b/%'",
        rows: [_folder('/b/y', 'other')],
      );
      expect(manager.cache.getTableByName('folder')!.find('/a/new'), isNotNull);

      await manager.dispose();
      final restarted = await _restart(dir);
      expect(
        restarted.cache.getTableByName('folder')!.find('/a/new'),
        isNotNull,
      );
      await restarted.dispose();
    });
  });

  group('guessed-note', () {
    test('a guessed note that an open query claims goes when the answer does '
        'not hold it', () async {
      final connection = _connected();
      final manager = _manager(connection, await _openStorage(dir));
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path = '/a/guess'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      final sentBeforeCall = connection.sentMessages.length;
      unawaited(
        manager.reducers.call(
          'create_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.insert(
              'folder',
              _folder('/a/guess', 'guess').toJson(),
            ),
          ],
        ),
      );
      await _waitUntil(
        () async =>
            manager.cache.getTableByName('folder')!.find('/a/guess') != null,
      );
      await _waitUntil(
        () async => connection.sentMessages.length > sentBeforeCall,
      );
      final requestId = connection.getLastSentRequestId();
      expect(
        manager.cache.getTableByName('folder')!.find('/a/guess'),
        isNotNull,
      );

      connection.simulateIncoming(
        _reducerCommitted(
          requestId: requestId,
          querySetId: 1,
          tableName: 'other',
        ),
      );
      await _waitUntil(
        () async =>
            manager.cache.getTableByName('folder')!.find('/a/guess') == null,
      );

      expect(manager.cache.getTableByName('folder')!.find('/a/guess'), isNull);
      await manager.dispose();
    });

    test('when the server picked another key and a later edit on the guess is '
        'rejected, the guess does not come back', () async {
      final connection = _connected();
      final storage = await _openStorage(dir);
      final manager = _manager(connection, storage);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path = '/a/guess'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(requestId: 0, querySetId: 1),
      );
      await subscribed.timeout(const Duration(seconds: 2));

      final beforeCreate = connection.sentMessages.length;
      unawaited(
        manager.reducers.call(
          'create_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.insert(
              'folder',
              _folder('/a/guess', 'guess').toJson(),
            ),
          ],
        ),
      );
      final created = await _sendAfter(connection, beforeCreate);
      final beforeRename = connection.sentMessages.length;
      _rename(manager, path: '/a/guess', from: 'guess', to: 'renamed');
      await _settle();

      connection.simulateIncoming(
        _reducerCommitted(
          requestId: created,
          querySetId: 1,
          tableName: 'folder',
          inserts: [_folder('/a/real', 'real')],
        ),
      );
      final renameSent = await _sendAfter(connection, beforeRename);
      connection.simulateIncoming(
        _reducerFailed(requestId: renameSent, message: 'no'),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isEmpty,
      );
      await _waitUntil(() async {
        final onDisk = await storage.loadTableSnapshot('folder');
        return manager.cache.getTableByName('folder')!.find('/a/guess') ==
                null &&
            !(onDisk?.any((row) => row['path'] == '/a/guess') ?? false);
      });

      expect(manager.cache.getTableByName('folder')!.find('/a/guess'), isNull);
      final onDisk = await storage.loadTableSnapshot('folder');
      expect(
        onDisk?.map((row) => row['path']) ?? const [],
        isNot(contains('/a/guess')),
      );
      await manager.dispose();
    });
  });

  group('given-up-insert', () {
    for (final edits in [1, 2]) {
      test('an insert given up with $edits edit(s) waiting, then a kill: the '
          'note is not on screen after the restart, nor in the offline copy '
          'once the edit is rejected', () async {
        final connection = _connected();
        final storage = await _openStorage(dir);
        final manager = _manager(connection, storage);
        final subscribed = manager.subscribe([
          "SELECT * FROM folder WHERE path LIKE '/a/%'",
        ]);
        connection.simulateIncoming(
          _subscribeApplied(requestId: 0, querySetId: 1),
        );
        await subscribed.timeout(const Duration(seconds: 2));

        unawaited(
          manager.reducers.call(
            'create_folder',
            Uint8List(0),
            optimisticChanges: [
              OptimisticChange.insert(
                'folder',
                _folder('/a/new', 'n1').toJson(),
              ),
            ],
          ),
        );
        await _settle();
        var sent = connection.getLastSentRequestId();
        for (var edit = 1; edit <= edits; edit++) {
          _rename(manager, path: '/a/new', from: 'n$edit', to: 'n${edit + 1}');
        }
        await _settle();

        for (var attempt = 0; attempt < 4; attempt++) {
          connection.simulateIncoming(
            _reducerFailed(requestId: sent, message: 'no'),
          );
          await _settle();
          if (attempt < 3) {
            final before = connection.sentMessages.length;
            unawaited(manager.syncPendingMutations());
            sent = await _sendAfter(connection, before);
          }
        }
        await _settle();
        await manager.dispose();

        final restarted = await _restart(dir);
        expect(
          restarted.cache.getTableByName('folder')!.find('/a/new'),
          isNull,
        );
        await restarted.dispose();
      });
    }
  });

  group('gone-note', () {
    test(
      'two edits wait on a note the server no longer has, both are rejected '
      'with a kill in between: the note is gone from screen and disk',
      () async {
        final first = _connected();
        final sessionOne = _manager(first, await _openStorage(dir));
        final subscribed = sessionOne.subscribe([
          "SELECT * FROM folder WHERE path = '/a/x'",
        ]);
        first.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subscribed.timeout(const Duration(seconds: 2));
        _rename(sessionOne, path: '/a/x', from: 'old', to: 'e1');
        _rename(sessionOne, path: '/a/x', from: 'e1', to: 'e2');
        await _settle();
        await sessionOne.dispose();

        final second = _connected();
        final sessionTwo = _manager(second, await _openStorage(dir));
        await sessionTwo.loadFromOfflineCache();
        final resubscribed = sessionTwo.subscribe([
          "SELECT * FROM folder WHERE path = '/a/x'",
        ]);
        second.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {'folder': const []},
          ),
        );
        await resubscribed.timeout(const Duration(seconds: 2));
        await _settle();
        unawaited(sessionTwo.syncPendingMutations());
        final firstSent = await _sendAfter(second, 1);
        second.simulateIncoming(
          _reducerFailed(requestId: firstSent, message: 'no'),
        );
        await _settle();
        await sessionTwo.dispose();

        final third = _connected();
        final sessionThree = _manager(third, await _openStorage(dir));
        await sessionThree.loadFromOfflineCache();
        expect(
          sessionThree.cache.getTableByName('folder')!.find('/a/x'),
          isNull,
        );
        unawaited(sessionThree.syncPendingMutations());
        final resent = await _sendAfter(third, 0);
        third.simulateIncoming(
          _reducerFailed(requestId: resent, message: 'no'),
        );
        await _waitUntil(() async {
          final pending = await (await _openStorage(dir)).getPendingMutations();
          if (pending.isNotEmpty) return false;
          if (sessionThree.cache.getTableByName('folder')!.find('/a/x') !=
              null) {
            return false;
          }
          final snapshot = await (await _openStorage(dir))
              .loadTableSnapshot('folder');
          return !(snapshot?.any((row) => row['path'] == '/a/x') ?? false);
        });

        expect(
          sessionThree.cache.getTableByName('folder')!.find('/a/x'),
          isNull,
        );
        final onDisk = await (await _openStorage(dir))
            .loadTableSnapshot('folder');
        expect(
          onDisk?.map((row) => row['path']) ?? const [],
          isNot(contains('/a/x')),
        );
        await sessionThree.dispose();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );
  });

  group('gone-note after a kill before any reject', () {
    test(
      'the server reports the note gone, the app is killed before either edit '
      'is rejected: after the restart both rejects leave it gone from screen '
      'and disk',
      () async {
        final first = _connected();
        final sessionOne = _manager(first, await _openStorage(dir));
        final subscribed = sessionOne.subscribe([
          "SELECT * FROM folder WHERE path = '/a/x'",
        ]);
        first.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subscribed.timeout(const Duration(seconds: 2));
        _rename(sessionOne, path: '/a/x', from: 'old', to: 'e1');
        _rename(sessionOne, path: '/a/x', from: 'e1', to: 'e2');
        await _settle();
        await sessionOne.dispose();

        final second = _connected();
        final sessionTwo = _manager(second, await _openStorage(dir));
        await sessionTwo.loadFromOfflineCache();
        final resubscribed = sessionTwo.subscribe([
          "SELECT * FROM folder WHERE path = '/a/x'",
        ]);
        second.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {'folder': const []},
          ),
        );
        await resubscribed.timeout(const Duration(seconds: 2));
        await _settle();
        await sessionTwo.dispose();

        final third = _connected();
        final sessionThree = _manager(third, await _openStorage(dir));
        await sessionThree.loadFromOfflineCache();
        final thirdSubscribed = sessionThree.subscribe([
          "SELECT * FROM folder WHERE path = '/a/x'",
        ]);
        third.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {'folder': const []},
          ),
        );
        await thirdSubscribed.timeout(const Duration(seconds: 2));
        await _settle();
        unawaited(sessionThree.syncPendingMutations());
        final firstSent = await _sendAfter(third, 1);
        final afterFirst = third.sentMessages.length;
        third.simulateIncoming(
          _reducerFailed(requestId: firstSent, message: 'no'),
        );
        final resent = await _sendAfter(third, afterFirst);
        third.simulateIncoming(
          _reducerFailed(requestId: resent, message: 'no'),
        );
        await _waitUntil(() async {
          final pending = await (await _openStorage(dir)).getPendingMutations();
          if (pending.isNotEmpty) return false;
          if (sessionThree.cache.getTableByName('folder')!.find('/a/x') !=
              null) {
            return false;
          }
          final snapshot = await (await _openStorage(dir))
              .loadTableSnapshot('folder');
          return !(snapshot?.any((row) => row['path'] == '/a/x') ?? false);
        });

        expect(
          sessionThree.cache.getTableByName('folder')!.find('/a/x'),
          isNull,
        );
        final onDisk = await (await _openStorage(dir))
            .loadTableSnapshot('folder');
        expect(
          onDisk?.map((row) => row['path']) ?? const [],
          isNot(contains('/a/x')),
        );
        await sessionThree.dispose();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );
  });

  group('folder delete under a waiting note edit', () {
    test(
      'D1: a note removed by a folder delete the server applied stays gone when '
      'its waiting edit is refused, after a reconnect and an offline restart',
      () async {
        final first = _connected();
        final sessionOne = _manager(first, await _openStorage(dir));
        final subscribed = sessionOne.subscribe(['SELECT * FROM note']);
        first.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'note': [_note(1, 'old')],
            },
          ),
        );
        await subscribed.timeout(const Duration(seconds: 2));
        unawaited(
          sessionOne.reducers.call(
            'edit_note',
            Uint8List(0),
            optimisticChanges: [
              OptimisticChange.update(
                'note',
                _note(1, 'old').toJson(),
                _note(1, 'edited').toJson(),
              ),
            ],
          ),
        );
        await _settle();
        await sessionOne.dispose();

        final second = _connected();
        final sessionTwo = _manager(second, await _openStorage(dir));
        await sessionTwo.loadFromOfflineCache();
        final resubscribed = sessionTwo.subscribe(['SELECT * FROM note']);
        second.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'note': [_note(1, 'old')],
            },
          ),
        );
        await resubscribed.timeout(const Duration(seconds: 2));
        await _settle();
        second.simulateIncoming(
          _reducerCommittedDeleting(
            requestId: 777,
            querySetId: 1,
            tableName: 'note',
            deletes: [_note(1, 'old')],
          ),
        );
        await _settle();
        unawaited(sessionTwo.syncPendingMutations());
        final editSent = await _sendAfter(second, 1);
        second.simulateIncoming(
          _reducerFailed(requestId: editSent, message: 'no'),
        );
        await _settle();

        expect(sessionTwo.cache.getTableByName('note')!.find(1), isNull);
        await sessionTwo.dispose();

        final third = _connected();
        final sessionThree = _manager(third, await _openStorage(dir));
        await sessionThree.loadFromOfflineCache();
        final thirdSubscribed = sessionThree.subscribe(['SELECT * FROM note']);
        third.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {'note': const []},
          ),
        );
        await thirdSubscribed.timeout(const Duration(seconds: 2));
        await _settle();

        expect(sessionThree.cache.getTableByName('note')!.find(1), isNull);
        final onDisk = await (await _openStorage(dir))
            .loadTableSnapshot('note');
        expect(onDisk?.map((row) => row['id']) ?? const [], isNot(contains(1)));
        await sessionThree.dispose();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );
  });

  group('tags-file', () {
    test('a tags file that cannot be read during one start keeps the closed '
        'notes of the table, and the tags file is not overwritten', () async {
      final connection = _connected();
      final manager = _manager(connection, await _openStorage(dir));
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path LIKE '/a/%'",
      ]);
      connection.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'closed')],
          },
        ),
      );
      await subscribed.timeout(const Duration(seconds: 2));
      manager.unsubscribe(1);
      connection.simulateIncoming(
        _unsubscribeApplied(requestId: 0, querySetId: 1),
      );
      await _settle();
      await manager.dispose();

      final tagsBefore = await (await _openStorage(dir))
          .loadTableSnapshot('__tags__folder');
      expect(tagsBefore, isNotNull);

      final unreadable = _TagsUnreadableStorage(dir);
      await unreadable.initialize();
      final startConnection = _connected();
      final startOne = _manager(startConnection, unreadable);
      await startOne.loadFromOfflineCache();
      await _subscribeOther(
        startOne,
        startConnection,
        querySetId: 1,
        query: "SELECT * FROM folder WHERE path LIKE '/b/%'",
        rows: [_folder('/b/y', 'other')],
      );
      await startOne.dispose();

      final reopened = await _openStorage(dir);
      final rows = await reopened.loadTableSnapshot('folder');
      expect(rows?.map((row) => row['path']), contains('/a/x'));
      expect(
        await reopened.loadTableSnapshot('__tags__folder'),
        equals(tagsBefore),
      );
    });
  });

  group('failure-text', () {
    test('an edit on a note the server does not have, rejected after a '
        'restart, keeps the text of that edit in the failure', () async {
      final first = _connected();
      final sessionOne = _manager(first, await _openStorage(dir));
      final subscribed = sessionOne.subscribe([
        "SELECT * FROM folder WHERE path = '/a/x'",
      ]);
      first.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {
            'folder': [_folder('/a/x', 'old')],
          },
        ),
      );
      await subscribed.timeout(const Duration(seconds: 2));
      _rename(sessionOne, path: '/a/x', from: 'old', to: 'typed');
      await _settle();
      await sessionOne.dispose();

      final second = _connected();
      final sessionTwo = _manager(second, await _openStorage(dir));
      await sessionTwo.loadFromOfflineCache();
      final resubscribed = sessionTwo.subscribe([
        "SELECT * FROM folder WHERE path = '/a/x'",
      ]);
      second.simulateIncoming(
        _subscribeApplied(
          requestId: 0,
          querySetId: 1,
          rowsByTable: {'folder': const []},
        ),
      );
      await resubscribed.timeout(const Duration(seconds: 2));
      await _settle();

      final failures = <MutationSyncResult>[];
      final sub = sessionTwo.onMutationSyncResult.listen(failures.add);
      unawaited(sessionTwo.syncPendingMutations());
      final sent = await _sendAfter(second, 1);
      second.simulateIncoming(_reducerFailed(requestId: sent, message: 'no'));
      await _waitUntil(() async => failures.isNotEmpty);
      await sub.cancel();

      final changes = failures.single.optimisticChanges!;
      expect(changes.single.newRowJson?['name'], equals('typed'));
      await sessionTwo.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  group('retain-off', () {
    test(
      'with retainRowsOnUnsubscribe off, a new row whose query was closed is '
      'removed when the server confirms it',
      () async {
        final connection = _connected();
        final manager = _manager(
          connection,
          await _openStorage(dir),
          retain: false,
        );
        final requestId = await _insertThenClose(
          manager,
          connection,
          path: '/a/new',
          name: 'fresh',
        );
        connection.simulateIncoming(
          _reducerCommitted(
            requestId: requestId,
            querySetId: 1,
            tableName: 'folder',
            inserts: [_folder('/a/new', 'fresh')],
          ),
        );
        await _waitUntil(
          () async =>
              manager.cache.getTableByName('folder')!.find('/a/new') == null,
        );

        expect(manager.cache.getTableByName('folder')!.find('/a/new'), isNull);
        await manager.dispose();
      },
    );
  });

  group('dispose', () {
    test('a two-table edit discarded while the client closes leaves its old '
        'text in both tables', () async {
      final storage = _GatedStorage(dir);
      await storage.initialize();
      final connection = _connected();
      final manager = _manager(connection, storage);
      final subscribed = manager.subscribe([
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
      await subscribed.timeout(const Duration(seconds: 2));

      final oldNote = Note(
        id: 1,
        title: 'old',
        content: 'old',
        timestamp: Int64(0),
        status: const NoteStatusDraft(),
      );
      final newNote = Note(
        id: 1,
        title: 'rejected',
        content: 'rejected',
        timestamp: Int64(0),
        status: const NoteStatusDraft(),
      );
      manager.cache.getTableByName('note')!.insertRow(oldNote);
      unawaited(
        manager.reducers.call(
          'rename_both',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.update(
              'folder',
              _folder('/a/x', 'old').toJson(),
              _folder('/a/x', 'rejected').toJson(),
            ),
            OptimisticChange.update('note', oldNote.toJson(), newNote.toJson()),
          ],
        ),
      );
      await _waitUntil(
        () async => (await storage.getPendingMutations()).isNotEmpty,
      );
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      final sent = connection.getLastSentRequestId();
      storage.gate = Completer<void>();
      connection.simulateIncoming(
        _reducerFailed(requestId: sent, message: 'no'),
      );
      final heldTable = await storage.started.future;
      expect(heldTable, isNotNull);

      final closing = manager.dispose();
      storage.gate!.complete();
      await closing;

      final reopened = await _openStorage(dir);
      final folderRows = await reopened.loadTableSnapshot('folder');
      final noteRows = await reopened.loadTableSnapshot('note');
      expect(folderRows?.map((row) => row['name']), contains('old'));
      expect(
        folderRows?.map((row) => row['name']),
        isNot(contains('rejected')),
      );
      expect(noteRows?.map((row) => row['title']), contains('old'));
      expect(noteRows?.map((row) => row['title']), isNot(contains('rejected')));
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  group('timeout-delay', () {
    test('a send that times out, with an earlier sync request and another edit '
        'made meanwhile, sends nothing before the retry delay', () async {
      final connection = _connected();
      final manager = _manager(connection, await _openStorage(dir));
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

      _rename(manager, path: '/a/x', from: 'server', to: 'a1');
      final sentA1 = await _sendAfter(connection, 1);
      unawaited(manager.syncPendingMutations());
      connection.simulateIncoming(
        _reducerCommitted(
          requestId: sentA1,
          querySetId: 1,
          tableName: 'folder',
          inserts: [_folder('/a/x', 'a1')],
        ),
      );
      await _settle();

      final beforeB1 = connection.sentMessages.length;
      _rename(manager, path: '/a/x', from: 'a1', to: 'b1');
      await _sendAfter(connection, beforeB1);
      _rename(manager, path: '/a/x', from: 'b1', to: 'c1');
      final countAtSend = connection.sentMessages.length;
      await Future<void>.delayed(const Duration(milliseconds: 2000));
      expect(connection.sentMessages.length, equals(countAtSend));
      await manager.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('an update with an unreadable row that times out leaves the next edit '
        'waiting for the retry delay', () async {
      final connection = _connected();
      final manager = _manager(connection, await _openStorage(dir));
      manager.reducers.defaultTimeout = const Duration(milliseconds: 100);
      final subscribed = manager.subscribe([
        "SELECT * FROM folder WHERE path = '/a/x'",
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
      await subscribed.timeout(const Duration(seconds: 2));

      final before = connection.sentMessages.length;
      unawaited(
        manager.reducers.call(
          'rename_folder',
          Uint8List(0),
          optimisticChanges: [
            OptimisticChange.update('folder', _folder('/a/x', 'old').toJson(), {
              'path': '/a/x',
              'name': 'bad',
              'createdAt': 'not a number',
            }),
          ],
        ),
      );
      await _sendAfter(connection, before);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final sentAtTimeout = connection.sentMessages.length;
      _rename(manager, path: '/a/x', from: 'old', to: 'later');
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      expect(connection.sentMessages.length, equals(sentAtTimeout));
      await manager.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));
  });

  group('no-hold-back', () {
    test(
      'a waiting edit on a note the server does not have does not hold back '
      'an edit on another note, while a new note waits for its row',
      () async {
        final first = _connected();
        final sessionOne = _manager(first, await _openStorage(dir));
        final subX = sessionOne.subscribe([
          "SELECT * FROM folder WHERE path = '/a/x'",
        ]);
        first.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subX.timeout(const Duration(seconds: 2));
        final subY = sessionOne.subscribe([
          "SELECT * FROM folder WHERE path = '/a/y'",
        ]);
        first.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 2,
            rowsByTable: {
              'folder': [_folder('/a/y', 'old')],
            },
          ),
        );
        await subY.timeout(const Duration(seconds: 2));

        unawaited(
          sessionOne.reducers.call(
            'create_folder',
            Uint8List(0),
            optimisticChanges: [
              OptimisticChange.insert(
                'folder',
                _folder('/a/n', 'new').toJson(),
              ),
            ],
          ),
        );
        _rename(sessionOne, path: '/a/x', from: 'old', to: 'e1');
        _rename(sessionOne, path: '/a/y', from: 'old', to: 'e2');
        await _settle();
        await sessionOne.dispose();

        final second = _connected();
        final sessionTwo = _manager(second, await _openStorage(dir));
        await sessionTwo.loadFromOfflineCache();
        final subX2 = sessionTwo.subscribe([
          "SELECT * FROM folder WHERE path = '/a/x'",
        ]);
        second.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {'folder': const []},
          ),
        );
        await subX2.timeout(const Duration(seconds: 2));
        final subY2 = sessionTwo.subscribe([
          "SELECT * FROM folder WHERE path = '/a/y'",
        ]);
        second.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 2,
            rowsByTable: {
              'folder': [_folder('/a/y', 'old')],
            },
          ),
        );
        await subY2.timeout(const Duration(seconds: 2));

        unawaited(sessionTwo.syncPendingMutations());
        final insert = await _sendAfter(second, 2);
        second.simulateIncoming(
          _reducerFailed(requestId: insert, message: 'no'),
        );
        final renameX = await _sendAfter(second, 3);
        second.simulateIncoming(
          _reducerCommitted(
            requestId: renameX,
            querySetId: 1,
            tableName: 'folder',
            inserts: [_folder('/a/x', 'e1')],
          ),
        );
        final renameY = await _sendAfter(second, 4);
        expect(renameY, isNotNull);
        second.simulateIncoming(
          _reducerCommitted(
            requestId: renameY,
            querySetId: 2,
            tableName: 'folder',
            inserts: [_folder('/a/y', 'e2')],
          ),
        );
        await _settle();
        await sessionTwo.dispose();
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );
  });

  group('stored values', () {
    test('a stored value that is not an object is skipped and the rows around '
        'it load', () async {
      final storage = await _openStorage(dir);
      await File('$dir/table_folder.json')
          .writeAsString(jsonEncode([1, _folder('/a/x', 'kept').toJson()]));
      final rows = await storage.loadTableSnapshot('folder');
      expect(rows?.map((row) => row['path']), equals(['/a/x']));
    });
  });

  group('confirmed-edit', () {
    Future<_GatedStorage> gatedSessionOne() async {
      final storage = _GatedStorage(dir);
      await storage.initialize();
      return storage;
    }

    for (final answer in ['no-query-sets', 'empty-query-set']) {
      test('an update confirmed with a $answer answer is saved: the next '
          'offline start shows its text', () async {
        final first = _connected();
        final storageOne = await gatedSessionOne();
        final sessionOne = _manager(first, storageOne);
        final subscribed = sessionOne.subscribe([
          "SELECT * FROM folder WHERE path = '/a/x'",
        ]);
        first.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subscribed.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        storageOne.gate = Completer<void>();
        _rename(sessionOne, path: '/a/x', from: 'old', to: 'e1');
        await _settle();

        final second = _connected();
        final sessionTwo = _manager(second, await _openStorage(dir));
        final reader = await _openStorage(dir);
        await sessionTwo.loadFromOfflineCache();
        unawaited(sessionTwo.syncPendingMutations());
        final sent = await _sendAfter(second, 0);
        second.simulateIncoming(
          answer == 'no-query-sets'
              ? _reducerCommittedNoQuerySets(requestId: sent)
              : _reducerCommitted(
                  requestId: sent,
                  querySetId: 1,
                  tableName: 'folder',
                ),
        );
        await _waitUntil(() async => sessionTwo.syncState.pendingCount == 0);
        await _waitUntil(() async {
          final snapshot = await reader.loadTableSnapshot('folder');
          return snapshot?.any(
                (row) => row['path'] == '/a/x' && row['name'] == 'e1',
              ) ??
              false;
        }, attempts: 1500);
        final onDiskAfterConfirm = await reader.loadTableSnapshot('folder');
        expect(
          onDiskAfterConfirm?.firstWhere(
            (row) => row['path'] == '/a/x',
            orElse: () => const {},
          )['name'],
          'e1',
        );

        final third = await _restart(dir);
        expect(third.cache.getTableByName('folder')!.find('/a/x')?.name, 'e1');
        await third.dispose();
        await sessionTwo.dispose();
      }, timeout: const Timeout(Duration(seconds: 30)));

      test('a delete confirmed with a $answer answer is saved: the note stays '
          'gone after the next offline start', () async {
        final first = _connected();
        final storageOne = await gatedSessionOne();
        final sessionOne = _manager(first, storageOne);
        final subscribed = sessionOne.subscribe([
          "SELECT * FROM folder WHERE path = '/a/x'",
        ]);
        first.simulateIncoming(
          _subscribeApplied(
            requestId: 0,
            querySetId: 1,
            rowsByTable: {
              'folder': [_folder('/a/x', 'old')],
            },
          ),
        );
        await subscribed.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        storageOne.gate = Completer<void>();
        unawaited(
          sessionOne.reducers.call(
            'delete_folder',
            Uint8List(0),
            optimisticChanges: [
              OptimisticChange.delete(
                'folder',
                _folder('/a/x', 'old').toJson(),
              ),
            ],
          ),
        );
        await _settle();

        final second = _connected();
        final sessionTwo = _manager(second, await _openStorage(dir));
        final reader = await _openStorage(dir);
        await sessionTwo.loadFromOfflineCache();
        unawaited(sessionTwo.syncPendingMutations());
        final sent = await _sendAfter(second, 0);
        second.simulateIncoming(
          answer == 'no-query-sets'
              ? _reducerCommittedNoQuerySets(requestId: sent)
              : _reducerCommitted(
                  requestId: sent,
                  querySetId: 1,
                  tableName: 'folder',
                ),
        );
        await _waitUntil(() async => sessionTwo.syncState.pendingCount == 0);
        await _waitUntil(() async {
          final snapshot = await reader.loadTableSnapshot('folder');
          return !(snapshot?.any((row) => row['path'] == '/a/x') ?? false);
        }, attempts: 1500);
        final onDiskAfterConfirm = await reader.loadTableSnapshot('folder');
        expect(
          onDiskAfterConfirm?.map((row) => row['path']) ?? const [],
          isNot(contains('/a/x')),
        );

        final third = await _restart(dir);
        expect(third.cache.getTableByName('folder')!.find('/a/x'), isNull);
        await third.dispose();
        await sessionTwo.dispose();
      }, timeout: const Timeout(Duration(seconds: 30)));
    }
  });
}
