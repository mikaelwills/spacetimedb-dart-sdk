import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:spacetimedb_sdk/codegen.dart';
import 'package:spacetimedb_sdk/protocol.dart';
import 'package:spacetimedb_sdk/src/subscription/query_set_tags.dart';
import 'package:spacetimedb_sdk/src/subscription/subscription_manager.dart';

class _StringDecoder extends RowDecoder<String> {
  @override
  String decode(BsatnDecoder decoder) => decoder.readString();

  @override
  dynamic getPrimaryKey(String row) => row;

  @override
  bool get supportsJsonSerialization => true;

  @override
  Map<String, dynamic>? toJson(String row) => {'v': row};

  @override
  String? fromJson(Map<String, dynamic> json) {
    final value = json['v'];
    return value is String ? value : '';
  }
}

Uint8List _encodeRow(String row) {
  final encoder = BsatnEncoder();
  encoder.writeString(row);
  return encoder.toBytes();
}

BsatnRowList _rowList(List<String> rows) {
  if (rows.isEmpty) return BsatnRowList.empty();
  final encoded = rows.map(_encodeRow).toList();
  final offsets = <int>[];
  var offset = 0;
  for (final row in encoded) {
    offsets.add(offset);
    offset += row.length;
  }
  final combined = Uint8List(offset);
  var write = 0;
  for (final row in encoded) {
    combined.setRange(write, write + row.length, row);
    write += row.length;
  }
  return BsatnRowList(
    sizeHint: RowSizeHint.rowOffsets(offsets),
    rowsData: combined,
  );
}

EventContext get _ctx =>
    EventContext(myConnectionId: null, event: UnknownTransactionEvent());

int _tagOf(String query) => SubscriptionManager.computeQuerySetHash([query]);

String _queryFor(String row) => "SELECT * FROM note WHERE v = '$row'";

void main() {
  group('QuerySetTags', () {
    test('a row keeps the tag of the query that matched it', () {
      final queries = [_queryFor('a'), _queryFor('b')];
      final tags = QuerySetTags.forTable(queries, 'note');

      expect(tags.tagsForRow({'v': 'a'}), {_tagOf(queries[0])});
      expect(tags.tagsForRow({'v': 'b'}), {_tagOf(queries[1])});
    });

    test('a row no query matches keeps every tag of the set', () {
      final queries = [_queryFor('a'), _queryFor('b')];
      final tags = QuerySetTags.forTable(queries, 'note');

      expect(tags.tagsForRow({'v': 'z'}), tags.allTags);
      expect(tags.allTags, {_tagOf(queries[0]), _tagOf(queries[1])});
    });

    test('a row no query can be tested on keeps every tag of the set', () {
      final queries = ['SELECT * FROM note WHERE a != b', _queryFor('a')];
      final tags = QuerySetTags.forTable(queries, 'note');

      expect(tags.tagsForRow(null), tags.allTags);
      expect(tags.tagsForRow({'v': 'a'}), {
        _tagOf(queries[0]),
        _tagOf(queries[1]),
      });
    });
  });

  group('TableCache tag writes', () {
    const rowCount = 420;
    final rows = [for (var i = 0; i < rowCount; i++) 'r$i'];
    final queries = [for (final row in rows) _queryFor(row)];

    test('resolves each query set once per write, not once per row', () {
      final table = TableCache<String>(
        tableName: 'note',
        decoder: _StringDecoder(),
      );
      addTearDown(table.dispose);
      table.applySnapshot(_rowList(rows), _ctx, querySetId: 1);

      var resolverCalls = 0;
      final tagRows = table.tagsToSerializable((id, name) {
        resolverCalls++;
        return QuerySetTags.forTable(queries, name);
      });

      expect(resolverCalls, 1);
      expect(tagRows, hasLength(rowCount));
      for (final tagRow in tagRows) {
        expect((tagRow['qtags'] as List), hasLength(1));
      }
    });

    test('closing a set resolves no tags for a table it owns no rows in', () {
      final table = TableCache<String>(
        tableName: 'note',
        decoder: _StringDecoder(),
      );
      addTearDown(table.dispose);
      table.applySnapshot(_rowList(rows), _ctx, querySetId: 1);

      var resolved = 0;
      QuerySetTags retain() {
        resolved++;
        return QuerySetTags.forTable(queries, 'note');
      }

      table.dropQuerySet(2, retainTags: retain);
      expect(resolved, 0);

      table.dropQuerySet(1, retainTags: retain);
      expect(resolved, 1);
      expect(table.retainedTagEntryCount, rowCount);
    });

    test('a retained row keeps one tag and survives its set closing', () {
      final table = TableCache<String>(
        tableName: 'note',
        decoder: _StringDecoder(),
      );
      addTearDown(table.dispose);
      table.applySnapshot(_rowList(['a', 'b']), _ctx, querySetId: 1);

      table.dropQuerySet(
        1,
        retainTags: () =>
            QuerySetTags.forTable([_queryFor('a'), _queryFor('b')], 'note'),
      );

      expect(table.rows.value.map((r) => r), unorderedEquals(['a', 'b']));
      expect(table.retainedTagsFor('a'), {_tagOf(_queryFor('a'))});
      expect(table.retainedTagsFor('b'), {_tagOf(_queryFor('b'))});
    });
  });
}
