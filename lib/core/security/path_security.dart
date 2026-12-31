import 'package:path/path.dart' as p;

import '../constants.dart';

/// Security utilities for preventing Zip Slip, path traversal, and
/// decompression bomb attacks when reading local comic archives.
class PathSecurity {
  PathSecurity._();

  /// Returns true if an archive entry path is safe (relative, no traversal,
  /// no null bytes, no drive letters, no leading slashes).
  static bool isSafeArchiveEntryPath(String rawPath) {
    if (rawPath.isEmpty || rawPath.contains('\u0000')) return false;
    final normalized = rawPath.replaceAll('\\', '/');
    if (normalized.startsWith('/')) return false;
    // Block Windows drive letters (e.g. C:/foo)
    if (normalized.length >= 2 && normalized[1] == ':') return false;
    final segments = normalized.split('/');
    for (final seg in segments) {
      if (seg == '..') return false;
    }
    final canonical = p.posix.normalize(normalized);
    if (canonical.startsWith('/') ||
        canonical == '..' ||
        canonical.startsWith('../')) {
      return false;
    }
    return true;
  }

  /// Resolves [childPath] strictly inside [rootDir]. Throws [SecurityException]
  /// if the resolved path escapes [rootDir].
  static String safeJoinInside(String rootDir, String childPath) {
    if (childPath.contains('\u0000')) {
      throw const FormatException('Null byte detected in path.');
    }
    final root = p.canonicalize(rootDir);
    final candidate = p.canonicalize(p.join(root, childPath));
    if (candidate == root) return candidate;
    final prefix = root.endsWith(p.separator) ? root : '$root${p.separator}';
    if (!candidate.startsWith(prefix)) {
      throw SecurityException('Path escapes allowed directory: $childPath');
    }
    return candidate;
  }

  /// Checks whether an archive entry is a supported comic image file.
  static bool isSupportedImageEntry(String entryName) {
    if (!isSafeArchiveEntryPath(entryName)) return false;
    final base = p.posix.basename(entryName.replaceAll('\\', '/'));
    if (base.isEmpty || base.startsWith('.') || base.startsWith('__MACOSX')) {
      return false;
    }
    if (entryName.replaceAll('\\', '/').contains('__MACOSX/')) {
      return false;
    }
    final ext = p.posix.extension(base).toLowerCase();
    return AppConstants.imageExtensions.contains(ext);
  }

  /// Sanitizes a user-supplied filename stem for sidecar/cache files.
  static String sanitizeFileStem(String name) {
    final cleaned = name
        .replaceAll(RegExp(r'[^\w\u0600-\u06FF\-. ]+'), '_')
        .trim();
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
      return 'comic';
    }
    return cleaned.length > 80 ? cleaned.substring(0, 80) : cleaned;
  }

  /// Masks an API key so it is never accidentally printed in UI or logs.
  static String maskSecret(String secret) {
    final trimmed = secret.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.length <= 8) return '••••••••';
    return '${trimmed.substring(0, 4)}••••••••${trimmed.substring(trimmed.length - 4)}';
  }
}

class SecurityException implements Exception {
  const SecurityException(this.message);
  final String message;

  @override
  String toString() => 'SecurityException: $message';
}
