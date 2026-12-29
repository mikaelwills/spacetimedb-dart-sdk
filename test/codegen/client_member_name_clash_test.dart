import 'package:spacetimedb_sdk/src/codegen/client_generator.dart';
import 'package:spacetimedb_sdk/src/codegen/models.dart';
import 'package:test/test.dart';

Map<String, dynamic> _table(String name) => {
  'name': name,
  'product_type_ref': 0,
  'primary_key': [0],
};

void main() {
  test('a table with the name of a member of the client gets a getter of '
      'its own', () {
    final schema = DatabaseSchema.fromJson('gamedb', {
      'typespace': {
        'types': [
          {
            'Product': {
              'elements': [
                {
                  'name': {'some': 'id'},
                  'algebraic_type': {'U32': []},
                },
              ],
            },
          },
        ],
      },
      'tables': [_table('connection'), _table('token'), _table('player')],
      'reducers': [],
      'types': [
        {
          'name': {'name': 'Row', 'scope': []},
          'ty': 0,
          'custom_ordering': false,
        },
      ],
      'views': [],
    });

    final client = ClientGenerator(schema).generate();

    expect(client, contains('get connectionTable'));
    expect(client, contains('get tokenTable'));
    expect(client, contains('get player'));
    expect(client, contains('final SpacetimeDbConnection connection;'));
    expect(client, isNot(contains('> get connection ')));
    expect(client, isNot(contains('> get token ')));
  });
}
