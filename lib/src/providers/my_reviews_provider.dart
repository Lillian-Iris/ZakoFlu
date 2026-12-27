import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:equatable/equatable.dart';

import '../models/work.dart';
import '../models/paged_list.dart';
import '../utils/error_classification.dart';
import '../utils/work_filter.dart';
import '../models/sort_options.dart';
import '../services/kikoeru_api_service.dart';
import '../services/log_service.dart';
import 'auth_provider.dart';
import 'settings_provider.dart';
import 'subtitle_library_provider.dart';
import '../utils/subtitle_filter.dart';
import '../utils/paged_collection.dart';
import '../services/persistent_enum_preference.dart';

/// 用户 Review/收藏状态的过滤枚举
enum MyReviewFilter {
  all(null, '全部'),
  marked('marked', '想听'),
  listening('listening', '在听'),
  listened('listened', '听过'),
  replay('replay', '重听'),
  postponed('postponed', '搁置');

  final String? value;
  final String label;
  const MyReviewFilter(this.value, this.label);
}

/// 布局类型枚举
enum MyReviewLayoutType {
  bigGrid, // 大网格（2列）
  smallGrid, // 小网格（3列）
  list, // 列表视图
}

class MyReviewsState extends Equatable {
  final PagedList<Work> page;
  final MyReviewFilter filter;
  final int pageSize;
  final MyReviewLayoutType layoutType;
  final SortOrder sortType;
  final SortDirection sortOrder;
  final int subtitleFilter; // 0: 全部, 1: 有字幕

  int get effectivePageSize =>
      SubtitleFilterMode.fromValue(subtitleFilter).isActive
      ? pageSize * 2
      : pageSize;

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

  const MyReviewsState({
    this.page = const PagedList<Work>(),
    this.filter = MyReviewFilter.all,
    this.pageSize = 20,
    this.layoutType = MyReviewLayoutType.bigGrid,
    this.sortType = SortOrder.updatedAt,
    this.sortOrder = SortDirection.desc,
    this.subtitleFilter = 0,
  });

  MyReviewsState copyWith({
    PagedList<Work>? page,
    MyReviewFilter? filter,
    int? pageSize,
    MyReviewLayoutType? layoutType,
    SortOrder? sortType,
    SortDirection? sortOrder,
    int? subtitleFilter,
  }) {
    return MyReviewsState(
      page: page ?? this.page,
      filter: filter ?? this.filter,
      pageSize: pageSize ?? this.pageSize,
      layoutType: layoutType ?? this.layoutType,
      sortType: sortType ?? this.sortType,
      sortOrder: sortOrder ?? this.sortOrder,
      subtitleFilter: subtitleFilter ?? this.subtitleFilter,
    );
  }

  @override
  List<Object?> get props => [
    page,
    filter,
    pageSize,
    layoutType,
    sortType,
    sortOrder,
    subtitleFilter,
  ];
}

class MyReviewsNotifier extends StateNotifier<MyReviewsState> {
  static const String layoutPreferenceKey = 'my_reviews_layout_type';
  static const String filterPreferenceKey = 'my_reviews_filter';

  final KikoeruApiService _apiService;
  final Ref _ref;
  final PagedRequestGate _requestGate = PagedRequestGate();
  final _layoutPreference = PersistentEnumPreference<MyReviewLayoutType>(
    key: layoutPreferenceKey,
    values: MyReviewLayoutType.values,
    fallback: MyReviewLayoutType.bigGrid,
  );
  final _filterPreference = PersistentEnumPreference<MyReviewFilter>(
    key: filterPreferenceKey,
    values: MyReviewFilter.values,
    fallback: MyReviewFilter.all,
  );
  late final Future<void> preferencesReady;

  MyReviewsNotifier(this._apiService, this._ref, {int initialPageSize = 20})
    : super(MyReviewsState(pageSize: initialPageSize)) {
    preferencesReady = _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    await Future.wait([_loadLayoutPreference(), _loadFilterPreference()]);
  }

  Future<void> _loadLayoutPreference() async {
    final layoutType = await _layoutPreference.load();
    if (!mounted || layoutType == null) return;

    state = state.copyWith(layoutType: layoutType);
  }

  Future<void> _loadFilterPreference() async {
    final filter = await _filterPreference.load();
    if (!mounted || filter == null) return;

    state = state.copyWith(filter: filter);
  }

  void updatePageSize(int newSize) {
    if (state.pageSize == newSize) return;
    state = state.copyWith(pageSize: newSize);
    load(targetPage: 1, supersede: true);
  }

  Future<void> load({
    bool refresh = false,
    int? targetPage,
    bool append = false,
    bool supersede = false,
  }) async {
    await preferencesReady;
    if (!mounted) return;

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
      final result = await _apiService.getMyReviews(
        page: page,
        pageSize: state.effectivePageSize,
        filter: state.filter.value,
        order: state.sortType.value,
        sort: state.sortOrder.value,
      );

      // 服务器返回结构未知，尝试多种字段名
      final List<dynamic> rawList =
          (result['works'] as List?) ?? // 与 searchWorks 保持一致
          (result['reviews'] as List?) ??
          (result['data'] as List?) ??
          [];

      // 每个条目可能直接是 Work 或包含 work 字段
      final works = rawList.map((item) {
        if (item is Map<String, dynamic>) {
          if (item.containsKey('work')) {
            final workJson = item['work'] as Map<String, dynamic>;
            return Work.fromJson(workJson);
          } else {
            // 直接当作 Work
            return Work.fromJson(item);
          }
        }
        throw Exception('Unexpected review item format');
      }).toList();

      if (!_requestGate.isCurrent(requestToken)) return;

      final rawWorks = mergePagedItems<Work, int>(
        existing: const [],
        incoming: works,
        idOf: (work) => work.id,
        replace: true,
      );

      // 获取分页信息
      final pagination = result['pagination'] as Map<String, dynamic>?;
      final totalCount = pagination?['totalCount'] ?? 0;

      // 计算是否有更多页
      final totalPages = totalCount > 0
          ? (totalCount / state.effectivePageSize).ceil()
          : 1;
      final hasMore = page < totalPages;

      state = state.copyWith(
        page: state.page.copyWith(
          items: _filterWorks(rawWorks),
          rawItems: rawWorks,
          totalCount: totalCount,
          hasMore: hasMore,
          isLoading: false,
          isRefreshing: false,
          isLoadingMore: false,
          currentPage: page,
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

  // 跳转到指定页
  Future<void> goToPage(int page) async {
    if (page < 1 || state.isLoading) return;
    await load(targetPage: page);
  }

  // 上一页
  Future<void> previousPage() async {
    if (state.currentPage > 1) {
      final prevPage = state.currentPage - 1;
      await load(targetPage: prevPage);
    }
  }

  // 下一页
  Future<void> nextPage() async {
    if (state.isLoading || !state.hasMore) return;
    await load(targetPage: state.currentPage + 1);
  }

  Future<void> loadMore() async {
    if (state.isLoading || !state.hasMore) return;
    await load(targetPage: state.currentPage + 1);
  }

  void changeFilter(MyReviewFilter filter) {
    if (state.filter == filter) return;
    state = state.copyWith(
      filter: filter,
      page: state.page.copyWith(
        currentPage: 1,
        totalCount: 0,
        error: null,
        errorKind: null,
        loadMoreError: null,
        loadMoreErrorKind: null,
      ),
    );
    unawaited(_filterPreference.save(filter));
    load(targetPage: 1, supersede: true);
  }

  bool get isSubtitleFilterActive =>
      SubtitleFilterMode.fromValue(state.subtitleFilter).isActive;

  void toggleSubtitleFilter() {
    final currentPage = state.currentPage;
    final oldFilterMode = SubtitleFilterMode.fromValue(state.subtitleFilter);
    final newFilterMode = oldFilterMode.next;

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
      subtitleFilter: newFilterMode.value,
      page: state.page.copyWith(
        currentPage: newPage,
        totalCount: 0,
        error: null,
        errorKind: null,
        loadMoreError: null,
        loadMoreErrorKind: null,
      ),
    );
    load(targetPage: newPage, supersede: true);
  }

  void changeSort(SortOrder sortType, SortDirection sortOrder) {
    if (state.sortType == sortType && state.sortOrder == sortOrder) return;
    state = state.copyWith(
      sortType: sortType,
      sortOrder: sortOrder,
      page: state.page.copyWith(
        currentPage: 1,
        totalCount: 0,
        error: null,
        errorKind: null,
        loadMoreError: null,
        loadMoreErrorKind: null,
      ),
    );
    load(targetPage: 1, supersede: true);
  }

  // 切换布局类型
  void toggleLayoutType() {
    final nextLayout = switch (state.layoutType) {
      MyReviewLayoutType.bigGrid => MyReviewLayoutType.smallGrid,
      MyReviewLayoutType.smallGrid => MyReviewLayoutType.list,
      MyReviewLayoutType.list => MyReviewLayoutType.bigGrid,
    };
    state = state.copyWith(layoutType: nextLayout);
    unawaited(_layoutPreference.save(nextLayout));
  }

  Future<void> refresh() =>
      load(targetPage: state.currentPage, supersede: true);

  void reapplyFilters() {
    state = state.copyWith(
      page: state.page.copyWith(items: _filterWorks(state.rawWorks)),
    );
  }

  List<Work> _filterWorks(List<Work> works) {
    final blockedItems = _ref.read(blockedItemsProvider);
    return filterWorksForDisplay(
      works: works,
      localSubtitleIds: _ref.read(subtitleLibraryProvider),
      subtitleFilter: state.subtitleFilter,
      blockedTags: blockedItems.tags,
      blockedCvs: blockedItems.cvs,
      blockedCircles: blockedItems.circles,
    );
  }
}

final myReviewsProvider =
    StateNotifierProvider<MyReviewsNotifier, MyReviewsState>((ref) {
      final apiService = ref.watch(kikoeruApiServiceProvider);
      final pageSize = ref.read(pageSizeProvider);
      final notifier = MyReviewsNotifier(
        apiService,
        ref,
        initialPageSize: pageSize,
      );

      ref.listen(pageSizeProvider, (previous, next) {
        if (previous != next) {
          notifier.updatePageSize(next);
        }
      });

      // 监听用户切换，自动刷新我的评价/收藏列表
      ref.listen(currentUserProvider, (previous, next) {
        final prevUser = previous;
        final nextUser = next;
        if (prevUser?.name != nextUser?.name ||
            prevUser?.host != nextUser?.host) {
          logOutput('[MyReviewsProvider] User changed, refreshing my reviews');
          notifier.refresh();
        }
      });

      ref.listen(subtitleLibraryProvider, (previous, next) {
        if (previous != next && notifier.isSubtitleFilterActive) {
          notifier.reapplyFilters();
        }
      });

      ref.listen(blockedItemsProvider, (previous, next) {
        if (previous != next) {
          notifier.reapplyFilters();
        }
      });

      return notifier;
    });
