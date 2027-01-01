import 'dart:convert';
import 'dart:typed_data';

import 'package:comicsub/core/security/secure_storage.dart';
import 'package:comicsub/core/theme/app_theme.dart';
import 'package:comicsub/models/comic_models.dart';
import 'package:comicsub/services/archive_reader.dart';
import 'package:comicsub/services/bubble_detector.dart';
import 'package:comicsub/services/gemini_translation_service.dart';
import 'package:comicsub/services/ocr_service.dart';
import 'package:comicsub/services/processing_pipeline.dart';
import 'package:comicsub/services/sidecar_repository.dart';
import 'package:comicsub/ui/screens/reader_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

// Minimal valid 1x1 transparent PNG.
final Uint8List _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

class _FakeArchiveReader extends ArchiveReader {
  @override
  Future<List<String>> listPages(String sourcePath, ComicFormat format) async =>
      const ['page_0', 'page_1', 'page_2', 'page_3'];

  @override
  Future<List<({int width, int height})>> getPdfPageSizes(String pdfPath) async =>
      const [
        (width: 1000, height: 1400),
        (width: 1000, height: 2200),
        (width: 1000, height: 1400),
        (width: 1000, height: 1400),
      ];

  @override
  Future<Uint8List> readPageBytes(
    String sourcePath,
    ComicFormat format,
    String pageId,
  ) async =>
      _tinyPng;

  @override
  Future<Uint8List?> renderPdfRegion({
    required String pdfPath,
    required int pageIndex,
    int targetWidth = 1440,
    required double startY,
    required double height,
  }) async =>
      _tinyPng;
}

class _FakeSidecarRepository extends SidecarRepository {
  @override
  Future<ComicSidecar> loadOrCreateSidecar({
    required String sourcePath,
    required ComicFormat format,
    required ReadingMode defaultReadingMode,
  }) async {
    return ComicSidecar(
      comicId: 'test_pdf',
      title: 'Test Manhwa',
      sourcePath: sourcePath,
      format: format,
      readingMode: defaultReadingMode,
      lastPageIndex: 2, // Explicitly exercises _pendingStartPage != null!
    );
  }

  @override
  Future<String> saveSidecar(ComicSidecar sidecar) async => '/fake/sidecar.json';
}

void main() {
  testWidgets(
    'ReaderScreen opens PDF on persisted page, zooms, and scrolls across pages without errors',
    (tester) async {
      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final archive = _FakeArchiveReader();
      final pipeline = ProcessingPipeline(
        archiveReader: archive,
        bubbleDetector: BubbleDetector(),
        ocrService: OcrService(),
      );
      final sidecarRepo = _FakeSidecarRepository();
      final secureStorage = SecureStorage();
      final translationService = GeminiTranslationService();

      const item = ComicLibraryItem(
        id: 'test_pdf',
        title: 'Test Manhwa',
        sourcePath: '/fake/test.pdf',
        format: ComicFormat.pdf,
        pageCount: 4,
        lastPageIndex: 2,
        readingMode: ReadingMode.verticalScroll,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppThemePreset.obsidianAmber.toThemeData(),
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: ReaderScreen(
              item: item,
              settings: const AppSettings(
                defaultReadingMode: ReadingMode.verticalScroll,
              ),
              archiveReader: archive,
              pipeline: pipeline,
              sidecarRepository: sidecarRepo,
              secureStorage: secureStorage,
              translationService: translationService,
              onProgressUpdated: (_) {},
            ),
          ),
        ),
      );

      // Pump past async _initReader and post-frame initial camera positioning.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(find.text('3 / 4'), findsOneWidget);
      expect(find.byType(Image), findsWidgets);

      // Trigger double-tap zoom and verify the Positioned zoom pill appears cleanly.
      final center = const Offset(210, 450);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tapAt(center);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 220));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('250%'), findsOneWidget);

      // Drag vertically upward while zoomed at 250% — must scroll cleanly across pages.
      await tester.timedDragFrom(
        const Offset(210, 700),
        const Offset(0, -680),
        const Duration(milliseconds: 260),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);
      expect(find.text('4 / 4'), findsOneWidget);

      // Tap zoom pill to smoothly reset to 100% without exceptions.
      await tester.tap(find.textContaining('250%'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 220));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('250%'), findsNothing);
    },
  );
}
