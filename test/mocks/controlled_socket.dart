import 'dart:async';
import 'dart:typed_data';

import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class ControlledSink implements WebSocketSink {
  ControlledSink(this._inbound, this._closeGate);

  final StreamController<dynamic> _inbound;
  final Completer<void> _closeGate;
  final List<dynamic> sent = <dynamic>[];
  int closeCalls = 0;

  @override
  void add(dynamic data) => sent.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<dynamic> stream) => stream.forEach(add);

  @override
  Future<void> get done => _closeGate.future;

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    closeCalls++;
    await _closeGate.future;
    if (!_inbound.isClosed) unawaited(_inbound.close());
  }
}

class ControlledSocket extends StreamChannelMixin<dynamic>
    implements WebSocketChannel {
  ControlledSocket() {
    _sink = ControlledSink(_inbound, closeGate);
  }

  final StreamController<dynamic> _inbound = StreamController<dynamic>();
  final Completer<void> readyGate = Completer<void>();
  final Completer<void> closeGate = Completer<void>();
  late final ControlledSink _sink;

  @override
  String? get protocol => 'v2.bsatn.spacetimedb';

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  Future<void> get ready => readyGate.future;

  @override
  Stream<dynamic> get stream => _inbound.stream;

  @override
  ControlledSink get sink => _sink;

  bool get hasListener => _inbound.hasListener;

  int get closeCalls => _sink.closeCalls;

  List<dynamic> get sent => _sink.sent;

  void deliver(Uint8List data) {
    if (!_inbound.isClosed) _inbound.add(data);
  }
}
