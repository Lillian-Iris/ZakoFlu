import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../models/work.dart';
import '../screens/audio_player_screen.dart';
import '../screens/downloads_screen.dart';
import '../screens/search_result_screen.dart';
import '../screens/work_detail_screen.dart';

/// Central entry points for opening screens from reusable widgets.
///
/// Widgets should not import concrete screens directly; keeping route creation
/// here avoids widget -> screen cycles and leaves navigation policy in one
/// place.
class AppNavigator {
  AppNavigator._();

  static Future<void> openDownloads(BuildContext context) {
    return Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (context) => const DownloadsScreen()),
    );
  }

  static Future<void> openWorkDetail(
    BuildContext context, {
    required Work work,
    String? heroTag,
    ImageProvider<Object>? initialCoverImageProvider,
  }) {
    return Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => WorkDetailScreen(
          work: work,
          heroTag: heroTag,
          initialCoverImageProvider: initialCoverImageProvider,
        ),
      ),
    );
  }

  static Future<void> openSearchResult(
    BuildContext context, {
    required String keyword,
    String? searchTypeLabel,
    Map<String, dynamic>? searchParams,
  }) {
    return Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => SearchResultScreen(
          keyword: keyword,
          searchTypeLabel: searchTypeLabel,
          searchParams: searchParams,
        ),
      ),
    );
  }

  static Future<void> openAudioPlayer(BuildContext context) {
    return Navigator.of(context).push(
      PlayerPageRoute<void>(builder: (context) => const AudioPlayerScreen()),
    );
  }
}

/// Slide/scale transition used when opening the full audio player.
///
/// - Forward (enter): scale + fade from bottom-left, Hero flies from mini
///   player artwork.
/// - Back via swipe: Cupertino slide transition (natural iOS feel).
/// - Back via button: fade out (letting Hero fly back when available).
class PlayerPageRoute<T> extends PageRoute<T>
    with CupertinoRouteTransitionMixin<T> {
  PlayerPageRoute({required this.builder});

  final WidgetBuilder builder;

  @override
  Widget buildContent(BuildContext context) => builder(context);

  @override
  String? get title => null;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 400);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 400);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    // Fallback / non-iOS: simple scale + fade.
    const curve = Curves.easeOutCubic;
    final scale = Tween<double>(
      begin: 0.0,
      end: 1.0,
    ).chain(CurveTween(curve: curve)).evaluate(animation);
    final opacity = CurveTween(curve: Curves.easeIn).evaluate(animation);
    return Transform.scale(
      scale: scale,
      alignment: Alignment.bottomLeft,
      child: Opacity(opacity: opacity, child: child),
    );
  }
}
