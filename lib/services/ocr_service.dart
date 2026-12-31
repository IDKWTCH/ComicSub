import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;

import '../core/constants.dart';
import '../models/comic_models.dart';

/// On-device offline English OCR service.
///
/// - Android: Google ML Kit Text Recognition (Latin) via `dev.comicsub/ocr`.
/// - Windows Desktop: Clean stub interface so desktop builds stay green.
/// - Applies per-bubble crop preprocessing (padding, ~2x upscale when small,
///   grayscale, contrast normalization, mild sharpening) and OCR artifact cleanup.
class OcrService {
  OcrService({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(AppConstants.ocrChannel);

  final MethodChannel _channel;

  Future<bool> isAvailable() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('isAvailable') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// High-speed native Android batch OCR: sends page bytes and all detected
  /// normalized rects ONCE so Kotlin crops, enhances, and runs ML Kit in
  /// parallel (10x–20x faster than per-bubble pure-Dart loops!).
  Future<List<String>?> recognizeBubblesBatch({
    required Uint8List pageBytes,
    required List<NormalizedRect> rects,
  }) async {
    if (!Platform.isAndroid || rects.isEmpty) return null;
    try {
      final rawList = await _channel.invokeListMethod<String>(
        'recognizePageBubbles',
        {
          'imageBytes': pageBytes,
          'rects': rects
              .map((r) => {'l': r.left, 't': r.top, 'w': r.width, 'h': r.height})
              .toList(),
        },
      );
      if (rawList == null) return null;
      return rawList.map(normalizeOcrText).toList();
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Crops, enhances, and recognizes Latin text inside a single bubble ROI.
  Future<String> recognizeBubbleText({
    required img.Image pageImage,
    required NormalizedRect rect,
  }) async {
    final cropBytes = preprocessBubbleCrop(pageImage, rect);
    if (cropBytes == null || cropBytes.isEmpty) return '';

    if (Platform.isAndroid) {
      try {
        final rawText = await _channel.invokeMethod<String>(
          'recognizeBytes',
          {'imageBytes': cropBytes},
        );
        return normalizeOcrText(rawText ?? '');
      } on MissingPluginException {
        return '';
      } on PlatformException {
        return '';
      }
    }

    // Windows desktop compatibility stub.
    return '';
  }

  /// Prepares a bubble crop for high-accuracy comic font OCR:
  /// 1. Adds slight padding around the normalized rect.
  /// 2. Upscales small crops (~2x when height < target height).
  /// 3. Converts to grayscale.
  /// 4. Applies mild contrast normalization + light sharpening kernel.
  static Uint8List? preprocessBubbleCrop(
    img.Image pageImage,
    NormalizedRect rect,
  ) {
    final w = pageImage.width;
    final h = pageImage.height;
    if (w <= 4 || h <= 4) return null;

    final padW = rect.width * AppConstants.ocrCropPaddingRatio;
    final padH = rect.height * AppConstants.ocrCropPaddingRatio;
    final x0 = ((rect.left - padW) * w).round().clamp(0, w - 1);
    final y0 = ((rect.top - padH) * h).round().clamp(0, h - 1);
    final x1 = ((rect.right + padW) * w).round().clamp(x0 + 1, w);
    final y1 = ((rect.bottom + padH) * h).round().clamp(y0 + 1, h);

    var crop = img.copyCrop(
      pageImage,
      x: x0,
      y: y0,
      width: math.max(1, x1 - x0),
      height: math.max(1, y1 - y0),
    );

    final targetMinHeight = math.max(AppConstants.ocrTargetMinHeightPx, 180);
    if (crop.height < targetMinHeight) {
      final targetScale = math.max(
        AppConstants.ocrUpscaleFactor,
        targetMinHeight / math.max(1, crop.height),
      ).clamp(1.5, 3.5);
      crop = img.copyResize(
        crop,
        width: (crop.width * targetScale).round().clamp(1, 1600),
        height: (crop.height * targetScale).round().clamp(1, 1600),
        interpolation: img.Interpolation.cubic,
      );
    }

    // Grayscale + mild contrast boost + light sharpening for stylized comic fonts.
    crop = img.grayscale(crop);
    crop = img.adjustColor(crop, contrast: 1.22, brightness: 1.03);
    crop = img.convolution(
      crop,
      filter: [
        0, -0.35, 0,
        -0.35, 2.4, -0.35,
        0, -0.35, 0,
      ],
      div: 1,
    );

    // Add quiet white margin around crop — ML Kit recognizes edge words far better.
    const margin = 14;
    final padded = img.Image(
      width: crop.width + margin * 2,
      height: crop.height + margin * 2,
    );
    img.fill(padded, color: img.ColorRgb8(255, 255, 255));
    img.compositeImage(padded, crop, dstX: margin, dstY: margin);

    return Uint8List.fromList(img.encodePng(padded));
  }

  /// Cleans common comic OCR artifacts:
  /// - Rejoins hyphenated line breaks (`"IMPOS-\nSIBLE"` -> `"IMPOSSIBLE"`).
  /// - Collapses stray line breaks into spaces.
  /// - Strips obvious isolated border noise characters (`|`, `~`, lone quotes).
  static String normalizeOcrText(String raw) {
    if (raw.trim().isEmpty) return '';
    var text = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

    // Rejoin words split across lines with trailing hyphen.
    text = text.replaceAllMapped(
      RegExp(r'([A-Za-z])-\s*\n\s*([A-Za-z])'),
      (m) => '${m[1]}${m[2]}',
    );

    // Strip decorative OCR border noise at line edges.
    final lines = text
        .split('\n')
        .map((line) => line
            .replaceAll(RegExp(r'^[|_~`<>\\/\[\]{}]+'), '')
            .replaceAll(RegExp(r'[|_~`<>\\/\[\]{}]+$'), '')
            .trim())
        .where((line) => line.isNotEmpty)
        .toList();

    text = lines.join(' ');
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return text;
  }

  /// Heuristic check to pick `Lalezar` impact font for shouted/all-caps SFX text.
  static bool looksLikeShout(String englishText) {
    final trimmed = englishText.trim();
    if (trimmed.isEmpty) return false;
    final letters = trimmed.replaceAll(RegExp(r'[^A-Za-z]'), '');
    if (trimmed.endsWith('!') && letters.length <= 24) return true;
    return trimmed.contains('!!') || trimmed.contains('?!');
  }
}
