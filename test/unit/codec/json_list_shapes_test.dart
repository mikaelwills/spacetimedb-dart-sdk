import 'dart:convert';

import 'package:spacetimedb_sdk/codegen.dart';
import 'package:test/test.dart';

import '../../generated/json_shapes.dart';

const String _identityHex =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const String _connectionIdHex = '0123456789abcdef0123456789abcdef';
const String _uuid = '123e4567-e89b-12d3-a456-426614174000';

Map<String, dynamic> _sampleJson() => {
  'id': 7,
  'name': 'shapes',
  'tagIds': [1, 2, 9007199254740993],
  'labels': ['a', 'b'],
  'nested': [
    [1, 2],
    [3],
  ],
  'maybeLabels': ['a', null],
  'identities': [_identityHex],
  'connectionIds': [_connectionIdHex],
  'uuids': [_uuid],
  'stamps': [1700000000000000],
  'durations': [1000000],
  'floats': [1, 2.5],
  'maybeNumbers': [4, 5],
  'maybeIdentity': _identityHex,
};

void main() {
  test('every list shape reads real JSON and writes it back unchanged', () {
    final json = _sampleJson();

    final row = JsonShapes.fromJson(json);
    final written = jsonDecode(jsonEncode(row.toJson()));

    expect(written, equals(json));
  });

  test('nested lists read as typed lists of typed lists', () {
    final row = JsonShapes.fromJson(_sampleJson());

    expect(row.nested.first, isA<List<Int64>>());
    expect(row.nested.first.first, Int64(1));
  });

  test('a list of optional strings keeps its nulls', () {
    final row = JsonShapes.fromJson(_sampleJson());

    expect(row.maybeLabels, equals(['a', null]));
  });

  test('a whole-number float list reads as doubles', () {
    final row = JsonShapes.fromJson(_sampleJson());

    expect(row.floats, equals([1.0, 2.5]));
    expect(row.floats.first, isA<double>());
  });

  test('a null optional list and a null optional identity read as null', () {
    final json = _sampleJson()
      ..['maybeNumbers'] = null
      ..['maybeIdentity'] = null;

    final row = JsonShapes.fromJson(json);
    final written = jsonDecode(jsonEncode(row.toJson()));

    expect(row.maybeNumbers, isNull);
    expect(row.maybeIdentity, isNull);
    expect(written['maybeNumbers'], isNull);
    expect(written['maybeIdentity'], isNull);
  });

  test('an optional list that is present reads and writes its items', () {
    final row = JsonShapes.fromJson(_sampleJson());

    expect(row.maybeNumbers, equals([4, 5]));
    expect(jsonDecode(jsonEncode(row.toJson()))['maybeNumbers'], [4, 5]);
  });
}
