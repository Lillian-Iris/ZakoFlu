import 'package:equatable/equatable.dart';

import '../utils/error_classification.dart';

/// Shared pagination state for list-like providers.
///
/// [error] and [loadMoreError] keep the raw detail for logs/tests, while the
/// matching `*Kind` fields drive localized UI messages.
class PagedList<T> extends Equatable {
  static const _noValue = Object();

  final List<T> items;
  final List<T> rawItems;
  final bool isLoading;
  final bool isRefreshing;
  final bool isLoadingMore;
  final String? error;
  final UserErrorKind? errorKind;
  final String? loadMoreError;
  final UserErrorKind? loadMoreErrorKind;
  final int currentPage;
  final int totalCount;
  final bool hasMore;
  final bool isLastPage;

  const PagedList({
    this.items = const [],
    this.rawItems = const [],
    this.isLoading = false,
    this.isRefreshing = false,
    this.isLoadingMore = false,
    this.error,
    this.errorKind,
    this.loadMoreError,
    this.loadMoreErrorKind,
    this.currentPage = 1,
    this.totalCount = 0,
    this.hasMore = true,
    this.isLastPage = false,
  });

  PagedList<T> copyWith({
    List<T>? items,
    List<T>? rawItems,
    bool? isLoading,
    bool? isRefreshing,
    bool? isLoadingMore,
    Object? error = _noValue,
    Object? errorKind = _noValue,
    Object? loadMoreError = _noValue,
    Object? loadMoreErrorKind = _noValue,
    int? currentPage,
    int? totalCount,
    bool? hasMore,
    bool? isLastPage,
  }) {
    return PagedList<T>(
      items: items ?? this.items,
      rawItems: rawItems ?? this.rawItems,
      isLoading: isLoading ?? this.isLoading,
      isRefreshing: isRefreshing ?? this.isRefreshing,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      error: error == _noValue ? this.error : error as String?,
      errorKind: errorKind == _noValue
          ? this.errorKind
          : errorKind as UserErrorKind?,
      loadMoreError: loadMoreError == _noValue
          ? this.loadMoreError
          : loadMoreError as String?,
      loadMoreErrorKind: loadMoreErrorKind == _noValue
          ? this.loadMoreErrorKind
          : loadMoreErrorKind as UserErrorKind?,
      currentPage: currentPage ?? this.currentPage,
      totalCount: totalCount ?? this.totalCount,
      hasMore: hasMore ?? this.hasMore,
      isLastPage: isLastPage ?? this.isLastPage,
    );
  }

  @override
  List<Object?> get props => [
    items,
    rawItems,
    isLoading,
    isRefreshing,
    isLoadingMore,
    error,
    errorKind,
    loadMoreError,
    loadMoreErrorKind,
    currentPage,
    totalCount,
    hasMore,
    isLastPage,
  ];
}
