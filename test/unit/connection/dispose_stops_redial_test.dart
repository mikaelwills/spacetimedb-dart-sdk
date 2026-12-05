import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';
import 'package:spacetimedb_sdk/spacetimedb_sdk.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../mocks/silent_socket.dart';

void main() {
  group('dispose stops the redial', () {
    late int factoryCalls;

    SpacetimeDbConnection build({required int failTimes}) {
      factoryCalls = 0;
      return SpacetimeDbConnection(
        host: 'localhost:3000',
        database: 'notesdb',
        config: const ConnectionConfig(
          autoReconnect: false,
          baseReconnectDelay: Duration(seconds: 5),
          maxReconnectDelay: Duration(seconds: 5),
          maxReconnectAttempts: 5,
          retryInitialConnect: true,
        ),
        socketFactory:
            (
              uri,
              protocols,
              headers, {
              connectTimeout = const Duration(seconds: 10),
              pingInterval,
            }) {
              factoryCalls++;
              if (factoryCalls <= failTimes) {
                throw Exception('simulated connect failure $factoryCalls');
              }
              return SilentWebSocketChannel();
            },
      );
    }

    test('connect, disconnect, dispose during the first backoff: no redial, '
        'no unhandled error', () {
      fakeAsync((async) {
        final connection = build(failTimes: 99);
        Object? connectError;
        Object? uncaught;
        runZonedGuarded(
          () {
            unawaited(
              connection.connect().catchError((Object e) => connectError = e),
            );
          },
          (Object e, StackTrace _) => uncaught = e,
        );
        async.flushMicrotasks();
        expect(factoryCalls, equals(1), reason: 'the first dial failed');

        unawaited(connection.disconnect());
        unawaited(connection.dispose());
        async.flushMicrotasks();

        async.elapse(const Duration(minutes: 1));
        async.flushMicrotasks();

        expect(
          factoryCalls,
          equals(1),
          reason: 'dispose must stop the backoff from dialing again',
        );
        expect(connectError, isA<SpacetimeDbConnectionException>());
        expect(uncaught, isNull, reason: 'nothing may throw after dispose');
      });
    });

    test('dispose while Disconnected still closes the socket and stops the '
        'retry timer', () {
      fakeAsync((async) {
        final connection = build(failTimes: 99);
        Object? connectError;
        unawaited(
          connection.connect().catchError((Object e) => connectError = e),
        );
        async.flushMicrotasks();
        expect(factoryCalls, equals(1));

        unawaited(connection.dispose());
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 1));
        async.flushMicrotasks();

        expect(factoryCalls, equals(1), reason: 'no dial after dispose');
        expect(connectError, isNotNull);
        expect(connection.state, isA<Disconnected>());
      });
    });
  });
}
