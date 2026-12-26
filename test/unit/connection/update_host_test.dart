import 'package:flutter_test/flutter_test.dart';
import 'package:spacetimedb_sdk/spacetimedb_sdk.dart';

void main() {
  group('SpacetimeDbConnection.updateHost', () {
    test('moves a disconnected connection and keeps its token', () {
      final connection = SpacetimeDbConnection(
        host: '192.168.1.10:3000',
        database: 'test',
        initialToken: 'kept-token',
      );

      connection.updateHost('10.0.0.5:3000');

      expect(connection.host, '10.0.0.5:3000');
      expect(
        connection.token,
        'kept-token',
        reason: 'a host switch must not drop the identity the cache belongs to',
      );
    });

    test('accepts the blackhole address before any dial', () {
      final connection = SpacetimeDbConnection(
        host: '192.168.1.10:3000',
        database: 'test',
      );

      connection.updateHost('127.0.0.1:1');

      expect(connection.host, '127.0.0.1:1');
    });
  });
}
