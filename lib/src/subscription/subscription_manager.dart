import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:spacetimedb_sdk/src/cache/client_cache.dart';
import 'package:spacetimedb_sdk/src/utils/sdk_logger.dart';

import '../connection/spacetimedb_connection.dart';
import '../connection/connection_state.dart';
import '../diagnostics/query_row_claim.dart';
import '../messages/message_decoder.dart';
import '../messages/server_messages.dart';
import '../messages/shared_types.dart';
import '../messages/client_messages.dart';
import '../messages/subscribe_batch.dart';
import '../messages/update_status.dart';
import '../procedures/procedure_caller.dart';
import '../reducers/reducer_caller.dart';
import '../reducers/reducer_registry.dart';
import '../reducers/reducer_emitter.dart';
import '../reducers/transaction_result.dart';
import '../exceptions.dart';
import '../events/event.dart';
import '../events/event_context.dart';
import '../auth/identity.dart';
import '../offline/offline_queue_policy.dart';
import '../offline/offline_storage.dart';
import '../offline/sync_state.dart';
import '../offline/pending_mutation.dart';
import '../offline/optimistic_state_manager.dart';
import '../offline/mutation_syncer.dart';
import 'failed_query_sets.dart';
import 'query_set_tags.dart';

typedef _DecodedFrame = ({List<Object> messages, Object? error});

class _PendingBatch {
  final int requestId;
  final Set<int> querySetIds;
  final Completer<bool> completer = Completer<bool>();
  bool replied = false;

  _PendingBatch(this.requestId, this.querySetIds);

  void finish(bool applied) {
    if (!completer.isCompleted) completer.complete(applied);
  }
}

typedef _TimedOutBatch = ({int requestId, Set<int> querySetIds});

const _reconnectReplayTimeout = Duration(seconds: 30);

class SubscriptionManager {
  final SpacetimeDbConnection _connection;
  final ClientCache cache = ClientCache();
  late final ReducerCaller reducers;
  late final ProcedureCaller procedures = ProcedureCaller(_connection);
  final ReducerRegistry reducerRegistry = ReducerRegistry();
  final ReducerEmitter reducerEmitter = ReducerEmitter();

  Identity? _identity;
  String? _address;
  Uint8List? _connectionId;

  /// Tracks active subscriptions by client-assigned `QuerySetId` so we can
  /// re-subscribe on reconnect and route `SubscribeApplied`/`UnsubscribeApplied`.
  final Map<int, List<String>> _subscriptionsByQuerySetId = {};
  final Map<int, List<String>> _everSubscribedQueriesByQuerySetId = {};
  final _failedQuerySets = FailedQuerySets();
  int _nextQuerySetId = 1;

  final _subscribeWaiters = <int, Completer<void>>{};

  final ValueNotifier<bool> _subscriptionsReady = ValueNotifier<bool>(false);

  late final OptimisticStateManager _optimisticState;
  MutationSyncer? _mutationSyncer;
  bool _disposed = false;

  final _transactionUpdateController =
      StreamController<TransactionUpdateMessage>.broadcast();
  final _initialConnectionController =
      StreamController<InitialConnectionMessage>.broadcast();
  final _oneOffQueryResultController =
      StreamController<OneOffQueryResult>.broadcast();
  final _subscribeAppliedController =
      StreamController<SubscribeApplied>.broadcast();
  final _unsubscribeAppliedController =
      StreamController<UnsubscribeApplied>.broadcast();
  final _subscriptionErrorController =
      StreamController<SubscriptionErrorMessage>.broadcast();
  final _reducerResultController =
      StreamController<ReducerResultMessage>.broadcast();
  final _procedureResultController =
      StreamController<ProcedureResultMessage>.broadcast();

  StreamSubscription<Uint8List>? _messageSubscription;
  StreamSubscription<ConnectionState>? _connectionStatusSubscription;

  Future<void> _routeTail = Future<void>.value();
  int _frameGeneration = 0;

  @visibleForTesting
  Future<List<Object>> Function(Uint8List bytes) frameDecoder =
      MessageDecoder.decodeAllInternal;

  SubscriptionManager(
    this._connection, {
    OfflineStorage? offlineStorage,
    OfflineQueuePolicy queuePolicy = const OfflineQueuePolicy(),
    this._retainRowsOnUnsubscribe = false,
  }) {
    _optimisticState = OptimisticStateManager(
      cache,
      isQuerySetOpen: (querySetId) =>
          _subscriptionsByQuerySetId.containsKey(querySetId),
      unsettledSetClaims: _unsettledSetClaimsRow,
      isQuerySetSettled: (querySetId) =>
          _appliedSetIds.contains(querySetId) &&
          !_batchErroredSetIds.contains(querySetId),
      openSetClaims: _openSetClaimsRowUnerrored,
    );

    if (offlineStorage != null) {
      late ReducerCaller caller;
      _mutationSyncer = MutationSyncer(
        connection: _connection,
        storage: offlineStorage,
        optimisticState: _optimisticState,
        cache: cache,
        send: (name, args, {requestId}) =>
            caller.callWithBytes(name, args, requestId: requestId),
        policy: queuePolicy,
      );
      caller = ReducerCaller(
        _connection,
        offlineStorage: offlineStorage,
        mutationHandler: _mutationSyncer,
        policy: queuePolicy,
      );
      reducers = caller;
    } else {
      reducers = ReducerCaller(_connection);
    }

    if (_retainRowsOnUnsubscribe) {
      _mutationSyncer?.querySetTagResolver = _tagsForQuerySetTable;
    }

    _startListening();
    _startConnectionMonitoring();
  }

  final bool _retainRowsOnUnsubscribe;

  /// Stable hash identifying a query set by its content: each query is
  /// trimmed and internal whitespace runs collapse to one space (case is
  /// preserved — SQL string literals are case-sensitive), the normalized
  /// list is sorted, and FNV-1a 32-bit runs over the joined result. The
  /// same queries in any order always produce the same hash, across
  /// process restarts.
  static int computeQuerySetHash(Iterable<String> queries) {
    final normalized =
        queries.map((q) => q.trim().replaceAll(RegExp(r'\s+'), ' ')).toList()
          ..sort();
    var hash = 0x811c9dc5;
    void mix(int byte) {
      hash ^= byte;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }

    for (final query in normalized) {
      for (final unit in query.codeUnits) {
        mix(unit & 0xFF);
        mix((unit >> 8) & 0xFF);
      }
      mix(0x0A);
    }
    return hash;
  }

  Stream<SyncState> get onSyncStateChanged =>
      _mutationSyncer?.onSyncStateChanged ?? const Stream.empty();
  Stream<MutationSyncResult> get onMutationSyncResult =>
      _mutationSyncer?.onMutationSyncResult ?? const Stream.empty();
  SyncState get syncState => _mutationSyncer?.syncState ?? const SyncState();
  bool get hasOfflineStorage => _mutationSyncer != null;

  /// True only when the connection is open AND every active query set has had
  /// its `SubscribeApplied` fully applied to the cache — i.e. the connection is
  /// genuinely usable, not merely socket-open. Latches back to false the moment
  /// the socket drops or a reconnect begins resubscribing, and returns to true
  /// when the resubscribe completes. Consumers should treat "connected but not
  /// ready" as still-connecting.
  ValueListenable<bool> get subscriptionsReady => _subscriptionsReady;

  bool isQuerySetFailed(int querySetId) =>
      _failedQuerySets.contains(querySetId);

  Map<int, List<String>> get subscriptionsByQuerySetId =>
      _subscriptionsByQuerySetId;

  /// All currently-subscribed query strings across every active `QuerySetId`.
  Set<String> get activeSubscriptionQueries =>
      _subscriptionsByQuerySetId.values.expand((q) => q).toSet();

  @visibleForTesting
  int rowProvenanceCountForTable(String tableName) =>
      cache.getTableByName(tableName)?.ownerEntryCount ?? 0;

  @visibleForTesting
  Set<dynamic> optimisticKeysFor(String tableName) =>
      _optimisticState.optimisticPrimaryKeysForTable(tableName);

  @visibleForTesting
  int retainedUnownedInsertCountFor(String tableName) =>
      _optimisticState.retainedUnownedInsertRowsForTable(tableName).length;

  /// How many reconnects in a row abandoned their ownership generation without
  /// finalizing. Anything above zero means rows are being carried forward
  /// unreconciled; a climbing value means the cache is not converging.
  @visibleForTesting
  int get consecutiveEvictionSkips => _consecutiveEvictionSkips;

  Stream<TransactionUpdateMessage> get onTransactionUpdate =>
      _transactionUpdateController.stream;
  Stream<InitialConnectionMessage> get onInitialConnection =>
      _initialConnectionController.stream;
  Stream<OneOffQueryResult> get onOneOffQueryResult =>
      _oneOffQueryResultController.stream;
  Stream<SubscribeApplied> get onSubscribeApplied =>
      _subscribeAppliedController.stream;
  Stream<UnsubscribeApplied> get onUnsubscribeApplied =>
      _unsubscribeAppliedController.stream;
  Stream<SubscriptionErrorMessage> get onSubscriptionError =>
      _subscriptionErrorController.stream;
  Stream<ReducerResultMessage> get onReducerResult =>
      _reducerResultController.stream;
  Stream<ProcedureResultMessage> get onProcedureResult =>
      _procedureResultController.stream;

  Identity? get identity => _identity;
  String? get address => _address;

  /// Subscribe a new query set. Returns the assigned `querySetId`.
  /// Awaits the matching `SubscribeApplied` so initial rows are in the cache.
  /// Resolves without throwing if the manager is disposed, the connection
  /// drops, or the server rejects the subscription before then.
  Future<int> subscribe(List<String> queries) async {
    final querySetId = _nextQuerySetId++;
    _subscriptionsByQuerySetId[querySetId] = List.of(queries);
    _everSubscribedQueriesByQuerySetId[querySetId] =
        _subscriptionsByQuerySetId[querySetId]!;
    await _sendSubscribeAndWait(
      querySetId,
      _subscriptionsByQuerySetId[querySetId]!,
    );
    return querySetId;
  }

  void oneOffQuery(String query, {int requestId = 0}) {
    final message = OneOffQueryMessage(
      queryString: query,
      requestId: requestId,
    );
    _connection.send(message.encode());
  }

  int _healthCheckRequestId = 100000;

  /// Probe whether the server is actually answering on this socket.
  ///
  /// Sends a trivial `OneOffQuery` and awaits the matching
  /// `OneOffQueryResult` within [timeout]. Returns `true` if a response
  /// arrives, `false` if the timeout elapses first OR if the connection
  /// reports itself disconnected.
  ///
  /// Intended for app-resume flows on mobile, where the OS may have
  /// silently killed the socket's read-half while the app was suspended.
  /// The SDK's built-in `KeepAliveMonitor` will catch this eventually
  /// (via its own idle-ping + pong-timeout), but its timers are paused
  /// while the app is backgrounded, so on resume there's a window where
  /// the client believes the connection is alive but server messages
  /// never arrive. Callers should invoke `checkHealth()` on resume and
  /// call [SpacetimeDbConnection.reconnect] when it returns `false`.
  Future<bool> checkHealth({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (!_connection.isConnected) return false;

    final requestId = _healthCheckRequestId++;
    final completer = Completer<bool>();
    late StreamSubscription<OneOffQueryResult> sub;

    sub = onOneOffQueryResult.listen((result) {
      if (result.requestId == requestId && !completer.isCompleted) {
        completer.complete(true);
      }
    });

    try {
      oneOffQuery(
        'SELECT * FROM __spacetime_dart_sdk_healthcheck__',
        requestId: requestId,
      );
      return await completer.future.timeout(timeout, onTimeout: () => false);
    } finally {
      await sub.cancel();
    }
  }

  /// Remove a subscription. Set `sendDroppedRows: true` to receive the
  /// dropped-row payload on the resulting `UnsubscribeApplied` (slice 5 /
  /// `v2.rs:86-93`). The default is `false` — server sends no dropped rows.
  void unsubscribe(
    int querySetId, {
    int requestId = 0,
    bool sendDroppedRows = false,
  }) {
    final message = UnsubscribeMessage(
      querySetId: querySetId,
      requestId: requestId,
      flags: sendDroppedRows
          ? UnsubscribeFlags.sendDroppedRows
          : UnsubscribeFlags.defaultFlag,
    );
    final heldByServer =
        _subscriptionsByQuerySetId.containsKey(querySetId) ||
        _forgottenOnCurrentSocket.remove(querySetId);
    if (heldByServer) _connection.send(message.encode());
    _failedQuerySets.clear(querySetId);
    final queries =
        _subscriptionsByQuerySetId.remove(querySetId) ??
        _everSubscribedQueriesByQuerySetId[querySetId];
    final retainQueries = _retainRowsOnUnsubscribe ? queries : null;
    _dropQuerySetEverywhere(
      querySetId,
      retainQueries: retainQueries,
      serverSendsDroppedRows: sendDroppedRows && heldByServer,
    );
    if (retainQueries != null) {
      _mutationSyncer?.markSnapshotsDirty(_tablesFromQueries(retainQueries));
    }
  }

  bool forgetQuerySet(int querySetId) {
    _failedQuerySets.clear(querySetId);
    final queries = _subscriptionsByQuerySetId.remove(querySetId);
    if (queries == null) return false;
    if (_connection.isConnected) _forgottenOnCurrentSocket.add(querySetId);
    if (!_retainRowsOnUnsubscribe) return true;
    for (final table in cache.allTables) {
      if (!table.hasPrimaryKey) continue;
      table.dropQuerySet(
        querySetId,
        retainTags: () => QuerySetTags.forTable(queries, table.tableName),
      );
    }
    _mutationSyncer?.markSnapshotsDirty(_tablesFromQueries(queries));
    return true;
  }

  void callProcedure(
    String procedureName,
    Uint8List args, {
    int requestId = 0,
  }) {
    final message = CallProcedureMessage(
      procedureName: procedureName,
      args: args,
      requestId: requestId,
    );
    _connection.send(message.encode());
  }

  // --- Offline API (delegates to syncer/coordinator) ---

  Future<void> loadFromOfflineCache() async {
    await _mutationSyncer?.loadFromOfflineCache();
  }

  Future<void> syncPendingMutations() async {
    await _mutationSyncer?.syncPendingMutations();
  }

  Future<List<PendingMutation>> getPendingMutations() async {
    return await _mutationSyncer?.getPendingMutations() ?? [];
  }

  Future<void> clearPendingMutation(String requestId) async {
    await _mutationSyncer?.clearPendingMutation(requestId);
  }

  Future<void> clearAllPendingMutations() async {
    await _mutationSyncer?.clearAllPendingMutations();
  }

  void clearSyncErrors() {
    _mutationSyncer?.clearSyncErrors();
  }

  Future<void> dismissFailures(Iterable<String> requestIds) async {
    await _mutationSyncer?.dismissFailures(requestIds);
  }

  Future<void> flushOfflineSnapshots() async {
    await _mutationSyncer?.flushPendingSnapshots();
  }

  Map<String, List<Map<String, dynamic>>> snapshotForHandover() {
    return _mutationSyncer?.snapshotForHandover() ?? {};
  }

  Set<String> unreadableTablesForHandover() {
    return _mutationSyncer?.unreadableTablesForHandover() ?? {};
  }

  // --- Lifecycle ---

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _completeAllSubscribeWaiters();
    _messageSubscription?.cancel();
    _connectionStatusSubscription?.cancel();
    _transactionUpdateController.close();
    _initialConnectionController.close();
    _oneOffQueryResultController.close();
    _subscribeAppliedController.close();
    _unsubscribeAppliedController.close();
    _subscriptionErrorController.close();
    _reducerResultController.close();
    _procedureResultController.close();
    procedures.dispose();
    reducerEmitter.dispose();
    _subscriptionsReady.dispose();
    await _mutationSyncer?.dispose();
  }

  bool get _allQuerySetsApplied =>
      _subscriptionsByQuerySetId.isNotEmpty &&
      _subscriptionsByQuerySetId.keys.every(
        (id) =>
            !_subscribeWaiters.containsKey(id) ||
            _subscribeWaiters[id]!.isCompleted,
      );

  QuerySetTags? _tagsForQuerySetTable(int querySetId, String tableName) {
    final queries = _subscriptionsByQuerySetId[querySetId];
    if (queries == null) return null;
    return QuerySetTags.forTable(queries, tableName);
  }

  RowClaim? _rowClaimFor(int querySetId, String tableName) {
    final queries = _subscriptionsByQuerySetId[querySetId];
    if (queries == null) return null;
    return tryBuildRowClaim(queries, tableName);
  }

  void _completeSubscribeWaiter(int querySetId) {
    final waiter = _subscribeWaiters[querySetId];
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
  }

  void _completeAllSubscribeWaiters() {
    for (final waiter in _subscribeWaiters.values) {
      if (!waiter.isCompleted) {
        waiter.complete();
      }
    }
    _pendingBatch?.finish(false);
    _timedOutBatch = null;
    _connection.setKeepAliveWorkInFlight(false);
  }

  void _startConnectionMonitoring() {
    bool hasConnectedBefore = false;

    _connectionStatusSubscription = _connection.onStateChanged.listen((state) {
      if (_disposed) return;
      if (state is Connected) {
        _frameGeneration++;
        _forgottenOnCurrentSocket.clear();
        if (hasConnectedBefore) {
          _mutationSyncer?.resetRetryAttempts();
          _onReconnected();
        } else {
          _sendSetsSubscribedBeforeConnect();
        }
        hasConnectedBefore = true;
      } else if (state is Disconnected ||
          state is FatalError ||
          state is AuthError) {
        _subscriptionsReady.value = false;
        _mutationSyncer?.cancelRetry();
        reducers.failAllPendingRequests(state.displayName);
        procedures.failAllPending(state.displayName);
        _mutationSyncer?.flushPendingSnapshots();
        _completeAllSubscribeWaiters();
      }
    });
  }

  final Set<int> _querySetIdsDroppedBeforeFirstConnect = {};

  final Set<int> _forgottenOnCurrentSocket = {};

  void _sendSetsSubscribedBeforeConnect() {
    final dropped = _querySetIdsDroppedBeforeFirstConnect.toList();
    _querySetIdsDroppedBeforeFirstConnect.clear();
    for (final querySetId in dropped) {
      final queries = _subscriptionsByQuerySetId[querySetId];
      if (queries == null) continue;
      SdkLogger.i(
        'Sending query set $querySetId subscribed before the first connect',
      );
      _connection.send(
        SubscribeMessage(queries, querySetId: querySetId).encode(),
      );
    }
  }

  bool _reconnectInFlight = false;

  final Set<int> _appliedSetIds = {};

  final Set<int> _batchErroredSetIds = {};

  int _consecutiveEvictionSkips = 0;

  _PendingBatch? _pendingBatch;
  int _nextBatchRequestId = 1;
  _TimedOutBatch? _timedOutBatch;

  Future<void> _onReconnected() async {
    _querySetIdsDroppedBeforeFirstConnect.clear();
    if (_subscriptionsByQuerySetId.isNotEmpty) {
      _subscriptionsReady.value = false;

      _appliedSetIds.clear();
      _batchErroredSetIds.clear();
      var carriedPending = 0;
      for (final table in cache.allTables) {
        if (!table.hasPrimaryKey) continue;
        carriedPending += table.pendingOwnerEntryCount;
        table.beginReconnectGeneration();
      }
      if (carriedPending > 0) {
        SdkLogger.w(
          'RECONNECT_GENERATION: opening over $carriedPending row(s) still '
          'pending from an earlier unfinalized reconnect '
          '(consecutive skips so far: $_consecutiveEvictionSkips)',
        );
      }

      _reconnectInFlight = true;
      var allResubscribed = true;
      final replayedSetIds = <int>{};
      try {
        final entries = _subscriptionsByQuerySetId.entries.toList();
        replayedSetIds.addAll(entries.map((entry) => entry.key));
        SdkLogger.i(
          'Re-subscribing to ${entries.length} query sets concurrently...',
        );
        if (!_connection.isConnected) {
          allResubscribed = false;
        } else if (!subscribeBatchUnsupported(_connection)) {
          allResubscribed = await _replayBatch(entries);
          if (!_connection.isConnected) allResubscribed = false;
        } else {
          final results = await Future.wait([
            for (final entry in entries)
              _sendSubscribeAndWait(entry.key, entry.value)
                  .then((_) => true)
                  .timeout(
                    const Duration(seconds: 30),
                    onTimeout: () {
                      SdkLogger.e(
                        'subscribe(${entry.value}) timed out during reconnect '
                        '(querySetId=${entry.key}); retaining it for the next '
                        'reconnect',
                      );
                      _completeSubscribeWaiter(entry.key);
                      closeForReconnect(_connection, 'resubscribe timed out');
                      return false;
                    },
                  ),
          ]);
          if (results.any((ok) => !ok)) allResubscribed = false;
          if (!_connection.isConnected) allResubscribed = false;
        }
      } finally {
        _reconnectInFlight = false;
      }

      if (_disposed) return;
      final liveSetIds = _subscriptionsByQuerySetId.keys.toSet();
      final everySetApplied = liveSetIds.every(_appliedSetIds.contains);
      final replayedLiveIds = replayedSetIds.intersection(liveSetIds);
      final everySetSettled = replayedLiveIds.every(
        (id) => _appliedSetIds.contains(id) || _batchErroredSetIds.contains(id),
      );
      if (allResubscribed && _connection.isConnected && everySetSettled) {
        _finalizeReconnectGeneration(
          replayedLiveIds.intersection(_appliedSetIds),
        );
        _consecutiveEvictionSkips = 0;
        if (everySetApplied) _subscriptionsReady.value = true;
      } else {
        _consecutiveEvictionSkips++;
        SdkLogger.w(
          'Skipping reconnect eviction: resubscribe did not fully complete '
          '(connection dropped mid-reconnect, or a query set never applied); '
          'retaining cached rows, ownership and subscription map for the next '
          'reconnect | consecutive skips: $_consecutiveEvictionSkips, '
          'allResubscribed=$allResubscribed, '
          'connected=${_connection.isConnected}, '
          'everySetApplied=$everySetApplied',
        );
      }
    }

    if (_mutationSyncer != null) {
      SdkLogger.i('Syncing pending mutations after reconnect...');
      _mutationSyncer!.syncPendingMutations();
    }
  }

  Future<bool> _replayBatch(List<MapEntry<int, List<String>>> entries) async {
    _timedOutBatch = null;
    final batch = _PendingBatch(_nextBatchRequestId++, {
      for (final entry in entries) entry.key,
    });
    _pendingBatch = batch;
    setSubscribeBatchInFlight(_connection, true);
    _syncKeepAliveWorkInFlight();
    _connection.send(
      SubscribeBatchMessage(
        requestId: batch.requestId,
        sets: [
          for (final entry in entries)
            (querySetId: entry.key, queries: List.of(entry.value)),
        ],
      ).encode(),
    );
    var timedOut = false;
    try {
      return await batch.completer.future.timeout(
        _reconnectReplayTimeout,
        onTimeout: () {
          timedOut = true;
          SdkLogger.e(
            'SubscribeBatch(requestId=${batch.requestId}, '
            '${entries.length} query sets) timed out during reconnect; '
            'retaining every set for the next reconnect',
          );
          batch.querySetIds.forEach(_completeSubscribeWaiter);
          closeForReconnect(_connection, 'resubscribe timed out');
          return false;
        },
      );
    } finally {
      if (identical(_pendingBatch, batch)) _pendingBatch = null;
      if (timedOut) {
        _timedOutBatch = (
          requestId: batch.requestId,
          querySetIds: batch.querySetIds,
        );
      }
      setSubscribeBatchInFlight(_connection, false);
      _syncKeepAliveWorkInFlight();
    }
  }

  void _routeBatchApplied(SubscribeBatchApplied reply) {
    if (_disposed) return;
    final replyIds = [for (final result in reply.results) result.querySetId];
    final replyIdSet = replyIds.toSet();
    bool matches(int requestId, Set<int> querySetIds) =>
        reply.requestId == requestId &&
        replyIds.length == querySetIds.length &&
        replyIdSet.length == querySetIds.length &&
        querySetIds.containsAll(replyIdSet);

    final pending = _pendingBatch;
    if (pending != null &&
        !pending.replied &&
        !pending.completer.isCompleted &&
        matches(pending.requestId, pending.querySetIds)) {
      pending.replied = true;
      _applyBatchResults(reply).whenComplete(() => pending.finish(true));
      return;
    }

    final timedOut = _timedOutBatch;
    if (timedOut != null && matches(timedOut.requestId, timedOut.querySetIds)) {
      _timedOutBatch = null;
      _applyBatchResults(reply).whenComplete(_markReadyIfEverySetApplied);
      return;
    }

    closeForReconnect(
      _connection,
      'unexpected SubscribeBatchApplied(requestId=${reply.requestId}, '
      'querySetIds=$replyIds); pending=${pending?.requestId}',
    );
  }

  Future<void> _applyBatchResults(SubscribeBatchApplied reply) => Future.wait([
    for (final result in reply.results)
      _applyBatchResult(reply.requestId, result),
  ]);

  Future<void> _applyBatchResult(int requestId, SubscribeSetResult result) {
    switch (result.outcome) {
      case SubscribeSetApplied(:final rows):
        return _applySubscribeApplied(
          SubscribeApplied(
            requestId: requestId,
            querySetId: result.querySetId,
            rows: rows,
          ),
        );
      case SubscribeSetError(:final error):
        _applySubscriptionError(result.querySetId, error);
        _subscriptionErrorController.add(
          SubscriptionErrorMessage(
            requestId: requestId,
            querySetId: result.querySetId,
            error: error,
          ),
        );
        return Future.value();
    }
  }

  Future<void> _applySubscribeApplied(SubscribeApplied message) =>
      _handleSubscribeApplied(message)
          .then((_) {
            if (_disposed) return;
            _subscribeAppliedController.add(message);
            SdkLogger.i('Syncing pending mutations after SubscribeApplied...');
            _mutationSyncer?.syncPendingMutations();
          })
          .catchError((Object e, StackTrace st) {
            SdkLogger.e('SUBSCRIBE_APPLIED_FAILED: $e\n$st');
          })
          .whenComplete(() {
            if (_disposed) return;
            _completeSubscribeWaiter(message.querySetId);
          });

  void _markReadyIfEverySetApplied() {
    if (_disposed) return;
    if (!_reconnectInFlight &&
        _connection.isConnected &&
        _allQuerySetsApplied) {
      _subscriptionsReady.value = true;
    }
  }

  void _finalizeReconnectGeneration(Set<int> liveSetIds) {
    var totalPending = 0;
    var totalEvicted = 0;
    final context = _reconnectContext();
    for (final table in cache.allTables) {
      if (!table.hasPrimaryKey) continue;
      final pendingBefore = table.pendingOwnerEntryCount;
      totalPending += pendingBefore;
      final evicted = table.finalizeReconnectGeneration(
        protectedKeys: _optimisticState.optimisticPrimaryKeysForTable(
          table.tableName,
        ),
        retainWhere: (owners) => !owners.any(liveSetIds.contains),
        carryWhere: (owners) => owners.any(_batchErroredSetIds.contains),
        context: context,
        onProtectedKeyCommitted: (primaryKey, committedRowJson) =>
            _optimisticState.stashCommittedState(
              table.tableName,
              primaryKey,
              committedRowJson,
            ),
      );
      totalEvicted += evicted;
      if (evicted > 0) {
        SdkLogger.w(
          'RECONNECT_EVICT: ${table.tableName} evicted $evicted of '
          '$pendingBefore previously-owned rows not re-delivered',
        );
      }
    }
    if (_consecutiveEvictionSkips > 0 || totalPending > 0) {
      SdkLogger.w(
        'RECONNECT_GENERATION: finalized after $_consecutiveEvictionSkips '
        'skipped attempt(s), reconciled $totalPending pending row(s), '
        'evicted $totalEvicted',
      );
    }
  }

  void _startListening() {
    _messageSubscription = _connection.onMessage.listen(_enqueueFrame);
  }

  void _enqueueFrame(Uint8List bytes) {
    if (_disposed) return;
    final generation = _frameGeneration;
    final decoding = _decodeFrame(bytes);
    _routeTail = _routeTail
        .then((_) => _routeFrame(bytes, decoding, generation))
        .catchError((Object e, StackTrace st) {
          SdkLogger.e('RX_ROUTE_FAILED: $e\n$st');
        });
  }

  Future<_DecodedFrame> _decodeFrame(Uint8List bytes) async {
    try {
      return (messages: await frameDecoder(bytes), error: null);
    } catch (e, st) {
      SdkLogger.e(
        'RX_DECODE_FAILED: $e (${bytes.length} bytes, '
        'head=${bytes.take(8).map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')})\n$st',
      );
      return (messages: const <Object>[], error: e);
    }
  }

  Future<void> _routeFrame(
    Uint8List bytes,
    Future<_DecodedFrame> decoding,
    int generation,
  ) async {
    final (:messages, :error) = await decoding;
    if (_disposed) return;
    if (generation != _frameGeneration) {
      SdkLogger.w(
        'RX_STALE_FRAME_DROPPED: ${bytes.length} bytes from a socket that '
        'has since been replaced',
      );
      return;
    }
    if (error != null) {
      closeForReconnect(_connection, 'inbound frame failed to decode: $error');
      return;
    }
    try {
      for (final message in messages) {
        if (_disposed || generation != _frameGeneration) return;
        SdkLogger.d('RX_MSG: ${message.runtimeType}');
        if (message is SubscribeBatchApplied) {
          _routeBatchApplied(message);
        } else {
          _routeMessage(message as ServerMessage);
        }
      }
    } catch (e, st) {
      SdkLogger.e('RX_APPLY_FAILED: $e\n$st');
    }
  }

  bool _isIdentityChange(Identity identity) {
    final previous = _identity;
    return previous != null &&
        previous != identity &&
        connectSentToken(_connection);
  }

  void _stopForIdentityChange(Identity identity) {
    SdkLogger.e(
      'RX_IDENTITY_CHANGED: reconnected as $identity, expected $_identity',
    );
    _frameGeneration++;
    _pendingBatch?.finish(false);
    stopForIdentityChange(
      _connection,
      'Reconnected with a different identity; the token was revoked or '
      'replaced',
    );
  }

  void _routeMessage(ServerMessage message) {
    if (_disposed) return;
    switch (message) {
      case InitialConnectionMessage():
        final identity = Identity(message.identity);
        if (_isIdentityChange(identity)) {
          _stopForIdentityChange(identity);
          return;
        }
        _identity = identity;
        _connectionId = message.connectionId;
        _address = message.connectionId
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
        final longLivedToken = _connection.token;
        final echoesWebToken =
            longLivedToken != null &&
            message.token == webTokenSent(_connection);
        _initialConnectionController.add(
          echoesWebToken
              ? InitialConnectionMessage(
                  identity: message.identity,
                  connectionId: message.connectionId,
                  token: longLivedToken,
                )
              : message,
        );
      case SubscribeApplied():
        _applySubscribeApplied(message)
            .whenComplete(_markReadyIfEverySetApplied);
      case TransactionUpdateMessage():
        _handleTransactionUpdate(message);
        _transactionUpdateController.add(message);
      case OneOffQueryResult():
        _oneOffQueryResultController.add(message);
      case UnsubscribeApplied():
        _handleUnsubscribeApplied(message);
        _unsubscribeAppliedController.add(message);
      case SubscriptionErrorMessage():
        _applySubscriptionError(message.querySetId, message.error);
        _subscriptionErrorController.add(message);
        _markReadyIfEverySetApplied();
      case ReducerResultMessage():
        _handleReducerResult(message);
        _reducerResultController.add(message);
      case ProcedureResultMessage():
        procedures.handleResult(message);
        _procedureResultController.add(message);
    }
  }

  void _applySubscriptionError(int querySetId, String error) {
    _batchErroredSetIds.add(querySetId);
    final tableNameMatch = _badTableErrorRegex.firstMatch(error);
    if (tableNameMatch == null) {
      SdkLogger.e('Subscription error: $error');
      _failQuerySet(querySetId);
      return;
    }

    final badTable = (tableNameMatch.group(1) ?? tableNameMatch.group(2))!;
    final queries = _subscriptionsByQuerySetId[querySetId];
    if (queries == null) {
      SdkLogger.e(
        'Subscription error for unknown querySetId $querySetId: $error',
      );
      _failQuerySet(querySetId);
      return;
    }

    final badQuery = queries.firstWhere(
      (q) => RegExp(
        'FROM\\s+[`"]?${RegExp.escape(badTable)}[`"]?',
        caseSensitive: false,
      ).hasMatch(q),
      orElse: () => '',
    );

    if (badQuery.isEmpty) {
      SdkLogger.e('Subscription error for unknown table "$badTable": $error');
      _failQuerySet(querySetId);
      return;
    }

    queries.remove(badQuery);
    SdkLogger.w(
      'Subscription failed for table "$badTable" in querySetId $querySetId, removed query. ${queries.length} queries left in the set.',
    );

    final badTableCache = cache.getTableByName(badTable);
    badTableCache?.markSubscribeFailed(
      SpacetimeDbSubscriptionException(error, tableName: badTable),
    );

    if (queries.isEmpty) {
      _subscriptionsByQuerySetId.remove(querySetId);
      _dropQuerySetEverywhere(querySetId);
      _failQuerySet(querySetId);
    } else {
      final resubscribe = SubscribeMessage(
        List.of(queries),
        querySetId: querySetId,
      );
      _connection.send(resubscribe.encode());
    }
  }

  void _failQuerySet(int querySetId) {
    _failedQuerySets.markFailed(querySetId);
    _completeSubscribeWaiter(querySetId);
  }

  Future<void> _handleSubscribeApplied(SubscribeApplied message) async {
    SdkLogger.d(
      'Handling SubscribeApplied querySetId=${message.querySetId}, ${message.rows.tables.length} tables',
    );

    final event = SubscribeAppliedEvent();
    final context = EventContext(myConnectionId: _connectionId, event: event);
    final querySetId = message.querySetId;

    final serverRowsByTable = _groupRowsByTable(message.rows);
    final querySetTables = _tablesToApply(serverRowsByTable, querySetId);
    _applyInitialRows(querySetTables, serverRowsByTable, querySetId, context);
    _appliedSetIds.add(querySetId);
    _batchErroredSetIds.remove(querySetId);
    _failedQuerySets.clear(querySetId);

    _mutationSyncer?.markSnapshotsDirty(querySetTables);
  }

  Map<String, BsatnRowList> _groupRowsByTable(QueryRows rows) {
    final serverRowsByTable = <String, BsatnRowList>{};
    for (final tableRows in rows.tables) {
      final existing = serverRowsByTable[tableRows.tableName];
      serverRowsByTable[tableRows.tableName] = existing == null
          ? tableRows.rows
          : _mergeRowLists(existing, tableRows.rows);
    }
    return serverRowsByTable;
  }

  Set<String> _tablesToApply(
    Map<String, BsatnRowList> serverRowsByTable,
    int querySetId,
  ) => <String>{...serverRowsByTable.keys, ..._tablesForQuerySetId(querySetId)};

  void _applyInitialRows(
    Set<String> querySetTables,
    Map<String, BsatnRowList> serverRowsByTable,
    int querySetId,
    EventContext context,
  ) {
    for (final tableName in querySetTables) {
      final table = cache.getTableByName(tableName);
      if (table == null) continue;

      SdkLogger.d('  Table "$tableName": applying initial rows');
      final protectedKeys = _optimisticState.optimisticPrimaryKeysForTable(
        tableName,
      );
      final merged = serverRowsByTable[tableName];
      final inserts = merged ?? BsatnRowList.empty();

      if (table.hasPrimaryKey) {
        table.applySnapshot(
          inserts,
          context,
          querySetId: querySetId,
          protectedKeys: protectedKeys,
          reconnectInFlight: _reconnectInFlight,
          retainTags: _tagsForQuerySetTable(querySetId, tableName)?.allTags,
          claimsRow: _rowClaimFor(querySetId, tableName),
          committedRowJsonFor: (primaryKey) => _optimisticState
              .committedStateFor(tableName, primaryKey)
              ?.rowJson,
          onProtectedKeyCommitted: (primaryKey, committedRowJson) =>
              _optimisticState.stashCommittedState(
                tableName,
                primaryKey,
                committedRowJson,
              ),
        );
      } else {
        _optimisticState.clearNonOptimisticRows(
          tableName,
          querySetId: querySetId,
        );
        if (merged != null) {
          table.applyInitialData(
            inserts,
            context,
            protectedKeys: protectedKeys,
            querySetId: querySetId,
          );
        }
      }
      table.markSubscribed();
    }
  }

  BsatnRowList _mergeRowLists(BsatnRowList a, BsatnRowList b) =>
      _rowListFrom([...a.getRows(), ...b.getRows()]);

  ({BsatnRowList deletes, BsatnRowList inserts})? _mergePersistentGroups(
    TableUpdate tableUpdate,
  ) {
    final groups = tableUpdate.rows.whereType<PersistentTableRows>().toList();
    if (groups.isEmpty) return null;
    if (groups.length == 1) {
      return (deletes: groups.single.deletes, inserts: groups.single.inserts);
    }
    return (
      deletes: _distinctRowList(groups.map((group) => group.deletes)),
      inserts: _distinctRowList(groups.map((group) => group.inserts)),
    );
  }

  BsatnRowList _distinctRowList(Iterable<BsatnRowList> lists) {
    final rows = LinkedHashSet<Uint8List>(
      equals: listEquals,
      hashCode: Object.hashAll,
    );
    for (final list in lists) {
      rows.addAll(list.getRows());
    }
    return _rowListFrom(rows.toList());
  }

  BsatnRowList _rowListFrom(List<Uint8List> rows) {
    final offsets = <int>[];
    var offset = 0;
    for (final row in rows) {
      offsets.add(offset);
      offset += row.length;
    }
    final merged = Uint8List(offset);
    var writeOffset = 0;
    for (final row in rows) {
      merged.setRange(writeOffset, writeOffset + row.length, row);
      writeOffset += row.length;
    }
    return BsatnRowList(
      sizeHint: RowSizeHint.rowOffsets(offsets),
      rowsData: merged,
    );
  }

  void _dropQuerySetEverywhere(
    int querySetId, {
    List<String>? retainQueries,
    bool serverSendsDroppedRows = false,
  }) {
    final deleteContext = _reconnectInFlight && !serverSendsDroppedRows
        ? _reconnectContext()
        : null;
    for (final table in cache.allTables) {
      if (!table.hasPrimaryKey) {
        table.dropNoPkQuerySet(
          querySetId,
          retain: retainQueries != null,
          deleteContext: deleteContext,
        );
        continue;
      }
      table.dropQuerySet(
        querySetId,
        protectedKeys: _optimisticState.optimisticPrimaryKeysForTable(
          table.tableName,
        ),
        retainTags: retainQueries == null
            ? null
            : () => QuerySetTags.forTable(retainQueries, table.tableName),
        deleteContext: deleteContext,
      );
    }
  }

  EventContext _reconnectContext() => EventContext(
    myConnectionId: _connectionId,
    event: SubscribeAppliedEvent(),
  );

  static final _badTableErrorRegex = RegExp(
    r'`(\w+)` is not a valid table|no such table: `(\w+)`',
  );

  static final _fromRegex = RegExp(
    r'FROM\s+[`"]?(\w+)[`"]?',
    caseSensitive: false,
  );

  Set<String> _tablesForQuerySetId(int querySetId) =>
      _tablesFromQueries(_subscriptionsByQuerySetId[querySetId] ?? const []);

  Set<String> _tablesFromQueries(List<String> queries) => <String>{
    for (final query in queries)
      for (final match in _fromRegex.allMatches(query)) match.group(1)!,
  };

  bool _openSetClaimsRow(String tableName, Map<String, dynamic> rowJson) {
    for (final entry in _subscriptionsByQuerySetId.entries) {
      if (!_appliedSetIds.contains(entry.key)) continue;
      final claim = tryBuildRowClaim(entry.value, tableName);
      if (claim != null && claim(rowJson)) return true;
    }
    return false;
  }

  Set<int> _unsettledSetClaimsRow(
    String tableName,
    Map<String, dynamic> rowJson,
  ) {
    final claimed = <int>{};
    for (final entry in _subscriptionsByQuerySetId.entries) {
      final settled =
          _appliedSetIds.contains(entry.key) &&
          !_batchErroredSetIds.contains(entry.key);
      if (settled) continue;
      final claim = tryBuildRowClaim(entry.value, tableName);
      if (claim != null && claim(rowJson)) claimed.add(entry.key);
    }
    return claimed;
  }

  Set<int> _openSetClaimsRowUnerrored(
    String tableName,
    Map<String, dynamic> rowJson,
  ) {
    final claimed = <int>{};
    for (final entry in _subscriptionsByQuerySetId.entries) {
      if (_batchErroredSetIds.contains(entry.key)) continue;
      final claim = tryBuildRowClaim(entry.value, tableName);
      if (claim != null && claim(rowJson)) claimed.add(entry.key);
    }
    return claimed;
  }

  Set<int> _closedSetTagsForRow(
    String tableName,
    Map<String, dynamic> rowJson,
  ) {
    final tags = <int>{};
    for (final entry in _everSubscribedQueriesByQuerySetId.entries) {
      if (_subscriptionsByQuerySetId.containsKey(entry.key)) continue;
      final claim = tryBuildRowClaim(entry.value, tableName);
      if (claim == null || !claim(rowJson)) continue;
      tags.addAll(
        QuerySetTags.forTable(entry.value, tableName).tagsForRow(rowJson),
      );
    }
    return tags;
  }

  bool _isTableCoveredByLiveQuerySet(String tableName) {
    for (final querySetId in _subscriptionsByQuerySetId.keys) {
      if (_tablesForQuerySetId(querySetId).contains(tableName)) return true;
    }
    return false;
  }

  void _handleUnsubscribeApplied(UnsubscribeApplied message) {
    final querySetId = message.querySetId;
    final queries =
        _subscriptionsByQuerySetId.remove(querySetId) ??
        _everSubscribedQueriesByQuerySetId[querySetId];
    final retainQueries = _retainRowsOnUnsubscribe ? queries : null;
    _dropQuerySetEverywhere(
      querySetId,
      retainQueries: retainQueries,
      serverSendsDroppedRows: message.rows != null,
    );
    if (retainQueries != null) {
      _mutationSyncer?.markSnapshotsDirty(_tablesFromQueries(retainQueries));
    }

    final rows = message.rows;
    if (rows == null) return;

    final context = EventContext(
      myConnectionId: _connectionId,
      event: UnknownTransactionEvent(),
    );

    for (final single in rows.tables) {
      final table = cache.getTableByName(single.tableName);
      if (table == null) continue;
      if (table.hasPrimaryKey) {
        table.applyServerDelta(
          single.rows,
          BsatnRowList.empty(),
          context,
          querySetId: querySetId,
          protectedKeys: _optimisticState.optimisticPrimaryKeysForTable(
            single.tableName,
          ),
          trackImbalance: false,
        );
      } else {
        table.applyTransactionUpdate(
          single.rows,
          BsatnRowList.empty(),
          context,
        );
      }
    }
  }

  /// Non-caller `TransactionUpdate` — row broadcasts for remote writes.
  /// Wire carries no reducer metadata (v2.rs:302-306); nothing to complete
  /// on the caller side here. Caller completion runs in `_handleReducerResult`.
  void _handleTransactionUpdate(TransactionUpdateMessage message) {
    if (message.querySets.isEmpty) return;

    final context = EventContext(
      myConnectionId: _connectionId,
      event: UnknownTransactionEvent(),
    );

    final touchedTables = <String>{};
    final ownershipGains = <(String, dynamic)>[];

    for (final querySet in message.querySets) {
      if (!_subscriptionsByQuerySetId.containsKey(querySet.querySetId)) {
        continue;
      }
      for (final tableUpdate in querySet.tables) {
        final table = cache.getTableByName(tableUpdate.tableName);
        if (table == null) continue;
        touchedTables.add(tableUpdate.tableName);

        void onProtectedKeyCommitted(
          dynamic primaryKey,
          Map<String, dynamic>? committedRowJson,
        ) {
          _optimisticState.stashCommittedState(
            tableUpdate.tableName,
            primaryKey,
            committedRowJson,
          );
        }

        void applyDelta(BsatnRowList deletes, BsatnRowList inserts) {
          table.applyServerDelta(
            deletes,
            inserts,
            context,
            querySetId: querySet.querySetId,
            protectedKeys: _optimisticState.optimisticPrimaryKeysForTable(
              tableUpdate.tableName,
            ),
            reconcile: true,
            onProtectedKeyCommitted: onProtectedKeyCommitted,
            onOwnershipGained: (pk) =>
                ownershipGains.add((tableUpdate.tableName, pk)),
          );
        }

        final merged = table.hasPrimaryKey
            ? _mergePersistentGroups(tableUpdate)
            : null;
        if (merged != null) applyDelta(merged.deletes, merged.inserts);

        for (final rowGroup in tableUpdate.rows) {
          if (rowGroup is PersistentTableRows && merged == null) {
            applyDelta(rowGroup.deletes, rowGroup.inserts);
          } else if (rowGroup is EventTableRows) {
            table.applyTransactionUpdate(
              BsatnRowList.empty(),
              rowGroup.events,
              context,
            );
          }
        }
      }
    }

    _mutationSyncer?.markSnapshotsDirty(touchedTables);
    for (final (tableName, pk) in ownershipGains) {
      _mutationSyncer?.notifyOwnershipGained(tableName, pk);
    }
  }

  void _handleReducerResult(ReducerResultMessage message) {
    final numericRequestId = message.requestId;
    final reducerName = reducers.pendingReducerName(numericRequestId) ?? '';
    final uuidRequestId = reducers.getUuidForRequest(numericRequestId);
    final lateUuid = uuidRequestId == null
        ? reducers.lateUuidFor(numericRequestId)
        : null;
    if (lateUuid != null) reducers.forgetLateUuid(numericRequestId);
    final lateSavedUuid = message.status is Committed ? lateUuid : null;

    final result = TransactionResult.fromReducerResult(
      message,
      reducerName: reducerName,
    );

    final effectiveRequestId =
        uuidRequestId ?? lateSavedUuid ?? numericRequestId.toString();
    final isOurTransaction = uuidRequestId != null || lateSavedUuid != null;
    final hasOptimistic = _optimisticState.hasOptimisticChange(
      effectiveRequestId,
    );
    final isCommitted = message.status is Committed;

    SdkLogger.d(
      'REDUCER_RESULT: reducer=$reducerName, requestId=$numericRequestId, '
      'status=${message.status}, querySets=${message.querySets.length}, '
      'isOurs=$isOurTransaction, hasOptimistic=$hasOptimistic',
    );

    final context = _buildReducerContext(
      message,
      reducerName,
      numericRequestId,
    );

    if (isOurTransaction && isCommitted && hasOptimistic) {
      _confirmSelfCommit(message, effectiveRequestId, context);
    } else {
      _applyForeignOrRollback(
        message,
        effectiveRequestId,
        isCommitted,
        context,
      );
    }
    if (lateSavedUuid != null) {
      _mutationSyncer?.markLateCommitted(lateSavedUuid);
    }

    reducers.completeRequest(numericRequestId, result);
    final event = context.event;
    if (event is ReducerEvent) {
      reducerEmitter.emit(event.reducerName, context);
    }
  }

  EventContext _buildReducerContext(
    ReducerResultMessage message,
    String reducerName,
    int numericRequestId,
  ) {
    Event event = UnknownTransactionEvent();
    if (reducerName.isNotEmpty) {
      final argsBytes = reducers.pendingArgs(numericRequestId);
      dynamic reducerArgs;
      if (argsBytes != null) {
        reducerArgs = reducerRegistry.deserializeArgs(reducerName, argsBytes);
      }
      event = ReducerEvent(
        timestamp: message.timestamp,
        status: message.status,
        callerIdentity: _identity?.bytes ?? Uint8List(32),
        callerConnectionId: _connectionId,
        reducerName: reducerName,
        reducerArgs: reducerArgs,
      );
    }
    return EventContext(myConnectionId: _connectionId, event: event);
  }

  Map<String, Set<dynamic>> _applyReducerTables(
    ReducerResultMessage message,
    EventContext context, {
    required bool reconcile,
  }) {
    final touchedKeysByTable = <String, Set<dynamic>>{};
    final ownershipGains = <(String, dynamic)>[];
    for (final querySet in message.querySets) {
      if (!_subscriptionsByQuerySetId.containsKey(querySet.querySetId)) {
        continue;
      }
      for (final tableUpdate in querySet.tables) {
        final table = cache.getTableByName(tableUpdate.tableName);
        if (table == null) continue;

        final protectedKeys = _optimisticState.optimisticPrimaryKeysForTable(
          tableUpdate.tableName,
        );
        void onProtectedKeyCommitted(
          dynamic primaryKey,
          Map<String, dynamic>? committedRowJson,
        ) {
          _optimisticState.stashCommittedState(
            tableUpdate.tableName,
            primaryKey,
            committedRowJson,
          );
        }

        final touchedKeys = touchedKeysByTable.putIfAbsent(
          tableUpdate.tableName,
          () => <dynamic>{},
        );
        void applyDelta(BsatnRowList deletes, BsatnRowList inserts) {
          touchedKeys.addAll(
            table.applyServerDelta(
              deletes,
              inserts,
              context,
              querySetId: querySet.querySetId,
              protectedKeys: protectedKeys,
              reconcile: reconcile,
              onProtectedKeyCommitted: reconcile
                  ? onProtectedKeyCommitted
                  : deletes.getRows().isEmpty
                  ? null
                  : (primaryKey, committedRowJson) {
                      if (committedRowJson == null) {
                        onProtectedKeyCommitted(primaryKey, committedRowJson);
                      }
                    },
              onOwnershipGained: (pk) =>
                  ownershipGains.add((tableUpdate.tableName, pk)),
            ),
          );
        }

        final merged = table.hasPrimaryKey
            ? _mergePersistentGroups(tableUpdate)
            : null;
        if (merged != null) applyDelta(merged.deletes, merged.inserts);

        for (final rowGroup in tableUpdate.rows) {
          if (rowGroup is PersistentTableRows && merged == null) {
            applyDelta(rowGroup.deletes, rowGroup.inserts);
          } else if (rowGroup is EventTableRows) {
            touchedKeys.addAll(
              table.applyTransactionUpdateAndCollectKeys(
                BsatnRowList.empty(),
                rowGroup.events,
                context,
                protectedKeys: reconcile ? protectedKeys : null,
                reconcile: reconcile,
                onProtectedKeyCommitted: reconcile
                    ? onProtectedKeyCommitted
                    : null,
              ),
            );
          }
        }
      }
    }
    for (final (tableName, pk) in ownershipGains) {
      _mutationSyncer?.notifyOwnershipGained(tableName, pk);
    }
    return touchedKeysByTable;
  }

  void _confirmSelfCommit(
    ReducerResultMessage message,
    String effectiveRequestId,
    EventContext context,
  ) {
    final confirmedEntries = _optimisticState.confirmOptimisticChange(
      effectiveRequestId,
    );

    final touchedKeysByTable = _applyReducerTables(
      message,
      context,
      reconcile: true,
    );
    _optimisticState.showReportedAfterConfirm(
      effectiveRequestId,
      touchedKeysByTable,
    );

    final tables = <String>{
      ...touchedKeysByTable.keys,
      for (final entry in confirmedEntries) entry.tableName,
    };
    if (_retainRowsOnUnsubscribe) {
      tables.addAll(
        _optimisticState.settleConfirmedInserts(
          effectiveRequestId,
          confirmedEntries,
          _confirmedRowFacts(message),
        ),
      );
    } else {
      tables.addAll(
        _settleConfirmedInsertsWithoutRetention(
          message,
          effectiveRequestId,
          confirmedEntries,
          touchedKeysByTable,
        ),
      );
    }

    if (_optimisticState.isRequestDurablyQueued(effectiveRequestId)) {
      _mutationSyncer?.markSnapshotsDirty(tables);
      return;
    }
    _mutationSyncer?.persistTableSnapshots(onlyTables: tables);
  }

  ConfirmedRowFacts _confirmedRowFacts(ReducerResultMessage message) =>
      ConfirmedRowFacts(
        answerHasQuerySets: message.querySets.isNotEmpty,
        answerInsertedKeys: (tableName) {
          final table = cache.getTableByName(tableName);
          if (table == null) return const {};
          return {
            for (final rows in message.insertsInto(tableName))
              ...table.primaryKeysOfRows(rows),
          };
        },
        answerHasRows: (tableName) => message
            .insertsInto(tableName)
            .any((rows) => rows.rowsData.isNotEmpty),
        openSetClaims: _openSetClaimsRow,
        closedSetTags: _closedSetTagsForRow,
      );

  Set<String> _settleConfirmedInsertsWithoutRetention(
    ReducerResultMessage message,
    String effectiveRequestId,
    List<OptimisticEntry> confirmedEntries,
    Map<String, Set<dynamic>> touchedKeysByTable,
  ) {
    final confirmedTables = <String>{};
    final skippedTables = <String>{};
    final appliedTables = <String>{};
    for (final querySet in message.querySets) {
      final registered = _subscriptionsByQuerySetId.containsKey(
        querySet.querySetId,
      );
      for (final tableUpdate in querySet.tables) {
        (registered ? appliedTables : skippedTables).add(tableUpdate.tableName);
      }
    }

    for (final entry in confirmedEntries) {
      if (entry.type != OptimisticChangeType.insert) continue;
      final pk = entry.primaryKey;
      if (pk == null) continue;
      final tableName = entry.tableName;
      final table = cache.getTableByName(tableName);
      if (table == null) continue;
      if (_optimisticState
          .optimisticPrimaryKeysForTable(tableName)
          .contains(pk)) {
        continue;
      }
      confirmedTables.add(tableName);
      if (message.querySets.isEmpty) {
        if (table.ownedKeys(pk).isEmpty &&
            _optimisticState.isRequestDurablyQueued(effectiveRequestId)) {
          _optimisticState.retainUnownedInsert(tableName, pk, entry.newRowJson);
        }
        continue;
      }
      if (skippedTables.contains(tableName) &&
          !appliedTables.contains(tableName) &&
          _isTableCoveredByLiveQuerySet(tableName)) {
        continue;
      }
      final touchedKeys = touchedKeysByTable[tableName] ?? const {};
      if (!touchedKeys.contains(pk) && table.ownedKeys(pk).isEmpty) {
        table.deleteRow(pk);
      }
    }
    return confirmedTables;
  }

  void _applyForeignOrRollback(
    ReducerResultMessage message,
    String effectiveRequestId,
    bool isCommitted,
    EventContext context,
  ) {
    final touchedKeysByTable = _applyReducerTables(
      message,
      context,
      reconcile: false,
    );

    if (!isCommitted) {
      _optimisticState.rollbackOptimisticChanges(effectiveRequestId);
    }

    _mutationSyncer?.markSnapshotsDirty(touchedKeysByTable.keys.toSet());
  }

  Future<void> _sendSubscribeAndWait(
    int querySetId,
    List<String> queries,
  ) async {
    final message = SubscribeMessage(queries, querySetId: querySetId);
    if (!_connection.isConnected) {
      _querySetIdsDroppedBeforeFirstConnect.add(querySetId);
    }
    _connection.send(message.encode());

    final waiter = _subscribeWaiters.putIfAbsent(
      querySetId,
      Completer<void>.new,
    );
    _syncKeepAliveWorkInFlight();
    try {
      await waiter.future;
    } finally {
      if (identical(_subscribeWaiters[querySetId], waiter)) {
        _subscribeWaiters.remove(querySetId);
      }
      _syncKeepAliveWorkInFlight();
    }
  }

  void _syncKeepAliveWorkInFlight() {
    _connection.setKeepAliveWorkInFlight(
      _subscribeWaiters.isNotEmpty || _pendingBatch != null,
    );
  }
}
