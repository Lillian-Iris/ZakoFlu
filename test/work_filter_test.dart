import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/work.dart';
import 'package:kikoeru_flutter/src/utils/work_filter.dart';

const _blockedTag = Work(
  id: 1,
  title: 'blocked tag',
  tags: [Tag(id: 7, name: 'blocked')],
  hasSubtitle: true,
);

const _blockedCv = Work(
  id: 2,
  title: 'blocked cv',
  vas: [Va(id: 'v1', name: 'blocked cv')],
  hasSubtitle: true,
);

const _blockedCircle = Work(
  id: 3,
  title: 'blocked circle',
  name: 'blocked circle',
  hasSubtitle: true,
);

const _visible = Work(id: 4, title: 'visible', hasSubtitle: true);
const _noSubtitle = Work(id: 5, title: 'no subtitle', hasSubtitle: false);

void main() {
  const works = [
    _blockedTag,
    _blockedCv,
    _blockedCircle,
    _visible,
    _noSubtitle,
  ];

  test('applies subtitle filtering and blocked tags, CVs and circles', () {
    final result = filterWorksForDisplay(
      works: works,
      localSubtitleIds: const {},
      subtitleFilter: 1,
      blockedTags: const ['blocked'],
      blockedCvs: const ['blocked cv'],
      blockedCircles: const ['blocked circle'],
    );

    expect(result.map((work) => work.id), [4]);
  });

  test('keeps everything when no filter or blocked item is active', () {
    final result = filterWorksForDisplay(
      works: works,
      localSubtitleIds: const {},
      subtitleFilter: 0,
      blockedTags: const [],
      blockedCvs: const [],
      blockedCircles: const [],
    );

    expect(result.map((work) => work.id), [1, 2, 3, 4, 5]);
  });

  test('accepts any iterable for blocked entries', () {
    final result = filterWorksForDisplay(
      works: works,
      localSubtitleIds: const {},
      subtitleFilter: 0,
      blockedTags: const [],
      blockedCvs: const [],
      blockedCircles: {'blocked circle'},
    );

    expect(result.map((work) => work.id), [1, 2, 4, 5]);
  });
}
