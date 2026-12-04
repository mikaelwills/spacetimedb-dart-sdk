import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';

import '../../helpers/reconnect_replay.dart';
import '../../mocks/mock_connection.dart';

const _timeout = Duration(seconds: 30);
const _unsubscribeTag = 1;

Uint8List _subscribeApplied(int querySetId) {
  final encoder = BsatnEncoder();
  encoder.writeU8(0);
  encoder.writeU8(1);
  encoder.writeU32(0);
  encoder.writeU32(querySetId);
  encoder.writeU32(0);
  return encoder.toBytes();
}

void main() {
  late MockConnection mockConnection;
  late SubscriptionManager subscriptionManager;

  setUp(() async {
    mockConnection = MockConnection();
    subscriptionManager = SubscriptionManager(mockConnection);
    await mockConnection.connect();
  });

  tearDown(() async {
    await subscriptionManager.dispose();
  });

  Future<int> subscribe(String table) async {
    final pending = subscriptionManager.subscribe(['SELECT * FROM $table']);
    final querySetId = subscriptionManager.subscriptionsByQuerySetId.keys.last;
    mockConnection.simulateIncoming(_subscribeApplied(querySetId));
    await pending.timeout(_timeout);
    return querySetId;
  }

  Future<void> reconnect() async {
    await mockConnection.disconnect();
    await pumpEventQueue();
    await mockConnection.connect();
    await pumpEventQueue();
  }

  int unsubscribesSentSince(int index) => sentWithTag(
    mockConnection.sentMessages.skip(index),
    _unsubscribeTag,
  ).length;

  test('a set forgotten while offline is not unsubscribed on the new '
      'socket', () async {
    await subscribe('a');
    final forgotten = await subscribe('b');
    await subscribe('c');

    await mockConnection.disconnect();
    await pumpEventQueue();
    subscriptionManager.forgetQuerySet(forgotten);
    await mockConnection.connect();
    await pumpEventQueue();
    final sentAfterReconnect = mockConnection.sentMessages.length;

    subscriptionManager.unsubscribe(forgotten);

    expect(unsubscribesSentSince(sentAfterReconnect), 0);
  });

  test('a set forgotten on a socket that then closed is not unsubscribed on '
      'the next socket', () async {
    final forgotten = await subscribe('a');
    subscriptionManager.forgetQuerySet(forgotten);

    await reconnect();
    final sentAfterReconnect = mockConnection.sentMessages.length;
    subscriptionManager.unsubscribe(forgotten);

    expect(unsubscribesSentSince(sentAfterReconnect), 0);
  });

  test('a set forgotten on the live socket is still unsubscribed on that '
      'socket', () async {
    final forgotten = await subscribe('a');
    subscriptionManager.forgetQuerySet(forgotten);
    final sentBefore = mockConnection.sentMessages.length;

    subscriptionManager.unsubscribe(forgotten);

    expect(unsubscribesSentSince(sentBefore), 1);
  });

  test(
    'a set the reconnect replayed is unsubscribed on the new socket',
    () async {
      final live = await subscribe('a');

      await reconnect();
      final sentAfterReconnect = mockConnection.sentMessages.length;
      subscriptionManager.unsubscribe(live);

      expect(unsubscribesSentSince(sentAfterReconnect), 1);
    },
  );
}
