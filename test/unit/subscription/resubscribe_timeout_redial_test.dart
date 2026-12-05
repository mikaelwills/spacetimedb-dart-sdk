import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';
import 'package:spacetimedb_sdk/src/connection/spacetimedb_connection.dart'
    show closeForReconnect;

import '../../mocks/silent_socket.dart';

void main() {
  test('a resubscribe with no reply for 30 s closes that socket and dials '
      'a second one', () {
    fakeAsync((async) {
      final sockets = <SilentWebSocketChannel>[];
      final connection = SpacetimeDbConnection(
        host: 'localhost:3000',
        database: 'notesdb',
        config: const ConnectionConfig(
          connectTimeout: Duration(hours: 1),
          pingInterval: Duration(hours: 1),
          pongTimeout: Duration(hours: 1),
          baseReconnectDelay: Duration(milliseconds: 20),
          maxReconnectDelay: Duration(milliseconds: 20),
        ),
        socketFactory:
            (
              uri,
              protocols,
              headers, {
              connectTimeout = const Duration(seconds: 10),
              pingInterval,
            }) {
              final socket = SilentWebSocketChannel();
              sockets.add(socket);
              return socket;
            },
      );
      final manager = SubscriptionManager(connection);

      unawaited(connection.connect());
      async.flushMicrotasks();
      expect(sockets, hasLength(1));

      unawaited(manager.subscribe(['SELECT * FROM note']));
      async.flushMicrotasks();

      closeForReconnect(connection, 'test drop');
      async.elapse(const Duration(milliseconds: 100));
      async.flushMicrotasks();

      expect(sockets, hasLength(2));
      expect(sockets[1].sent, isNotEmpty, reason: 'the replay was sent');
      expect(sockets[1].closeCalls, 0);

      async.elapse(const Duration(seconds: 29));
      expect(sockets, hasLength(2));
      expect(sockets[1].closeCalls, 0);

      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();

      expect(sockets[1].closeCalls, 1);
      expect(sockets, hasLength(3));

      unawaited(manager.dispose());
      unawaited(connection.dispose());
      async.flushMicrotasks();
    });
  });
}
