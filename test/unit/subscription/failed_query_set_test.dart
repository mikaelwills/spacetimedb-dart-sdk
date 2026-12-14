import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:spacetimedb_sdk/codegen.dart';

import '../../mocks/mock_connection.dart';

const _timeout = Duration(seconds: 2);
const _badTableError = '`bad_table` is not a valid table';
const _unparseableError = 'server exploded';

const _uncompressed = 0;
const _subscribeAppliedTag = 1;
const _subscriptionErrorTag = 3;
const _anyRequestId = 0;
const _noTables = 0;

BsatnEncoder _frame(int tag) => BsatnEncoder()
  ..writeU8(_uncompressed)
  ..writeU8(tag);

Uint8List _subscribeApplied(int querySetId) {
  final encoder = _frame(_subscribeAppliedTag);
  encoder.writeU32(_anyRequestId);
  encoder.writeU32(querySetId);
  encoder.writeU32(_noTables);
  return encoder.toBytes();
}

Uint8List _subscriptionError(int querySetId, String error) {
  final encoder = _frame(_subscriptionErrorTag);
  encoder.writeOption<int>(null, (v) => encoder.writeU32(v));
  encoder.writeU32(querySetId);
  encoder.writeString(error);
  return encoder.toBytes();
}

void main() {
  late MockConnection connection;
  late SubscriptionManager manager;

  setUp(() {
    connection = MockConnection();
    manager = SubscriptionManager(connection);
  });

  tearDown(() async {
    await manager.dispose();
  });

  Future<void> subscribeThen(List<String> queries, List<Uint8List> frames) {
    final subscribed = manager.subscribe(queries);
    frames.forEach(connection.simulateIncoming);
    return subscribed.timeout(_timeout);
  }

  test('a set whose every query errors is failed', () async {
    await subscribeThen(
      ['SELECT * FROM bad_table'],
      [_subscriptionError(1, _badTableError)],
    );

    expect(manager.isQuerySetFailed(1), isTrue);
  });

  test('a set with an unparseable error is failed', () async {
    await subscribeThen(
      ['SELECT * FROM notes'],
      [_subscriptionError(1, _unparseableError)],
    );

    expect(manager.isQuerySetFailed(1), isTrue);
  });

  test('an applied set is not failed', () async {
    await subscribeThen(['SELECT * FROM notes'], [_subscribeApplied(1)]);

    expect(manager.isQuerySetFailed(1), isFalse);
  });

  test('a partly refused set that applies is not failed', () async {
    await subscribeThen(
      ['SELECT * FROM bad_table', 'SELECT * FROM notes'],
      [_subscriptionError(1, _badTableError), _subscribeApplied(1)],
    );

    expect(manager.isQuerySetFailed(1), isFalse);
  });

  test('an unsubscribed failed set is not failed', () async {
    await subscribeThen(
      ['SELECT * FROM notes'],
      [_subscriptionError(1, _unparseableError)],
    );

    manager.unsubscribe(1);

    expect(manager.isQuerySetFailed(1), isFalse);
  });
}
