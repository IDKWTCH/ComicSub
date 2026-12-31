import 'dart:convert';

import 'package:comicsub/core/security/path_security.dart';
import 'package:comicsub/models/comic_models.dart';
import 'package:comicsub/services/bubble_detector.dart';
import 'package:comicsub/services/ocr_service.dart';
import 'package:comicsub/services/reading_order_sorter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ComicSidecar JSON serialization', () {
    test('round-trips bubbles, masks, eraser strokes, and progress losslessly', () {
      final sidecar = ComicSidecar(
        comicId: 'abc123def4567890',
        title: 'Chapter 1',
        sourcePath: '/storage/emulated/0/Comics/ch1.cbz',
        format: ComicFormat.cbz,
        readingMode: ReadingMode.horizontalRtl,
        lastPageIndex: 7,
        updatedAtIso: '2026-12-31T10:00:00Z',
        pages: {
          0: ComicPageData(
            pageIndex: 0,
            pageName: '001.jpg',
            processedWithModel: 'onnx-nnapi',
            bubbles: const [
              ComicBubble(
                id: 'p0_b0',
                pageIndex: 0,
                rect: NormalizedRect(left: 0.12, top: 0.08, width: 0.28, height: 0.16),
                type: BubbleType.narrationBox,
                confidence: 0.91,
                readingOrder: 0,
                polygonMask: [
                  NormalizedPoint(0.12, 0.08),
                  NormalizedPoint(0.40, 0.08),
                  NormalizedPoint(0.40, 0.24),
                  NormalizedPoint(0.12, 0.24),
                ],
                originalText: 'MEANWHILE...',
                translatedText: 'در همین حال...',
                backgroundColorArgb: 0xFFFEF3C7,
                fontFamily: 'Lalezar',
                fontSizeOverride: 18.0,
                isShout: false,
                manualOverride: true,
              ),
            ],
            eraserStrokes: const [
              EraserStroke(
                points: [NormalizedPoint(0.2, 0.2), NormalizedPoint(0.25, 0.22)],
                radiusNormalized: 0.03,
                colorArgb: 0xFFFFFFFF,
              ),
            ],
          ),
        },
      );

      final encoded = jsonEncode(sidecar.toJson());
      final decoded = ComicSidecar.fromJson(
        jsonDecode(encoded) as Map<String, dynamic>,
      );

      expect(decoded.comicId, equals(sidecar.comicId));
      expect(decoded.readingMode, equals(ReadingMode.horizontalRtl));
      expect(decoded.lastPageIndex, equals(7));
      expect(decoded.pages[0]?.bubbles.length, equals(1));
      final b = decoded.pages[0]!.bubbles.first;
      expect(b.type, equals(BubbleType.narrationBox));
      expect(b.translatedText, equals('در همین حال...'));
      expect(b.fontFamily, equals('Lalezar'));
      expect(b.fontSizeOverride, equals(18.0));
      expect(b.manualOverride, isTrue);
      expect(decoded.pages[0]?.eraserStrokes.length, equals(1));
    });
  });

  group('ReadingOrderSorter', () {
    final bubbles = [
      const ComicBubble(
        id: 'top_left',
        pageIndex: 0,
        rect: NormalizedRect(left: 0.10, top: 0.10, width: 0.20, height: 0.12),
        type: BubbleType.speechBubble,
        confidence: 0.9,
      ),
      const ComicBubble(
        id: 'top_right',
        pageIndex: 0,
        rect: NormalizedRect(left: 0.65, top: 0.12, width: 0.20, height: 0.12),
        type: BubbleType.speechBubble,
        confidence: 0.9,
      ),
      const ComicBubble(
        id: 'bottom_left',
        pageIndex: 0,
        rect: NormalizedRect(left: 0.12, top: 0.55, width: 0.20, height: 0.12),
        type: BubbleType.speechBubble,
        confidence: 0.9,
      ),
      const ComicBubble(
        id: 'bottom_right',
        pageIndex: 0,
        rect: NormalizedRect(left: 0.68, top: 0.56, width: 0.20, height: 0.12),
        type: BubbleType.speechBubble,
        confidence: 0.9,
      ),
    ];

    test('sorts manga RTL top-to-bottom, right-to-left within rows', () {
      final sorted = ReadingOrderSorter.sortBubbles(bubbles, ReadingMode.horizontalRtl);
      expect(
        sorted.map((b) => b.id).toList(),
        equals(['top_right', 'top_left', 'bottom_right', 'bottom_left']),
      );
      expect(sorted.map((b) => b.readingOrder).toList(), equals([0, 1, 2, 3]));
    });

    test('sorts Western LTR top-to-bottom, left-to-right within rows', () {
      final sorted = ReadingOrderSorter.sortBubbles(bubbles, ReadingMode.horizontalLtr);
      expect(
        sorted.map((b) => b.id).toList(),
        equals(['top_left', 'top_right', 'bottom_left', 'bottom_right']),
      );
      expect(sorted.map((b) => b.readingOrder).toList(), equals([0, 1, 2, 3]));
    });
  });

  group('Security & OCR helpers', () {
    test('blocks Zip Slip and traversal archive paths', () {
      expect(PathSecurity.isSafeArchiveEntryPath('ch1/001.jpg'), isTrue);
      expect(PathSecurity.isSafeArchiveEntryPath('../evil.jpg'), isFalse);
      expect(PathSecurity.isSafeArchiveEntryPath('ch1/../../etc/passwd'), isFalse);
      expect(PathSecurity.isSafeArchiveEntryPath('/absolute/page.png'), isFalse);
      expect(PathSecurity.isSafeArchiveEntryPath(r'C:\Windows\page.png'), isFalse);
      expect(PathSecurity.isSafeArchiveEntryPath('bad\u0000.jpg'), isFalse);
    });

    test('normalizes OCR hyphenated breaks and stray border noise', () {
      const raw = '| THIS IS IM-\nPOSSIBLE!\n~  ';
      expect(OcrService.normalizeOcrText(raw), equals('THIS IS IMPOSSIBLE!'));
    });

    test('NMS suppresses overlapping lower-confidence duplicate boxes', () {
      const candidates = [
        DetectionCandidate(
          rect: NormalizedRect(left: 0.10, top: 0.10, width: 0.30, height: 0.20),
          type: BubbleType.speechBubble,
          confidence: 0.92,
        ),
        DetectionCandidate(
          rect: NormalizedRect(left: 0.11, top: 0.11, width: 0.30, height: 0.20),
          type: BubbleType.speechBubble,
          confidence: 0.70,
        ),
        DetectionCandidate(
          rect: NormalizedRect(left: 0.60, top: 0.60, width: 0.20, height: 0.15),
          type: BubbleType.narrationBox,
          confidence: 0.80,
        ),
      ];

      final kept = BubbleDetector.applyNms(candidates, iouThreshold: 0.45);
      expect(kept.length, equals(2));
      expect(kept.first.confidence, equals(0.92));
      expect(kept.last.type, equals(BubbleType.narrationBox));
    });

    test('NMS containment suppresses nested duplicate box inside larger bubble', () {
      const candidates = [
        DetectionCandidate(
          rect: NormalizedRect(left: 0.10, top: 0.10, width: 0.40, height: 0.30),
          type: BubbleType.speechBubble,
          confidence: 0.90,
        ),
        // Small inner box almost completely inside the outer bubble (IoU < 0.45!)
        DetectionCandidate(
          rect: NormalizedRect(left: 0.18, top: 0.16, width: 0.14, height: 0.10),
          type: BubbleType.speechBubble,
          confidence: 0.65,
        ),
      ];

      final kept = BubbleDetector.applyNms(candidates, iouThreshold: 0.45);
      expect(kept.length, equals(1));
      expect(kept.first.confidence, equals(0.90));
    });

    test('computeVerticalTiles splits 10-page stitched manhwa strips with overlap', () {
      // Normal comic page -> single tile
      final normal = BubbleDetector.computeVerticalTiles(1000, 1400);
      expect(normal.length, equals(1));
      expect(normal.first.topPx, equals(0));
      expect(normal.first.heightPx, equals(1400));

      // 10-page stitched manhwa strip (720 x 14000) -> multiple overlapping tiles
      final stitched = BubbleDetector.computeVerticalTiles(720, 14000);
      expect(stitched.length, greaterThan(10));
      expect(stitched.first.topPx, equals(0));
      expect(
        stitched.last.topPx + stitched.last.heightPx,
        equals(14000),
      );
      // Verify consecutive tiles overlap so split bubbles are never lost.
      for (var i = 0; i < stitched.length - 1; i++) {
        final currEnd = stitched[i].topPx + stitched[i].heightPx;
        expect(currEnd, greaterThan(stitched[i + 1].topPx));
      }
    });
  });
}
