import 'package:spacetimedb_sdk/src/diagnostics/held_query.dart';
import 'package:spacetimedb_sdk/src/diagnostics/row_predicate.dart';
import 'package:spacetimedb_sdk/src/subscription/subscription_manager.dart';

const int unclaimedInsertTag = -1;

class QuerySetTags {
  QuerySetTags._(this._queries, this._tags) : allTags = _tags.toSet();

  factory QuerySetTags.forTable(List<String> queries, String tableName) {
    final onTable = [
      for (final query in queries)
        if (_tableRefRegex
            .allMatches(query)
            .any((match) => match.group(1) == tableName))
          query,
    ];
    final scoped = onTable.isEmpty ? queries : onTable;
    return QuerySetTags._(scoped, [
      for (final query in scoped)
        SubscriptionManager.computeQuerySetHash([query]),
    ]);
  }

  static final RegExp _tableRefRegex = RegExp(
    r'(?:FROM|JOIN)\s+[`"]?(\w+)[`"]?',
    caseSensitive: false,
  );

  final List<String> _queries;
  final List<int> _tags;

  final Set<int> allTags;

  List<HeldQuery>? _parsed;

  Set<int> tagsForRow(Map<String, dynamic>? rowJson) {
    if (rowJson == null) return allTags;
    final parsed = _parsed ??= [
      for (final query in _queries) HeldQuery.parse(query),
    ];
    var testable = false;
    final matched = <int>{};
    for (var i = 0; i < parsed.length; i++) {
      final query = parsed[i];
      if (!query.canTestRows) {
        matched.add(_tags[i]);
        continue;
      }
      testable = true;
      final bool isMatch;
      try {
        isMatch = query.matches(rowJson);
      } on UnsupportedPredicate {
        matched.add(_tags[i]);
        continue;
      }
      if (isMatch) matched.add(_tags[i]);
    }
    if (!testable || matched.isEmpty) return allTags;
    return matched;
  }
}
