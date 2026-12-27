import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:equatable/equatable.dart';

import '../models/work.dart';
import '../models/paged_list.dart';
import '../utils/error_classification.dart';
import '../utils/work_filter.dart';
import '../services/kikoeru_api_service.dart';
import '../providers/works_provider.dart';
import '../models/sort_options.dart';
import 'auth_provider.dart';
import 'settings_provider.dart';
import 'subtitle_library_provider.dart';
import '../utils/subtitle_filter.dart';
import '../utils/paged_collection.dart';
import '../services/persistent_enum_preference.dart';

// Layout types for search results
enum SearchLayoutType { list, smallGrid, bigGrid }

// Extension to convert SearchLayoutType to LayoutType
extension SearchLayoutTypeExtension on SearchLayoutType {
  LayoutType toWorksLayoutType() {
    switch (this) {
      case SearchLayoutType.list:
        return LayoutType.list;
      case SearchLayoutType.smallGrid:
        return LayoutType.smallGrid;
      case SearchLayoutType.bigGrid:
        return LayoutType.bigGrid;
    }
  }
}

// Search result state
class SearchResultState extends Equatable {
  final PagedList<Work> page;
  final SearchLayoutType layoutType;
  final SortOrder sortOption;
  final SortDirection sortDirection;
  final int subtitleFilter;
  final int basePageSize;
  final String keyword;
  final Map<String, dynamic>? searchParams;

  // 实际使用的分页大小（字幕筛选时翻倍）
  int get pageSize => SubtitleFilterMode.fromValue(subtitleFilter).isActive
      ? basePageSize * 2
      : basePageSize;

  List<Work> get works => page.items;
  List<Work> get rawWorks => page.rawItems;
  bool get isLoading => page.isLoading;
  bool get isRefreshing => page.isRefreshing;
  bool get isLoadingMore => page.isLoadingMore;
  String? get error => page.error;
  UserErrorKind? get errorKind => page.errorKind;
  String? get loadMoreError => page.loadMoreError;
  UserErrorKind? get loadMoreErrorKind => page.loadMoreErrorKind;
  int get currentPage => page.currentPage;
  int get totalCount => page.totalCount;
  bool get hasMore => page.hasMore;

  const SearchResultState({
    this.page = const PagedList<Work>(),
    this.layoutType = SearchLayoutType.bigGrid,
    this.sortOption = SortOrder.release,
    this.sortDirection = SortDirection.desc,
    this.subtitleFilter = 0,
    this.basePageSize = 40,
    this.keyword = '',
    this.searchParams,
  });

  SearchResultState copyWith({
    PagedList<Work>? page,
    SearchLayoutType? layoutType,
    SortOrder? sortOption,
    SortDirection? sortDirection,
    int? subtitleFilter,
    int? basePageSize,
    String? keyword,
    Map<String, dynamic>? searchParams,
  }) {
    return SearchResultState(
      page: page ?? this.page,
      layoutType: layoutType ?? this.layoutType,
      sortOption: sortOption ?? this.sortOption,
      sortDirection: sortDirection ?? this.sortDirection,
      subtitleFilter: subtitleFilter ?? this.subtitleFilter,
      basePageSize: basePageSize ?? this.basePageSize,
      keyword: keyword ?? this.keyword,
      searchParams: searchParams ?? this.searchParams,
    );
  }

  @override
  List<Object?> get props => [
    page,
    layoutType,
    sortOption,
    sortDirection,
    subtitleFilter,
    basePageSize,
    keyword,
    searchParams,
  ];
}

// Search result notifier
class SearchResultNotifier extends StateNotifier<SearchResultState> {
  static const String layoutPreferenceKey = 'search_result_layout_type';

  final KikoeruApiService _apiService;
  final Ref _ref;
  final PagedRequestGate _requestGate = PagedRequestGate();
  final _layoutPreference = PersistentEnumPreference<SearchLayoutType>(
    key: layoutPreferenceKey,
    values: SearchLayoutType.values,
    fallback: SearchLayoutType.bigGrid,
  );

  SearchResultNotifier(this._apiService, this._ref, {int initialPageSize = 20})
    : super(SearchResultState(basePageSize: initialPageSize)) {
    _loadLayoutPreference();
  }

  Future<void> _loadLayoutPreference() async {
    final layoutType = await _layoutPreference.load();
    if (!mounted || layoutType == null || layoutType == state.layoutType) {
      return;
    }
    state = state.copyWith(layoutType: layoutType);
  }

  Future<void> initializeSearch({
    required String keyword,
    Map<String, dynamic>? searchParams,
  }) async {
    state = state.copyWith(
      keyword: keyword,
      searchParams: searchParams,
      page: state.page.copyWith(
        currentPage: 1,
        items: const [],
        rawItems: const [],
        error: null,
        errorKind: null,
        loadMoreError: null,
        loadMoreErrorKind: null,
      ),
    );
    await loadResults(targetPage: 1, supersede: true);
  }

  void updatePageSize(int newSize) {
    if (state.basePageSize == newSize) return;
    state = state.copyWith(basePageSize: newSize);
    // 如果当前有搜索内容，刷新列表
    if (state.keyword.isNotEmpty || state.searchParams != null) {
      refresh();
    }
  }

  Future<void> loadResults({
    int? targetPage,
    bool append = false,
    bool supersede = false,
  }) async {
    final requestToken = _requestGate.begin(supersede: supersede);
    if (requestToken == null) return;

    final page = targetPage ?? state.currentPage;
    state = state.copyWith(
      page: state.page.copyWith(
        isLoading: true,
        isRefreshing: !append,
        isLoadingMore: append,
        error: null,
        errorKind: null,
        loadMoreError: null,
        loadMoreErrorKind: null,
      ),
    );

    try {
      Map<String, dynamic> result;
      const serverSubtitleParam = 0;

      if (state.searchParams?.containsKey('vaId') == true) {
        result = await _apiService.getWorksByVa(
          vaId: state.searchParams!['vaId'],
          page: page,
          pageSize: state.pageSize,
          order: state.sortOption.value,
          sort: state.sortDirection.value,
          subtitle: serverSubtitleParam,
        );
      } else if (state.searchParams?.containsKey('tagId') == true) {
        result = await _apiService.getWorksByTag(
          tagId: state.searchParams!['tagId'],
          page: page,
          pageSize: state.pageSize,
          order: state.sortOption.value,
          sort: state.sortDirection.value,
          subtitle: serverSubtitleParam,
        );
      } else {
        result = await _apiService.searchWorks(
          keyword: state.keyword,
          page: page,
          pageSize: state.pageSize,
          order: state.sortOption.value,
          sort: state.sortDirection.value,
          subtitle: serverSubtitleParam,
        );
      }

      if (!_requestGate.isCurrent(requestToken)) return;

      final pageWorks = (result['works'] as List)
          .map((json) => Work.fromJson(json))
          .toList();
      final rawWorks = mergePagedItems<Work, int>(
        existing: const [],
        incoming: pageWorks,
        idOf: (work) => work.id,
        replace: true,
      );
      final blockedItems = _ref.read(blockedItemsProvider);
      final filteredWorks = _filterWorks(rawWorks, blockedItems);
      final pagination = result['pagination'] as Map<String, dynamic>?;
      final totalCount = pagination?['totalCount'] ?? pageWorks.length;
      final totalPages = totalCount > 0
          ? (totalCount / state.pageSize).ceil()
          : 1;

      state = state.copyWith(
        page: state.page.copyWith(
          items: filteredWorks,
          rawItems: rawWorks,
          currentPage: page,
          totalCount: totalCount,
          hasMore: page < totalPages,
          isLoading: false,
          isRefreshing: false,
          isLoadingMore: false,
          error: null,
          errorKind: null,
          loadMoreError: null,
          loadMoreErrorKind: null,
        ),
      );
    } catch (e) {
      if (!_requestGate.isCurrent(requestToken)) return;
      final kind = classifyUserError(e);
      final message = e.toString();
      state = state.copyWith(
        page: state.page.copyWith(
          isLoading: false,
          isRefreshing: false,
          isLoadingMore: false,
          error: append ? null : message,
          errorKind: append ? null : kind,
          loadMoreError: append ? message : null,
          loadMoreErrorKind: append ? kind : null,
        ),
      );
    } finally {
      _requestGate.complete(requestToken);
    }
  }

  void reapplyFilters() {
    final blockedItems = _ref.read(blockedItemsProvider);
    final filteredWorks = _filterWorks(state.rawWorks, blockedItems);
    state = state.copyWith(page: state.page.copyWith(items: filteredWorks));
  }

  List<Work> _filterWorks(List<Work> works, BlockedItemsState blockedItems) {
    return filterWorksForDisplay(
      works: works,
      localSubtitleIds: _ref.read(subtitleLibraryProvider),
      subtitleFilter: state.subtitleFilter,
      blockedTags: blockedItems.tags,
      blockedCvs: blockedItems.cvs,
      blockedCircles: blockedItems.circles,
    );
  }

  Future<void> goToPage(int page) async {
    await loadResults(targetPage: page);
  }

  Future<void> refresh() async {
    await loadResults(targetPage: state.currentPage, supersede: true);
  }

  Future<void> loadMore() async {
    if (state.isLoading || !state.hasMore) return;
    await loadResults(targetPage: state.currentPage + 1);
  }

  void toggleLayoutType() {
    final nextLayout = switch (state.layoutType) {
      SearchLayoutType.bigGrid => SearchLayoutType.smallGrid,
      SearchLayoutType.smallGrid => SearchLayoutType.list,
      SearchLayoutType.list => SearchLayoutType.bigGrid,
    };
    state = state.copyWith(layoutType: nextLayout);
    unawaited(_layoutPreference.save(nextLayout));
  }

  bool get isSubtitleFilterActive =>
      SubtitleFilterMode.fromValue(state.subtitleFilter).isActive;

  void toggleSubtitleFilter() {
    final currentPage = state.currentPage;
    final oldFilterMode = SubtitleFilterMode.fromValue(state.subtitleFilter);
    final newFilterMode = oldFilterMode.next;
    final newFilter = newFilterMode.value;

    int newPage;
    if (oldFilterMode == SubtitleFilterMode.all && newFilterMode.isActive) {
      // 每页条数翻倍：旧的第 p 页从第 (p-1)*N 条开始，落在新的第 ceil(p/2) 页
      newPage = (currentPage + 1) ~/ 2;
    } else if (oldFilterMode.isActive &&
        newFilterMode == SubtitleFilterMode.all) {
      newPage = (currentPage * 2) - 1;
    } else {
      newPage = currentPage;
    }
    newPage = newPage.clamp(1, 9999);

    state = state.copyWith(
      subtitleFilter: newFilter,
      page: state.page.copyWith(
        currentPage: newPage,
        items: const [],
        rawItems: const [],
        error: null,
        errorKind: null,
        loadMoreError: null,
        loadMoreErrorKind: null,
      ),
    );
    loadResults(targetPage: newPage, supersede: true);
  }

  void updateSort(SortOrder option, SortDirection direction) {
    state = state.copyWith(
      sortOption: option,
      sortDirection: direction,
      page: state.page.copyWith(
        currentPage: 1,
        items: const [],
        rawItems: const [],
        error: null,
        errorKind: null,
        loadMoreError: null,
        loadMoreErrorKind: null,
      ),
    );
    refresh();
  }
}

// Provider
final searchResultProvider =
    StateNotifierProvider<SearchResultNotifier, SearchResultState>((ref) {
      final apiService = ref.watch(kikoeruApiServiceProvider);
      final pageSize = ref.read(pageSizeProvider);
      final notifier = SearchResultNotifier(
        apiService,
        ref,
        initialPageSize: pageSize,
      );

      ref.listen(pageSizeProvider, (previous, next) {
        if (previous != next) {
          notifier.updatePageSize(next);
        }
      });

      // 监听屏蔽列表变化，重新过滤
      ref.listen(blockedItemsProvider, (previous, next) {
        if (previous != next) {
          notifier.reapplyFilters();
        }
      });

      // 监听本地字幕库变化，当字幕筛选开启时重新过滤
      ref.listen(subtitleLibraryProvider, (previous, next) {
        if (previous != next && notifier.isSubtitleFilterActive) {
          notifier.reapplyFilters();
        }
      });

      return notifier;
    });
