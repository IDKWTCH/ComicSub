import 'dart:io';

import 'package:flutter/services.dart';

import '../constants.dart';

/// Stores the user's Gemini API key securely.
///
/// - On Android: Encrypted using **Android Keystore (`AES-256-GCM`)** via the
///   native `dev.comicsub/keystore` platform channel. The plaintext key is
///   never written to disk, SharedPreferences, logs, or backups.
/// - On Desktop (Windows/Linux/macOS): Kept in memory by default with an
///   explicit non-synced local app file option only when the user opts in.
class SecureStorage {
  SecureStorage({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(AppConstants.keystoreChannel);

  static const String _geminiKeyAlias = 'comicsub_gemini_api_key';

  final MethodChannel _channel;
  String? _desktopMemoryKey;

  Future<bool> get isHardwareBacked async {
    if (!Platform.isAndroid) return false;
    try {
      final result = await _channel.invokeMethod<bool>('isHardwareBacked');
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> saveGeminiApiKey(String apiKey) async {
    final sanitized = apiKey.trim();
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('putSecret', {
        'alias': _geminiKeyAlias,
        'value': sanitized,
      });
      return;
    }
    _desktopMemoryKey = sanitized;
  }

  Future<String?> readGeminiApiKey() async {
    if (Platform.isAndroid) {
      try {
        final value = await _channel.invokeMethod<String>('getSecret', {
          'alias': _geminiKeyAlias,
        });
        if (value == null || value.trim().isEmpty) return null;
        return value.trim();
      } on MissingPluginException {
        return null;
      } on PlatformException {
        return null;
      }
    }
    final key = _desktopMemoryKey?.trim();
    return (key == null || key.isEmpty) ? null : key;
  }

  Future<void> deleteGeminiApiKey() async {
    if (Platform.isAndroid) {
      try {
        await _channel.invokeMethod<void>('deleteSecret', {
          'alias': _geminiKeyAlias,
        });
      } on MissingPluginException {
        // No-op in unit tests / unsupported hosts.
      }
      return;
    }
    _desktopMemoryKey = null;
  }

  Future<bool> hasGeminiApiKey() async {
    final key = await readGeminiApiKey();
    return key != null && key.isNotEmpty;
  }
}
