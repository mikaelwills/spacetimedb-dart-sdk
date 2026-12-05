import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:spacetimedb_sdk/spacetimedb_sdk.dart';
import 'package:test/test.dart';

import '../../mocks/silent_socket.dart';

void main() {
  test('connect() during the reconnect backoff dials once and never '
      'reports Disconnected', () {
    fakeAsync((async) {
      final sockets = <SilentWebSocketChannel>[];
      final connection = SpacetimeDbConnection(
        host: 'localhost:3000',
        database: 'notesdb',
        config: const ConnectionConfig(
          baseReconnectDelay: Duration(seconds: 5),
          maxReconnectDelay: Duration(seconds: 5),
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
      final states = <ConnectionState>[];
      final sub = connection.onStateChanged.listen(states.add);

      unawaited(connection.connect());
      async.flushMicrotasks();
      expect(connection.state, isA<Connected>());

      sockets.single.serverClose();
      async.flushMicrotasks();
      expect(connection.state, isA<Reconnecting>());
      states.clear();

      unawaited(connection.connect());
      async.flushMicrotasks();
      expect(connection.state, isA<Connected>());

      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();

      expect(sockets, hasLength(2), reason: 'one redial, not two');
      expect(states.whereType<Disconnected>(), isEmpty);
      expect(connection.state, isA<Connected>());

      sub.cancel();
      unawaited(connection.dispose());
      async.flushMicrotasks();
    });
  });
}
