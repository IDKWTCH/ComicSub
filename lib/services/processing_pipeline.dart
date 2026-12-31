import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../core/constants.dart';
import '../models/comic_models.dart';
import 'archive_reader.dart';
import 'bubble_detector.dart';
import 'ocr_service.dart';
import 'reading_order_sorter.dart';

/// Non-blocking comic processing pipeline with a **Lookahead Cache of 2–3 pages**
/// so page turns feel instantaneous while detection, contour refinement, OCR,
/// and border-color analysis run off the UI thread.
class ProcessingPipeline {
  ProcessingPipeline({
    required this._archiveReader,
    required this._bubbleDetector,
    required this._ocrService,
  });

  final ArchiveReader _archiveReader;
  final BubbleDetector _bubbleDetector;
  final OcrService _ocrService;

  final LinkedHashMap<int, Uint8List> _pageBytesCache = LinkedHashMap();
  final Set<int> _inFlightPages = {};
  static const int _maxCachedPages = 6;

  /// Reads raw bytes for [pageIndex] from cache or source archive, and triggers
  /// lookahead preloading for the next [lookahead] pages.
  Future<Uint8List> getPageBytes({
    required String sourcePath,
    required ComicFormat format,
    required List<String> pageIds,
    required int pageIndex,
    int lookahead = AppConstants.defaultLookaheadPages,
  }) async {
    final cached = _pageBytesCache.remove(pageIndex);
    if (cached != null) {
      // Refresh LRU position.
      _pageBytesCache[pageIndex] = cached;
      _scheduleLookahead(sourcePath, format, pageIds, pageIndex, lookahead);
      return cached;
    }

    final bytes = await _archiveReader.readPageBytes(
      sourcePath,
      format,
      pageIds[pageIndex],
    );
    _putCache(pageIndex, bytes);
    _scheduleLookahead(sourcePath, format, pageIds, pageIndex, lookahead);
    return bytes;
  }

  /// Processes a single page off the UI thread:
  /// 1. Bubble detection (ONNX Runtime on Android or classical-CV Isolate fallback).
  /// 2. Secondary contour refinement & dominant fill color extraction.
  /// 3. Per-bubble OCR preprocessing + offline ML Kit Latin OCR.
  /// 4. Reading-order sorting (RTL or LTR).
  Future<ComicPageData> processPage({
    required Uint8List pageBytes,
    required int pageIndex,
    required String pageName,
    required ReadingMode readingMode,
    double confidenceThreshold = AppConstants.defaultConfidenceThreshold,
    double iouThreshold = AppConstants.defaultIouThreshold,
    String customModelPath = '',
  }) async {
    final detection = await _bubbleDetector.detectBubbles(
      pageBytes: pageBytes,
      pageIndex: pageIndex,
      readingMode: readingMode,
      confidenceThreshold: confidenceThreshold,
      iouThreshold: iouThreshold,
      customModelPath: customModelPath,
    );

    if (detection.bubbles.isEmpty) {
      return ComicPageData(
        pageIndex: pageIndex,
        pageName: pageName,
        bubbles: const [],
        processedWithModel: detection.backendName,
      );
    }

    // Fast path (Android): send page bytes + all rects ONCE to native Kotlin
    // parallel ML Kit OCR (skips pure-Dart decode/convolution/PNG encode!).
    final batchTexts = await _ocrService.recognizeBubblesBatch(
      pageBytes: pageBytes,
      rects: detection.bubbles.map((b) => b.rect).toList(),
    );
    if (batchTexts != null && batchTexts.length == detection.bubbles.length) {
      final withOcr = <ComicBubble>[];
      for (var i = 0; i < detection.bubbles.length; i++) {
        final bubble = detection.bubbles[i];
        final text = batchTexts[i];
        final isShout = OcrService.looksLikeShout(text);
        withOcr.add(
          bubble.copyWith(
            originalText: text,
            isShout: isShout,
            fontFamily:
                isShout ? AppConstants.fontShout : AppConstants.fontDialogue,
          ),
        );
      }
      final sorted = ReadingOrderSorter.sortBubbles(withOcr, readingMode);
      return ComicPageData(
        pageIndex: pageIndex,
        pageName: pageName,
        bubbles: sorted,
        processedWithModel: detection.backendName,
      );
    }

    // Fallback path (Windows desktop / unit tests): decode in Isolate.
    final decoded = await Isolate.run(() {
      final raw = img.decodeImage(pageBytes);
      if (raw == null) return null;
      return BubbleDetector.downsampleForManhwaOcr(
        raw,
        maxWidth: 1280,
        maxSinglePageHeight: 2200,
      );
    });

    if (decoded == null) {
      return ComicPageData(
        pageIndex: pageIndex,
        pageName: pageName,
        bubbles: detection.bubbles,
        processedWithModel: detection.backendName,
      );
    }

    final withOcr = <ComicBubble>[];
    for (final bubble in detection.bubbles) {
      final text = await _ocrService.recognizeBubbleText(
        pageImage: decoded,
        rect: bubble.rect,
      );
      final isShout = OcrService.looksLikeShout(text);
      withOcr.add(
        bubble.copyWith(
          originalText: text,
          isShout: isShout,
          fontFamily:
              isShout ? AppConstants.fontShout : AppConstants.fontDialogue,
        ),
      );
    }

    final sorted = ReadingOrderSorter.sortBubbles(withOcr, readingMode);
    return ComicPageData(
      pageIndex: pageIndex,
      pageName: pageName,
      bubbles: sorted,
      processedWithModel: detection.backendName,
    );
  }

  void clearCache() {
    _pageBytesCache.clear();
    _inFlightPages.clear();
  }

  void _putCache(int pageIndex, Uint8List bytes) {
    _pageBytesCache.remove(pageIndex);
    _pageBytesCache[pageIndex] = bytes;
    while (_pageBytesCache.length > _maxCachedPages) {
      _pageBytesCache.remove(_pageBytesCache.keys.first);
    }
  }

  void _scheduleLookahead(
    String sourcePath,
    ComicFormat format,
    List<String> pageIds,
    int currentIndex,
    int lookahead,
  ) {
    for (var offset = 1; offset <= lookahead; offset++) {
      final nextIndex = currentIndex + offset;
      if (nextIndex >= pageIds.length) break;
      if (_pageBytesCache.containsKey(nextIndex) ||
          _inFlightPages.contains(nextIndex)) {
        continue;
      }
      _inFlightPages.add(nextIndex);
      unawaited(
        _archiveReader
            .readPageBytes(sourcePath, format, pageIds[nextIndex])
            .then((bytes) {
              _putCache(nextIndex, bytes);
            })
            .catchError((_) {
              // Lookahead failure is non-fatal; explicit load will report errors.
            })
            .whenComplete(() {
              _inFlightPages.remove(nextIndex);
            }),
      );
    }
  }
}
