import 'dart:typed_data';

import 'package:spacetimedb_sdk/codegen.dart';
import 'package:test/test.dart';

import '../../mocks/mock_connection.dart';

const _timeout = Duration(seconds: 30);

const _teamA = ["SELECT * FROM standing WHERE team = 'a'"];
const _teamB = ["SELECT * FROM standing WHERE team = 'b'"];
const _all = ['SELECT * FROM standing'];

void _writeRowList(BsatnEncoder encoder, List<String> rows) {
  final encoded = [
    for (final row in rows) (BsatnEncoder()..writeString(row)).toBytes(),
  ];
  encoder.writeU8(1);
  encoder.writeU32(encoded.length);
  var offset = 0;
  for (final row in encoded) {
    encoder.writeU64(Int64(offset));
    offset += row.length;
  }
  encoder.writeU32(offset);
  encoded.forEach(encoder.writeBytes);
}

Uint8List _subscribeApplied(int querySetId, List<String> rows) {
  final encoder = BsatnEncoder()
    ..writeU8(0)
    ..writeU8(1)
    ..writeU32(0)
    ..writeU32(querySetId)
    ..writeU32(1)
    ..writeString('standing');
  _writeRowList(encoder, rows);
  return encoder.toBytes();
}

Uint8List _transactionUpdate(
  int querySetId, {
  List<String> inserts = const [],
  List<String> deletes = const [],
}) {
  final encoder = BsatnEncoder()
    ..writeU8(0)
    ..writeU8(4)
    ..writeU32(1)
    ..writeU32(querySetId)
    ..writeU32(1)
    ..writeString('standing')
    ..writeU32(1)
    ..writeU8(0);
  _writeRowList(encoder, inserts);
  _writeRowList(encoder, deletes);
  return encoder.toBytes();
}

class _NoPkDecoder extends RowDecoder<String> {
  @override
  bool get hasPrimaryKey => false;

  @override
  String decode(BsatnDecoder decoder) => decoder.readString();

  @override
  dynamic getPrimaryKey(String row) => null;
}

void main() {
  late MockConnection connection;
  late SubscriptionManager manager;
  late TableCache<String> standing;
  late List<String> events;

  setUp(() async {
    connection = MockConnection();
    manager = SubscriptionManager(connection);
    manager.cache.registerDecoder<String>('standing', _NoPkDecoder());
    standing = manager.cache.getTableByTypedName<String>('standing');
    events = [];
    standing.onInsert.listen((e) => events.add('+${e.row}'));
    standing.onDelete.listen((e) => events.add('-${e.row}'));
    await connection.connect();
  });

  tearDown(() => manager.dispose());

  Future<int> subscribe(List<String> queries, List<String> rows) async {
    final pending = manager.subscribe(queries);
    final id = manager.subscriptionsByQuerySetId.keys.last;
    connection.simulateIncoming(_subscribeApplied(id, rows));
    await pending.timeout(_timeout);
    return id;
  }

  Future<void> update(
    int id, {
    List<String> inserts = const [],
    List<String> deletes = const [],
  }) async {
    connection.simulateIncoming(
      _transactionUpdate(id, inserts: inserts, deletes: deletes),
    );
    await pumpEventQueue();
  }

  group('query sets on a table without a primary key', () {
    test('a second query set keeps the rows of the first', () async {
      await subscribe(_teamA, ['a1', 'a2']);
      await subscribe(_teamB, ['b1']);

      expect(standing.rows.value, unorderedEquals(['a1', 'a2', 'b1']));
      expect(standing.count(), 3);
    });

    test('a row that two query sets match is in the table once', () async {
      await subscribe(_teamA, ['a1', 'a2']);
      await pumpEventQueue();
      events.clear();
      await subscribe(_all, ['a1', 'a2', 'b1']);
      await pumpEventQueue();

      expect(standing.rows.value, unorderedEquals(['a1', 'a2', 'b1']));
      expect(standing.iter(), hasLength(3));
      expect(events, ['+b1']);
    });

    test('each query set removes only its own rows', () async {
      final a = await subscribe(_teamA, ['a1']);
      final all = await subscribe(_all, ['a1', 'b1']);
      await pumpEventQueue();
      events.clear();

      await update(a, deletes: ['a1']);
      expect(standing.rows.value, unorderedEquals(['a1', 'b1']));
      expect(events, isEmpty);

      await update(all, deletes: ['a1'], inserts: ['b2']);
      expect(standing.rows.value, unorderedEquals(['b1', 'b2']));
      expect(events, unorderedEquals(['-a1', '+b2']));
    });

    test('a new snapshot of one query set replaces only its rows', () async {
      final a = await subscribe(_teamA, ['a1', 'a2']);
      await subscribe(_teamB, ['b1']);

      connection.simulateIncoming(_subscribeApplied(a, ['a2', 'a3']));
      await pumpEventQueue();

      expect(standing.rows.value, unorderedEquals(['a2', 'a3', 'b1']));
    });

    test('unsubscribe removes the rows that only that query set '
        'holds', () async {
      final a = await subscribe(_teamA, ['a1']);
      await subscribe(_all, ['a1', 'b1']);
      final b = await subscribe(_teamB, ['b1']);

      manager.unsubscribe(a);
      expect(standing.rows.value, unorderedEquals(['a1', 'b1']));

      final all = manager.subscriptionsByQuerySetId.keys.firstWhere(
        (id) => id != b,
      );
      manager.unsubscribe(all);
      expect(standing.rows.value, ['b1']);

      manager.unsubscribe(b);
      expect(standing.rows.value, isEmpty);
    });
  });
}
