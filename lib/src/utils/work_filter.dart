import '../models/work.dart';
import 'subtitle_filter.dart';

/// Applies subtitle-library filtering and the user's blocked tags/CVs/circles
/// to a work list. Shared by the home, search and my-reviews providers.
List<Work> filterWorksForDisplay({
  required List<Work> works,
  required Set<int> localSubtitleIds,
  required int subtitleFilter,
  required Iterable<String> blockedTags,
  required Iterable<String> blockedCvs,
  required Iterable<String> blockedCircles,
}) {
  final tagSet = blockedTags.toSet();
  final vaSet = blockedCvs.toSet();
  final circleSet = blockedCircles.toSet();
  final subtitleFiltered = filterWorksBySubtitleMode(
    works,
    localSubtitleIds,
    subtitleFilter,
  );

  return subtitleFiltered.where((work) {
    if (work.tags != null) {
      for (final tag in work.tags!) {
        if (tagSet.contains(tag.name)) return false;
      }
    }
    if (work.vas != null) {
      for (final va in work.vas!) {
        if (vaSet.contains(va.name)) return false;
      }
    }
    if (work.name != null && circleSet.contains(work.name)) {
      return false;
    }
    return true;
  }).toList();
}
