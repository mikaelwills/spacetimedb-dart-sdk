import 'package:fake_async/fake_async.dart';
import 'package:spacetimedb_sdk/spacetimedb_sdk.dart';
import 'package:test/test.dart';

import '../../mocks/controlled_socket.dart';

SpacetimeDbConnection _connection(List<ControlledSocket> sockets) =>
    SpacetimeDbConnection(
      host: 'localhost:3000',
      database: 'notesdb',
      socketFactory:
          (
            uri,
            protocols,
            headers, {
            connectTimeout = const Duration(seconds: 10),
            pingInterval,
          }) {
            final socket = ControlledSocket();
            sockets.add(socket);
            return socket;
          },
    );

void main() {
  for (final readyFirst in [true, false]) {
    test('disconnect during a dial ends Disconnected '
        '(${readyFirst ? 'ready first' : 'close first'})', () {
      fakeAsync((async) {
        final sockets = <ControlledSocket>[];
        final connection = _connection(sockets);

        connection.connect();
        async.flushMicrotasks();
        connection.disconnect();
        async.flushMicrotasks();
        final socket = sockets.single;
        if (readyFirst) {
          socket.readyGate.complete();
          async.flushMicrotasks();
          socket.closeGate.complete();
        } else {
          socket.closeGate.complete();
          async.flushMicrotasks();
          socket.readyGate.complete();
        }
        async.flushMicrotasks();

        expect(connection.state, isA<Disconnected>());
        expect(connection.isConnected, isFalse);
        expect(sockets, hasLength(1));
        expect(socket.closeCalls, greaterThan(0));
      });
    });
  }
}
