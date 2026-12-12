@Tags(['unit'])
library;

import 'package:spacetimedb_sdk/diagnostics.dart';
import 'package:test/test.dart';

void main() {
  group('a query with view arguments', () {
    test('cannot test rows, so it claims and evicts none', () {
      final held = HeldQuery.parse("SELECT * FROM \"v\"('2026-12-01')");

      expect(held.tableName, 'v');
      expect(held.canTestRows, isFalse);
    });
  });

  group('a predicate the evaluator cannot answer', () {
    test('a string literal compared with a number column is unsupported', () {
      final held = HeldQuery.parse(
        "SELECT * FROM event WHERE created_at < '2025-01-01T00:00:00Z'",
      );

      expect(held.canTestRows, isTrue);
      expect(
        () => held.matches({'createdAt': 1735689600000000}),
        throwsA(isA<UnsupportedPredicate>()),
      );
    });

    test('a column compared with another column is unsupported', () {
      final held = HeldQuery.parse('SELECT * FROM note WHERE a != b');

      expect(held.canTestRows, isFalse);
    });

    test('comparing with NULL is unsupported', () {
      expect(
        HeldQuery.parse('SELECT * FROM note WHERE owner != NULL').canTestRows,
        isFalse,
      );
      expect(
        HeldQuery.parse('SELECT * FROM note WHERE owner = NULL').canTestRows,
        isFalse,
      );
    });

    test('a hex literal is unsupported', () {
      final held = HeldQuery.parse('SELECT * FROM note WHERE owner = 0xABCDEF');

      expect(held.canTestRows, isFalse);
    });

    test('a u64 literal above 2^63 is unsupported', () {
      expect(
        HeldQuery.parse('SELECT * FROM note WHERE id = 9223372036854775808')
            .canTestRows,
        isFalse,
      );
      expect(
        HeldQuery.parse('SELECT * FROM note WHERE id = 9223372036854775807')
            .canTestRows,
        isTrue,
      );
    });

    test('an ordering on booleans is unsupported', () {
      final held = HeldQuery.parse('SELECT * FROM note WHERE pinned < true');

      expect(held.canTestRows, isTrue);
      expect(
        () => held.matches({'pinned': false}),
        throwsA(isA<UnsupportedPredicate>()),
      );
    });

    test('equality on booleans still answers', () {
      final held = HeldQuery.parse('SELECT * FROM note WHERE pinned = true');

      expect(held.matches({'pinned': true}), isTrue);
      expect(held.matches({'pinned': false}), isFalse);
    });
  });
}
