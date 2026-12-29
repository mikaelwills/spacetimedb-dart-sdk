import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:spacetimedb_sdk/src/cache/row_decoder.dart';
import 'package:spacetimedb_sdk/src/cache/row_owners.dart';
import 'package:spacetimedb_sdk/src/codec/bsatn_decoder.dart';
import 'package:spacetimedb_sdk/src/messages/shared_types.dart';
import 'package:spacetimedb_sdk/src/subscription/query_set_tags.dart';
import 'package:spacetimedb_sdk/src/events/event_context.dart';
import 'package:spacetimedb_sdk/src/events/table_event.dart';
import 'package:spacetimedb_sdk/src/events/transaction_batch.dart';
import 'package:spacetimedb_sdk/src/utils/sdk_logger.dart';

class TableCache<T> {
  final String tableName;
  @internal
  final RowDecoder<T> decoder;
  final bool isEvent;
  final bool hasPrimaryKey;

  final Map<dynamic, T> _rowsByPrimaryKey = {};
  final List<_CachedRow<T>> _rows = [];

  Map<dynamic, RowOwners> _rowOwners = {};

  final Map<dynamic, RowOwners> _previousOwners = {};

  final Map<dynamic, Set<int>> _retainedTags = {};

  @internal
  @visibleForTesting
  int get ownershipImbalanceCount => _ownershipImbalanceCount;
  int _ownershipImbalanceCount = 0;

  /// Rows evicted because their last owning query set was unsubscribed
  /// (`dropQuerySet`). Monotonic per table instance. Together with
  /// [reconcileEvictionCount] and [sweepEvictionCount] this lets a consumer
  /// distinguish explained cache shrinkage from anomalies.
  int get unsubscribeEvictionCount => _unsubscribeEvictionCount;
  int _unsubscribeEvictionCount = 0;

  /// Rows evicted by snapshot reconciliation: previously owned or retained
  /// under the arriving query set's tag, but absent from its snapshot.
  int get reconcileEvictionCount => _reconcileEvictionCount;
  int _reconcileEvictionCount = 0;

  /// Rows evicted by the unowned-row sweep that runs when a snapshot applies
  /// outside a reconnect window (stale disk-loaded rows).
  int get sweepEvictionCount => _sweepEvictionCount;
  int _sweepEvictionCount = 0;

  @internal
  Set<int> retainedTagsFor(dynamic primaryKey) =>
      _retainedTags[primaryKey] ?? const {};

  @internal
  @visibleForTesting
  int get retainedTagEntryCount => _retainedTags.length;

  final Map<dynamic, _AutoDisposeNotifier<T?>> _rowNotifiers = {};

  final ValueNotifier<List<T>> rows = ValueNotifier<List<T>>([]);
  final _TransientNotifier<TransactionBatch<T>> _lastBatch =
      _TransientNotifier<TransactionBatch<T>>();
  ValueNotifier<TransactionBatch<T>?> get lastBatch => _lastBatch;

  final StreamController<TableInsertEvent<T>> _onInsertController =
      StreamController<TableInsertEvent<T>>.broadcast(sync: true);
  final StreamController<TableUpdateEvent<T>> _onUpdateController =
      StreamController<TableUpdateEvent<T>>.broadcast(sync: true);
  final StreamController<TableDeleteEvent<T>> _onDeleteController =
      StreamController<TableDeleteEvent<T>>.broadcast(sync: true);

  /// Fires when a row is inserted into this table. Broadcast — multiple
  /// subscribers each receive every event. No replay: late subscribers do not
  /// see past events. Fires synchronously during the transaction, before
  /// [lastBatch] fires.
  ///
  /// ```dart
  /// client.chat.onInsert.listen((e) => playDingSound());
  /// ```
  Stream<TableInsertEvent<T>> get onInsert => _onInsertController.stream;

  /// Fires when a row is updated. `oldRow` and `newRow` are both provided on
  /// the event. See [onInsert] for broadcast/ordering semantics.
  Stream<TableUpdateEvent<T>> get onUpdate => _onUpdateController.stream;

  /// Fires when a row is deleted from this table. See [onInsert] for
  /// broadcast/ordering semantics.
  Stream<TableDeleteEvent<T>> get onDelete => _onDeleteController.stream;

  final Completer<void> _subscribedCompleter = Completer<void>();

  /// Resolves when the server has delivered the initial subscription batch
  /// for this table. Completes exactly once; stays completed across
  /// reconnects. Resolves even for empty tables (no row-count gate). Throws
  /// [SpacetimeDbSubscriptionException] if the server rejects a subscription
  /// query that references this table by name.
  ///
  /// ```dart
  /// await client.connect(initialSubscriptions: ['SELECT * FROM notes']);
  /// await client.notes.subscribed;
  /// print('notes ready: ${client.notes.rows.value.length}');
  /// ```
  Future<void> get subscribed => _subscribedCompleter.future;

  bool get isSubscribed => _subscribedCompleter.isCompleted;

  TableCache({
    required this.tableName,
    required this.decoder,
    this.isEvent = false,
  }) : hasPrimaryKey = decoder.hasPrimaryKey;

  @internal
  void markSubscribed() {
    if (!_subscribedCompleter.isCompleted) {
      _subscribedCompleter.complete();
    }
  }

  @internal
  void markSubscribeFailed(Object error) {
    if (!_subscribedCompleter.isCompleted) {
      _subscribedCompleter.completeError(error);
    }
  }

  /// Apply transaction update with event context
  ///
  /// Updates the cache with inserts/deletes from a transaction and emits
  /// changes to streams. The EventContext contains metadata about what
  /// caused the transaction (reducer name, caller, status, etc.).
  ///
  /// Phase 3 will add enhanced event streams that include the context.
  @internal
  void applyTransactionUpdate(
    BsatnRowList deletes,
    BsatnRowList inserts,
    EventContext context, {
    Set<dynamic>? protectedKeys,
    bool reconcile = false,
  }) {
    final changes = _applyChanges(
      deletes,
      inserts,
      protectedKeys: protectedKeys,
      reconcile: reconcile,
    );
    _emitChanges(changes, context);

    if (isEvent) {
      _rowsByPrimaryKey.clear();
      _rows.clear();
    }
  }

  /// Apply transaction update and return the set of touched primary keys
  ///
  /// Used for touch-based optimistic confirmation. Returns all primary keys
  /// that were inserted, updated, or deleted in this transaction.
  @internal
  Set<dynamic> applyTransactionUpdateAndCollectKeys(
    BsatnRowList deletes,
    BsatnRowList inserts,
    EventContext context, {
    Set<dynamic>? protectedKeys,
    bool reconcile = false,
    void Function(dynamic primaryKey, Map<String, dynamic>? committedRowJson)?
    onProtectedKeyCommitted,
  }) {
    final changes = _applyChanges(
      deletes,
      inserts,
      protectedKeys: protectedKeys,
      reconcile: reconcile,
      onProtectedKeyCommitted: onProtectedKeyCommitted,
    );
    _emitChanges(changes, context);

    if (isEvent) {
      _rowsByPrimaryKey.clear();
      _rows.clear();
    }

    return changes.touchedKeys;
  }

  @internal
  Set<dynamic> applyServerDelta(
    BsatnRowList deletes,
    BsatnRowList inserts,
    EventContext context, {
    required int querySetId,
    Set<dynamic>? protectedKeys,
    bool reconcile = false,
    bool trackImbalance = true,
    void Function(dynamic primaryKey, Map<String, dynamic>? committedRowJson)?
    onProtectedKeyCommitted,
    void Function(dynamic primaryKey)? onOwnershipGained,
  }) {
    final hadOwnersBefore = <dynamic>{
      for (final pk in primaryKeysOfRows(inserts))
        if (_rowOwners[pk]?.isNotEmpty == true) pk,
    };

    final changes = _applyChanges(
      deletes,
      inserts,
      protectedKeys: protectedKeys,
      reconcile: reconcile,
      querySetId: querySetId,
      onProtectedKeyCommitted: onProtectedKeyCommitted,
    );

    for (final pk in changes.serverPresentKeys) {
      final owners = _rowOwners.putIfAbsent(pk, RowOwners.new);
      if (owners.isEmpty) onOwnershipGained?.call(pk);
      owners.add(querySetId);
      _releasePreviousOwner(pk, querySetId);
      _dropUnclaimedTag(pk);
    }

    final suppressInsertEvents = <dynamic>{};
    for (final pk in changes.serverPresentKeys) {
      if (hadOwnersBefore.contains(pk)) suppressInsertEvents.add(pk);
    }
    if (suppressInsertEvents.isNotEmpty) {
      changes.inserted.removeWhere((row) {
        final pk = decoder.getPrimaryKey(row);
        return pk != null && suppressInsertEvents.contains(pk);
      });
    }

    final deletedRowValues = <dynamic, T>{
      for (final row in changes.deleted)
        if (decoder.getPrimaryKey(row) != null) decoder.getPrimaryKey(row): row,
    };

    final toEvict = <dynamic>[];
    final surviving = <dynamic>[];
    for (final pk in changes.serverAbsentKeys) {
      _releasePreviousOwner(pk, querySetId);
      final owners = _rowOwners[pk];
      if (owners == null) {
        if (trackImbalance && deletedRowValues.containsKey(pk)) {
          _ownershipImbalanceCount++;
          SdkLogger.w(
            'OWNERSHIP_IMBALANCE[$tableName]: querySetId=$querySetId '
            'reported pk=$pk absent but it has no owner entry',
          );
        }
        if (_previousOwners.containsKey(pk)) {
          surviving.add(pk);
        } else if (protectedKeys?.contains(pk) == true) {
          onProtectedKeyCommitted?.call(pk, null);
        }
        continue;
      }
      final wasOwner = owners.contains(querySetId);
      owners.remove(querySetId);
      if (!wasOwner && trackImbalance) {
        _ownershipImbalanceCount++;
        SdkLogger.w(
          'OWNERSHIP_IMBALANCE[$tableName]: querySetId=$querySetId '
          'reported pk=$pk absent but was not among its owners $owners',
        );
      }
      if (owners.isEmpty) {
        _rowOwners.remove(pk);
        if (_previousOwners.containsKey(pk)) {
          if (protectedKeys?.contains(pk) == true) {
            onProtectedKeyCommitted?.call(pk, null);
          }
          surviving.add(pk);
          continue;
        }
        toEvict.add(pk);
        if (protectedKeys?.contains(pk) == true) {
          onProtectedKeyCommitted?.call(pk, null);
        }
      } else {
        surviving.add(pk);
      }
    }

    for (final pk in toEvict) {
      if (protectedKeys != null && protectedKeys.contains(pk)) continue;
      _evictRow(pk);
    }

    final suppressDeleteEvents = <dynamic>{};
    for (final pk in surviving) {
      final row = deletedRowValues[pk];
      if (row != null) {
        _rowsByPrimaryKey[pk] = row;
        suppressDeleteEvents.add(pk);
      }
    }
    if (suppressDeleteEvents.isNotEmpty) {
      changes.deleted.removeWhere((row) {
        final pk = decoder.getPrimaryKey(row);
        return pk != null && suppressDeleteEvents.contains(pk);
      });
    }

    _emitChanges(changes, context);

    if (isEvent) {
      _rowsByPrimaryKey.clear();
      _rows.clear();
    }

    return changes.touchedKeys;
  }

  @internal
  Set<dynamic> applySnapshot(
    BsatnRowList inserts,
    EventContext context, {
    required int querySetId,
    Set<dynamic>? protectedKeys,
    bool reconnectInFlight = false,
    Set<int>? retainTags,
    bool Function(Map<String, dynamic> rowJson)? claimsRow,
    Map<String, dynamic>? Function(dynamic primaryKey)? committedRowJsonFor,
    void Function(dynamic primaryKey, Map<String, dynamic>? committedRowJson)?
    onProtectedKeyCommitted,
  }) {
    final changes = _applyChanges(
      BsatnRowList.empty(),
      inserts,
      protectedKeys: protectedKeys,
      reconcile: reconnectInFlight,
      sameRow: sameContent,
      onProtectedKeyCommitted: onProtectedKeyCommitted,
    );

    final snapshotKeys = changes.serverPresentKeys;

    final toEvict = <dynamic>[];
    for (final entry in _rowOwners.entries.toList()) {
      final pk = entry.key;
      final owners = entry.value;
      if (!owners.contains(querySetId)) continue;
      if (snapshotKeys.contains(pk)) continue;
      owners.remove(querySetId);
      if (owners.isEmpty) {
        _rowOwners.remove(pk);
        if (_previousOwners.containsKey(pk)) continue;
        if (protectedKeys == null || !protectedKeys.contains(pk)) {
          toEvict.add(pk);
        } else {
          onProtectedKeyCommitted?.call(pk, null);
        }
      }
    }
    if (!reconnectInFlight) {
      for (final entry in _previousOwners.entries.toList()) {
        final pk = entry.key;
        if (!entry.value.contains(querySetId)) continue;
        if (snapshotKeys.contains(pk)) continue;
        _releasePreviousOwner(pk, querySetId);
        if (_previousOwners.containsKey(pk) || _rowOwners.containsKey(pk)) {
          continue;
        }
        if (protectedKeys != null && protectedKeys.contains(pk)) {
          onProtectedKeyCommitted?.call(pk, null);
        } else {
          toEvict.add(pk);
        }
      }
    }

    if (retainTags != null && _retainedTags.isNotEmpty) {
      for (final entry in _retainedTags.entries.toList()) {
        final pk = entry.key;
        final tags = entry.value;
        final tagCountBefore = tags.length;
        tags.removeAll(retainTags);
        if (tags.length == tagCountBefore) continue;
        if (tags.isEmpty) _retainedTags.remove(pk);
        if (snapshotKeys.contains(pk)) continue;
        if (tags.isNotEmpty) continue;
        if (_isHeld(pk)) continue;
        if (protectedKeys != null && protectedKeys.contains(pk)) {
          onProtectedKeyCommitted?.call(pk, null);
          continue;
        }
        toEvict.add(pk);
      }
    }
    if (claimsRow != null) {
      toEvict.addAll(
        _untagRetainedRowsTheSnapshotDisowns(
          snapshotKeys,
          claimsRow,
          protectedKeys: protectedKeys,
        ),
      );
    }
    _reconcileEvictionCount += toEvict.length;

    for (final pk in snapshotKeys) {
      _rowOwners.putIfAbsent(pk, RowOwners.new).add(querySetId);
      _releasePreviousOwner(pk, querySetId);
      _dropUnclaimedTag(pk);
    }

    if (!reconnectInFlight) {
      for (final row in _rowsByPrimaryKey.values.toList()) {
        final pk = decoder.getPrimaryKey(row);
        if (pk == null) continue;
        if (snapshotKeys.contains(pk)) continue;
        if (protectedKeys != null && protectedKeys.contains(pk)) {
          final json = committedRowJsonFor != null
              ? committedRowJsonFor(pk)
              : decoder.toJson(row);
          if (json != null &&
              !_isHeld(pk) &&
              !_hasQueryTag(pk) &&
              claimsRow != null &&
              claimsRow(json)) {
            _dropUnclaimedTag(pk);
            onProtectedKeyCommitted?.call(pk, null);
          }
          continue;
        }
        if (_isHeld(pk)) continue;
        if (_retainedTags.containsKey(pk)) continue;
        toEvict.add(pk);
        _sweepEvictionCount++;
      }
    }

    for (final pk in toEvict) {
      final row = _rowsByPrimaryKey[pk];
      if (reconnectInFlight && row != null) changes.deleted.add(row);
      _evictRow(pk);
    }

    _emitChanges(changes, context);
    if (toEvict.isNotEmpty) {
      _refreshRowsNotifier();
      _notifyRowListeners(toEvict);
    }
    return changes.insertedPrimaryKeys;
  }

  List<dynamic> _untagRetainedRowsTheSnapshotDisowns(
    Set<dynamic> snapshotKeys,
    bool Function(Map<String, dynamic> rowJson) claimsRow, {
    Set<dynamic>? protectedKeys,
  }) {
    if (!decoder.supportsJsonSerialization) return const [];
    final disowned = <dynamic>[];
    for (final pk in _retainedTags.keys.toList()) {
      if (snapshotKeys.contains(pk)) continue;
      if (_rowOwners.containsKey(pk) || _previousOwners.containsKey(pk)) {
        continue;
      }
      if (protectedKeys != null && protectedKeys.contains(pk)) continue;
      final row = _rowsByPrimaryKey[pk];
      final rowJson = row == null ? null : decoder.toJson(row);
      if (rowJson == null || !claimsRow(rowJson)) continue;
      _retainedTags.remove(pk);
      disowned.add(pk);
    }
    return disowned;
  }

  @internal
  void dropQuerySet(
    int querySetId, {
    Set<dynamic>? protectedKeys,
    QuerySetTags Function()? retainTags,
    EventContext? deleteContext,
  }) {
    final toEvict = <dynamic>[];
    QuerySetTags? tags;
    void retain(dynamic pk) {
      tags ??= retainTags!();
      final row = _rowsByPrimaryKey[pk];
      final rowJson = row == null || !decoder.supportsJsonSerialization
          ? null
          : decoder.toJson(row);
      _addRetainedTags(pk, tags!.tagsForRow(rowJson));
    }

    void evictOrRetain(dynamic pk, {required bool protected}) {
      if (retainTags != null) {
        retain(pk);
        return;
      }
      if (!protected) toEvict.add(pk);
    }

    for (final entry in _rowOwners.entries.toList()) {
      final pk = entry.key;
      final owners = entry.value;
      if (!owners.contains(querySetId)) continue;
      owners.remove(querySetId);
      if (owners.isEmpty) {
        _rowOwners.remove(pk);
        evictOrRetain(
          pk,
          protected: protectedKeys != null && protectedKeys.contains(pk),
        );
      }
    }
    for (final entry in _previousOwners.entries.toList()) {
      final pk = entry.key;
      final owners = entry.value;
      if (!owners.contains(querySetId)) continue;
      owners.remove(querySetId);
      if (owners.isEmpty) {
        _previousOwners.remove(pk);
        if (!_rowOwners.containsKey(pk)) {
          evictOrRetain(
            pk,
            protected: protectedKeys != null && protectedKeys.contains(pk),
          );
        }
      }
    }
    _unsubscribeEvictionCount += toEvict.length;
    _evictEmittingDeletes(toEvict, deleteContext);
  }

  bool _isHeld(dynamic primaryKey) =>
      _rowOwners.containsKey(primaryKey) ||
      _previousOwners.containsKey(primaryKey);

  void _releasePreviousOwner(dynamic primaryKey, int querySetId) {
    final owners = _previousOwners[primaryKey];
    if (owners == null) return;
    owners.remove(querySetId);
    if (owners.isEmpty) _previousOwners.remove(primaryKey);
  }

  @internal
  int get ownerEntryCount => _rowOwners.length;

  @internal
  Set<dynamic> ownedKeys(dynamic primaryKey) =>
      (_rowOwners[primaryKey] ?? _previousOwners[primaryKey])?.toSet() ??
      const {};

  @internal
  void holdRowForSets(dynamic primaryKey, Set<int> querySetIds) {
    if (querySetIds.isEmpty) return;
    final owners = _previousOwners.putIfAbsent(primaryKey, RowOwners.new);
    for (final id in querySetIds) {
      owners.add(id);
    }
  }

  @internal
  Set<dynamic> liveOwnedKeys(dynamic primaryKey) =>
      _rowOwners[primaryKey]?.toSet() ?? const {};

  @internal
  int get pendingOwnerEntryCount => _previousOwners.length;

  @internal
  void beginReconnectGeneration() {
    if (_rowOwners.isEmpty) return;
    for (final entry in _rowOwners.entries) {
      final existing = _previousOwners[entry.key];
      if (existing == null) {
        _previousOwners[entry.key] = entry.value;
      } else {
        existing.addAll(entry.value);
      }
    }
    _rowOwners = {};
  }

  @internal
  int finalizeReconnectGeneration({
    Set<dynamic>? protectedKeys,
    bool Function(Set<int> owners)? retainWhere,
    bool Function(Set<int> owners)? carryWhere,
    EventContext? context,
    void Function(dynamic primaryKey, Map<String, dynamic>? committedRowJson)?
    onProtectedKeyCommitted,
  }) {
    if (_previousOwners.isEmpty) return 0;
    final evicted = <dynamic>[];
    final carried = <dynamic, RowOwners>{};
    for (final entry in _previousOwners.entries) {
      final pk = entry.key;
      if (_rowOwners.containsKey(pk)) continue;
      if (carryWhere != null && carryWhere(entry.value.toSet())) {
        carried[pk] = entry.value;
        continue;
      }
      if (retainWhere != null && retainWhere(entry.value.toSet())) continue;
      if (protectedKeys != null && protectedKeys.contains(pk)) {
        onProtectedKeyCommitted?.call(pk, null);
        continue;
      }
      evicted.add(pk);
    }
    _previousOwners
      ..clear()
      ..addAll(carried);
    _evictEmittingDeletes(evicted, context);
    return evicted.length;
  }

  /// Returns the number of rows in the cache
  ///
  /// Example:
  /// ```dart
  /// print('Total notes: ${noteTable.count()}');
  /// ```
  int count() {
    return hasPrimaryKey ? _rowsByPrimaryKey.length : _noPkEntries().length;
  }

  /// Finds a row by its primary key
  ///
  /// Returns null if the row is not found or if the table has no primary key.
  ///
  /// Example:
  /// ```dart
  /// final note = noteTable.find(42);
  /// if (note != null) {
  ///   print('Found: ${note.title}');
  /// }
  /// ```
  T? find(dynamic primaryKey) => _rowsByPrimaryKey[primaryKey];

  /// Returns an iterable of all rows in the cache
  ///
  /// Example:
  /// ```dart
  /// for (final note in noteTable.iter()) {
  ///   print('${note.id}. ${note.title}');
  /// }
  /// ```
  Iterable<T> iter() {
    return hasPrimaryKey
        ? _rowsByPrimaryKey.values
        : _noPkEntries().map((e) => e.row);
  }

  Iterable<Map<String, dynamic>?> rowJsons() => [
    for (final row in iter()) decoder.toJson(row),
  ];

  @internal
  Set<dynamic> get primaryKeys =>
      hasPrimaryKey ? _rowsByPrimaryKey.keys.toSet() : const {};

  @internal
  void applyDeletes(BsatnRowList deletes) {
    final rowBytes = deletes.getRows();
    for (final bytes in rowBytes) {
      final bsatnDecoder = BsatnDecoder(bytes);
      final row = decoder.decode(bsatnDecoder);
      final primaryKey = decoder.getPrimaryKey(row);
      if (primaryKey != null) {
        _evictRow(primaryKey);
      } else {
        _removeUntaggedNoPkRow(row, null);
      }
    }
  }

  /// Clears all rows from the cache
  ///
  /// Example:
  /// ```dart
  /// noteTable.clear();
  /// ```
  void clear() {
    _rowsByPrimaryKey.clear();
    _rows.clear();
    _rowOwners.clear();
    _previousOwners.clear();
    _retainedTags.clear();
    _refreshRowsNotifier();
    if (_rowNotifiers.isNotEmpty) {
      _notifyRowListeners(_rowNotifiers.keys.toList());
    }
  }

  /// Apply initial subscription data with event context
  ///
  /// Called when initial subscription data arrives. Emits events with
  /// SubscribeAppliedEvent so users can distinguish initial load from updates.
  @internal
  Set<dynamic> applyInitialData(
    BsatnRowList inserts,
    EventContext context, {
    Set<dynamic>? protectedKeys,
    int? querySetId,
  }) {
    // Treat initial data as inserts with no deletes
    final changes = _applyChanges(
      BsatnRowList.empty(),
      inserts,
      protectedKeys: protectedKeys,
      querySetId: querySetId,
    );
    _emitChanges(changes, context);
    return changes.insertedPrimaryKeys;
  }

  @internal
  void dispose() {
    if (!_subscribedCompleter.isCompleted) {
      _subscribedCompleter.complete();
    }
    for (final notifier in _rowNotifiers.values) {
      notifier.dispose();
    }
    _rowNotifiers.clear();
    rows.dispose();
    lastBatch.dispose();
    _onInsertController.close();
    _onUpdateController.close();
    _onDeleteController.close();
  }

  @internal
  List<Map<String, dynamic>> toSerializable({
    List<Map<String, dynamic>> excludeRows = const [],
    Set<String> excludeRequestIds = const {},
  }) {
    if (!decoder.supportsJsonSerialization) {
      throw UnsupportedError(
        'Table "$tableName" decoder does not support JSON serialization. '
        'Implement toJson() and fromJson() in your RowDecoder.',
      );
    }
    final Iterable<Map<String, dynamic>> all;
    if (hasPrimaryKey) {
      all = _rowsByPrimaryKey.values.map((row) => decoder.toJson(row)!);
    } else {
      all = _noPkEntries()
          .where(
            (e) =>
                e.requestId == null || !excludeRequestIds.contains(e.requestId),
          )
          .map((e) => decoder.toJson(e.row)!);
    }
    if (excludeRows.isEmpty) return [..._unreadableJson, ...all];
    final remaining = List<Map<String, dynamic>>.of(excludeRows);
    final out = <Map<String, dynamic>>[..._unreadableJson];
    for (final row in all) {
      final matchIndex = remaining.indexWhere((e) => _jsonEquals(e, row));
      if (matchIndex >= 0) {
        remaining.removeAt(matchIndex);
      } else {
        out.add(row);
      }
    }
    return out;
  }

  final List<Map<String, dynamic>> _unreadableJson = [];
  bool _unreadableRowsLogged = false;

  @internal
  T? rowFromJson(Map<String, dynamic> json) {
    try {
      final row = decoder.fromJson(json);
      if (row != null) return row;
      _logUnreadableRow('the decoder returned null');
    } catch (e) {
      _logUnreadableRow(e);
    }
    return null;
  }

  @internal
  dynamic primaryKeyFromJson(Map<String, dynamic> json) {
    final row = rowFromJson(json);
    return row == null ? null : decoder.getPrimaryKey(row);
  }

  @internal
  Set<dynamic> primaryKeysOfRows(BsatnRowList rows) {
    final keys = <dynamic>{};
    for (final bytes in rows.getRows()) {
      final key = decoder.getPrimaryKey(decoder.decode(BsatnDecoder(bytes)));
      if (key != null) keys.add(key);
    }
    return keys;
  }

  void _logUnreadableRow(Object reason) {
    if (_unreadableRowsLogged) return;
    _unreadableRowsLogged = true;
    SdkLogger.e(
      'Rows of table "$tableName" cannot be read; they are kept in the '
      'offline copy and skipped in memory. First error: $reason',
    );
  }

  @internal
  void loadFromSerializable(List<Map<String, dynamic>> jsonRows) {
    if (!decoder.supportsJsonSerialization) {
      throw UnsupportedError(
        'Table "$tableName" decoder does not support JSON serialization. '
        'Implement toJson() and fromJson() in your RowDecoder.',
      );
    }
    _rowsByPrimaryKey.clear();
    _rows.clear();
    _rowOwners.clear();
    _previousOwners.clear();
    _retainedTags.clear();
    _unreadableJson.clear();
    _unreadableTagRows.clear();
    for (final json in jsonRows) {
      final row = rowFromJson(json);
      if (row == null) {
        _unreadableJson.add(json);
        continue;
      }
      final primaryKey = decoder.getPrimaryKey(row);
      if (primaryKey != null) {
        _rowsByPrimaryKey[primaryKey] = row;
      } else {
        _rows.add(_CachedRow(row));
      }
    }
    _refreshRowsNotifier();
    if (_rowNotifiers.isNotEmpty) {
      _notifyRowListeners(_rowNotifiers.keys.toList());
    }
  }

  @internal
  List<Map<String, dynamic>> tagsToSerializable(
    QuerySetTags? Function(int querySetId, String tableName) resolveQueryTags, {
    Set<dynamic> excludePrimaryKeys = const {},
  }) {
    final resolved = <int, QuerySetTags?>{};
    QuerySetTags? tagsOf(int querySetId) => resolved.putIfAbsent(
      querySetId,
      () => resolveQueryTags(querySetId, tableName),
    );

    final out = <Map<String, dynamic>>[];
    final pks = <dynamic>{
      ..._retainedTags.keys,
      ..._rowOwners.keys,
      ..._previousOwners.keys,
    };
    for (final pk in pks) {
      if (excludePrimaryKeys.contains(pk)) continue;
      final row = _rowsByPrimaryKey[pk];
      if (row == null) continue;
      final tags = <int>{...?_retainedTags[pk]};
      Map<String, dynamic>? rowJson;
      void fold(RowOwners? owners) {
        if (owners == null) return;
        for (final querySetId in owners.ids) {
          final setTags = tagsOf(querySetId);
          if (setTags == null) continue;
          rowJson ??= decoder.toJson(row);
          tags.addAll(setTags.tagsForRow(rowJson));
        }
      }

      fold(_rowOwners[pk]);
      fold(_previousOwners[pk]);
      if (tags.isEmpty) continue;
      out.add({'pk': pk.toString(), 'qtags': tags.toList()});
    }
    return [..._unreadableTagRows, ...out];
  }

  final List<Map<String, dynamic>> _unreadableTagRows = [];

  @internal
  void loadRetainedTags(List<Map<String, dynamic>> tagRows) {
    if (tagRows.isEmpty) return;
    final pksByString = <String, dynamic>{
      for (final pk in _rowsByPrimaryKey.keys) pk.toString(): pk,
    };
    for (final tagRow in tagRows) {
      final pkString = tagRow['pk'];
      final tags = tagRow['qtags'];
      if (pkString is! String || tags is! List) continue;
      final pk = pksByString[pkString];
      if (pk == null) {
        if (_unreadableJson.isNotEmpty) _unreadableTagRows.add(tagRow);
        continue;
      }
      final parsed = <int>{
        for (final tag in tags)
          if (tag is int) tag,
      };
      if (parsed.isEmpty) continue;
      _addRetainedTags(pk, parsed);
    }
  }

  @internal
  void retainRowWithTags(dynamic primaryKey, Set<int> tags) {
    if (tags.isEmpty) return;
    _addRetainedTags(primaryKey, tags);
  }

  void _addRetainedTags(dynamic primaryKey, Set<int> tags) {
    _retainedTags.putIfAbsent(primaryKey, () => <int>{}).addAll(tags);
    if (tags.any((tag) => tag != unclaimedInsertTag)) {
      _dropUnclaimedTag(primaryKey);
    }
  }

  bool _hasQueryTag(dynamic primaryKey) =>
      _retainedTags[primaryKey]?.any((tag) => tag != unclaimedInsertTag) ??
      false;

  void _dropUnclaimedTag(dynamic primaryKey) {
    final tags = _retainedTags[primaryKey];
    if (tags == null || !tags.remove(unclaimedInsertTag)) return;
    if (tags.isEmpty) _retainedTags.remove(primaryKey);
  }

  @internal
  void insertRow(T row, {String? requestId}) {
    final primaryKey = decoder.getPrimaryKey(row);
    if (primaryKey != null) {
      _rowsByPrimaryKey[primaryKey] = row;
    } else {
      _rows.add(_CachedRow(row, requestId: requestId));
    }
    _refreshRowsNotifier();
    if (primaryKey != null && _rowNotifiers.containsKey(primaryKey)) {
      _notifyRowListeners([primaryKey]);
    }
  }

  @internal
  @visibleForTesting
  void insertServerOwnedRow(T row, {int querySetId = 0}) {
    final primaryKey = decoder.getPrimaryKey(row);
    insertRow(row);
    if (primaryKey != null) {
      _rowOwners.putIfAbsent(primaryKey, RowOwners.new).add(querySetId);
    }
  }

  @internal
  void updateRow(T row) {
    if (!hasPrimaryKey) {
      throw StateError(
        'updateRow called on no-PK table "$tableName". '
        'Rebuild the cache via applyTransactionUpdate or loadFromSerializable instead.',
      );
    }
    final primaryKey = decoder.getPrimaryKey(row);
    if (primaryKey != null) {
      _rowsByPrimaryKey[primaryKey] = row;
    }
    _refreshRowsNotifier();
    if (primaryKey != null && _rowNotifiers.containsKey(primaryKey)) {
      _notifyRowListeners([primaryKey]);
    }
  }

  @internal
  void deleteRow(dynamic primaryKey) {
    if (!hasPrimaryKey) {
      throw StateError(
        'deleteRow called on no-PK table "$tableName". '
        'Rebuild the cache via applyTransactionUpdate or loadFromSerializable instead.',
      );
    }
    _rowsByPrimaryKey.remove(primaryKey);
    _refreshRowsNotifier();
    if (_rowNotifiers.containsKey(primaryKey)) {
      _notifyRowListeners([primaryKey]);
    }
  }

  @internal
  T? getRow(dynamic primaryKey) => _rowsByPrimaryKey[primaryKey];

  /// Returns a [ValueNotifier] that fires only when the row with this
  /// [primaryKey] changes. Fires when the row's value changes per `==` —
  /// a server touch that doesn't change any field is de-duplicated.
  ///
  /// The notifier is cached per key: repeated calls with the same key
  /// return the same instance. When the last listener detaches, the notifier
  /// is disposed and removed from the cache on the next microtask; a
  /// subsequent `rowNotifier(pk)` call creates a fresh instance.
  ///
  /// Only valid for tables with a declared primary key. Throws [StateError]
  /// on no-PK tables.
  ///
  /// ```dart
  /// final entity = client.entity.rowNotifier(entityId);
  /// entity.addListener(() => print('entity changed: ${entity.value}'));
  /// ```
  ValueNotifier<T?> rowNotifier(dynamic primaryKey) {
    if (!hasPrimaryKey) {
      throw StateError(
        'rowNotifier called on no-PK table "$tableName". '
        'Per-row notifiers require a declared primary key.',
      );
    }
    return _rowNotifiers.putIfAbsent(
      primaryKey,
      () => _AutoDisposeNotifier<T?>(
        _rowsByPrimaryKey[primaryKey],
        onEmpty: () => _removeRowNotifier(primaryKey),
      ),
    );
  }

  @internal
  void emitBatch(List<TableEventSpec> specs, EventContext context) {
    _refreshRowsNotifier();
    if (specs.isEmpty) return;

    final events = <TableEvent<T>>[];
    for (final spec in specs) {
      switch (spec.kind) {
        case .insert:
          events.add(TableInsertEvent<T>(context, spec.newRow as T));
        case .update:
          events.add(
            TableUpdateEvent<T>(context, spec.oldRow as T, spec.newRow as T),
          );
        case .delete:
          events.add(TableDeleteEvent<T>(context, spec.oldRow as T));
      }
    }

    for (final event in events) {
      switch (event) {
        case TableInsertEvent<T>():
          _onInsertController.add(event);
        case TableUpdateEvent<T>():
          _onUpdateController.add(event);
        case TableDeleteEvent<T>():
          _onDeleteController.add(event);
      }
    }

    _publishTransientBatch(TransactionBatch<T>(context, events));
  }

  @internal
  void removeRowsWhere(bool Function(dynamic pk) test) {
    final touchedKeys = <dynamic>[];
    if (_rowNotifiers.isNotEmpty) {
      for (final key in _rowNotifiers.keys) {
        if (test(key)) touchedKeys.add(key);
      }
    }
    final matchedKeys = _rowsByPrimaryKey.keys.where(test).toList();
    for (final key in matchedKeys) {
      _rowsByPrimaryKey.remove(key);
      _rowOwners.remove(key);
      _retainedTags.remove(key);
    }
    _rows.removeWhere((entry) {
      final pk = decoder.getPrimaryKey(entry.row);
      return test(pk);
    });
    _refreshRowsNotifier();
    if (touchedKeys.isNotEmpty) {
      _notifyRowListeners(touchedKeys);
    }
  }

  @internal
  void removeNoPkRow(Map<String, dynamic> rowJson, {String? requestId}) {
    if (hasPrimaryKey) return;
    if (requestId != null) {
      final i = _rows.indexWhere((e) => e.requestId == requestId);
      if (i >= 0) {
        _rows.removeAt(i);
        _refreshRowsNotifier();
      }
      return;
    }
    for (var i = 0; i < _rows.length; i++) {
      final asJson = decoder.toJson(_rows[i].row);
      if (asJson != null && _jsonEquals(asJson, rowJson)) {
        _rows.removeAt(i);
        _refreshRowsNotifier();
        return;
      }
    }
  }

  @internal
  void clearNoPkRequestTag(String requestId) {
    if (hasPrimaryKey) return;
    for (final entry in _rows) {
      if (entry.requestId == requestId) entry.requestId = null;
    }
  }

  @internal
  void clearUntaggedNoPkRows({int? querySetId}) {
    if (hasPrimaryKey) return;
    final before = _rows.length;
    _rows.removeWhere(
      (e) =>
          e.requestId == null &&
          (querySetId == null ||
              e.querySetId == null ||
              e.querySetId == querySetId),
    );
    if (_rows.length != before) _refreshRowsNotifier();
  }

  void _removeUntaggedNoPkRow(T row, int? querySetId) {
    bool matches(_CachedRow<T> e) => e.requestId == null && e.row == row;
    var i = _rows.indexWhere((e) => matches(e) && e.querySetId == querySetId);
    if (i < 0) i = _rows.indexWhere((e) => matches(e) && e.querySetId == null);
    if (i >= 0) _rows.removeAt(i);
  }

  /// Removes the rows that only [querySetId] holds in a table without a
  /// primary key. With [retain] the rows stay, owned by no query set.
  @internal
  void dropNoPkQuerySet(
    int querySetId, {
    bool retain = false,
    EventContext? deleteContext,
  }) {
    if (hasPrimaryKey) return;
    final dropped = _rows.where((e) => e.querySetId == querySetId).toList();
    if (dropped.isEmpty) return;
    if (retain) {
      for (final entry in dropped) {
        entry.querySetId = _noPkRowHeldByOther(entry) ? querySetId : null;
      }
      _rows.removeWhere((e) => e.querySetId == querySetId);
      _refreshRowsNotifier();
      return;
    }
    _rows.removeWhere((e) => e.querySetId == querySetId);
    _unsubscribeEvictionCount += dropped.length;
    if (deleteContext == null) {
      _refreshRowsNotifier();
      return;
    }
    final changes = _RowChanges<T>();
    for (final entry in dropped) {
      if (!_noPkRowHeld(entry.row)) changes.deleted.add(entry.row);
    }
    _emitChanges(changes, deleteContext);
  }

  bool _noPkRowHeldByOther(_CachedRow<T> entry) => _rows.any(
    (e) =>
        !identical(e, entry) &&
        e.requestId == null &&
        e.querySetId != entry.querySetId &&
        e.row == entry.row,
  );

  bool _jsonEquals(Map<String, dynamic> a, Map<String, dynamic> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key) || b[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  @internal
  bool sameContent(T a, T b) {
    if (a == b) return true;
    final aJson = decoder.toJson(a);
    if (aJson == null) return false;
    return _deepEquals(aJson, decoder.toJson(b));
  }

  static bool _deepEquals(Object? a, Object? b) {
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final entry in a.entries) {
        if (!b.containsKey(entry.key)) return false;
        if (!_deepEquals(entry.value, b[entry.key])) return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  void _refreshRowsNotifier() {
    rows.value = hasPrimaryKey
        ? List<T>.of(_rowsByPrimaryKey.values)
        : _noPkEntries().map((e) => e.row).toList();
  }

  /// The rows of a table without a primary key, each one once.
  ///
  /// The server sends a row once for each query set that matches it, and the
  /// cache keeps one entry per query set so that each set can remove its own.
  /// A table is a set, so equal rows from two query sets are the same row.
  Iterable<_CachedRow<T>> _noPkEntries() {
    int? firstOwner;
    var shared = false;
    for (final entry in _rows) {
      final owner = entry.querySetId;
      if (owner == null) continue;
      firstOwner ??= owner;
      if (owner != firstOwner) {
        shared = true;
        break;
      }
    }
    if (!shared) return _rows;
    final seen = <T>{};
    return _rows.where((e) => e.querySetId == null || seen.add(e.row)).toList();
  }

  bool _noPkRowHeld(T row) =>
      _rows.any((e) => e.requestId == null && e.row == row);

  void _removeRowNotifier(dynamic primaryKey) {
    final removed = _rowNotifiers.remove(primaryKey);
    removed?.dispose();
  }

  void _notifyRowListeners(Iterable<dynamic> touchedKeys) {
    for (final key in touchedKeys) {
      final notifier = _rowNotifiers[key];
      if (notifier != null) {
        notifier.value = _rowsByPrimaryKey[key];
      }
    }
  }

  void _emitChanges(_RowChanges<T> changes, EventContext context) {
    if (!isEvent) {
      SdkLogger.d(
        'EMIT_CHANGES[$tableName]: inserts=${changes.inserted.length}, updates=${changes.updated.length}, deletes=${changes.deleted.length}',
      );
    }

    final events = <TableEvent<T>>[];
    for (final row in changes.inserted) {
      events.add(TableInsertEvent<T>(context, row));
    }
    for (final row in changes.deleted) {
      events.add(TableDeleteEvent<T>(context, row));
    }
    for (final (oldRow, newRow) in changes.updated) {
      events.add(TableUpdateEvent<T>(context, oldRow, newRow));
    }

    _refreshRowsNotifier();

    if (_rowNotifiers.isNotEmpty) {
      final touchedKeys = <dynamic>{};
      for (final row in changes.inserted) {
        final pk = decoder.getPrimaryKey(row);
        if (pk != null) touchedKeys.add(pk);
      }
      for (final row in changes.deleted) {
        final pk = decoder.getPrimaryKey(row);
        if (pk != null) touchedKeys.add(pk);
      }
      for (final (_, newRow) in changes.updated) {
        final pk = decoder.getPrimaryKey(newRow);
        if (pk != null) touchedKeys.add(pk);
      }
      _notifyRowListeners(touchedKeys);
    }

    for (final event in events) {
      switch (event) {
        case TableInsertEvent<T>():
          _onInsertController.add(event);
        case TableUpdateEvent<T>():
          _onUpdateController.add(event);
        case TableDeleteEvent<T>():
          _onDeleteController.add(event);
      }
    }

    if (events.isNotEmpty) {
      _publishTransientBatch(TransactionBatch<T>(context, events));
    }
  }

  _RowChanges<T> _applyChanges(
    BsatnRowList deletes,
    BsatnRowList inserts, {
    Set<dynamic>? protectedKeys,
    bool reconcile = false,
    bool Function(T a, T b)? sameRow,
    int? querySetId,
    void Function(dynamic primaryKey, Map<String, dynamic>? committedRowJson)?
    onProtectedKeyCommitted,
  }) {
    // True when another query set holds rows of this table without a primary
    // key: only then can a row of this change be in the table a second time.
    final noPkShared =
        !hasPrimaryKey &&
        _rows.any((e) => e.requestId == null && e.querySetId != querySetId);
    final isSame = sameRow ?? (T a, T b) => a == b;
    final changes = _RowChanges<T>();
    final oldValues = <dynamic, T>{};
    final pendingDeletes = <(dynamic, T)>[];
    final protectedInsertedRows = <dynamic, T>{};
    final alreadyGoneKeys = <dynamic>{};

    final deleteBytes = deletes.getRows();
    final insertBytes = inserts.getRows();

    final insertedKeysRaw = primaryKeysOfRows(inserts);
    for (final primaryKey in primaryKeysOfRows(deletes)) {
      if (!insertedKeysRaw.contains(primaryKey)) {
        changes.serverAbsentKeys.add(primaryKey);
      }
    }
    changes.serverPresentKeys.addAll(insertedKeysRaw);

    for (final bytes in deleteBytes) {
      final bsatnDecoder = BsatnDecoder(bytes);
      final row = decoder.decode(bsatnDecoder);
      final primaryKey = decoder.getPrimaryKey(row);
      if (primaryKey != null) {
        if (protectedKeys != null && protectedKeys.contains(primaryKey)) {
          continue;
        }
        changes.touchedKeys.add(primaryKey);
        final old = _rowsByPrimaryKey.remove(primaryKey);
        if (old != null) {
          oldValues[primaryKey] = old;
          pendingDeletes.add((primaryKey, old));
        } else if (!reconcile) {
          pendingDeletes.add((primaryKey, row));
        } else {
          alreadyGoneKeys.add(primaryKey);
        }
      } else {
        _removeUntaggedNoPkRow(row, querySetId);
        if (!noPkShared || !_noPkRowHeld(row)) changes.deleted.add(row);
      }
    }

    final coalescedKeys = <dynamic>{};
    for (final bytes in insertBytes) {
      final bsatnDecoder = BsatnDecoder(bytes);
      final row = decoder.decode(bsatnDecoder);
      final primaryKey = decoder.getPrimaryKey(row);

      if (primaryKey != null) {
        if (protectedKeys != null && protectedKeys.contains(primaryKey)) {
          protectedInsertedRows[primaryKey] = row;
          continue;
        }
        changes.touchedKeys.add(primaryKey);
        changes.insertedPrimaryKeys.add(primaryKey);
        alreadyGoneKeys.remove(primaryKey);
        if (oldValues.containsKey(primaryKey)) {
          final old = oldValues[primaryKey] as T;
          if (!(reconcile && old == row)) {
            changes.updated.add((old, row));
          }
          coalescedKeys.add(primaryKey);
        } else if (reconcile) {
          final existing = _rowsByPrimaryKey[primaryKey];
          if (existing == null) {
            changes.inserted.add(row);
            changes.freshInsertedPrimaryKeys.add(primaryKey);
          } else if (!isSame(existing, row)) {
            changes.updated.add((existing, row));
          }
        } else {
          changes.inserted.add(row);
          if (!_rowsByPrimaryKey.containsKey(primaryKey)) {
            changes.freshInsertedPrimaryKeys.add(primaryKey);
          }
        }
        _rowsByPrimaryKey[primaryKey] = row;
      } else {
        if (!noPkShared || !_noPkRowHeld(row)) changes.inserted.add(row);
        _rows.add(_CachedRow(row, querySetId: querySetId));
      }
    }

    for (final (primaryKey, deletedRow) in pendingDeletes) {
      if (!coalescedKeys.contains(primaryKey)) {
        changes.deleted.add(deletedRow);
        changes.removedPrimaryKeys.add(primaryKey);
      }
    }
    changes.removedPrimaryKeys.addAll(alreadyGoneKeys);

    if (onProtectedKeyCommitted != null) {
      for (final entry in protectedInsertedRows.entries) {
        onProtectedKeyCommitted(entry.key, decoder.toJson(entry.value));
      }
    }

    return changes;
  }

  void _publishTransientBatch(TransactionBatch<T> batch) {
    _lastBatch.publish(batch);
  }

  @internal
  @visibleForTesting
  bool sharesOwnerSet(dynamic primaryKey) {
    final owners = _rowOwners[primaryKey];
    return owners != null && owners.hasSharedOwnerSet;
  }

  void _evictRow(dynamic primaryKey) {
    _rowsByPrimaryKey.remove(primaryKey);
    _rowOwners.remove(primaryKey);
    _previousOwners.remove(primaryKey);
    _retainedTags.remove(primaryKey);
  }

  void _evictEmittingDeletes(List<dynamic> keys, EventContext? context) {
    if (keys.isEmpty) return;
    final changes = _RowChanges<T>();
    for (final pk in keys) {
      final row = _rowsByPrimaryKey[pk];
      if (context != null && row != null) changes.deleted.add(row);
      _evictRow(pk);
    }
    if (context == null) {
      _refreshRowsNotifier();
    } else {
      _emitChanges(changes, context);
    }
    _notifyRowListeners(keys);
  }
}

class _CachedRow<T> {
  _CachedRow(this.row, {this.requestId, this.querySetId});
  final T row;
  String? requestId;

  /// The query set that sent this row of a table without a primary key.
  /// Null for a row that no live query set owns (loaded from disk, optimistic
  /// or retained after an unsubscribe).
  int? querySetId;
}

class _RowChanges<T> {
  final List<T> inserted = [];
  final List<T> deleted = [];
  final List<(T, T)> updated = [];
  final Set<dynamic> touchedKeys = {};
  final Set<dynamic> insertedPrimaryKeys = {};
  final Set<dynamic> freshInsertedPrimaryKeys = {};
  final Set<dynamic> removedPrimaryKeys = {};
  final Set<dynamic> serverPresentKeys = {};
  final Set<dynamic> serverAbsentKeys = {};
}

class _AutoDisposeNotifier<T> extends ValueNotifier<T> {
  final VoidCallback onEmpty;
  bool _disposed = false;

  _AutoDisposeNotifier(super.value, {required this.onEmpty});

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    scheduleMicrotask(() {
      if (_disposed) return;
      if (!hasListeners) onEmpty();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class _TransientNotifier<V> extends ValueNotifier<V?> {
  V? _current;

  _TransientNotifier() : super(null);

  @override
  V? get value => _current;

  @override
  set value(V? newValue) {
    if (_current == newValue) return;
    _current = newValue;
    notifyListeners();
  }

  void publish(V newValue) {
    _current = newValue;
    notifyListeners();
    _current = null;
  }
}
