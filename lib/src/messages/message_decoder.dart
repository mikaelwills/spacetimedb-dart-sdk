import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../codec/bsatn_decoder.dart';
import '../exceptions.dart';
import '../utils/sdk_logger.dart';
import 'decompress.dart';
import 'server_messages.dart';
import 'subscribe_batch.dart';

enum CompressionTag {
  none(0),
  brotli(1),
  gzip(2);

  final int value;
  const CompressionTag(this.value);

  static CompressionTag fromValue(int value) {
    return CompressionTag.values.firstWhere(
      (tag) => tag.value == value,
      orElse: () => throw ArgumentError('Unknown compression tag: $value'),
    );
  }
}

class MessageDecoder {
  static Future<ServerMessage> decode(Uint8List bytes) async {
    final messages = await decodeAll(bytes);
    if (messages.length != 1) {
      throw SpacetimeDbProtocolException(
        'MessageDecoder.decode expects exactly one server message per frame; '
        'got ${messages.length}. Use decodeAll on the v3 path.',
      );
    }
    return messages.single;
  }

  static Future<List<ServerMessage>> decodeAll(Uint8List bytes) async {
    final cursor = await _messageCursor(bytes);
    final results = <ServerMessage>[];
    while (cursor.remaining > 0) {
      results.add(_decodeServerMessage(cursor));
    }
    return results;
  }

  @internal
  static Future<List<Object>> decodeAllInternal(Uint8List bytes) async {
    final cursor = await _messageCursor(bytes);
    final stopwatch = Stopwatch()..start();
    final results = <Object>[];
    while (cursor.remaining > 0) {
      final tag = cursor.readU8();
      results.add(
        tag == SubscribeBatchApplied.tag
            ? SubscribeBatchApplied.decode(cursor)
            : _decodeServerMessageWithTag(tag, cursor),
      );
    }
    SdkLogger.d(
      'Decoded ${results.length} message(s) from ${bytes.length} bytes '
      'in ${stopwatch.elapsedMicroseconds / 1000} ms',
    );
    return results;
  }

  static Future<BsatnDecoder> _messageCursor(Uint8List bytes) async {
    final outer = BsatnDecoder(bytes);
    final compressionTag = CompressionTag.fromValue(outer.readU8());
    final payload = outer.readBytes(outer.remaining);

    final stopwatch = Stopwatch()..start();
    final messageBytes = switch (compressionTag) {
      .none => payload,
      .brotli => await decompressBrotli(payload),
      .gzip => await decompressGzip(payload),
    };
    SdkLogger.d(
      'Decompressed ${compressionTag.name} ${payload.length} -> '
      '${messageBytes.length} bytes in '
      '${stopwatch.elapsedMicroseconds / 1000} ms',
    );

    if (messageBytes.isEmpty) {
      throw SpacetimeDbProtocolException(
        'WebSocket frame payload is empty after decompression — expected at '
        'least one server message',
      );
    }

    return BsatnDecoder(messageBytes);
  }

  static ServerMessage _decodeServerMessage(BsatnDecoder decoder) =>
      _decodeServerMessageWithTag(decoder.readU8(), decoder);

  static ServerMessage _decodeServerMessageWithTag(
    int tag,
    BsatnDecoder decoder,
  ) {
    final messageType = ServerMessageType.fromTag(tag);

    return switch (messageType) {
      .initialConnection => InitialConnectionMessage.decode(decoder),
      .subscribeApplied => SubscribeApplied.decode(decoder),
      .unsubscribeApplied => UnsubscribeApplied.decode(decoder),
      .subscriptionError => SubscriptionErrorMessage.decode(decoder),
      .transactionUpdate => TransactionUpdateMessage.decode(decoder),
      .oneOffQueryResult => OneOffQueryResult.decode(decoder),
      .reducerResult => ReducerResultMessage.decode(decoder),
      .procedureResult => ProcedureResultMessage.decode(decoder),
    };
  }
}
