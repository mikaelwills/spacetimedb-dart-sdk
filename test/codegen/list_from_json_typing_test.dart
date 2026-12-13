import 'package:spacetimedb_sdk/src/codegen/dart_generator.dart';
import 'package:spacetimedb_sdk/src/codegen/models.dart';
import 'package:test/test.dart';

Map<String, dynamic> _field(String name, Map<String, dynamic> type) => {
  'name': {'some': name},
  'algebraic_type': type,
};

Map<String, dynamic> _product(List<Map<String, dynamic>> elements) => {
  'Product': {'elements': elements},
};

Map<String, dynamic> _typeDef(String name, int ty) => {
  'name': {'name': name, 'scope': []},
  'ty': ty,
  'custom_ordering': false,
};

DatabaseSchema _holderOfListsSchema() {
  return DatabaseSchema.fromJson('listdb', {
    'typespace': {
      'types': [
        _product([
          _field('id', {'U32': []}),
        ]),
        _product([
          _field('id', {'U32': []}),
          _field('items', {
            'Array': {'Ref': 0},
          }),
          _field('stamps', {
            'Array': {'U64': []},
          }),
        ]),
      ],
    },
    'tables': [
      {
        'name': 'holder',
        'product_type_ref': 1,
        'primary_key': [0],
      },
    ],
    'reducers': [],
    'types': [_typeDef('Item', 0), _typeDef('Holder', 1)],
    'views': [],
  });
}

void main() {
  final files = DartGenerator(_holderOfListsSchema()).generateAll();
  final holder = files.firstWhere((f) => f.filename == 'holder.dart').content;

  test('a struct list read from JSON is typed by its element', () {
    expect(holder, contains('.map<Item>((e) => Item.fromJson(e)).toList()'));
  });

  test('a u64 list read from JSON is typed as Int64', () {
    expect(holder, contains('.map<Int64>((e) => Int64(e)).toList()'));
  });
}
