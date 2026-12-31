import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core/constants.dart';
import '../core/platform_bridge.dart';
import '../core/security/path_security.dart';
import '../models/comic_models.dart';

/// Persists non-destructive `.comicsub.json` sidecar files, the local comic
/// library list (including last-page progress), and non-secret app settings.
class SidecarRepository {
  SidecarRepository({PlatformBridge? bridge})
      : _bridge = bridge ?? PlatformBridge();

  final PlatformBridge _bridge;

  /// Generates a stable SHA-256 comic ID from its original path.
  static String computeComicId(String sourcePath) {
    final normalized = p.normalize(sourcePath.trim());
    return sha256.convert(utf8.encode(normalized)).toString().substring(0, 16);
  }

  /// Resolves the sidecar path: prefers directly next to the comic archive/folder
  /// and falls back to the app data directory if the source folder is read-only.
  Future<File> _resolveSidecarFile(
    String sourcePath,
    ComicFormat format, {
    required bool forWrite,
  }) async {
    final preferredPath = format == ComicFormat.folder
        ? p.join(sourcePath, AppConstants.sidecarExtension)
        : '$sourcePath${AppConstants.sidecarExtension}';
    final preferredFile = File(preferredPath);

    if (!forWrite && await preferredFile.exists()) {
      return preferredFile;
    }

    if (forWrite) {
      try {
        final parent = preferredFile.parent;
        if (await parent.exists()) {
          final test = File('${preferredFile.path}.tmp');
          await test.writeAsString('', flush: true);
          await test.delete();
          return preferredFile;
        }
      } catch (_) {
        // Scoped storage / read-only SAF location -> fallback cleanly.
      }
    }

    final appDir = await _bridge.getAppDataDir();
    final sidecarsDir = Directory(p.join(appDir, 'sidecars'));
    if (!await sidecarsDir.exists()) {
      await sidecarsDir.create(recursive: true);
    }
    final comicId = computeComicId(sourcePath);
    final stem = PathSecurity.sanitizeFileStem(p.basenameWithoutExtension(sourcePath));
    return File(p.join(sidecarsDir.path, '${stem}_$comicId${AppConstants.sidecarExtension}'));
  }

  Future<ComicSidecar> loadOrCreateSidecar({
    required String sourcePath,
    required ComicFormat format,
    required ReadingMode defaultReadingMode,
  }) async {
    final file = await _resolveSidecarFile(sourcePath, format, forWrite: false);
    if (await file.exists()) {
      try {
        final raw = await file.readAsString();
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          return ComicSidecar.fromJson(decoded);
        }
      } catch (_) {
        // Corrupted sidecar falls back to a fresh one without deleting source.
      }
    }

    final title = format == ComicFormat.folder
        ? p.basename(sourcePath)
        : p.basenameWithoutExtension(sourcePath);
    return ComicSidecar(
      comicId: computeComicId(sourcePath),
      title: title.isEmpty ? 'کمیک' : title,
      sourcePath: sourcePath,
      format: format,
      readingMode: defaultReadingMode,
      updatedAtIso: DateTime.now().toUtc().toIso8601String(),
    );
  }

  Future<String> saveSidecar(ComicSidecar sidecar) async {
    final file = await _resolveSidecarFile(
      sidecar.sourcePath,
      sidecar.format,
      forWrite: true,
    );
    final updated = sidecar.copyWith(
      updatedAtIso: DateTime.now().toUtc().toIso8601String(),
    );
    final encoded = const JsonEncoder.withIndent('  ').convert(updated.toJson());
    // Atomic write to avoid half-written JSON files on unexpected exit.
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(encoded, flush: true);
    if (await file.exists()) {
      await file.delete();
    }
    await tmp.rename(file.path);
    return file.path;
  }

  Future<List<ComicLibraryItem>> loadLibrary() async {
    final appDir = await _bridge.getAppDataDir();
    final file = File(p.join(appDir, 'library.json'));
    if (!await file.exists()) return [];
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is List<dynamic>) {
        return raw
            .whereType<Map<String, dynamic>>()
            .map(ComicLibraryItem.fromJson)
            .toList();
      }
    } catch (_) {
      return [];
    }
    return [];
  }

  Future<void> saveLibrary(List<ComicLibraryItem> items) async {
    final appDir = await _bridge.getAppDataDir();
    final file = File(p.join(appDir, 'library.json'));
    final encoded = const JsonEncoder.withIndent('  ')
        .convert(items.map((e) => e.toJson()).toList());
    await file.writeAsString(encoded, flush: true);
  }

  Future<AppSettings> loadSettings() async {
    final appDir = await _bridge.getAppDataDir();
    final file = File(p.join(appDir, 'settings.json'));
    if (!await file.exists()) return const AppSettings();
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is Map<String, dynamic>) {
        return AppSettings.fromJson(raw);
      }
    } catch (_) {
      return const AppSettings();
    }
    return const AppSettings();
  }

  Future<void> saveSettings(AppSettings settings) async {
    final appDir = await _bridge.getAppDataDir();
    final file = File(p.join(appDir, 'settings.json'));
    final encoded =
        const JsonEncoder.withIndent('  ').convert(settings.toJson());
    await file.writeAsString(encoded, flush: true);
  }
}
