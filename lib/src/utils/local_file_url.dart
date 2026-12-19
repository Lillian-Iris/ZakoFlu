class LocalFileUrl {
  LocalFileUrl._();

  static const String schemePrefix = 'file://';

  static bool isLocalFileUrl(String? value) {
    return value != null && value.startsWith(schemePrefix);
  }

  static String fromPath(String path) {
    return '$schemePrefix$path';
  }

  static String? pathFromUrl(String? url) {
    if (!isLocalFileUrl(url)) return null;

    final rawPath = url!.substring(schemePrefix.length);
    return _tryDecode(rawPath);
  }

  static String? pathFromUrlOrPath(String? value) {
    if (value == null || value.isEmpty) return null;
    return pathFromUrl(value) ?? value;
  }

  static String _tryDecode(String path) {
    try {
      return Uri.decodeFull(path);
    } catch (_) {
      return path;
    }
  }
}
