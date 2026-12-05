import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';
import 'package:spacetimedb_sdk/src/offline/impl/json_file_storage.dart';
import 'package:spacetimedb_sdk/src/offline/pending_mutation.dart';

import '../../mocks/mock_connection.dart';

const _timeout = Duration(seconds: 2);

PendingMutation _mutation(String requestId) => PendingMutation(
  requestId: requestId,
  reducerName: 'create_note',
  encodedArgs: Uint8List.fromList([1, 2, 3]),
  createdAt: DateTime.now(),
);

void main() {
  late Directory tempDir;
  late JsonFileStorage storage;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('caller_owned_storage_');
    storage = JsonFileStorage(basePath: tempDir.path);
    await storage.initialize().timeout(_timeout);
  });

  tearDown(() async {
    await storage.dispose();
    await tempDir.delete(recursive: true);
  });

  test(
    'disposing a subscription manager leaves the storage it was given usable '
    'for the next client',
    () async {
      final first = SubscriptionManager(
        MockConnection(),
        offlineStorage: storage,
      );
      await first.dispose().timeout(_timeout);

      final second = SubscriptionManager(
        MockConnection(),
        offlineStorage: storage,
      );
      await storage
          .enqueueMutation(_mutation('after-dispose'))
          .timeout(_timeout);
      final pending = await storage.getPendingMutations().timeout(_timeout);

      expect(pending.map((m) => m.requestId), contains('after-dispose'));
      await second.dispose().timeout(_timeout);
    },
  );
}
