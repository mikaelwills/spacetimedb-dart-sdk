import 'dart:async';
import 'dart:typed_data';

import 'package:spacetimedb_sdk/codegen.dart';
import 'package:spacetimedb_sdk/src/connection/spacetimedb_connection.dart'
    show setReconnectCloser;

class MockConnection implements SpacetimeDbConnection {
  final List<Uint8List> sentMessages = [];

  @override
  NegotiatedWsProtocol get negotiatedProtocol => NegotiatedWsProtocol.v2;

  final StreamController<Uint8List> _incomingController =
      StreamController<Uint8List>.broadcast();

  ConnectionState _state = const Disconnected();
  final StreamController<ConnectionState> _stateController =
      StreamController<ConnectionState>.broadcast();

  final StreamController<ConnectionQuality> _qualityController =
      StreamController<ConnectionQuality>.broadcast();

  final StreamController<String> _errorController =
      StreamController<String>.broadcast();

  set mockState(ConnectionState newState) {
    _state = newState;
    _stateController.add(newState);
  }

  void setStateSilently(ConnectionState newState) {
    _state = newState;
  }

  MockConnection() {
    setReconnectCloser(this, closeForReconnectReasons.add);
  }

  @override
  Stream<Uint8List> get onMessage => _incomingController.stream;

  @override
  Stream<ConnectionState> get onStateChanged => _stateController.stream;

  @override
  ConnectionState get state => _state;

  @override
  bool get isConnected => _state is Connected;

  @override
  Stream<ConnectionQuality> get connectionQuality => _qualityController.stream;

  @override
  Stream<String> get onError => _errorController.stream;

  @override
  void send(Uint8List data) {
    sentMessages.add(data);
  }

  @override
  Future<void> connect() async {
    _state = const Connected();
    _stateController.add(_state);
  }

  @override
  Future<void> disconnect() async {
    _state = const Disconnected();
    _stateController.add(_state);
  }

  @override
  Future<void> dispose() async {
    await _incomingController.close();
    await _stateController.close();
    await _qualityController.close();
    await _errorController.close();
  }

  @override
  Future<void> reconnect() async {
    await connect();
  }

  @override
  Future<void> retryConnection() async {
    await connect();
  }

  final List<bool> keepAliveWorkInFlightCalls = <bool>[];

  bool get keepAliveWorkInFlight => keepAliveWorkInFlightCalls.isEmpty
      ? false
      : keepAliveWorkInFlightCalls.last;

  @override
  void setKeepAliveWorkInFlight(bool inFlight) {
    keepAliveWorkInFlightCalls.add(inFlight);
  }

  @override
  void enableAutoReconnect(bool enabled) {}

  @override
  void updateToken(String token) {}

  @override
  void clearToken() {}

  final List<String> closeForReconnectReasons = <String>[];

  void simulateIncoming(Uint8List data) {
    _incomingController.add(data);
  }

  int getLastSentRequestId() {
    if (sentMessages.isEmpty) {
      throw StateError('No messages sent yet');
    }
    return _extractRequestId(sentMessages.last);
  }

  int getSentRequestId(int index) {
    if (index >= sentMessages.length) {
      throw StateError(
        'Index $index out of bounds (${sentMessages.length} messages sent)',
      );
    }
    return _extractRequestId(sentMessages[index]);
  }

  void clearSent() {
    sentMessages.clear();
  }

  @override
  @override
  String host = 'mock://localhost';

  @override
  void updateHost(String newHost) => host = newHost;

  @override
  String get database => 'mock_db';

  @override
  String? get initialToken => null;

  @override
  String? get token => null;

  @override
  bool get ssl => false;

  @override
  ConnectionConfig get config => const ConnectionConfig();

  Identity? get identity => null;

  String? get address => null;

  @override
  Future<void> callReducer(
    String reducerName,
    Uint8List args, {
    int? requestId,
  }) async {
    throw UnimplementedError('Use ReducerCaller directly in tests');
  }

  int _extractRequestId(Uint8List data) {
    final decoder = BsatnDecoder(data);
    decoder.readU8(); // client message tag
    return decoder
        .readU32(); // v2 CallReducer: request_id first (v2.rs:115-131)
  }
}
