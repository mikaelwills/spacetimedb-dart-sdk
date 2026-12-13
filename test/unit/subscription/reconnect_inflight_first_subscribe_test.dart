import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';

import '../../helpers/reconnect_replay.dart';
import '../../mocks/mock_connection.dart';

void main() {
  test(
    'a first subscribe still in flight when the socket drops is sent again '
    'on the next connect, and subscriptionsReady turns true once it applies',
    () async {
      final connection = MockConnection();
      final subscriptions = SubscriptionManager(connection);
      addTearDown(() async {
        await subscriptions.dispose();
      });

      await connection.connect();
      await pumpEventQueue();
      final firstSubscribe = subscriptions.subscribe(['SELECT * FROM notes']);
      await pumpEventQueue();
      expect(connection.sentMessages, hasLength(1));
      expect(subscribeQuerySetId(connection.sentMessages.single), 1);
      expect(subscriptions.subscriptionsReady.value, isFalse);

      await connection.disconnect();
      await firstSubscribe.timeout(const Duration(seconds: 2));

      connection.clearSent();
      await connection.connect();
      await pumpEventQueue();

      final resentSetIds = {
        ...sentWithTag(
          connection.sentMessages,
          subscribeTag,
        ).map(subscribeQuerySetId),
        ...sentWithTag(
          connection.sentMessages,
          subscribeBatchTag,
        ).expand(batchQuerySetIds),
      };
      expect(
        resentSetIds,
        isNotEmpty,
        reason: 'the in-flight subscribe was not re-sent after reconnect',
      );
      expect(resentSetIds, contains(1));

      answerReconnectReplay(connection, applied: {1: queryRows({})});
      await pumpEventQueue();
      expect(subscriptions.subscriptionsReady.value, isTrue);
    },
  );
}
