import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:spacetimedb_sdk/spacetimedb_sdk.dart';
import 'package:test/test.dart';

import '../../mocks/silent_socket.dart';

const _config = ConnectionConfig(
  connectTimeout: Duration(seconds: 8),
  baseReconnectDelay: Duration(seconds: 1),
  maxReconnectDelay: Duration(seconds: 1),
);

SpacetimeDbConnection _connection(List<SilentWebSocketChannel> sockets) =>
    SpacetimeDbConnection(
      host: 'localhost:3000',
      database: 'notesdb',
      config: _config,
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

void main() {
  test(
    'a silent socket is declared dead after connectTimeout and redialled',
    () {
      fakeAsync((async) {
        final sockets = <SilentWebSocketChannel>[];
        final connection = _connection(sockets);
        connection.connect();
        async.flushMicrotasks();
        expect(connection.state, isA<Connected>());

        final states = <ConnectionState>[];
        connection.onStateChanged.listen(states.add);
        async.elapse(const Duration(seconds: 9));
        async.flushMicrotasks();

        expect(states.whereType<Reconnecting>(), isNotEmpty);
        expect(sockets, hasLength(2));
        expect(sockets.first.closeCalls, 1);
      });
    },
  );

  test('a send held before the first frame never reaches any sink', () {
    fakeAsync((async) {
      final sockets = <SilentWebSocketChannel>[];
      final connection = _connection(sockets);
      connection.connect();
      async.flushMicrotasks();

      connection.send(Uint8List.fromList([1, 2, 3]));
      async.elapse(const Duration(seconds: 9));
      sockets.first.deliver(Uint8List.fromList([9]));
      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      sockets.last.deliver(Uint8List.fromList([9]));
      async.flushMicrotasks();

      expect(sockets, hasLength(2));
      for (final socket in sockets) {
        expect(socket.sent, isEmpty);
      }
    });
  });
}
