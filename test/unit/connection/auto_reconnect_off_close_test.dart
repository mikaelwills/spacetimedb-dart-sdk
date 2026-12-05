import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:spacetimedb_sdk/spacetimedb_sdk.dart';
import 'package:test/test.dart';

import '../../mocks/silent_socket.dart';

void main() {
  for (final configured in [true, false]) {
    test('auto-reconnect off (config autoReconnect: $configured): a server '
        'close goes to Disconnected', () {
      fakeAsync((async) {
        final sockets = <SilentWebSocketChannel>[];
        final connection = SpacetimeDbConnection(
          host: 'localhost:3000',
          database: 'notesdb',
          config: ConnectionConfig(autoReconnect: configured),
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
        unawaited(connection.connect());
        async.flushMicrotasks();
        connection.enableAutoReconnect(false);

        sockets.single.serverClose();
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 1));

        expect(connection.state, isA<Disconnected>());
        expect(sockets, hasLength(1), reason: 'no redial was asked for');

        unawaited(connection.dispose());
        async.flushMicrotasks();
      });
    });
  }
}
