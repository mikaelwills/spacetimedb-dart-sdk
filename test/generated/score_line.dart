// GENERATED CODE - DO NOT MODIFY BY HAND

import 'package:spacetimedb_sdk/codegen.dart';

class ScoreLine {
  ScoreLine({required this.team, required this.points});

  factory ScoreLine.fromJson(Map<String, dynamic> json) {
    return ScoreLine(team: json['team'] ?? '', points: json['points'] ?? 0);
  }

  final String team;

  final int points;

  void encodeBsatn(BsatnEncoder encoder) {
    encoder.writeString(team);
    encoder.writeU32(points);
  }

  static ScoreLine decodeBsatn(BsatnDecoder decoder) {
    return ScoreLine(team: decoder.readString(), points: decoder.readU32());
  }

  Map<String, dynamic> toJson() {
    return {'team': team, 'points': points};
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is ScoreLine &&
            fieldEquals(team, other.team) &&
            fieldEquals(points, other.points);
  }

  @override
  int get hashCode {
    return Object.hashAll([fieldHash(team), fieldHash(points)]);
  }

  @override
  String toString() {
    return 'ScoreLine(team: $team, points: $points)';
  }

  ScoreLine copyWith({String? team, int? points}) {
    return ScoreLine(team: team ?? this.team, points: points ?? this.points);
  }
}

class ScoreLineDecoder extends RowDecoder<ScoreLine> {
  @override
  ScoreLine decode(BsatnDecoder decoder) {
    return ScoreLine.decodeBsatn(decoder);
  }

  @override
  bool get hasPrimaryKey {
    return false;
  }

  @override
  dynamic getPrimaryKey(ScoreLine row) {
    return null;
  }

  @override
  Map<String, dynamic>? toJson(ScoreLine row) {
    return row.toJson();
  }

  @override
  ScoreLine? fromJson(Map<String, dynamic> json) {
    return ScoreLine.fromJson(json);
  }

  @override
  bool get supportsJsonSerialization {
    return true;
  }
}
