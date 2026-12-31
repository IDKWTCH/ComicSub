import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'constants.dart';

/// Unified bridge for storage permissions, SAF/file pickers, app directories,
/// and temporary cache cleanup across Android (Kotlin) and Windows desktop.
class PlatformBridge {
  PlatformBridge({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(AppConstants.storageChannel);

  final MethodChannel _channel;

  Future<String> getAppDataDir() async {
    if (Platform.isAndroid) {
      try {
        final dir = await _channel.invokeMethod<String>('getAppFilesDir');
        if (dir != null && dir.isNotEmpty) return dir;
      } on MissingPluginException {
        // Fall through to safe fallback.
      }
    }
    final envHome = Platform.environment['LOCALAPPDATA'] ??
        Platform.environment['APPDATA'] ??
        Platform.environment['HOME'] ??
        Directory.systemTemp.path;
    final dir = Directory(p.join(envHome, 'ComicSub'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir.path;
  }

  Future<String> getTempCacheDir() async {
    if (Platform.isAndroid) {
      try {
        final dir = await _channel.invokeMethod<String>('getCacheDir');
        if (dir != null && dir.isNotEmpty) return dir;
      } on MissingPluginException {
        // Fall through.
      }
    }
    final dir = Directory(p.join(Directory.systemTemp.path, 'comicsub_cache'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir.path;
  }

  Future<int> clearTempCache() async {
    if (Platform.isAndroid) {
      try {
        final freed = await _channel.invokeMethod<int>('clearCache');
        return freed ?? 0;
      } on MissingPluginException {
        // Fall through to Dart cleanup.
      }
    }
    final dir = Directory(await getTempCacheDir());
    if (!await dir.exists()) return 0;
    var freedBytes = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        try {
          freedBytes += await entity.length();
          await entity.delete();
        } catch (_) {
          // Skip files currently locked by OS.
        }
      }
    }
    return freedBytes;
  }

  Future<bool> hasAllFilesPermission() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('hasStoragePermission') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> requestAllFilesPermission() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('requestStoragePermission') ??
          false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Opens the native system file picker (SAF on Android) for `.cbz`, `.cbr`, `.pdf`.
  Future<String?> pickComicFile() async {
    if (Platform.isAndroid) {
      try {
        return await _channel.invokeMethod<String>('pickComicFile');
      } on MissingPluginException {
        return null;
      }
    }
    return null;
  }

  /// Opens the native folder picker (SAF tree on Android).
  Future<String?> pickComicFolder() async {
    if (Platform.isAndroid) {
      try {
        return await _channel.invokeMethod<String>('pickComicFolder');
      } on MissingPluginException {
        return null;
      }
    }
    return null;
  }

  /// Opens file picker for loading a custom `.onnx` bubble detector model.
  Future<String?> pickModelFile() async {
    if (Platform.isAndroid) {
      try {
        return await _channel.invokeMethod<String>('pickModelFile');
      } on MissingPluginException {
        return null;
      }
    }
    return null;
  }

  /// Returns the file path passed via Android VIEW/SEND intent on cold launch.
  Future<String?> getInitialIntentFile() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('getInitialIntentFile');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Registers a callback invoked when the user opens a PDF/CBZ from Telegram
  /// or a file manager while ComicSub is already running.
  void setExternalFileHandler(void Function(String path)? onOpened) {
    if (!Platform.isAndroid) return;
    if (onOpened == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onExternalFileOpened') {
        final path = call.arguments as String?;
        if (path != null && path.isNotEmpty) {
          onOpened(path);
        }
      }
    });
  }

  /// Checks whether the app can read a direct path on Android.
  Future<bool> isNativeChannelAvailable() async {
    if (!Platform.isAndroid) return false;
    try {
      await _channel.invokeMethod<String>('getAppFilesDir');
      return true;
    } on MissingPluginException {
      return false;
    }
  }
}
