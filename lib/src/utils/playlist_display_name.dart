import '../../l10n/app_localizations.dart';
import '../models/playlist.dart';

/// Localized display names for system playlists.
extension PlaylistDisplayName on Playlist {
  String localizedDisplayName(S l10n) {
    switch (name) {
      case '__SYS_PLAYLIST_MARKED':
        return l10n.systemPlaylistMarked;
      case '__SYS_PLAYLIST_LIKED':
        return l10n.systemPlaylistLiked;
      default:
        return name;
    }
  }
}
