import 'package:test/test.dart';
import 'package:spacetimedb_sdk/spacetimedb_sdk.dart';

import '../../mocks/silent_socket.dart';

void main() {
  test('disconnect after a socket error closes the socket and keeps reconnect '
      'off', () async {
    final sockets = <SilentWebSocketChannel>[];

    final connection = SpacetimeDbConnection(
      host: 'localhost:3000',
      database: 'notesdb',
      config: const ConnectionConfig(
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
    addTearDown(connection.dispose);

    await connection.connect();
    sockets.single.fail(StateError('socket reset'));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(connection.state, isA<Disconnected>());

    await connection.disconnect();
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(sockets.single.closeCalls, 1);
    expect(sockets, hasLength(1));
    expect(connection.state, isA<Disconnected>());
  });
}
