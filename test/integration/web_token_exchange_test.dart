import 'package:spacetimedb_sdk/codegen.dart';
import 'package:spacetimedb_sdk/src/connection/spacetimedb_connection.dart'
    show closeForReconnect, forceWebTokenExchange;
import 'package:test/test.dart';

import '../generated/client.dart';
import '../helpers/integration_test_helper.dart';
import '../helpers/test_jwt.dart';

const _timeout = Duration(seconds: 10);

Future<SpacetimeDbClient> _webClient(AuthTokenStore store) async {
  final client = await SpacetimeDbClient.create(
    host: 'localhost:3000',
    database: 'notesdb',
    authStorage: store,
    config: const ConnectionConfig(
      baseReconnectDelay: Duration(milliseconds: 50),
      maxReconnectDelay: Duration(milliseconds: 50),
    ),
  );
  forceWebTokenExchange(client.connection);
  return client;
}

void main() {
  setUpAll(ensureTestEnvironment);
  tearDownAll(cleanupTestEnvironment);

  test(
    'the web path keeps the long-lived token in the store and the identity '
    'across a reconnect and a restart',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final store = InMemoryTokenStore();
      final first = await SpacetimeDbClient.create(
        host: 'localhost:3000',
        database: 'notesdb',
        authStorage: store,
      );
      await first.connect();
      await first.subscriptions.onInitialConnection.first.timeout(_timeout);
      final longLived = await store.loadToken();
      final identity = first.identity;
      await first.disconnect();
      expect(longLived, isNotNull);

      final web = await _webClient(store);
      addTearDown(web.disconnect);
      await web.connect();
      await web.subscriptions.onInitialConnection.first.timeout(_timeout);
      await pumpEventQueue();

      expect(web.identity, identity);
      expect(await store.loadToken(), longLived);
      expect(web.connection.token, longLived);

      final reconnected = web.subscriptions.onInitialConnection.first.timeout(
        _timeout,
      );
      closeForReconnect(web.connection, 'test: force a reconnect');
      await reconnected;
      await pumpEventQueue();

      expect(web.identity, identity);
      expect(await store.loadToken(), longLived);
      await web.disconnect();

      final restarted = await _webClient(store);
      addTearDown(restarted.disconnect);
      await restarted.connect();
      await restarted.subscriptions.onInitialConnection.first.timeout(_timeout);
      expect(restarted.identity, identity);
    },
  );

  test(
    'a failed token exchange fails the connect and issues no new identity',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final now = DateTime.now();
      final store = InMemoryTokenStore();
      await store.saveToken(
        testJwt({
          'iss': 'forged',
          'sub': 'forged',
          'iat': epochSeconds(now),
          'exp': epochSeconds(now.add(const Duration(hours: 1))),
        }),
      );
      final web = await _webClient(store);
      addTearDown(web.disconnect);
      var issued = 0;
      web.subscriptions.onInitialConnection.listen((_) => issued++);

      await expectLater(
        web.connect(),
        throwsA(isA<SpacetimeDbAuthException>()),
      );
      await pumpEventQueue();

      expect(issued, 0);
      expect(web.identity, isNull);
    },
  );
}
