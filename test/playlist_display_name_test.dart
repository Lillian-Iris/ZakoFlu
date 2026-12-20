import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/l10n/app_localizations.dart';
import 'package:kikoeru_flutter/src/models/playlist.dart';
import 'package:kikoeru_flutter/src/utils/playlist_display_name.dart';

void main() {
  test('system playlist names follow the app locale', () {
    const marked = Playlist(
      id: 'marked',
      userName: 'user',
      privacy: 0,
      name: '__SYS_PLAYLIST_MARKED',
    );
    const liked = Playlist(
      id: 'liked',
      userName: 'user',
      privacy: 0,
      name: '__SYS_PLAYLIST_LIKED',
    );
    const regular = Playlist(
      id: 'regular',
      userName: 'user',
      privacy: 0,
      name: 'Favorites',
    );

    expect(marked.localizedDisplayName(lookupS(const Locale('zh'))), '我标记的');
    expect(liked.localizedDisplayName(lookupS(const Locale('zh'))), '我喜欢的');
    expect(
      marked.localizedDisplayName(lookupS(const Locale('en'))),
      'My Marked',
    );
    expect(liked.localizedDisplayName(lookupS(const Locale('ja'))), 'お気に入り');
    expect(
      regular.localizedDisplayName(lookupS(const Locale('ja'))),
      'Favorites',
    );
  });
}
