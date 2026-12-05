import 'package:fake_async/fake_async.dart';
import 'package:spacetimedb_sdk/spacetimedb_sdk.dart';
import 'package:test/test.dart';

import '../../mocks/controlled_socket.dart';

void main() {
  test('overlapping dials leave one open, listened socket', () {
    fakeAsync((async) {
      final sockets = <ControlledSocket>[];
      final connection = SpacetimeDbConnection(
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

      connection.connect();
      async.flushMicrotasks();
      connection.disconnect();
      connection.connect();
      async.flushMicrotasks();
      expect(sockets, hasLength(2));

      sockets[0].closeGate.complete();
      sockets[0].readyGate.complete();
      async.flushMicrotasks();
      sockets[1].readyGate.complete();
      async.flushMicrotasks();

      expect(connection.state, isA<Connected>());
      expect(sockets[0].closeCalls, greaterThan(0));
      expect(sockets[0].hasListener, isFalse);
      expect(sockets[1].closeCalls, 0);
      expect(sockets[1].hasListener, isTrue);
    });
  });
}
