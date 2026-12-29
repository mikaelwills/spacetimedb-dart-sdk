import 'dart:convert';

import 'package:spacetimedb_sdk/src/cache/client_cache.dart';
import 'package:spacetimedb_sdk/src/events/event.dart';
import 'package:spacetimedb_sdk/src/events/event_context.dart';
import 'package:spacetimedb_sdk/src/events/transaction_batch.dart';
import 'package:spacetimedb_sdk/src/subscription/query_set_tags.dart';
import 'package:spacetimedb_sdk/src/utils/sdk_logger.dart';

import 'optimistic_change.dart';

enum RowAnswer { has, notKnownYet, gone, noAnswer }

class OptimisticEntry {
  final String tableName;
  final OptimisticChangeType type;
  final dynamic primaryKey;
  final Map<String, dynamic>? oldRowJson;
  final Map<String, dynamic>? newRowJson;

  OptimisticEntry({
    required this.tableName,
    required this.type,
    required this.primaryKey,
    this.oldRowJson,
    this.newRowJson,
  });
}

class StashedCommit {
  final Map<String, dynamic>? rowJson;
  final bool reported;

  const StashedCommit(this.rowJson, {this.reported = false});
}

class ConfirmedRowFacts {
  const ConfirmedRowFacts({
    required this.answerHasQuerySets,
    required this.answerInsertedKeys,
    required this.answerHasRows,
    required this.openSetClaims,
    required this.closedSetTags,
  });

  final bool answerHasQuerySets;
  final Set<dynamic> Function(String tableName) answerInsertedKeys;
  final bool Function(String tableName) answerHasRows;
  final bool Function(String tableName, Map<String, dynamic> rowJson)
  openSetClaims;
  final Set<int> Function(String tableName, Map<String, dynamic> rowJson)
  closedSetTags;
}

class _WrittenReport {
  const _WrittenReport(
    this.tableName,
    this.table,
    this.primaryKey,
    this.before,
    this.reported,
  );

  final String tableName;
  final dynamic table;
  final dynamic primaryKey;
  final dynamic before;
  final StashedCommit reported;
}

class OptimisticStateManager {
  final ClientCache _cache;
  final Map<String, List<OptimisticEntry>> _entries = {};
  final Map<String, Map<dynamic, StashedCommit>> _committed = {};
  final Map<String, Map<String, Map<dynamic, StashedCommit>>> _takenReported =
      {};
  final Map<String, Map<String, Set<dynamic>>> _confirmedOverlayKeys = {};
  final Map<String, Map<dynamic, Map<String, dynamic>>> _retainedUnowned = {};
  final Set<String> _durablyQueuedRequestIds = {};

  OptimisticStateManager(
    this._cache, {
    bool Function(int querySetId)? isQuerySetOpen,
    Set<int> Function(String tableName, Map<String, dynamic> rowJson)?
    unsettledSetClaims,
    bool Function(int querySetId)? isQuerySetSettled,
    Set<int> Function(String tableName, Map<String, dynamic> rowJson)?
    openSetClaims,
  }) : _isQuerySetOpen = isQuerySetOpen ?? ((_) => true),
       _unsettledSetClaims = unsettledSetClaims ?? ((_, _) => const {}),
       _isQuerySetSettled = isQuerySetSettled ?? ((_) => false),
       _openSetClaims = openSetClaims ?? ((_, _) => const {});

  final bool Function(int querySetId) _isQuerySetOpen;
  final bool Function(int querySetId) _isQuerySetSettled;
  final Set<int> Function(String tableName, Map<String, dynamic> rowJson)
  _unsettledSetClaims;
  final Set<int> Function(String tableName, Map<String, dynamic> rowJson)
  _openSetClaims;

  RowAnswer rowAnswerFor(
    String tableName,
    dynamic primaryKey,
    Map<String, dynamic>? rowJson,
  ) {
    final table = _cache.getTableByName(tableName);
    if (table == null || primaryKey == null) return RowAnswer.noAnswer;
    if (table.liveOwnedKeys(primaryKey).isNotEmpty ||
        isRetainedUnownedInsert(tableName, primaryKey)) {
      return RowAnswer.has;
    }
    if (rowJson == null) return RowAnswer.noAnswer;
    final claimed = _openSetClaims(tableName, rowJson);
    if (claimed.isEmpty) return RowAnswer.noAnswer;
    if (claimed.any((id) => !_isQuerySetSettled(id))) {
      return RowAnswer.notKnownYet;
    }
    return RowAnswer.gone;
  }

  void markRequestDurablyQueued(String requestId) {
    _durablyQueuedRequestIds.add(requestId);
  }

  bool isRequestDurablyQueued(String requestId) =>
      _durablyQueuedRequestIds.contains(requestId);

  void retainUnownedInsert(
    String tableName,
    dynamic primaryKey,
    Map<String, dynamic>? rowJson,
  ) {
    if (primaryKey == null || rowJson == null) return;
    (_retainedUnowned[tableName] ??= {})[primaryKey] = rowJson;
  }

  bool isRetainedUnownedInsert(String tableName, dynamic primaryKey) =>
      _retainedUnowned[tableName]?.containsKey(primaryKey) ?? false;

  void releaseRetainedUnownedInsert(String tableName, dynamic primaryKey) {
    final byKey = _retainedUnowned[tableName];
    if (byKey == null) return;
    byKey.remove(primaryKey);
    if (byKey.isEmpty) _retainedUnowned.remove(tableName);
  }

  List<Map<String, dynamic>> retainedUnownedInsertRowsForTable(
    String tableName,
  ) => _retainedUnowned[tableName]?.values.toList() ?? const [];

  bool hasOptimisticChange(String requestId) => _entries.containsKey(requestId);

  StashedCommit? reportedStateFor(String tableName, dynamic primaryKey) {
    final version = _committed[tableName]?[primaryKey];
    return version != null && version.reported ? version : null;
  }

  StashedCommit? committedStateFor(String tableName, dynamic primaryKey) {
    return _committed[tableName]?[primaryKey];
  }

  Set<dynamic> optimisticPrimaryKeysForTable(String tableName) {
    final keys = <dynamic>{};
    for (final entries in _entries.values) {
      for (final entry in entries) {
        if (entry.tableName == tableName && entry.primaryKey != null) {
          keys.add(entry.primaryKey);
        }
      }
    }
    return keys;
  }

  List<dynamic> reportedAbsentPrimaryKeysForTable(String tableName) {
    final stashed = _committed[tableName];
    if (stashed == null) return const [];
    return [
      for (final entry in stashed.entries)
        if (entry.value.reported &&
            entry.value.rowJson == null &&
            _isKeyStillOptimistic(tableName, entry.key))
          entry.key,
    ];
  }

  List<Map<String, dynamic>> optimisticPkInsertRowsForTable(String tableName) {
    final rows = <Map<String, dynamic>>[];
    for (final entries in _entries.values) {
      for (final entry in entries) {
        if (entry.tableName == tableName &&
            entry.type == OptimisticChangeType.insert &&
            entry.primaryKey != null &&
            entry.newRowJson != null) {
          rows.add(entry.newRowJson!);
        }
      }
    }
    return rows;
  }

  Set<String> optimisticNoPkInsertRequestIdsForTable(String tableName) {
    final ids = <String>{};
    for (final mapEntry in _entries.entries) {
      for (final entry in mapEntry.value) {
        if (entry.tableName == tableName &&
            entry.type == OptimisticChangeType.insert &&
            entry.primaryKey == null) {
          ids.add(mapEntry.key);
        }
      }
    }
    return ids;
  }

  void applyOptimisticChanges(
    String requestId,
    List<OptimisticChange>? changes,
  ) {
    if (changes == null) return;

    final entries = <OptimisticEntry>[];
    final specsByTable = <String, List<TableEventSpec>>{};
    final context = EventContext.optimistic(requestId: requestId);

    for (final change in changes) {
      final table = _cache.getTableByName(change.tableName);
      if (table == null) {
        SdkLogger.w(
          'Table "${change.tableName}" not found and no decoder registered',
        );
        continue;
      }
      if (!table.decoder.supportsJsonSerialization) continue;

      switch (change.type) {
        case .insert:
          final row = table.rowFromJson(change.newRowJson!);
          if (row != null) {
            final pk = table.decoder.getPrimaryKey(row);
            entries.add(
              OptimisticEntry(
                tableName: change.tableName,
                type: OptimisticChangeType.insert,
                primaryKey: pk,
                newRowJson: change.newRowJson,
              ),
            );
            table.insertRow(row, requestId: pk == null ? requestId : null);
            (specsByTable[change.tableName] ??= []).add(
              TableEventSpec.insert(row),
            );
          }
        case .update:
          final oldRow = table.rowFromJson(change.oldRowJson!);
          final newRow = table.rowFromJson(change.newRowJson!);
          if (oldRow != null && newRow != null) {
            final pk = table.decoder.getPrimaryKey(newRow);
            final oldPk = table.decoder.getPrimaryKey(oldRow);
            final baseCommitted = _pkHasCommittedBase(change.tableName, oldPk);
            if (baseCommitted) {
              _recordCommittedBase(change.tableName, pk, change.oldRowJson);
            }
            entries.add(
              OptimisticEntry(
                tableName: change.tableName,
                type: OptimisticChangeType.update,
                primaryKey: pk,
                oldRowJson: change.oldRowJson,
                newRowJson: change.newRowJson,
              ),
            );
            table.updateRow(newRow);
            (specsByTable[change.tableName] ??= []).add(
              TableEventSpec.update(oldRow, newRow),
            );
          }
        case .delete:
          final row = table.rowFromJson(change.oldRowJson!);
          if (row != null) {
            final pk = table.decoder.getPrimaryKey(row);
            final baseCommitted = _pkHasCommittedBase(change.tableName, pk);
            if (baseCommitted) {
              _recordCommittedBase(change.tableName, pk, change.oldRowJson);
            }
            entries.add(
              OptimisticEntry(
                tableName: change.tableName,
                type: OptimisticChangeType.delete,
                primaryKey: pk,
                oldRowJson: change.oldRowJson,
              ),
            );
            table.deleteRow(pk);
            (specsByTable[change.tableName] ??= []).add(
              TableEventSpec.delete(row),
            );
          }
      }
    }

    for (final entry in specsByTable.entries) {
      final table = _cache.getTableByName(entry.key);
      if (table != null) {
        table.emitBatch(entry.value, context);
      }
    }

    if (entries.isNotEmpty) {
      _entries.putIfAbsent(requestId, () => []).addAll(entries);
    }
  }

  List<OptimisticEntry> confirmOptimisticChange(String requestId) {
    final entries = _entries.remove(requestId) ?? const [];
    for (final entry in entries) {
      if (entry.type == OptimisticChangeType.insert &&
          entry.primaryKey == null) {
        _cache.getTableByName(entry.tableName)?.clearNoPkRequestTag(requestId);
      }
      if ((entry.type == OptimisticChangeType.update ||
              entry.type == OptimisticChangeType.delete) &&
          entry.primaryKey != null) {
        ((_confirmedOverlayKeys[requestId] ??= {})[entry.tableName] ??= {}).add(
          entry.primaryKey,
        );
      }
      if (entry.type == OptimisticChangeType.insert) {
        _dropReportedAbsence(entry.tableName, entry.primaryKey);
      }
      if (entry.primaryKey != null &&
          _isKeyStillOptimistic(entry.tableName, entry.primaryKey) &&
          !(_committed[entry.tableName]?[entry.primaryKey]?.reported ??
              false)) {
        (_committed[entry.tableName] ??= {})[entry.primaryKey] = StashedCommit(
          entry.type == OptimisticChangeType.delete ? null : entry.newRowJson,
        );
      }
      final pk = entry.primaryKey;
      if (pk != null && !_isKeyStillOptimistic(entry.tableName, pk)) {
        final reported = reportedStateFor(entry.tableName, pk);
        if (reported != null) {
          ((_takenReported[requestId] ??= {})[entry.tableName] ??= {})[pk] =
              reported;
        }
      }
      _releaseStashIfNoLongerOptimistic(entry.tableName, entry.primaryKey);
    }
    return entries;
  }

  void showReportedAfterConfirm(
    String requestId,
    Map<String, Set<dynamic>> touchedKeysByTable,
  ) {
    final taken = _takenReported.remove(requestId);
    if (taken == null) return;
    final written = <_WrittenReport>[];
    for (final tableEntry in taken.entries) {
      final table = _cache.getTableByName(tableEntry.key);
      if (table == null) continue;
      for (final keyEntry in tableEntry.value.entries) {
        final pk = keyEntry.key;
        if (touchedKeysByTable[tableEntry.key]?.contains(pk) ?? false) continue;
        if (_isKeyStillOptimistic(tableEntry.key, pk)) continue;
        final reported = keyEntry.value;
        final before = table.find(pk);
        if (reported.rowJson == null) {
          if (!_reportedAbsenceApplies(table, tableEntry.key, pk, before)) {
            continue;
          }
          if (before != null) table.deleteRow(pk);
        } else {
          if (!table
              .liveOwnedKeys(pk)
              .any((id) => _isQuerySetOpen(id as int))) {
            continue;
          }
          final row = table.rowFromJson(reported.rowJson!);
          if (row == null) continue;
          table.insertRow(row);
        }
        written.add(
          _WrittenReport(tableEntry.key, table, pk, before, reported),
        );
      }
    }
    for (final report in written) {
      if (_isKeyStillOptimistic(report.tableName, report.primaryKey)) {
        if (reportedStateFor(report.tableName, report.primaryKey) == null) {
          stashCommittedState(
            report.tableName,
            report.primaryKey,
            report.reported.rowJson,
          );
        }
        continue;
      }
      _emitIfShownChanged(
        report.table,
        report.before,
        report.table.find(report.primaryKey),
      );
    }
  }

  bool _reportedAbsenceApplies(
    dynamic table,
    String tableName,
    dynamic primaryKey,
    dynamic shownRow,
  ) {
    if (table.liveOwnedKeys(primaryKey).isNotEmpty) return false;
    final unsettledHolders = (table.ownedKeys(primaryKey) as Set<dynamic>)
        .where((id) => !_isQuerySetSettled(id as int));
    if (unsettledHolders.isNotEmpty) return false;
    final shownJson = shownRow == null
        ? null
        : table.decoder.toJson(shownRow) as Map<String, dynamic>?;
    final claimed = shownJson == null
        ? const <int>{}
        : _unsettledSetClaims(tableName, shownJson);
    if (claimed.isEmpty) return true;
    table.holdRowForSets(primaryKey, claimed);
    return false;
  }

  Set<String> settleConfirmedInserts(
    String requestId,
    List<OptimisticEntry> confirmed,
    ConfirmedRowFacts facts,
  ) {
    final tables = <String>{};
    final pureInsert = confirmed.every(
      (entry) => entry.type == OptimisticChangeType.insert,
    );
    for (final entry in confirmed) {
      if (entry.type != OptimisticChangeType.insert) continue;
      final pk = entry.primaryKey;
      final rowJson = entry.newRowJson;
      final tableName = entry.tableName;
      final table = _cache.getTableByName(tableName);
      if (pk == null || rowJson == null || table == null) continue;
      tables.add(tableName);
      if (table.ownedKeys(pk).isNotEmpty) continue;

      final laterEditWaits = _isKeyStillOptimistic(tableName, pk);
      final keep =
          facts.answerInsertedKeys(tableName).contains(pk) ||
          (!facts.answerHasRows(tableName) &&
              !facts.openSetClaims(tableName, rowJson));
      if (keep) {
        final tags = {...facts.closedSetTags(tableName, rowJson)};
        if (tags.isEmpty && pureInsert && table.retainedTagsFor(pk).isEmpty) {
          tags.add(unclaimedInsertTag);
        }
        table.retainRowWithTags(pk, tags);
        if (!facts.answerHasQuerySets &&
            isRequestDurablyQueued(requestId) &&
            table.retainedTagsFor(pk).isEmpty) {
          retainUnownedInsert(tableName, pk, rowJson);
        }
      } else if (!laterEditWaits) {
        table.deleteRow(pk);
      }
      if (laterEditWaits) {
        stashCommittedState(tableName, pk, keep ? rowJson : null);
      }
    }
    return tables;
  }

  bool hasPendingEntryForKey(String tableName, dynamic primaryKey) {
    return _isKeyStillOptimistic(tableName, primaryKey);
  }

  bool wasOverlayConfirmedForKey(
    String requestId,
    String tableName,
    dynamic primaryKey,
  ) {
    return _confirmedOverlayKeys[requestId]?[tableName]?.contains(primaryKey) ==
        true;
  }

  void clearConfirmedOverlay(String requestId) {
    _confirmedOverlayKeys.remove(requestId);
    _durablyQueuedRequestIds.remove(requestId);
  }

  Set<String> rollbackOptimisticChanges(String requestId) {
    final entries = _entries.remove(requestId);
    if (entries == null) return const {};

    final touchedTables = <String>{};
    for (final entry in entries.reversed) {
      _rollbackEntry(entry, requestId);
      touchedTables.add(entry.tableName);
      _releaseStashIfNoLongerOptimistic(entry.tableName, entry.primaryKey);
    }
    return touchedTables;
  }

  void clearNonOptimisticRows(String tableName, {int? querySetId}) {
    final table = _cache.getTableByName(tableName);
    if (table == null) return;

    if (!table.hasPrimaryKey) {
      table.clearUntaggedNoPkRows(querySetId: querySetId);
      return;
    }
    final optimisticPKs = optimisticPrimaryKeysForTable(tableName);
    if (optimisticPKs.isEmpty) {
      table.clear();
    } else {
      table.removeRowsWhere((pk) => !optimisticPKs.contains(pk));
    }
  }

  void stashCommittedState(
    String tableName,
    dynamic primaryKey,
    Map<String, dynamic>? committedRowJson,
  ) {
    if (primaryKey == null) return;
    (_committed[tableName] ??= {})[primaryKey] = StashedCommit(
      committedRowJson,
      reported: true,
    );
  }

  /// True iff no pending optimistic entry already sits on (tableName, pk) — i.e.
  /// the row currently at that pk is a committed row, not another overlay.
  bool _pkHasCommittedBase(String tableName, dynamic pk) {
    if (pk == null) return true;
    for (final entries in _entries.values) {
      for (final entry in entries) {
        if (entry.tableName == tableName && entry.primaryKey == pk) {
          return false;
        }
      }
    }
    return true;
  }

  bool _isKeyStillOptimistic(String tableName, dynamic primaryKey) {
    for (final entries in _entries.values) {
      for (final entry in entries) {
        if (entry.tableName == tableName && entry.primaryKey == primaryKey) {
          return true;
        }
      }
    }
    return false;
  }

  void _dropReportedAbsence(String tableName, dynamic primaryKey) {
    if (primaryKey == null) return;
    final byKey = _committed[tableName];
    final version = byKey?[primaryKey];
    if (version == null || !version.reported || version.rowJson != null) return;
    byKey!.remove(primaryKey);
    if (byKey.isEmpty) _committed.remove(tableName);
  }

  void _releaseStashIfNoLongerOptimistic(String tableName, dynamic primaryKey) {
    if (primaryKey == null) return;
    if (_isKeyStillOptimistic(tableName, primaryKey)) return;
    final tableCommitted = _committed[tableName];
    if (tableCommitted != null) {
      tableCommitted.remove(primaryKey);
      if (tableCommitted.isEmpty) _committed.remove(tableName);
    }
  }

  void _recordCommittedBase(
    String tableName,
    dynamic primaryKey,
    Map<String, dynamic>? rowJson,
  ) {
    if (primaryKey == null) return;
    (_committed[tableName] ??= {}).putIfAbsent(
      primaryKey,
      () => StashedCommit(rowJson),
    );
  }

  StashedCommit? _committedBaseFor(String tableName, dynamic primaryKey) {
    if (primaryKey == null) return null;
    return _committed[tableName]?[primaryKey];
  }

  void _restoreUnlessGone(dynamic table, OptimisticEntry entry) {
    final pk = entry.primaryKey;
    final baseJson = _committedBaseFor(entry.tableName, pk)?.rowJson;
    if (pk != null &&
        baseJson != null &&
        rowAnswerFor(entry.tableName, pk, baseJson) == RowAnswer.gone) {
      table.deleteRow(pk);
      return;
    }
    _restoreCommittedBase(table, entry);
  }

  void _restoreCommittedBase(dynamic table, OptimisticEntry entry) {
    final base = _committedBaseFor(entry.tableName, entry.primaryKey);
    if (base == null) {
      if (entry.primaryKey != null) table.deleteRow(entry.primaryKey);
      return;
    }
    if (base.rowJson == null) {
      if (entry.primaryKey != null) table.deleteRow(entry.primaryKey);
      return;
    }
    final row = table.rowFromJson(base.rowJson!);
    if (row != null) {
      table.insertRow(row);
    }
  }

  OptimisticEntry? _newestEntryFor(String tableName, dynamic primaryKey) {
    if (primaryKey == null) return null;
    OptimisticEntry? newest;
    for (final entries in _entries.values) {
      for (final entry in entries) {
        if (entry.tableName == tableName && entry.primaryKey == primaryKey) {
          newest = entry;
        }
      }
    }
    return newest;
  }

  void _showSurvivingOverlay(dynamic table, OptimisticEntry newest) {
    final primaryKey = newest.primaryKey;
    if (newest.type == OptimisticChangeType.delete) {
      if (table.find(primaryKey) != null) table.deleteRow(primaryKey);
      return;
    }
    final json = newest.newRowJson;
    if (json == null) return;
    final row = table.rowFromJson(json);
    if (row == null) return;
    final current = table.find(primaryKey);
    if (current != null &&
        jsonEncode(table.decoder.toJson(current)) == jsonEncode(json)) {
      return;
    }
    table.updateRow(row);
  }

  void _emitIfShownChanged(dynamic table, dynamic before, dynamic after) {
    if (before == null && after == null) return;
    final TableEventSpec? spec;
    if (before == null) {
      spec = TableEventSpec.insert(after);
    } else if (after == null) {
      spec = TableEventSpec.delete(before);
    } else {
      final sameJson =
          jsonEncode(table.decoder.toJson(before)) ==
          jsonEncode(table.decoder.toJson(after));
      spec = sameJson ? null : TableEventSpec.update(before, after);
    }
    if (spec == null) return;
    table.emitBatch([
      spec,
    ], EventContext(myConnectionId: null, event: UnknownTransactionEvent()));
  }

  void _rollbackEntry(OptimisticEntry entry, String requestId) {
    final table = _cache.getTableByName(entry.tableName);
    if (table == null) return;

    final survivor = _newestEntryFor(entry.tableName, entry.primaryKey);
    final rollsBackUncommittedInsert =
        entry.type == OptimisticChangeType.insert &&
        committedStateFor(entry.tableName, entry.primaryKey)?.rowJson == null;
    if (survivor != null && !rollsBackUncommittedInsert) {
      _showSurvivingOverlay(table, survivor);
      return;
    }

    final reportedVersion = entry.primaryKey == null
        ? null
        : reportedStateFor(entry.tableName, entry.primaryKey);
    if (reportedVersion != null) {
      final stashed = reportedVersion;
      final before = table.find(entry.primaryKey);
      if (stashed.rowJson == null) {
        table.deleteRow(entry.primaryKey);
      } else {
        final row = table.rowFromJson(stashed.rowJson!);
        if (row != null) {
          table.insertRow(row);
        }
      }
      _reapplyNewestSurvivingOverlay(
        table,
        entry.tableName,
        entry.primaryKey,
        rolledBackUncommittedInsert: stashed.rowJson == null,
      );
      _emitIfShownChanged(table, before, table.find(entry.primaryKey));
      return;
    }

    var rolledBackUncommittedInsert = false;
    switch (entry.type) {
      case .insert:
        if (!table.hasPrimaryKey) {
          if (entry.newRowJson != null) {
            table.removeNoPkRow(entry.newRowJson!, requestId: requestId);
          }
        } else {
          final base = _committedBaseFor(entry.tableName, entry.primaryKey);
          if (base?.rowJson != null) {
            _restoreCommittedBase(table, entry);
          } else {
            table.deleteRow(entry.primaryKey);
            rolledBackUncommittedInsert = true;
          }
        }
      case .update:
        _restoreUnlessGone(table, entry);
      case .delete:
        _restoreUnlessGone(table, entry);
    }

    _reapplyNewestSurvivingOverlay(
      table,
      entry.tableName,
      entry.primaryKey,
      rolledBackUncommittedInsert: rolledBackUncommittedInsert,
    );
  }

  void _reapplyNewestSurvivingOverlay(
    dynamic table,
    String tableName,
    dynamic primaryKey, {
    bool rolledBackUncommittedInsert = false,
  }) {
    if (primaryKey == null || !table.hasPrimaryKey) return;
    OptimisticEntry? newest;
    var hasSurvivingInsert = false;
    for (final entries in _entries.values) {
      for (final entry in entries) {
        if (entry.tableName == tableName && entry.primaryKey == primaryKey) {
          newest = entry;
          if (entry.type == OptimisticChangeType.insert) {
            hasSurvivingInsert = true;
          }
        }
      }
    }
    if (newest == null) return;
    // When we just rolled back an uncommitted insert (no committed row under
    // it), a surviving UPDATE overlay has no real base to sit on — re-applying
    // it would resurrect a phantom. Skip it UNLESS a surviving INSERT entry
    // still provides a base at this pk (stacked-insert / delete-recreate).
    if (rolledBackUncommittedInsert &&
        newest.type == OptimisticChangeType.update &&
        !hasSurvivingInsert) {
      return;
    }
    switch (newest.type) {
      case .insert:
      case .update:
        if (newest.newRowJson != null) {
          final row = table.rowFromJson(newest.newRowJson!);
          if (row != null) table.updateRow(row);
        }
      case .delete:
        table.deleteRow(primaryKey);
    }
  }
}
