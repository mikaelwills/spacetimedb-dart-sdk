import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'package:spacetimedb_sdk/src/cache/client_cache.dart';
import 'package:spacetimedb_sdk/src/cache/table_cache.dart';
import 'package:spacetimedb_sdk/src/connection/spacetimedb_connection.dart';
import 'package:spacetimedb_sdk/src/connection/connection_state.dart';
import 'package:spacetimedb_sdk/src/exceptions.dart';
import 'package:spacetimedb_sdk/src/reducers/transaction_result.dart';
import 'package:spacetimedb_sdk/src/reducers/mutation_handler.dart';
import 'package:spacetimedb_sdk/src/offline/awaited_rows.dart';
import 'package:spacetimedb_sdk/src/offline/offline_queue_policy.dart';
import 'package:spacetimedb_sdk/src/offline/offline_storage.dart';
import 'package:spacetimedb_sdk/src/offline/optimistic_state_manager.dart';
import 'package:spacetimedb_sdk/src/offline/pending_mutation.dart';
import 'package:spacetimedb_sdk/src/offline/sync_state.dart';
import 'package:spacetimedb_sdk/src/subscription/query_set_tags.dart';
import 'package:spacetimedb_sdk/src/utils/sdk_logger.dart';

typedef SendReducer = Future<TransactionResult> Function(
  String reducerName,
  Uint8List args, {
  String? requestId,
});

class MutationSyncer implements MutationHandler {
  final SpacetimeDbConnection _connection;
  final OfflineStorage _storage;
  final OptimisticStateManager _optimisticState;
  final ClientCache _cache;
  final SendReducer _send;
  final OfflineQueuePolicy _policy;

  QuerySetTags? Function(int querySetId, String tableName)? querySetTagResolver;

  bool _syncLoopActive = false;
  _ResyncRequest? _resyncRequest;
  bool _lastCyclePaused = false;
  bool _disposed = false;
  bool _storageInitialized = false;
  int _cachedPendingCount = 0;
  SyncState _currentSyncState = const SyncState();

  Timer? _retryTimer;
  DateTime? _nextRetryAt;
  int _retryAttempt = 0;
  static const Duration _initialRetryDelay = Duration(seconds: 5);
  static const Duration _maxRetryDelay = Duration(seconds: 60);

  final Map<String, int> _abortRecheckCount = {};
  final Set<String> _lateCommitted = {};
  static const int _maxAbortRecheck = 3;
  bool _timedOutAwaitingRetry = false;
  final Set<String> _unreadableTables = {};

  static const String failuresSnapshotName = '__failures__';
  final List<MutationSyncResult> _failures = [];
  final Set<String> _awaitingDequeue = {};
  int _failureTotal = 0;
  bool _failuresUnreadable = false;
  final Set<String> _dismissalsInFlight = {};
  Timer? _failureRetryTimer;

  bool get _persistsFailures => _policy.maxRetainedFailures == null;

  late final AwaitedRows _awaitedRows = AwaitedRows(_cache);

  static const Duration snapshotFlushWindow = Duration(seconds: 2);
  final Set<String> _dirtySnapshotTables = {};
  Timer? _snapshotFlushTimer;
  Timer? _snapshotRetryTimer;
  int _snapshotRetryAttempt = 0;
  Future<void> _snapshotFlushes = Future<void>.value();

  final StreamController<SyncState> _syncStateController =
      StreamController<SyncState>.broadcast();
  final StreamController<MutationSyncResult> _mutationSyncResultController =
      StreamController<MutationSyncResult>.broadcast();

  MutationSyncer({
    required this._connection,
    required this._storage,
    required this._optimisticState,
    required this._cache,
    required this._send,
    this._policy = const OfflineQueuePolicy(),
  });

  Stream<SyncState> get onSyncStateChanged => _syncStateController.stream;
  Stream<MutationSyncResult> get onMutationSyncResult =>
      _mutationSyncResultController.stream;
  SyncState get syncState => _currentSyncState;

  @override
  void trySyncNow() {
    SdkLogger.d('Immediate sync triggered by reducer call');
    syncPendingMutations(afterNewEdit: true);
  }

  @override
  void onMutationQueued(String requestId, List<OptimisticChange>? changes) {
    SdkLogger.d(
      'onMutationQueued called: requestId=$requestId, changes=${changes?.length ?? 0}',
    );
    _optimisticState.markRequestDurablyQueued(requestId);
    _cachedPendingCount++;
    _updateSyncState(
      _currentSyncState.copyWith(pendingCount: _cachedPendingCount),
    );
  }

  @override
  void onOptimisticChanges(String requestId, List<OptimisticChange>? changes) {
    _optimisticState.applyOptimisticChanges(requestId, changes);
    markSnapshotsDirty(changes?.map((c) => c.tableName).toSet() ?? const {});
  }

  @override
  void onRollbackOptimistic(String requestId) {
    SdkLogger.w(
      'Rolling back optimistic changes for request $requestId due to timeout/failure',
    );
    markSnapshotsDirty(_optimisticState.rollbackOptimisticChanges(requestId));
  }

  void markLateCommitted(String requestId) {
    _lateCommitted.add(requestId);
    syncPendingMutations();
  }

  Future<void> _persistSavedTables(PendingMutation mutation) async {
    final tables = {
      for (final change
          in mutation.optimisticChanges ?? const <OptimisticChange>[])
        change.tableName,
    };
    if (tables.isEmpty) return;
    await persistTableSnapshots(onlyTables: tables);
  }

  Future<_SyncStep> _settleLateSaved(PendingMutation mutation) async {
    final requestId = mutation.requestId;
    _lateCommitted.remove(requestId);
    _abortRecheckCount.remove(requestId);
    _optimisticState.clearConfirmedOverlay(requestId);
    if (!await _saveConfirmedInserts(mutation)) return _SyncStep.stop;
    await _storage.dequeueMutation(requestId);
    _decrementPendingCount();
    await _persistSavedTables(mutation);
    if (!_disposed) {
      _mutationSyncResultController.add(
        MutationSyncResult(
          requestId: requestId,
          reducerName: mutation.reducerName,
          success: true,
        ),
      );
    }
    return _SyncStep.next;
  }

  Future<void> updatePendingCount() async {
    final pending = await _storage.getPendingMutations();
    _cachedPendingCount = pending.length;
    _updateSyncState(
      _currentSyncState.copyWith(pendingCount: _cachedPendingCount),
    );
  }

  void resetRetryAttempts() {
    _retryAttempt = 0;
  }

  void clearSyncErrors() {
    unawaited(dismissFailures([for (final f in _failures) f.requestId]));
    if (!_persistsFailures) {
      _failureTotal = 0;
      _publishFailures();
    }
  }

  Future<void> dismissFailures(Iterable<String> requestIds) async {
    final ids = requestIds.toSet();
    if (_disposed || ids.isEmpty) return;
    if (!_persistsFailures) {
      final before = _failures.length;
      _failures.removeWhere((f) => ids.contains(f.requestId));
      final removed = before - _failures.length;
      _failureTotal = _failureTotal > removed ? _failureTotal - removed : 0;
      _publishFailures();
      return;
    }
    _dismissalsInFlight.addAll(ids);
    if (!await _persistFailures(dismissing: ids)) {
      _failureRetryTimer?.cancel();
      _failureRetryTimer = Timer(_initialRetryDelay, () {
        _failureRetryTimer = null;
        unawaited(dismissFailures(ids));
      });
      return;
    }
    _dismissalsInFlight.removeAll(ids);
    _failureTotal = _failures.length;
    _publishFailures();
    for (final requestId in ids) {
      if (!_awaitingDequeue.contains(requestId)) continue;
      try {
        await _storage.dequeueMutation(requestId);
      } catch (e) {
        SdkLogger.e('Dequeue of a dismissed change failed: $e');
        continue;
      }
      _awaitingDequeue.remove(requestId);
      _decrementPendingCount();
    }
  }

  void _publishFailures() {
    _updateSyncState(
      _currentSyncState.copyWith(
        failedCount: _failureTotal,
        recentFailures: List<MutationSyncResult>.of(_failures),
      ),
    );
  }

  MutationSyncResult? _decodeFailure(Map<String, dynamic> entry) {
    try {
      return MutationSyncResult.fromJson(entry);
    } catch (e) {
      SdkLogger.e('Skipping a failed change that cannot be read: $e');
      return null;
    }
  }

  Future<bool> _persistFailures({Set<String> dismissing = const {}}) async {
    try {
      if (_failuresUnreadable) {
        final onDisk = await _storage.loadTableSnapshot(failuresSnapshotName);
        final known = {for (final f in _failures) f.requestId};
        final older = <MutationSyncResult>[];
        for (final entry in onDisk ?? const <Map<String, dynamic>>[]) {
          final failure = _decodeFailure(entry);
          if (failure != null && known.add(failure.requestId)) {
            older.add(failure);
          }
        }
        _failures.insertAll(0, older);
        _failuresUnreadable = false;
      }
      final keep = [
        for (final f in _failures)
          if (!dismissing.contains(f.requestId)) f,
      ];
      await _storage.saveTableSnapshot(failuresSnapshotName, [
        for (final f in keep) f.toJson(),
      ]);
      _failures.removeWhere((f) => dismissing.contains(f.requestId));
      return true;
    } catch (e) {
      SdkLogger.e('Saving failed changes failed: $e');
      return false;
    }
  }

  Future<bool> _saveAndDequeueFailures() async {
    if (_awaitingDequeue.isEmpty) return true;
    if (!await _persistFailures()) return false;
    for (final requestId in _awaitingDequeue.toList()) {
      try {
        await _storage.dequeueMutation(requestId);
      } catch (e) {
        SdkLogger.e('Dequeue of a saved failed change failed: $e');
        return false;
      }
      _awaitingDequeue.remove(requestId);
      _decrementPendingCount();
    }
    return true;
  }

  void cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _nextRetryAt = null;
    _timedOutAwaitingRetry = false;
  }

  void notifyOwnershipGained(String tableName, dynamic primaryKey) {
    if (_disposed) return;
    if (!_awaitedRows.releaseOwnedRow(tableName, primaryKey)) return;
    SdkLogger.d(
      'Awaited insert pk=$primaryKey on "$tableName" gained a server '
      'owner; replaying the mutations waiting on it',
    );
    syncPendingMutations();
  }

  Future<void> syncPendingMutations({bool afterNewEdit = false}) async {
    if (_disposed) return;
    if (_syncLoopActive) {
      _requestResync(
        afterNewEdit ? _ResyncRequest.newEdit : _ResyncRequest.full,
      );
      SdkLogger.d('Sync already in progress; follow-up sync requested');
      return;
    }
    if (afterNewEdit &&
        _timedOutAwaitingRetry &&
        (_retryTimer?.isActive ?? false)) {
      SdkLogger.d('Edit made after a timed-out send; the retry timer sends it');
      return;
    }
    if (!afterNewEdit) _timedOutAwaitingRetry = false;
    _syncLoopActive = true;
    try {
      await _runSyncCycle(
        clearAwaited: !afterNewEdit,
        afterNewEdit: afterNewEdit,
      );
      while (true) {
        final request = _takeResyncRequest();
        if (request == null) break;
        await _runSyncCycle(
          clearAwaited: request == _ResyncRequest.full,
          afterNewEdit: request == _ResyncRequest.newEdit,
        );
      }
    } finally {
      _syncLoopActive = false;
    }
  }

  @override
  Future<void> onMutationDropped(
    PendingMutation mutation,
    String reason,
  ) async {
    await _rollBackAndSave(mutation);
    _optimisticState.clearConfirmedOverlay(mutation.requestId);
    await _storage.dequeueMutation(mutation.requestId);
    _decrementPendingCount();
    SdkLogger.w('Dropping queued mutation ${mutation.reducerName}: $reason');
    final failure = MutationSyncResult(
      requestId: mutation.requestId,
      reducerName: mutation.reducerName,
      success: false,
      error: reason,
      optimisticChanges: mutation.optimisticChanges,
    );
    final recentFailures = _capFailures([
      ..._currentSyncState.recentFailures,
      failure,
    ]);
    _updateSyncState(
      _currentSyncState.copyWith(
        failedCount: _currentSyncState.failedCount + 1,
        recentFailures: recentFailures,
      ),
    );
    if (!_disposed) {
      _mutationSyncResultController.add(failure);
    }
  }

  Future<List<PendingMutation>> getPendingMutations() async {
    return _storage.getPendingMutations();
  }

  Future<void> clearPendingMutation(String requestId) async {
    _optimisticState.clearConfirmedOverlay(requestId);
    await _storage.dequeueMutation(requestId);
    await updatePendingCount();
  }

  Future<void> clearAllPendingMutations() async {
    await _storage.clearMutationQueue();
    await updatePendingCount();
  }

  Future<void> ensureInitialized() async {
    if (_storageInitialized) return;
    await _storage.initialize();
    _storageInitialized = true;
  }

  Future<void> loadFromOfflineCache() async {
    try {
      await ensureInitialized();

      final registered = _cache.registeredTableNames.toList();
      SdkLogger.w(
        'CACHE_LOAD: begin, registeredTables=${registered.length} '
        '[${registered.join(',')}]',
      );
      var loadedTables = 0;
      var loadedRows = 0;

      for (final tableName in registered) {
        if (_cache.isEventTable(tableName)) continue;
        final List<Map<String, dynamic>>? rows;
        final List<Map<String, dynamic>>? tagRows;
        try {
          rows = await _storage.loadTableSnapshot(tableName);
          final hasTags =
              querySetTagResolver != null &&
              (_cache.getTableByName(tableName)?.hasPrimaryKey ?? false);
          tagRows = hasTags
              ? await _storage.loadTableSnapshot(tagSnapshotName(tableName))
              : null;
        } catch (e) {
          SdkLogger.e(
            'CACHE_LOAD: table "$tableName" cannot be read, not saved until '
            'the next start: $e',
          );
          _unreadableTables.add(tableName);
          continue;
        }
        try {
          if (rows == null || rows.isEmpty) {
            SdkLogger.w(
              'CACHE_LOAD: no snapshot on disk for "$tableName" '
              '(null=${rows == null})',
            );
            continue;
          }
          final table = _cache.getTableByName(tableName);
          if (table == null) {
            SdkLogger.w('CACHE_LOAD: table "$tableName" absent from cache');
            continue;
          }
          if (!table.decoder.supportsJsonSerialization) {
            SdkLogger.w(
              'CACHE_LOAD: decoder for "$tableName" cannot deserialize JSON, '
              'skipping ${rows.length} rows',
            );
            continue;
          }
          table.loadFromSerializable(rows);
          if (tagRows != null) table.loadRetainedTags(tagRows);
          loadedTables++;
          loadedRows += rows.length;
          SdkLogger.d(
            'Loaded ${rows.length} rows from offline cache for "$tableName"',
          );
        } catch (e, st) {
          SdkLogger.e('CACHE_LOAD: table "$tableName" skipped: $e\n$st');
        }
      }

      SdkLogger.w('CACHE_LOAD: done, tables=$loadedTables rows=$loadedRows');

      if (_persistsFailures) {
        try {
          final saved = await _storage.loadTableSnapshot(failuresSnapshotName);
          for (final entry in saved ?? const <Map<String, dynamic>>[]) {
            final failure = _decodeFailure(entry);
            if (failure != null &&
                !_failures.any((f) => f.requestId == failure.requestId)) {
              _failures.add(failure);
            }
          }
        } catch (e) {
          SdkLogger.e(
            'Failed changes cannot be read, not saved until the next start: $e',
          );
          _failuresUnreadable = true;
        }
        _failureTotal = _failures.length;
        _publishFailures();
      }

      final pending = await _storage.getPendingMutations();
      final rejectedInsertKeys = <RowKey>{
        for (final mutation in pending)
          if (mutation.insertRejected)
            for (final change in mutation.optimisticChanges ?? const [])
              ?_rowKeyOfChange(change),
      };
      final failedIds = {for (final f in _failures) f.requestId};
      for (final mutation in pending) {
        if (failedIds.contains(mutation.requestId)) {
          _awaitingDequeue.add(mutation.requestId);
          continue;
        }
        _optimisticState.markRequestDurablyQueued(mutation.requestId);
        _optimisticState.applyOptimisticChanges(mutation.requestId, [
          for (final change in mutation.optimisticChanges ?? const [])
            if (!change.serverRowAbsent &&
                !rejectedInsertKeys.contains(_rowKeyOfChange(change)))
              change,
        ]);
      }

      await updatePendingCount();
    } catch (e, st) {
      SdkLogger.e('Error loading from offline cache: $e\n$st');
    }
  }

  void markSnapshotsDirty(Set<String> tables) {
    if (_disposed || tables.isEmpty) return;
    for (final tableName in tables) {
      if (_cache.isEventTable(tableName)) continue;
      final table = _cache.getTableByName(tableName);
      if (table == null || !table.decoder.supportsJsonSerialization) continue;
      _releaseOwnedRetainedInserts(tableName, table);
      _dirtySnapshotTables.add(tableName);
    }
    if (_dirtySnapshotTables.isEmpty || _snapshotFlushTimer != null) return;
    _snapshotFlushTimer = Timer(snapshotFlushWindow, flushPendingSnapshots);
  }

  Future<void> flushPendingSnapshots() {
    _snapshotFlushTimer?.cancel();
    _snapshotFlushTimer = null;
    if (_dirtySnapshotTables.isNotEmpty) {
      final tables = Set<String>.of(_dirtySnapshotTables);
      _dirtySnapshotTables.clear();
      _snapshotFlushes = _snapshotFlushes.then(
        (_) => _writeTableSnapshots(tables),
      );
    }
    return _snapshotFlushes;
  }

  Future<void> persistTableSnapshots({required Set<String> onlyTables}) async {
    if (_disposed) return;
    _clearDirtySnapshots(onlyTables);
    final save = _writeTableSnapshots(onlyTables);
    _snapshotFlushes = Future.wait([_snapshotFlushes, save]).then((_) {});
    await save;
    if (_snapshotFlushTimer == null && _dirtySnapshotTables.isNotEmpty) {
      final tables = Set<String>.of(_dirtySnapshotTables);
      _dirtySnapshotTables.clear();
      _snapshotFlushes = _snapshotFlushes.then(
        (_) => _writeTableSnapshots(tables),
      );
    }
  }

  @visibleForTesting
  static String tagSnapshotName(String tableName) => '__tags__$tableName';

  Future<void> dispose() async {
    if (!_disposed) {
      await flushPendingSnapshots();
      await flushPendingSnapshots();
    }
    _disposed = true;
    _snapshotFlushTimer?.cancel();
    _snapshotFlushTimer = null;
    _snapshotRetryTimer?.cancel();
    _snapshotRetryTimer = null;
    cancelRetry();
    _syncStateController.close();
    _mutationSyncResultController.close();
  }

  @visibleForTesting
  Duration retryDelayForAttempt(int attempt) {
    // Clamp the shift exponent BEFORE the multiply: `1 << attempt` overflows
    // 64-bit int arithmetic past attempt ~50 and the delay collapses to 0
    // (permanently from ~63), turning a persistently-stuck mutation into a
    // send-every-10s hot loop. The exponent that reaches _maxRetryDelay is
    // small (5s * 2^4 = 80s > 60s cap), so cap it there.
    final maxShift =
        (_maxRetryDelay.inMilliseconds ~/ _initialRetryDelay.inMilliseconds)
            .bitLength;
    final exponent = attempt < maxShift ? attempt : maxShift;
    return Duration(
      milliseconds: (_initialRetryDelay.inMilliseconds * (1 << exponent)).clamp(
        0,
        _maxRetryDelay.inMilliseconds,
      ),
    );
  }

  void _clearDirtySnapshots(Set<String> tables) {
    _dirtySnapshotTables.removeAll(tables);
    if (_dirtySnapshotTables.isNotEmpty) return;
    _snapshotFlushTimer?.cancel();
    _snapshotFlushTimer = null;
    _snapshotRetryTimer?.cancel();
    _snapshotRetryTimer = null;
  }

  void _scheduleSnapshotRetry() {
    if (_disposed || _snapshotRetryTimer != null) return;
    final delay = retryDelayForAttempt(_snapshotRetryAttempt);
    _snapshotRetryAttempt++;
    SdkLogger.w(
      'Offline copy save failed for ${_dirtySnapshotTables.length} table(s), '
      'retrying in ${delay.inMilliseconds}ms',
    );
    _snapshotRetryTimer = Timer(delay, () {
      _snapshotRetryTimer = null;
      if (_disposed) return;
      unawaited(flushPendingSnapshots());
    });
  }

  List<Map<String, dynamic>> _releaseOwnedRetainedInserts(
    String tableName,
    TableCache table,
  ) {
    final retained = <Map<String, dynamic>>[];
    for (final row in _optimisticState.retainedUnownedInsertRowsForTable(
      tableName,
    )) {
      final decoded = table.rowFromJson(row);
      if (decoded == null) continue;
      final pk = table.decoder.getPrimaryKey(decoded);
      if (pk == null) continue;
      if (table.ownedKeys(pk).isNotEmpty) {
        _optimisticState.releaseRetainedUnownedInsert(tableName, pk);
        continue;
      }
      retained.add(row);
    }
    return retained;
  }

  Future<void> _writeTableSnapshots(Iterable<String> tableNames) async {
    var anyFailed = false;
    for (final tableName in tableNames.toList()) {
      if (_disposed) return;
      try {
        await _writeTableSnapshot(tableName);
      } catch (e) {
        SdkLogger.e('Error persisting snapshot of "$tableName": $e');
        if (e is Exception) {
          _dirtySnapshotTables.add(tableName);
          anyFailed = true;
        }
      }
    }
    if (anyFailed) {
      _scheduleSnapshotRetry();
    } else {
      _snapshotRetryAttempt = 0;
    }
  }

  Future<void> _writeTableSnapshot(String tableName) async {
    if (_cache.isEventTable(tableName)) return;
    if (_unreadableTables.contains(tableName)) return;
    final table = _cache.getTableByName(tableName);
    if (table == null || !table.decoder.supportsJsonSerialization) return;
    final stopwatch = Stopwatch()..start();
    final absentKeys = _optimisticState.reportedAbsentPrimaryKeysForTable(
      tableName,
    );
    final rows = _tableRowsForSnapshot(tableName, table, absentKeys);
    final rowsMs = stopwatch.elapsedMilliseconds;
    await _storage.saveTableSnapshot(tableName, rows);
    final diskMs = stopwatch.elapsedMilliseconds - rowsMs;
    final resolver = querySetTagResolver;
    var tagCount = 0;
    var tagsMs = 0;
    if (resolver != null && table.hasPrimaryKey) {
      final tagRows = _tagRowsForSnapshot(table, resolver, absentKeys);
      tagsMs = stopwatch.elapsedMilliseconds - rowsMs - diskMs;
      tagCount = tagRows.length;
      final tagStart = stopwatch.elapsedMilliseconds;
      await _storage.saveTableSnapshot(tagSnapshotName(tableName), tagRows);
      tagsMs += stopwatch.elapsedMilliseconds - tagStart;
    }
    SdkLogger.i(
      'Snapshot "$tableName": ${rows.length} rows in ${rowsMs}ms, '
      '$tagCount tag rows in ${tagsMs}ms, disk ${diskMs}ms, '
      'total ${stopwatch.elapsedMilliseconds}ms',
    );
  }

  Set<String> unreadableTablesForHandover() => Set.of(_unreadableTables);

  Map<String, List<Map<String, dynamic>>> snapshotForHandover() {
    final out = <String, List<Map<String, dynamic>>>{};
    if (_persistsFailures && !_failuresUnreadable) {
      out[failuresSnapshotName] = [
        for (final f in _failures)
          if (!_dismissalsInFlight.contains(f.requestId)) f.toJson(),
      ];
    }
    final resolver = querySetTagResolver;
    for (final tableName in _cache.registeredTableNames) {
      if (_cache.isEventTable(tableName)) continue;
      final table = _cache.getTableByName(tableName);
      if (table == null || !table.decoder.supportsJsonSerialization) continue;
      final absentKeys = _optimisticState.reportedAbsentPrimaryKeysForTable(
        tableName,
      );
      out[tableName] = _tableRowsForSnapshot(tableName, table, absentKeys);
      if (resolver != null && table.hasPrimaryKey) {
        out[tagSnapshotName(tableName)] = _tagRowsForSnapshot(
          table,
          resolver,
          absentKeys,
        );
      }
    }
    return out;
  }

  List<Map<String, dynamic>> _tableRowsForSnapshot(
    String tableName,
    TableCache table,
    List<dynamic> absentKeys,
  ) {
    final retained = _releaseOwnedRetainedInserts(tableName, table);
    final absentRows = <Map<String, dynamic>>[];
    for (final pk in absentKeys) {
      final row = table.find(pk);
      final json = row == null ? null : table.decoder.toJson(row);
      if (json != null) absentRows.add(json);
    }
    return table.toSerializable(
      excludeRows: [
        ..._optimisticState.optimisticPkInsertRowsForTable(tableName),
        ...absentRows,
        ...retained,
      ],
      excludeRequestIds: _optimisticState
          .optimisticNoPkInsertRequestIdsForTable(tableName),
    );
  }

  List<Map<String, dynamic>> _tagRowsForSnapshot(
    TableCache table,
    QuerySetTags? Function(int querySetId, String tableName) resolver,
    List<dynamic> absentKeys,
  ) {
    return table.tagsToSerializable(
      resolver,
      excludePrimaryKeys: absentKeys.toSet(),
    );
  }

  void _requestResync(_ResyncRequest request) {
    if (_resyncRequest != _ResyncRequest.full) _resyncRequest = request;
  }

  _ResyncRequest? _takeResyncRequest() {
    final request = _resyncRequest;
    if (request == null) return null;
    _resyncRequest = null;
    if (_disposed) return null;
    if (_connection.state is! Connected) return null;
    if (_lastCyclePaused && request != _ResyncRequest.full) return null;
    if (_cachedPendingCount <= 0) return null;
    return request;
  }

  Future<void> _runSyncCycle({
    required bool clearAwaited,
    required bool afterNewEdit,
  }) async {
    if (_connection.state is! Connected) {
      SdkLogger.d('syncPendingMutations: not connected, skipping');
      return;
    }

    SdkLogger.d('syncPendingMutations: starting');
    _lastCyclePaused = false;
    if (clearAwaited) _awaitedRows.clear();
    final cycleFailures = <MutationSyncResult>[];

    try {
      final pending = await _storage.getPendingMutations();
      if (pending.isEmpty) {
        SdkLogger.d('syncPendingMutations: no pending mutations, setting idle');
        _cachedPendingCount = 0;
        _updateSyncState(
          _currentSyncState.copyWith(
            status: SyncStatus.idle,
            pendingCount: 0,
            clearNextRetryAt: true,
          ),
        );
        return;
      }

      _cachedPendingCount = pending.length;
      _updateSyncState(
        _currentSyncState.copyWith(
          status: SyncStatus.syncing,
          pendingCount: _cachedPendingCount,
          clearNextRetryAt: true,
        ),
      );

      SdkLogger.d('Syncing ${pending.length} pending mutations');

      for (final mutation in pending) {
        if (_awaitingDequeue.contains(mutation.requestId)) continue;
        if (_awaitedRows.holdIfBlocked(mutation)) continue;
        final _SyncStep step;
        try {
          step = await _processMutation(mutation, cycleFailures);
        } catch (e) {
          SdkLogger.e('Sending a pending change failed, pausing the queue: $e');
          _lastCyclePaused = true;
          break;
        }
        if (step == _SyncStep.stop) return;
        if (step == _SyncStep.pauseQueue) {
          _lastCyclePaused = true;
          break;
        }
      }
    } finally {
      SdkLogger.d('syncPendingMutations: finished');
    }

    if (_disposed) {
      SdkLogger.d(
        'syncPendingMutations: disposed, skipping final state update',
      );
      return;
    }

    await _finalizeSyncCycle(cycleFailures, afterNewEdit: afterNewEdit);
  }

  bool _isPureInsert(PendingMutation mutation) {
    final changes = mutation.optimisticChanges;
    if (changes == null || changes.isEmpty) return false;
    return changes.every((c) => c.type == OptimisticChangeType.insert);
  }

  _TimeoutOutcome _resolveTimedOutMutation(
    PendingMutation mutation, {
    bool overlayIsProof = false,
  }) {
    final changes = mutation.optimisticChanges;
    if (changes == null || changes.isEmpty) {
      return _TimeoutOutcome.undetectable;
    }

    var allLanded = true;
    var deleteHeld = false;
    var deleteGone = false;
    final unanswered = <(TableCache, Object?)>[];
    for (final change in changes) {
      final table = _cache.getTableByName(change.tableName);
      if (table == null || !table.decoder.supportsJsonSerialization) {
        return _TimeoutOutcome.undetectable;
      }
      if (overlayIsProof && change.type == OptimisticChangeType.delete) {
        final target = table.rowFromJson(change.oldRowJson!);
        if (target == null) return _TimeoutOutcome.undetectable;
        final pk = table.decoder.getPrimaryKey(target);
        switch (_optimisticState.rowAnswerFor(
          change.tableName,
          pk,
          change.oldRowJson,
        )) {
          case RowAnswer.has || RowAnswer.notKnownYet:
            deleteHeld = true;
          case RowAnswer.gone:
            deleteGone = true;
          case RowAnswer.noAnswer:
            unanswered.add((table, pk));
        }
        continue;
      }
      if (!table.isSubscribed) return _TimeoutOutcome.undetectable;

      switch (change.type) {
        case .insert:
          final expected = table.rowFromJson(change.newRowJson!);
          if (expected == null) return _TimeoutOutcome.undetectable;
          final pk = table.decoder.getPrimaryKey(expected);
          if (table.ownedKeys(pk).isEmpty) {
            allLanded = false;
          }
        case .update:
          final expected = table.rowFromJson(change.newRowJson!);
          if (expected == null) return _TimeoutOutcome.undetectable;
          final pk = table.decoder.getPrimaryKey(expected);
          if (!overlayIsProof &&
              (_optimisticState.hasPendingEntryForKey(change.tableName, pk) ||
                  _optimisticState.wasOverlayConfirmedForKey(
                    mutation.requestId,
                    change.tableName,
                    pk,
                  ))) {
            return _TimeoutOutcome.undetectable;
          }
          final reported = _optimisticState.reportedStateFor(
            change.tableName,
            pk,
          );
          final Map<String, dynamic>? serverJson;
          if (reported != null) {
            serverJson = reported.rowJson;
          } else {
            final current = table.getRow(pk);
            if (current == null) return _TimeoutOutcome.undetectable;
            serverJson = table.decoder.toJson(current);
          }
          if (serverJson == null ||
              !_jsonEquals(serverJson, change.newRowJson)) {
            allLanded = false;
          }
        case .delete:
          final target = table.rowFromJson(change.oldRowJson!);
          if (target == null) return _TimeoutOutcome.undetectable;
          final pk = table.decoder.getPrimaryKey(target);
          if (_optimisticState.hasPendingEntryForKey(change.tableName, pk) ||
              _optimisticState.wasOverlayConfirmedForKey(
                mutation.requestId,
                change.tableName,
                pk,
              )) {
            return _TimeoutOutcome.undetectable;
          }
          if (table.getRow(pk) != null) {
            allLanded = false;
          }
      }
    }
    if (deleteHeld) allLanded = false;
    if (!deleteHeld && !deleteGone) {
      for (final (table, pk) in unanswered) {
        if (!table.isSubscribed) return _TimeoutOutcome.undetectable;
        if (table.getRow(pk) != null) allLanded = false;
      }
    }
    return allLanded ? _TimeoutOutcome.landed : _TimeoutOutcome.notLanded;
  }

  bool _jsonEquals(Map<String, dynamic>? a, Map<String, dynamic>? b) {
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key)) return false;
      final av = a[key];
      final bv = b[key];
      if (av is Map<String, dynamic> && bv is Map<String, dynamic>) {
        if (!_jsonEquals(av, bv)) return false;
      } else if (av.toString() != bv.toString()) {
        return false;
      }
    }
    return true;
  }

  Future<void> _rollBackAndSave(PendingMutation mutation) async {
    final serverStates = _serverStatesOf(mutation);
    final touched = _optimisticState.rollbackOptimisticChanges(
      mutation.requestId,
    );
    await _correctLaterEdits(mutation, serverStates);
    final tables = <String>{
      ...touched,
      for (final change
          in mutation.optimisticChanges ?? const <OptimisticChange>[])
        change.tableName,
    };
    if (tables.isNotEmpty) {
      await persistTableSnapshots(onlyTables: tables);
    }
  }

  RowKey? _rowKeyOfChange(OptimisticChange change) {
    final table = _cache.getTableByName(change.tableName);
    final json = change.newRowJson ?? change.oldRowJson;
    if (table == null ||
        json == null ||
        !table.hasPrimaryKey ||
        !table.decoder.supportsJsonSerialization) {
      return null;
    }
    final primaryKey = table.primaryKeyFromJson(json);
    if (primaryKey == null) return null;
    return (tableName: change.tableName, primaryKey: primaryKey);
  }

  Map<RowKey, StashedCommit> _serverStatesOf(PendingMutation mutation) {
    final states = <RowKey, StashedCommit>{};
    for (final change
        in mutation.optimisticChanges ?? const <OptimisticChange>[]) {
      final key = _rowKeyOfChange(change);
      if (key == null) continue;
      final known = _optimisticState.committedStateFor(
        key.tableName,
        key.primaryKey,
      );
      if (known != null) {
        states[key] = known;
      } else if (change.type == OptimisticChangeType.insert) {
        states[key] = const StashedCommit(null);
      }
    }
    return states;
  }

  Future<void> _correctLaterEdits(
    PendingMutation dropped,
    Map<RowKey, StashedCommit> serverStates,
  ) async {
    for (final entry in serverStates.entries) {
      final serverRow = entry.value.rowJson;
      if (serverRow == null) {
        await _markLaterChangesAbsent(dropped, entry.key);
      } else {
        await _rebaseFirstLaterEdit(dropped, entry.key, serverRow);
      }
    }
  }

  Future<void> _rebaseFirstLaterEdit(
    PendingMutation dropped,
    RowKey key,
    Map<String, dynamic> serverRow,
  ) async {
    final queue = await _storage.getPendingMutations();
    final start = queue.indexWhere((m) => m.requestId == dropped.requestId);
    if (start < 0) return;
    for (var i = start + 1; i < queue.length; i++) {
      final later = queue[i];
      final changes = later.optimisticChanges;
      if (changes == null) continue;
      final index = changes.indexWhere((c) => _rowKeyOfChange(c) == key);
      if (index < 0) continue;
      final next = List<OptimisticChange>.of(changes);
      next[index] = changes[index].withServerRow(serverRow);
      await _storage.enqueueMutation(later.copyWith(optimisticChanges: next));
      return;
    }
  }

  Future<void> _markLaterChangesAbsent(
    PendingMutation dropped,
    RowKey key,
  ) async {
    final queue = await _storage.getPendingMutations();
    final start = queue.indexWhere((m) => m.requestId == dropped.requestId);
    if (start < 0) return;
    for (var i = start + 1; i < queue.length; i++) {
      final later = queue[i];
      final changes = later.optimisticChanges;
      if (changes == null) continue;
      var reachedInsert = false;
      var marked = false;
      final next = <OptimisticChange>[];
      for (final change in changes) {
        if (reachedInsert || _rowKeyOfChange(change) != key) {
          next.add(change);
        } else if (change.type == OptimisticChangeType.insert) {
          reachedInsert = true;
          next.add(change);
        } else {
          marked = true;
          next.add(change.withServerRowAbsent());
        }
      }
      if (marked) {
        await _storage.enqueueMutation(later.copyWith(optimisticChanges: next));
      }
      if (reachedInsert) return;
    }
  }

  Future<bool> _saveConfirmedInserts(PendingMutation mutation) async {
    final tables = <String>{};
    for (final change
        in mutation.optimisticChanges ?? const <OptimisticChange>[]) {
      if (change.type != OptimisticChangeType.insert) continue;
      final key = _rowKeyOfChange(change);
      if (key == null ||
          _optimisticState.isRetainedUnownedInsert(
            key.tableName,
            key.primaryKey,
          )) {
        continue;
      }
      tables.add(key.tableName);
    }
    if (tables.isNotEmpty) await persistTableSnapshots(onlyTables: tables);
    return !_disposed;
  }

  Future<void> _markInsertRejected(PendingMutation mutation) async {
    await _storage.enqueueMutation(mutation.copyWith(insertRejected: true));
  }

  Future<void> _discardMutation(
    PendingMutation mutation,
    String reason,
    List<MutationSyncResult> cycleFailures, {
    bool expired = false,
  }) async {
    await _rollBackAndSave(mutation);
    _abortRecheckCount.remove(mutation.requestId);
    _optimisticState.clearConfirmedOverlay(mutation.requestId);
    SdkLogger.w('Discarding mutation ${mutation.reducerName}: $reason');
    final failure = MutationSyncResult(
      requestId: mutation.requestId,
      reducerName: mutation.reducerName,
      success: false,
      error: reason,
      expired: expired,
      optimisticChanges: mutation.optimisticChanges,
    );
    if (_persistsFailures) {
      if (!_failures.any((f) => f.requestId == mutation.requestId)) {
        _failures.add(failure);
      }
      _awaitingDequeue.add(mutation.requestId);
    } else {
      await _storage.dequeueMutation(mutation.requestId);
      _decrementPendingCount();
    }
    cycleFailures.add(failure);
    if (!_disposed) {
      _mutationSyncResultController.add(failure);
    }
  }

  List<MutationSyncResult> _capFailures(List<MutationSyncResult> failures) {
    final max = _policy.maxRetainedFailures;
    if (max == null || failures.length <= max) return failures;
    if (max <= 0) return const [];
    return failures.sublist(failures.length - max);
  }

  void _updateSyncState(SyncState state) {
    if (_disposed) return;
    final prev = _currentSyncState;
    if (prev.status != state.status ||
        prev.pendingCount != state.pendingCount) {
      SdkLogger.d(
        'SyncState: ${prev.status}(${prev.pendingCount}) -> ${state.status}(${state.pendingCount})',
      );
    }
    _currentSyncState = state;
    _syncStateController.add(state);
  }

  void _decrementPendingCount() {
    _cachedPendingCount = (_cachedPendingCount - 1).clamp(
      0,
      _cachedPendingCount,
    );
    _updateSyncState(
      _currentSyncState.copyWith(pendingCount: _cachedPendingCount),
    );
  }

  bool _deleteAwaitsAnswer(PendingMutation mutation) {
    for (final change
        in mutation.optimisticChanges ?? const <OptimisticChange>[]) {
      if (change.type != OptimisticChangeType.delete) continue;
      final table = _cache.getTableByName(change.tableName);
      final oldJson = change.oldRowJson;
      if (table == null || oldJson == null) continue;
      final target = table.rowFromJson(oldJson);
      if (target == null) continue;
      final pk = table.decoder.getPrimaryKey(target);
      if (_optimisticState.rowAnswerFor(change.tableName, pk, oldJson) ==
          RowAnswer.notKnownYet) {
        return true;
      }
    }
    return false;
  }

  Future<_SyncStep> _processMutation(
    PendingMutation mutation,
    List<MutationSyncResult> cycleFailures,
  ) async {
    if (_disposed) return _SyncStep.stop;
    if (_lateCommitted.contains(mutation.requestId)) {
      return _settleLateSaved(mutation);
    }
    if (_connection.state is! Connected) {
      SdkLogger.d('Connection lost during sync. Pausing queue.');
      return _SyncStep.pauseQueue;
    }
    if (_deleteAwaitsAnswer(mutation)) {
      return _SyncStep.pauseQueue;
    }

    final maxAge = _policy.maxMutationAge;
    if (maxAge != null &&
        DateTime.now().difference(mutation.createdAt) > maxAge) {
      await _discardMutation(
        mutation,
        'expired: older than ${maxAge.inSeconds}s at replay',
        cycleFailures,
        expired: true,
      );
      return _SyncStep.next;
    }

    final hook = _policy.onBeforeReplay;
    if (hook != null) {
      ReplayDecision decision;
      try {
        decision = await hook(mutation);
      } catch (e) {
        SdkLogger.e('onBeforeReplay hook threw, replaying anyway: $e');
        decision = ReplayDecision.replay;
      }
      if (decision == ReplayDecision.discard) {
        await _discardMutation(
          mutation,
          'discarded by onBeforeReplay',
          cycleFailures,
        );
        return _SyncStep.next;
      }
    }

    try {
      SdkLogger.d(
        'SYNC_SEND: ${mutation.reducerName}, uuidRequestId=${mutation.requestId}, argsLen=${mutation.encodedArgs.length}',
      );
      final result = await _send(
        mutation.reducerName,
        mutation.encodedArgs,
        requestId: mutation.requestId,
      );

      if (_disposed) return _SyncStep.stop;

      return await _onSendResult(mutation, result, cycleFailures);
    } on SpacetimeDbReducerException catch (e) {
      return await _onReducerAbort(mutation, e, cycleFailures);
    } on SpacetimeDbTimeoutException catch (e) {
      return await _onTimeout(mutation, e);
    } on SpacetimeDbStorageException catch (e) {
      SdkLogger.e(
        'Storage error after sending ${mutation.reducerName}: $e. '
        'Pausing queue; the mutation may re-send on the next cycle.',
      );
      return _SyncStep.pauseQueue;
    } catch (e) {
      SdkLogger.w(
        'Network error syncing ${mutation.reducerName}: $e. Pausing queue.',
      );
      return _SyncStep.pauseQueue;
    }
  }

  Future<_SyncStep> _onSendResult(
    PendingMutation mutation,
    TransactionResult result,
    List<MutationSyncResult> cycleFailures,
  ) async {
    if (result.isSuccess) {
      _abortRecheckCount.remove(mutation.requestId);
      _optimisticState.clearConfirmedOverlay(mutation.requestId);
      if (!await _saveConfirmedInserts(mutation)) return _SyncStep.stop;
      try {
        await _storage.dequeueMutation(mutation.requestId);
      } catch (e) {
        throw SpacetimeDbStorageException(
          'Failed to dequeue ${mutation.reducerName} after a successful '
          'send (requestId=${mutation.requestId}): $e',
        );
      }
      _decrementPendingCount();
      SdkLogger.d('Synced mutation: ${mutation.reducerName}');
      if (!_disposed) {
        _mutationSyncResultController.add(
          MutationSyncResult(
            requestId: mutation.requestId,
            reducerName: mutation.reducerName,
            success: true,
          ),
        );
      }
      return _SyncStep.next;
    }

    final errorMsg = result.errorMessage ?? 'Unknown error';
    SdkLogger.e(
      'Server rejected mutation: ${mutation.reducerName} - $errorMsg',
    );
    await _discardMutation(mutation, errorMsg, cycleFailures);
    return _SyncStep.next;
  }

  Future<_SyncStep> _onReducerAbort(
    PendingMutation mutation,
    SpacetimeDbReducerException e,
    List<MutationSyncResult> cycleFailures,
  ) async {
    if (_lateCommitted.contains(mutation.requestId)) {
      return _settleLateSaved(mutation);
    }
    if (_resolveTimedOutMutation(mutation, overlayIsProof: true) ==
        _TimeoutOutcome.landed) {
      SdkLogger.w(
        'Reducer ${mutation.reducerName} aborted on replay but its '
        'effect is server-owned in cache; the abort is a unique-key '
        'collision on the already-committed row. Confirming instead of '
        'failing.',
      );
      _abortRecheckCount.remove(mutation.requestId);
      _optimisticState.confirmOptimisticChange(mutation.requestId);
      _optimisticState.showReportedAfterConfirm(mutation.requestId, const {});
      _optimisticState.clearConfirmedOverlay(mutation.requestId);
      if (!await _saveConfirmedInserts(mutation)) return _SyncStep.stop;
      await _storage.dequeueMutation(mutation.requestId);
      _decrementPendingCount();
      await _persistSavedTables(mutation);
      if (!_disposed) {
        _mutationSyncResultController.add(
          MutationSyncResult(
            requestId: mutation.requestId,
            reducerName: mutation.reducerName,
            success: true,
          ),
        );
      }
      return _SyncStep.next;
    }
    if (_isPureInsert(mutation)) {
      final rechecks = _abortRecheckCount[mutation.requestId] ?? 0;
      if (rechecks < _maxAbortRecheck) {
        _abortRecheckCount[mutation.requestId] = rechecks + 1;
        SdkLogger.w(
          'Reducer ${mutation.reducerName} aborted on replay; its '
          'insert is not yet server-owned in cache. Keeping in queue to '
          're-check after resubscribe hydrates ownership '
          '(${rechecks + 1}/$_maxAbortRecheck).',
        );
        await _markInsertRejected(mutation);
        _awaitedRows.trackUnownedInserts(mutation);
        return _SyncStep.next;
      }
      SdkLogger.w(
        'Reducer ${mutation.reducerName} aborted on replay '
        '$_maxAbortRecheck times without becoming server-owned; treating '
        'as a genuine failure.',
      );
    }
    SdkLogger.e(
      'Server rejected mutation: ${mutation.reducerName} - ${e.message}',
    );
    await _discardMutation(mutation, e.message, cycleFailures);
    return _SyncStep.next;
  }

  Future<_SyncStep> _onTimeout(
    PendingMutation mutation,
    SpacetimeDbTimeoutException e,
  ) async {
    if (_lateCommitted.contains(mutation.requestId)) {
      return _settleLateSaved(mutation);
    }
    final outcome = _resolveTimedOutMutation(mutation);
    switch (outcome) {
      case _TimeoutOutcome.landed:
        SdkLogger.w(
          'Timeout syncing ${mutation.reducerName}: $e. Effect already '
          'present in cache; confirming instead of re-sending.',
        );
        _abortRecheckCount.remove(mutation.requestId);
        _optimisticState.confirmOptimisticChange(mutation.requestId);
        _optimisticState.showReportedAfterConfirm(mutation.requestId, const {});
        _optimisticState.clearConfirmedOverlay(mutation.requestId);
        if (!await _saveConfirmedInserts(mutation)) return _SyncStep.stop;
        await _storage.dequeueMutation(mutation.requestId);
        _decrementPendingCount();
        await _persistSavedTables(mutation);
        if (!_disposed) {
          _mutationSyncResultController.add(
            MutationSyncResult(
              requestId: mutation.requestId,
              reducerName: mutation.reducerName,
              success: true,
            ),
          );
        }
        return _SyncStep.next;
      case _TimeoutOutcome.notLanded:
        SdkLogger.w(
          'Timeout syncing ${mutation.reducerName}: $e. Effect not '
          'present; keeping in queue for retry.',
        );
        _awaitedRows.trackUnownedInserts(mutation);
        _timedOutAwaitingRetry = true;
        return _SyncStep.pauseQueue;
      case _TimeoutOutcome.undetectable:
        SdkLogger.w(
          'Timeout syncing ${mutation.reducerName}: $e. Outcome cannot '
          'be verified; keeping in queue for retry (at-least-once — the '
          'server may or may not have executed it).',
        );
        _awaitedRows.trackUnownedInserts(mutation);
        _timedOutAwaitingRetry = true;
        return _SyncStep.pauseQueue;
    }
  }

  Future<void> _finalizeSyncCycle(
    List<MutationSyncResult> cycleFailures, {
    required bool afterNewEdit,
  }) async {
    try {
      if (_persistsFailures) {
        await _saveAndDequeueFailures();
      } else if (cycleFailures.isNotEmpty) {
        _failureTotal += cycleFailures.length;
        final kept = _capFailures([..._failures, ...cycleFailures]);
        _failures
          ..clear()
          ..addAll(kept);
      }
      final remaining = await _storage.getPendingMutations();
      _cachedPendingCount = remaining.length;
      if (_persistsFailures) _failureTotal = _failures.length;
      SdkLogger.d(
        'syncPendingMutations: remaining=$_cachedPendingCount, '
        'failures=$_failureTotal, setting idle',
      );
      final failedCount = _failureTotal;
      final recentFailures = List<MutationSyncResult>.of(_failures);

      if (remaining.isNotEmpty && _connection.state is Connected) {
        if (!(afterNewEdit && (_retryTimer?.isActive ?? false))) {
          _scheduleRetry();
        }
        _updateSyncState(
          _currentSyncState.copyWith(
            status: SyncStatus.waitingToRetry,
            pendingCount: _cachedPendingCount,
            lastSyncTime: DateTime.now(),
            nextRetryAt: _nextRetryAt,
            failedCount: failedCount,
            recentFailures: recentFailures,
          ),
        );
        return;
      }

      if (remaining.isEmpty) {
        cancelRetry();
        _retryAttempt = 0;
      }
      _updateSyncState(
        _currentSyncState.copyWith(
          status: SyncStatus.idle,
          pendingCount: _cachedPendingCount,
          lastSyncTime: DateTime.now(),
          clearNextRetryAt: true,
          failedCount: failedCount,
          recentFailures: recentFailures,
        ),
      );
    } catch (e) {
      SdkLogger.e('syncPendingMutations: post-sync state update failed: $e');
    }
  }

  void _scheduleRetry() {
    if (_disposed) return;
    _retryTimer?.cancel();

    final delay = retryDelayForAttempt(_retryAttempt);
    _retryAttempt++;
    _nextRetryAt = DateTime.now().add(delay);

    SdkLogger.d(
      'Scheduling sync retry in ${delay.inSeconds}s (attempt $_retryAttempt)',
    );

    _retryTimer = Timer(delay, () {
      if (_disposed) return;
      _nextRetryAt = null;
      _timedOutAwaitingRetry = false;
      if (_connection.state is Connected) {
        SdkLogger.d('Auto-retry: syncing pending mutations');
        syncPendingMutations();
      }
    });
  }
}

typedef RowKey = ({String tableName, dynamic primaryKey});

enum _TimeoutOutcome { landed, notLanded, undetectable }

enum _SyncStep { next, pauseQueue, stop }

enum _ResyncRequest { newEdit, full }
