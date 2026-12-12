import 'package:spacetimedb_sdk/src/codegen/models.dart';

class ProductJsonExpressions {
  final TypeSpace typeSpace;
  final List<TypeDef> typeDefs;
  final List<TableSchema> tables;

  ProductJsonExpressions({
    required this.typeSpace,
    required this.typeDefs,
    required this.tables,
  });

  String toJsonValue(String fieldName, AlgebraicType type) => switch (type) {
    IdentityType() => '$fieldName.toJson()',
    ConnectionIdType() => '$fieldName.toJson()',
    UuidType() => '$fieldName.toJson()',
    TimestampType() => '$fieldName.toInt()',
    TimeDurationType() => '$fieldName.toInt()',
    ScheduleAtType() => '$fieldName.toJson()',
    PrimitiveType(kind: PrimitiveKind.u64 || PrimitiveKind.i64) =>
      '$fieldName.toInt()',
    RefType() => '$fieldName.toJson()',
    ArrayType(element: final inner) when _converts(inner) => _arrayToJson(
      fieldName,
      inner,
      0,
    ),
    ArrayType() => fieldName,
    OptionType(element: final inner) => _optionToJsonValue(fieldName, inner),
    _ => fieldName,
  };

  String fromJsonValue(String jsonKey, AlgebraicType type) {
    final dartType = _dartTypeOf(type);

    return switch (type) {
      IdentityType() => "Identity.fromJson(json['$jsonKey'] ?? '')",
      ConnectionIdType() => "ConnectionId.fromJson(json['$jsonKey'] as String)",
      UuidType() => "Uuid.fromJson(json['$jsonKey'] as String)",
      TimestampType() => "Int64(json['$jsonKey'] ?? 0)",
      TimeDurationType() => "Int64(json['$jsonKey'] ?? 0)",
      ScheduleAtType() =>
        "ScheduleAt.fromJson(Map<String, dynamic>.from(json['$jsonKey'] ?? {}))",
      PrimitiveType(kind: PrimitiveKind.u64 || PrimitiveKind.i64) =>
        "Int64(json['$jsonKey'] ?? 0)",
      RefType() =>
        "$dartType.fromJson(Map<String, dynamic>.from(json['$jsonKey'] ?? {}))",
      ArrayType(element: final inner) => _arrayFromJson(
        "json['$jsonKey']",
        inner,
        0,
      ),
      OptionType(element: final inner) => _optionFromJsonValue(jsonKey, inner),
      PrimitiveType(kind: PrimitiveKind.string) => "json['$jsonKey'] ?? ''",
      PrimitiveType(kind: PrimitiveKind.bool_) => "json['$jsonKey'] ?? false",
      PrimitiveType(kind: PrimitiveKind.f32 || PrimitiveKind.f64) =>
        "(json['$jsonKey'] ?? 0.0).toDouble()",
      PrimitiveType() when type.isInt => "json['$jsonKey'] ?? 0",
      _ => "json['$jsonKey']",
    };
  }

  String toJsonElement(String expr, AlgebraicType type, int depth) =>
      switch (type) {
        IdentityType() ||
        ConnectionIdType() ||
        UuidType() ||
        ScheduleAtType() ||
        RefType() => '$expr.toJson()',
        TimestampType() ||
        TimeDurationType() ||
        PrimitiveType(
          kind: PrimitiveKind.u64 || PrimitiveKind.i64,
        ) => '$expr.toInt()',
        OptionType(element: final inner) when _converts(inner) =>
          '$expr == null ? null : ${toJsonElement(expr, inner, depth)}',
        ArrayType(element: final inner) when _converts(inner) => _arrayToJson(
          expr,
          inner,
          depth,
        ),
        _ => expr,
      };

  String fromJsonElement(String expr, AlgebraicType type, int depth) =>
      switch (type) {
        IdentityType() => 'Identity.fromJson($expr)',
        ConnectionIdType() => 'ConnectionId.fromJson($expr as String)',
        UuidType() => 'Uuid.fromJson($expr as String)',
        TimestampType() || TimeDurationType() => 'Int64($expr)',
        ScheduleAtType() =>
          'ScheduleAt.fromJson(Map<String, dynamic>.from($expr))',
        PrimitiveType(kind: PrimitiveKind.u64 || PrimitiveKind.i64) =>
          'Int64($expr)',
        RefType() =>
          '${_dartTypeOf(type)}.fromJson(Map<String, dynamic>.from($expr))',
        OptionType(element: final inner) =>
          '$expr == null ? null : ${fromJsonElement(expr, inner, depth)}',
        ArrayType(element: final inner) => _arrayFromJson(expr, inner, depth),
        PrimitiveType(kind: PrimitiveKind.f32 || PrimitiveKind.f64) =>
          '($expr as num).toDouble()',
        PrimitiveType(kind: PrimitiveKind.string) => '$expr as String',
        PrimitiveType(kind: PrimitiveKind.bool_) => '$expr as bool',
        PrimitiveType() when type.isInt => '$expr as int',
        ByteArrayType() => 'List<int>.from($expr as List)',
        _ => '$expr as ${_dartTypeOf(type)}',
      };

  String _optionToJsonValue(String fieldName, AlgebraicType inner) =>
      switch (inner) {
        IdentityType() => '$fieldName?.toJson()',
        ConnectionIdType() => '$fieldName?.toJson()',
        UuidType() => '$fieldName?.toJson()',
        TimestampType() => '$fieldName?.toInt()',
        PrimitiveType(kind: PrimitiveKind.u64 || PrimitiveKind.i64) =>
          '$fieldName?.toInt()',
        RefType() => '$fieldName?.toJson()',
        _ when _converts(inner) =>
          '$fieldName == null ? null : ${toJsonElement(fieldName, inner, 0)}',
        _ => fieldName,
      };

  String _arrayToJson(String expr, AlgebraicType inner, int depth) {
    final item = _itemName(depth);
    return '$expr.map(($item) => ${toJsonElement(item, inner, depth + 1)}).toList()';
  }

  String _optionFromJsonValue(String jsonKey, AlgebraicType inner) {
    final source = "json['$jsonKey']";
    final innerDartType = _dartTypeOf(inner);

    return switch (inner) {
      IdentityType() =>
        "json['$jsonKey'] == null ? null : Identity.fromJson(json['$jsonKey'])",
      ConnectionIdType() =>
        "json['$jsonKey'] == null ? null : ConnectionId.fromJson(json['$jsonKey'] as String)",
      UuidType() =>
        "json['$jsonKey'] == null ? null : Uuid.fromJson(json['$jsonKey'] as String)",
      TimestampType() =>
        "json['$jsonKey'] == null ? null : Int64(json['$jsonKey'])",
      PrimitiveType(kind: PrimitiveKind.u64 || PrimitiveKind.i64) =>
        "json['$jsonKey'] == null ? null : Int64(json['$jsonKey'])",
      RefType() =>
        "json['$jsonKey'] == null ? null : $innerDartType.fromJson(Map<String, dynamic>.from(json['$jsonKey']))",
      _ => '$source == null ? null : ${fromJsonElement(source, inner, 0)}',
    };
  }

  String _arrayFromJson(String source, AlgebraicType inner, int depth) {
    final item = _itemName(depth);
    final innerDartType = _dartTypeOf(inner);

    return switch (inner) {
      RefType() when depth == 0 =>
        "($source ?? []).cast<Map<String, dynamic>>().map<$innerDartType>(($item) => $innerDartType.fromJson($item)).toList()",
      PrimitiveType(kind: PrimitiveKind.u64 || PrimitiveKind.i64)
          when depth == 0 =>
        "($source ?? []).cast<int>().map<Int64>(($item) => Int64($item)).toList()",
      _ =>
        "(($source ?? <dynamic>[]) as List).map<$innerDartType>(($item) => ${fromJsonElement(item, inner, depth + 1)}).toList()",
    };
  }

  bool _converts(AlgebraicType type) => toJsonElement('x', type, 0) != 'x';

  String _itemName(int depth) => depth == 0 ? 'e' : 'e$depth';

  String _dartTypeOf(AlgebraicType type) => type.toDartTypeName(
    typeSpace: typeSpace,
    typeDefs: typeDefs,
    tables: tables,
  );
}
