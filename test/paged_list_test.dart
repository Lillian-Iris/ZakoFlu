import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/paged_list.dart';
import 'package:kikoeru_flutter/src/utils/error_classification.dart';

void main() {
  test('copyWith preserves error details unless explicitly replaced', () {
    const page = PagedList<int>(
      items: [1],
      rawItems: [1, 2],
      error: 'raw detail',
      errorKind: UserErrorKind.network,
      loadMoreError: 'more detail',
      loadMoreErrorKind: UserErrorKind.timeout,
    );

    final updated = page.copyWith(isLoading: true);

    expect(updated.error, 'raw detail');
    expect(updated.errorKind, UserErrorKind.network);
    expect(updated.loadMoreError, 'more detail');
    expect(updated.loadMoreErrorKind, UserErrorKind.timeout);
    expect(updated.items, [1]);
  });

  test('copyWith can clear error and errorKind independently', () {
    const page = PagedList<int>(
      error: 'raw detail',
      errorKind: UserErrorKind.server,
      loadMoreError: 'more detail',
      loadMoreErrorKind: UserErrorKind.unknown,
    );

    final cleared = page.copyWith(error: null, errorKind: null);

    expect(cleared.error, isNull);
    expect(cleared.errorKind, isNull);
    expect(cleared.loadMoreError, 'more detail');
    expect(cleared.loadMoreErrorKind, UserErrorKind.unknown);
  });

  test('equality includes pagination and error state', () {
    const a = PagedList<int>(items: [1], currentPage: 2);
    const b = PagedList<int>(items: [1], currentPage: 2);
    const c = PagedList<int>(items: [1], currentPage: 3);

    expect(a, b);
    expect(a, isNot(c));
  });
}
