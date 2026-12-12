// GENERATED CODE - DO NOT MODIFY BY HAND

import 'package:spacetimedb_sdk/codegen.dart';

class JsonShapes {
  JsonShapes({
    required this.id,
    required this.name,
    required this.tagIds,
    required this.labels,
    required this.nested,
    required this.maybeLabels,
    required this.identities,
    required this.connectionIds,
    required this.uuids,
    required this.stamps,
    required this.durations,
    required this.floats,
    required this.maybeNumbers,
    required this.maybeIdentity,
  });

  factory JsonShapes.fromJson(Map<String, dynamic> json) {
    return JsonShapes(
      id: json['id'] ?? 0,
      name: json['name'] ?? '',
      tagIds: (json['tagIds'] ?? [])
          .cast<int>()
          .map<Int64>((e) => Int64(e))
          .toList(),
      labels: ((json['labels'] ?? <dynamic>[]) as List)
          .map<String>((e) => e as String)
          .toList(),
      nested: ((json['nested'] ?? <dynamic>[]) as List)
          .map<List<Int64>>(
            (e) => ((e ?? <dynamic>[]) as List)
                .map<Int64>((e1) => Int64(e1))
                .toList(),
          )
          .toList(),
      maybeLabels: ((json['maybeLabels'] ?? <dynamic>[]) as List)
          .map<String?>((e) => e == null ? null : e as String)
          .toList(),
      identities: ((json['identities'] ?? <dynamic>[]) as List)
          .map<Identity>((e) => Identity.fromJson(e))
          .toList(),
      connectionIds: ((json['connectionIds'] ?? <dynamic>[]) as List)
          .map<ConnectionId>((e) => ConnectionId.fromJson(e as String))
          .toList(),
      uuids: ((json['uuids'] ?? <dynamic>[]) as List)
          .map<Uuid>((e) => Uuid.fromJson(e as String))
          .toList(),
      stamps: ((json['stamps'] ?? <dynamic>[]) as List)
          .map<Int64>((e) => Int64(e))
          .toList(),
      durations: ((json['durations'] ?? <dynamic>[]) as List)
          .map<Int64>((e) => Int64(e))
          .toList(),
      floats: ((json['floats'] ?? <dynamic>[]) as List)
          .map<double>((e) => (e as num).toDouble())
          .toList(),
      maybeNumbers: json['maybeNumbers'] == null
          ? null
          : ((json['maybeNumbers'] ?? <dynamic>[]) as List)
                .map<int>((e) => e as int)
                .toList(),
      maybeIdentity: json['maybeIdentity'] == null
          ? null
          : Identity.fromJson(json['maybeIdentity']),
    );
  }

  final int id;

  final String name;

  final List<Int64> tagIds;

  final List<String> labels;

  final List<List<Int64>> nested;

  final List<String?> maybeLabels;

  final List<Identity> identities;

  final List<ConnectionId> connectionIds;

  final List<Uuid> uuids;

  final List<Int64> stamps;

  final List<Int64> durations;

  final List<double> floats;

  final List<int>? maybeNumbers;

  final Identity? maybeIdentity;

  void encodeBsatn(BsatnEncoder encoder) {
    encoder.writeU32(id);
    encoder.writeString(name);
    encoder.writeArray<Int64>(tagIds, (item) => encoder.writeU64(item));
    encoder.writeArray<String>(labels, (item) => encoder.writeString(item));
    encoder.writeArray<List<Int64>>(
      nested,
      (item) =>
          encoder.writeArray<Int64>(item, (item) => encoder.writeU64(item)),
    );
    encoder.writeArray<String?>(
      maybeLabels,
      (item) => encoder.writeOption<String>(
        item,
        (value) => encoder.writeString(value),
      ),
    );
    encoder.writeArray<Identity>(
      identities,
      (item) => encoder.writeIdentity(item),
    );
    encoder.writeArray<ConnectionId>(
      connectionIds,
      (item) => encoder.writeConnectionId(item),
    );
    encoder.writeArray<Uuid>(uuids, (item) => encoder.writeUuid(item));
    encoder.writeArray<Int64>(stamps, (item) => encoder.writeI64(item));
    encoder.writeArray<Int64>(durations, (item) => encoder.writeI64(item));
    encoder.writeArray<double>(floats, (item) => encoder.writeF64(item));
    encoder.writeOption<List<int>>(
      maybeNumbers,
      (value) =>
          encoder.writeArray<int>(value, (item) => encoder.writeU32(item)),
    );
    encoder.writeOption<Identity>(
      maybeIdentity,
      (value) => encoder.writeIdentity(value),
    );
  }

  static JsonShapes decodeBsatn(BsatnDecoder decoder) {
    return JsonShapes(
      id: decoder.readU32(),
      name: decoder.readString(),
      tagIds: decoder.readArray<Int64>(() => decoder.readU64()),
      labels: decoder.readArray<String>(() => decoder.readString()),
      nested: decoder.readArray<List<Int64>>(
        () => decoder.readArray<Int64>(() => decoder.readU64()),
      ),
      maybeLabels: decoder.readArray<String?>(
        () => decoder.readOption<String>(() => decoder.readString()),
      ),
      identities: decoder.readArray<Identity>(() => decoder.readIdentity()),
      connectionIds: decoder.readArray<ConnectionId>(
        () => decoder.readConnectionId(),
      ),
      uuids: decoder.readArray<Uuid>(() => decoder.readUuid()),
      stamps: decoder.readArray<Int64>(() => decoder.readI64()),
      durations: decoder.readArray<Int64>(() => decoder.readI64()),
      floats: decoder.readArray<double>(() => decoder.readF64()),
      maybeNumbers: decoder.readOption<List<int>>(
        () => decoder.readArray<int>(() => decoder.readU32()),
      ),
      maybeIdentity: decoder.readOption<Identity>(() => decoder.readIdentity()),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'tagIds': tagIds.map((e) => e.toInt()).toList(),
      'labels': labels,
      'nested': nested.map((e) => e.map((e1) => e1.toInt()).toList()).toList(),
      'maybeLabels': maybeLabels,
      'identities': identities.map((e) => e.toJson()).toList(),
      'connectionIds': connectionIds.map((e) => e.toJson()).toList(),
      'uuids': uuids.map((e) => e.toJson()).toList(),
      'stamps': stamps.map((e) => e.toInt()).toList(),
      'durations': durations.map((e) => e.toInt()).toList(),
      'floats': floats,
      'maybeNumbers': maybeNumbers,
      'maybeIdentity': maybeIdentity?.toJson(),
    };
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is JsonShapes &&
            fieldEquals(id, other.id) &&
            fieldEquals(name, other.name) &&
            fieldEquals(tagIds, other.tagIds) &&
            fieldEquals(labels, other.labels) &&
            fieldEquals(nested, other.nested) &&
            fieldEquals(maybeLabels, other.maybeLabels) &&
            fieldEquals(identities, other.identities) &&
            fieldEquals(connectionIds, other.connectionIds) &&
            fieldEquals(uuids, other.uuids) &&
            fieldEquals(stamps, other.stamps) &&
            fieldEquals(durations, other.durations) &&
            fieldEquals(floats, other.floats) &&
            fieldEquals(maybeNumbers, other.maybeNumbers) &&
            fieldEquals(maybeIdentity, other.maybeIdentity);
  }

  @override
  int get hashCode {
    return Object.hashAll([
      fieldHash(id),
      fieldHash(name),
      fieldHash(tagIds),
      fieldHash(labels),
      fieldHash(nested),
      fieldHash(maybeLabels),
      fieldHash(identities),
      fieldHash(connectionIds),
      fieldHash(uuids),
      fieldHash(stamps),
      fieldHash(durations),
      fieldHash(floats),
      fieldHash(maybeNumbers),
      fieldHash(maybeIdentity),
    ]);
  }

  @override
  String toString() {
    return 'JsonShapes(id: $id, name: $name, tagIds: $tagIds, labels: $labels, nested: $nested, maybeLabels: $maybeLabels, identities: $identities, connectionIds: $connectionIds, uuids: $uuids, stamps: $stamps, durations: $durations, floats: $floats, maybeNumbers: $maybeNumbers, maybeIdentity: $maybeIdentity)';
  }

  JsonShapes copyWith({
    int? id,
    String? name,
    List<Int64>? tagIds,
    List<String>? labels,
    List<List<Int64>>? nested,
    List<String?>? maybeLabels,
    List<Identity>? identities,
    List<ConnectionId>? connectionIds,
    List<Uuid>? uuids,
    List<Int64>? stamps,
    List<Int64>? durations,
    List<double>? floats,
    List<int>? maybeNumbers,
    Identity? maybeIdentity,
  }) {
    return JsonShapes(
      id: id ?? this.id,
      name: name ?? this.name,
      tagIds: tagIds ?? this.tagIds,
      labels: labels ?? this.labels,
      nested: nested ?? this.nested,
      maybeLabels: maybeLabels ?? this.maybeLabels,
      identities: identities ?? this.identities,
      connectionIds: connectionIds ?? this.connectionIds,
      uuids: uuids ?? this.uuids,
      stamps: stamps ?? this.stamps,
      durations: durations ?? this.durations,
      floats: floats ?? this.floats,
      maybeNumbers: maybeNumbers ?? this.maybeNumbers,
      maybeIdentity: maybeIdentity ?? this.maybeIdentity,
    );
  }
}

class JsonShapesDecoder extends RowDecoder<JsonShapes> {
  @override
  JsonShapes decode(BsatnDecoder decoder) {
    return JsonShapes.decodeBsatn(decoder);
  }

  @override
  int? getPrimaryKey(JsonShapes row) {
    return row.id;
  }

  @override
  Map<String, dynamic>? toJson(JsonShapes row) {
    return row.toJson();
  }

  @override
  JsonShapes? fromJson(Map<String, dynamic> json) {
    return JsonShapes.fromJson(json);
  }

  @override
  bool get supportsJsonSerialization {
    return true;
  }
}
