bool fieldEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!fieldEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

int fieldHash(Object? value) =>
    value is List ? Object.hashAll(value.map(fieldHash)) : value.hashCode;
