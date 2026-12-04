import 'package:fixnum/fixnum.dart';
import 'package:test/test.dart';

import '../../generated/tagged_item.dart';

TaggedItem _item({List<Int64>? tagIds, List<String>? labels}) => TaggedItem(
  id: 1,
  name: 'a',
  tagIds: tagIds ?? [Int64(1), Int64(2)],
  labels: labels ?? ['x', 'y'],
);

void main() {
  test('rows with equal list contents in different list objects are equal', () {
    final a = _item();
    final b = _item();
    expect(identical(a.tagIds, b.tagIds), isFalse);
    expect(a == b, isTrue);
    expect(a.hashCode, b.hashCode);
  });

  test('rows whose 64-bit list values differ above 2^53 are not equal', () {
    final big = Int64.parseInt('9007199254740993');
    final a = _item(tagIds: [big]);
    final b = _item(tagIds: [big + 1]);
    expect(a == b, isFalse);
  });

  test('rows whose list lengths differ are not equal', () {
    expect(_item(labels: ['x']) == _item(labels: ['x', 'y']), isFalse);
  });
}
