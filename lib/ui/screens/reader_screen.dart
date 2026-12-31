import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

import '../../core/security/secure_storage.dart';
import '../../core/theme/app_theme.dart';
import '../../models/comic_models.dart';
import '../../services/archive_reader.dart';
import '../../services/gemini_translation_service.dart';
import '../../services/processing_pipeline.dart';
import '../../services/sidecar_repository.dart';
import '../widgets/bubble_edit_sheet.dart';
import '../widgets/bubble_overlay.dart';

/// Prepared display representation for one comic page (or stitched manhwa strip).
class _DisplayPage {
  const _DisplayPage({
    required this.rawBytes,
    required this.width,
    required this.height,
    required this.slices,
  });

  final Uint8List rawBytes;
  final int width;
  final int height;
  /// When a stitched strip is taller than GPU texture comfort limits,
  /// [slices] holds crisp seamless vertical strips with exact heights.
  final List<({Uint8List bytes, int height})> slices;

  double get aspectRatio => width / (height <= 0 ? 1 : height);
  bool get isTallStrip => height / (width <= 0 ? 1 : width) > 1.85;
}

/// Full-featured comic & manhwa reader supporting:
/// - Vertical scroll (webtoons/manhwa, including 10-page stitched strips)
/// - Horizontal paging LTR (Western) & RTL (manga) with 3-zone tap navigation
/// - Smooth pinch-to-zoom & focal-point animated double-tap zoom
/// - Exact AspectRatio-locked normalized bubble overlays (zero zoom drift)
/// - Automatic last-page persistence into `.comicsub.json`
/// - 1-tap Original / Persian toggle
/// - On-device page/chapter detection & OCR
/// - Whole-chapter Gemini API text-only translation with failed-item retry
/// - Touch eraser/mask brush fallback for complex textured bubbles
class ReaderScreen extends StatefulWidget {
  const ReaderScreen({
    super.key,
    required this.item,
    required this.settings,
    required this.archiveReader,
    required this.pipeline,
    required this.sidecarRepository,
    required this.secureStorage,
    required this.translationService,
    required this.onProgressUpdated,
  });

  final ComicLibraryItem item;
  final AppSettings settings;
  final ArchiveReader archiveReader;
  final ProcessingPipeline pipeline;
  final SidecarRepository sidecarRepository;
  final SecureStorage secureStorage;
  final GeminiTranslationService translationService;
  final ValueChanged<ComicLibraryItem> onProgressUpdated;

  @override
  State<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends State<ReaderScreen>
    with SingleTickerProviderStateMixin {
  List<String> _pageIds = const [];
  ComicSidecar? _sidecar;
  late ReadingMode _readingMode;
  int _currentPage = 0;

  bool _loading = true;
  String? _errorMessage;

  bool _showTranslation = true;
  bool _highlightOutlines = false;
  bool _eraserMode = false;
  bool _showControls = true;
  bool _isProcessing = false;
  bool _isZoomed = false;
  String _statusText = '';
  bool _tallStripHintShown = false;

  final Map<int, _DisplayPage> _displayPages = {};
  final Set<int> _loadingPages = {};
  PageController? _pageController;
  final ScrollController _verticalController = ScrollController();
  final TransformationController _zoomController = TransformationController();
  late final AnimationController _zoomAnimController;
  Animation<Matrix4>? _zoomAnimation;
  Offset _lastDoubleTapLocal = Offset.zero;

  @override
  void initState() {
    super.initState();
    _readingMode = widget.item.readingMode;
    _zoomAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(() {
        final anim = _zoomAnimation;
        if (anim != null) {
          _zoomController.value = anim.value;
        }
      });
    _zoomController.addListener(_onZoomChanged);
    _initReader();
  }

  @override
  void dispose() {
    _zoomController.removeListener(_onZoomChanged);
    _zoomAnimController.dispose();
    _pageController?.dispose();
    _verticalController.dispose();
    _zoomController.dispose();
    widget.pipeline.clearCache();
    super.dispose();
  }

  void _onZoomChanged() {
    final zoomedNow = _zoomController.value.getMaxScaleOnAxis() > 1.03;
    if (zoomedNow != _isZoomed && mounted) {
      setState(() => _isZoomed = zoomedNow);
    }
  }

  Future<void> _initReader() async {
    try {
      final pages = await widget.archiveReader.listPages(
        widget.item.sourcePath,
        widget.item.format,
      );
      if (pages.isEmpty) {
        setState(() {
          _loading = false;
          _errorMessage = 'هیچ تصویر معتبری در این فایل یا پوشه پیدا نشد.';
        });
        return;
      }

      final sidecar = await widget.sidecarRepository.loadOrCreateSidecar(
        sourcePath: widget.item.sourcePath,
        format: widget.item.format,
        defaultReadingMode: widget.item.readingMode,
      );

      final startPage = sidecar.lastPageIndex.clamp(0, pages.length - 1);
      _pageController?.dispose();
      _pageController = PageController(initialPage: startPage);

      setState(() {
        _pageIds = pages;
        _sidecar = sidecar;
        _readingMode = sidecar.readingMode;
        _currentPage = startPage;
        _loading = false;
      });

      unawaited(_ensurePageBytes(startPage));
    } on ArchiveReadException catch (e) {
      setState(() {
        _loading = false;
        _errorMessage = e.messageFa;
      });
    } catch (e) {
      setState(() {
        _loading = false;
        _errorMessage = 'خطا در باز کردن کمیک: $e';
      });
    }
  }

  Future<Uint8List?> _ensurePageBytes(int index) async {
    if (index < 0 || index >= _pageIds.length) return null;
    final cached = _displayPages[index];
    if (cached != null) return cached.rawBytes;
    if (_loadingPages.contains(index)) return null;
    _loadingPages.add(index);

    try {
      final bytes = await widget.pipeline.getPageBytes(
        sourcePath: widget.item.sourcePath,
        format: widget.item.format,
        pageIds: _pageIds,
        pageIndex: index,
        lookahead: widget.settings.lookaheadPages,
      );

      final prepared = await _prepareDisplayPage(bytes);
      if (mounted) {
        setState(() {
          _displayPages[index] = prepared;
          // Keep memory bounded while holding nearby pages crisp.
          if (_displayPages.length > 8) {
            final keysToRemove = _displayPages.keys
                .where((k) => (k - _currentPage).abs() > 3)
                .toList();
            for (final k in keysToRemove) {
              _displayPages.remove(k);
            }
          }
        });

        // Helpful one-time hint when a stitched tall manhwa strip is opened in paging mode.
        if (prepared.isTallStrip &&
            _readingMode.isHorizontal &&
            !_tallStripHintShown) {
          _tallStripHintShown = true;
          _showSnack(
            'این صفحه بسیار بلند است (چند صفحه به‌هم‌چسبیده). برای خواندن روان‌تر می‌توانید حالت «عمودی» را بزنید.',
          );
        }
      }
      return bytes;
    } catch (_) {
      return null;
    } finally {
      _loadingPages.remove(index);
    }
  }

  Future<_DisplayPage> _prepareDisplayPage(Uint8List rawBytes) async {
    // Fast native header/codec probe first (zero Dart re-encoding for normal pages).
    int width = 0;
    int height = 0;
    try {
      final buffer = await ui.ImmutableBuffer.fromUint8List(rawBytes);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      width = descriptor.width;
      height = descriptor.height;
      descriptor.dispose();
      buffer.dispose();
    } catch (_) {
      // Fallback to Dart image decoder below.
    }

    // Normal pages: render original bytes untouched for maximum crispness!
    if (width > 0 && height > 0 && height <= 3600) {
      return _DisplayPage(
        rawBytes: rawBytes,
        width: width,
        height: height,
        slices: [(bytes: rawBytes, height: height)],
      );
    }

    // Extra-tall stitched manhwa strips (>3600px): slice seamlessly inside a
    // background Isolate so Android's GPU texture limits never blur or drop frames.
    return Isolate.run(() {
      final decoded = img.decodeImage(rawBytes);
      if (decoded == null) {
        final safeH = height > 0 ? height : 1500;
        return _DisplayPage(
          rawBytes: rawBytes,
          width: width > 0 ? width : 1000,
          height: safeH,
          slices: [(bytes: rawBytes, height: safeH)],
        );
      }

      if (decoded.height <= 3600) {
        return _DisplayPage(
          rawBytes: rawBytes,
          width: decoded.width,
          height: decoded.height,
          slices: [(bytes: rawBytes, height: decoded.height)],
        );
      }

      const maxSliceHeight = 2000;
      final slices = <({Uint8List bytes, int height})>[];
      var y = 0;
      while (y < decoded.height) {
        final sliceH = (y + maxSliceHeight <= decoded.height)
            ? maxSliceHeight
            : (decoded.height - y);
        final crop = img.copyCrop(
          decoded,
          x: 0,
          y: y,
          width: decoded.width,
          height: sliceH,
        );
        slices.add((
          bytes: Uint8List.fromList(img.encodeJpg(crop, quality: 92)),
          height: sliceH,
        ));
        y += sliceH;
      }

      return _DisplayPage(
        rawBytes: rawBytes,
        width: decoded.width,
        height: decoded.height,
        slices: slices,
      );
    });
  }

  Future<void> _onPageChanged(int index) async {
    if (index == _currentPage) return;
    setState(() => _currentPage = index);
    unawaited(_ensurePageBytes(index));
    _animateZoomTo(Matrix4.identity());
    await _persistProgress();
  }

  Future<void> _persistProgress() async {
    final sidecar = _sidecar;
    if (sidecar == null) return;
    final updated = sidecar.copyWith(
      lastPageIndex: _currentPage,
      readingMode: _readingMode,
    );
    _sidecar = updated;
    await widget.sidecarRepository.saveSidecar(updated);
    widget.onProgressUpdated(
      widget.item.copyWith(
        lastPageIndex: _currentPage,
        readingMode: _readingMode,
        pageCount: _pageIds.length,
        lastOpenedIso: DateTime.now().toUtc().toIso8601String(),
      ),
    );
  }

  Future<void> _saveSidecar(ComicSidecar updated) async {
    setState(() => _sidecar = updated);
    await widget.sidecarRepository.saveSidecar(updated);
  }

  Future<void> _scanCurrentPage() async {
    final sidecar = _sidecar;
    if (sidecar == null || _isProcessing) return;
    setState(() {
      _isProcessing = true;
      _statusText = 'در حال تشخیص بالون و OCR صفحه ${_currentPage + 1}...';
    });
    try {
      final bytes = await _ensurePageBytes(_currentPage);
      if (bytes == null) return;
      final pageData = await widget.pipeline.processPage(
        pageBytes: bytes,
        pageIndex: _currentPage,
        pageName: _pageIds[_currentPage],
        readingMode: _readingMode,
        confidenceThreshold: widget.settings.confidenceThreshold,
        iouThreshold: widget.settings.iouThreshold,
        customModelPath: widget.settings.customModelPath,
      );

      final pages = Map<int, ComicPageData>.from(sidecar.pages);
      pages[_currentPage] = pageData;
      await _saveSidecar(sidecar.copyWith(pages: pages));
      _showSnack(
        pageData.bubbles.isEmpty
            ? 'بالونی در این صفحه شناسایی نشد (${pageData.processedWithModel}).'
            : '${pageData.bubbles.length} بالون شناسایی شد (${pageData.processedWithModel}).',
      );
    } finally {
      if (mounted) {
        setState(() {
          _isProcessing = false;
          _statusText = '';
        });
      }
    }
  }

  Future<void> _scanAndTranslateChapter({bool retryFailedOnly = false}) async {
    final sidecar = _sidecar;
    if (sidecar == null || _isProcessing) return;

    final apiKey = await widget.secureStorage.readGeminiApiKey();
    if (apiKey == null || apiKey.isEmpty) {
      _showSnack('لطفاً ابتدا کلید Gemini API را در تنظیمات وارد کنید.');
      return;
    }

    setState(() {
      _isProcessing = true;
      _statusText = retryFailedOnly
          ? 'در حال تلاش مجدد برای بالون‌های ناموفق...'
          : 'در حال استخراج متن صفحات روی دستگاه...';
    });

    try {
      final pages = Map<int, ComicPageData>.from(sidecar.pages);

      if (!retryFailedOnly) {
        for (var i = 0; i < _pageIds.length; i++) {
          if (pages.containsKey(i) && pages[i]!.bubbles.isNotEmpty) continue;
          if (mounted) {
            setState(() {
              _statusText = 'تشخیص و OCR صفحه ${i + 1} از ${_pageIds.length}...';
            });
          }
          final bytes = await _ensurePageBytes(i);
          if (bytes == null) continue;
          pages[i] = await widget.pipeline.processPage(
            pageBytes: bytes,
            pageIndex: i,
            pageName: _pageIds[i],
            readingMode: _readingMode,
            confidenceThreshold: widget.settings.confidenceThreshold,
            iouThreshold: widget.settings.iouThreshold,
            customModelPath: widget.settings.customModelPath,
          );
        }
      }

      var workingSidecar = sidecar.copyWith(pages: pages);
      await _saveSidecar(workingSidecar);

      final targets = workingSidecar.allBubbles.where((b) {
        if (b.originalText.trim().isEmpty) return false;
        return retryFailedOnly ? b.translationFailed : true;
      }).toList();

      if (targets.isEmpty) {
        _showSnack(
          retryFailedOnly
              ? 'مورد ناموفقی برای تلاش مجدد وجود ندارد.'
              : 'متن انگلیسی قابل ترجمه‌ای پیدا نشد. روی دکمه اسکن صفحه بزنید یا متن را دستی وارد کنید.',
        );
        return;
      }

      if (mounted) {
        setState(() {
          _statusText = 'در حال ترجمه یکپارچه ${targets.length} بالون با Gemini...';
        });
      }

      final result = await widget.translationService.translateChapter(
        apiKey: apiKey,
        bubbles: targets,
        model: widget.settings.geminiModel,
        onProgress: (done, total) {
          if (mounted) {
            setState(() {
              _statusText = 'ترجمه دسته $done از $total...';
            });
          }
        },
      );

      final failedSet = result.failedIds.toSet();
      final updatedPages = <int, ComicPageData>{};
      for (final entry in workingSidecar.pages.entries) {
        final newBubbles = entry.value.bubbles.map((b) {
          final translated = result.translations[b.id];
          if (translated != null) {
            return b.copyWith(
              translatedText: translated,
              translationFailed: false,
            );
          }
          if (failedSet.contains(b.id)) {
            return b.copyWith(translationFailed: true);
          }
          return b;
        }).toList();
        updatedPages[entry.key] = entry.value.copyWith(bubbles: newBubbles);
      }

      workingSidecar = workingSidecar.copyWith(pages: updatedPages);
      await _saveSidecar(workingSidecar);

      final okCount = result.translations.length;
      final failCount = result.failedIds.length;
      _showSnack(
        failCount == 0
            ? 'ترجمه کامل شد! ($okCount بالون در sidecar ذخیره شد.)'
            : '$okCount بالون ترجمه شد، $failCount مورد نیاز به تلاش مجدد دارد.',
      );
    } on TranslationException catch (e) {
      _showSnack(e.messageFa);
    } catch (e) {
      _showSnack('خطا در ترجمه چپتر: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isProcessing = false;
          _statusText = '';
        });
      }
    }
  }

  void _openBubbleEdit(ComicBubble bubble) {
    final preset = AppThemePreset.fromId(widget.settings.themeId);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => BubbleEditSheet(
        bubble: bubble,
        preset: preset,
        onSave: (updatedBubble) async {
          final sidecar = _sidecar;
          if (sidecar == null) return;
          final page = sidecar.pages[bubble.pageIndex];
          if (page == null) return;
          final updatedList = page.bubbles
              .map((b) => b.id == updatedBubble.id ? updatedBubble : b)
              .toList();
          final pages = Map<int, ComicPageData>.from(sidecar.pages);
          pages[bubble.pageIndex] = page.copyWith(bubbles: updatedList);
          await _saveSidecar(sidecar.copyWith(pages: pages));
        },
        onDelete: () async {
          final sidecar = _sidecar;
          if (sidecar == null) return;
          final page = sidecar.pages[bubble.pageIndex];
          if (page == null) return;
          final updatedList =
              page.bubbles.where((b) => b.id != bubble.id).toList();
          final pages = Map<int, ComicPageData>.from(sidecar.pages);
          pages[bubble.pageIndex] = page.copyWith(bubbles: updatedList);
          await _saveSidecar(sidecar.copyWith(pages: pages));
        },
      ),
    );
  }

  Future<void> _addEraserStroke(int pageIndex, EraserStroke stroke) async {
    final sidecar = _sidecar;
    if (sidecar == null) return;
    final pages = Map<int, ComicPageData>.from(sidecar.pages);
    final existing = pages[pageIndex] ?? ComicPageData(pageIndex: pageIndex);
    pages[pageIndex] = existing.copyWith(
      eraserStrokes: [...existing.eraserStrokes, stroke],
    );
    await _saveSidecar(sidecar.copyWith(pages: pages));
  }

  void _cycleReadingMode() {
    final modes = ReadingMode.values;
    final nextIndex = (modes.indexOf(_readingMode) + 1) % modes.length;
    final next = modes[nextIndex];
    setState(() {
      _readingMode = next;
      if (next.isHorizontal) {
        _pageController?.dispose();
        _pageController = PageController(initialPage: _currentPage);
      }
    });
    unawaited(_persistProgress());
    _showSnack('حالت مطالعه: ${next.labelFa}');
  }

  void _animateZoomTo(Matrix4 target) {
    _zoomAnimation = Matrix4Tween(
      begin: _zoomController.value,
      end: target,
    ).animate(
      CurvedAnimation(parent: _zoomAnimController, curve: Curves.easeOutCubic),
    );
    _zoomAnimController.forward(from: 0);
  }

  void _handleDoubleTapZoom() {
    if (_zoomController.value.getMaxScaleOnAxis() > 1.2) {
      _animateZoomTo(Matrix4.identity());
      return;
    }
    const scale = 2.5;
    final pos = _lastDoubleTapLocal;
    final dx = -pos.dx * (scale - 1.0);
    final dy = -pos.dy * (scale - 1.0);
    final target = Matrix4.identity()
      ..translateByDouble(dx, dy, 0.0, 1.0)
      ..scaleByDouble(scale, scale, 1.0, 1.0);
    _animateZoomTo(target);
  }

  void _handlePageTap(TapUpDetails details, double viewportWidth) {
    if (_eraserMode) return;
    if (!_readingMode.isHorizontal || _isZoomed || viewportWidth <= 0) {
      setState(() => _showControls = !_showControls);
      return;
    }
    final xRatio = details.localPosition.dx / viewportWidth;
    if (xRatio < 0.25) {
      _stepPage(_readingMode.isRtl ? 1 : -1);
    } else if (xRatio > 0.75) {
      _stepPage(_readingMode.isRtl ? -1 : 1);
    } else {
      setState(() => _showControls = !_showControls);
    }
  }

  void _stepPage(int delta) {
    final target = (_currentPage + delta).clamp(0, _pageIds.length - 1);
    if (target == _currentPage) return;
    _pageController?.animateToPage(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  bool get _hasFailedBubbles =>
      _sidecar?.allBubbles.any((b) => b.translationFailed) ?? false;

  @override
  Widget build(BuildContext context) {
    final preset = AppThemePreset.fromId(widget.settings.themeId);

    return Scaffold(
      backgroundColor: preset.background,
      body: SafeArea(
        child: _loading
            ? Center(
                child: CircularProgressIndicator(color: preset.primary),
              )
            : _errorMessage != null
                ? _ErrorView(
                    preset: preset,
                    message: _errorMessage!,
                    onBack: () => Navigator.of(context).pop(),
                  )
                : Stack(
                    children: [
                      // Reader canvas
                      Positioned.fill(
                        child: _readingMode == ReadingMode.verticalScroll
                            ? _buildVerticalReader(preset)
                            : _buildHorizontalReader(preset),
                      ),

                      // Top toolbar
                      if (_showControls)
                        Positioned(
                          top: 0,
                          left: 0,
                          right: 0,
                          child: _buildTopBar(preset),
                        ),

                      // Bottom toolbar
                      if (_showControls)
                        Positioned(
                          bottom: 0,
                          left: 0,
                          right: 0,
                          child: _buildBottomBar(preset),
                        ),

                      // Processing overlay pill
                      if (_isProcessing)
                        Positioned(
                          top: 68,
                          left: 16,
                          right: 16,
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 9,
                              ),
                              decoration: BoxDecoration(
                                color: preset.surfaceElevated,
                                borderRadius: BorderRadius.circular(24),
                                border: Border.all(color: preset.primary),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: preset.primary,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Flexible(
                                    child: Text(
                                      _statusText,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: preset.textPrimary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
      ),
    );
  }

  Widget _buildVerticalReader(AppThemePreset preset) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return InteractiveViewer(
          transformationController: _zoomController,
          minScale: 1.0,
          maxScale: 4.5,
          // Keep 1-finger vertical scrolling native when at 1.0x zoom;
          // enable free 2D panning only after pinching or double-tapping in.
          panEnabled: !_eraserMode && _isZoomed,
          scaleEnabled: !_eraserMode,
          child: ListView.builder(
            controller: _verticalController,
            physics: (_eraserMode || _isZoomed)
                ? const NeverScrollableScrollPhysics()
                : const ClampingScrollPhysics(),
            itemCount: _pageIds.length,
            itemBuilder: (context, index) {
              unawaited(_ensurePageBytes(index));
              return _buildPageCanvas(
                index,
                preset,
                viewportWidth: constraints.maxWidth,
                fitWidth: true,
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildHorizontalReader(AppThemePreset preset) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return PageView.builder(
          controller: _pageController,
          reverse: _readingMode == ReadingMode.horizontalRtl,
          // Never fight panning while zoomed in or erasing.
          physics: (_eraserMode || _isZoomed)
              ? const NeverScrollableScrollPhysics()
              : const PageScrollPhysics(),
          itemCount: _pageIds.length,
          onPageChanged: _onPageChanged,
          itemBuilder: (context, index) {
            unawaited(_ensurePageBytes(index));
            final display = _displayPages[index];
            final isTall = display?.isTallStrip ?? false;

            final pageContent = _buildPageCanvas(
              index,
              preset,
              viewportWidth: constraints.maxWidth,
              fitWidth: isTall,
            );

            return InteractiveViewer(
              transformationController: _zoomController,
              minScale: 1.0,
              maxScale: 4.5,
              panEnabled: !_eraserMode && _isZoomed,
              scaleEnabled: !_eraserMode,
              child: isTall
                  // Tall stitched manhwa page: scroll vertically at crisp full width
                  // instead of shrinking to an unreadable vertical sliver!
                  ? SingleChildScrollView(
                      physics: (_eraserMode || _isZoomed)
                          ? const NeverScrollableScrollPhysics()
                          : const ClampingScrollPhysics(),
                      child: pageContent,
                    )
                  : Center(child: pageContent),
            );
          },
        );
      },
    );
  }

  Widget _buildPageCanvas(
    int index,
    AppThemePreset preset, {
    required double viewportWidth,
    required bool fitWidth,
  }) {
    final display = _displayPages[index];
    final pageData = _sidecar?.pages[index];

    if (display == null) {
      return SizedBox(
        height: 420,
        child: Center(
          child: CircularProgressIndicator(color: preset.primary, strokeWidth: 2),
        ),
      );
    }

    // Wrap BOTH image(s) and BubbleOverlay inside an exact AspectRatio box
    // matching natural image dimensions so normalized [0..1] bubble rects
    // NEVER drift regardless of zoom, letterboxing, DPI, or strip slicing!
    final imageStack = AspectRatio(
      aspectRatio: display.aspectRatio,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (display.slices.length == 1)
            Image.memory(
              display.slices.first.bytes,
              fit: BoxFit.fill,
              filterQuality: FilterQuality.high,
              gaplessPlayback: true,
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final slice in display.slices)
                  Expanded(
                    flex: slice.height,
                    child: Image.memory(
                      slice.bytes,
                      fit: BoxFit.fill,
                      filterQuality: FilterQuality.high,
                      gaplessPlayback: true,
                    ),
                  ),
              ],
            ),
          Positioned.fill(
            child: BubbleOverlay(
              pageData: pageData,
              showTranslation: _showTranslation,
              eraserMode: _eraserMode,
              highlightOutlines: _highlightOutlines,
              onBubbleTap: _openBubbleEdit,
              onEraserStroke: (stroke) => _addEraserStroke(index, stroke),
            ),
          ),
        ],
      ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) => _handlePageTap(details, viewportWidth),
      onDoubleTapDown: (details) => _lastDoubleTapLocal = details.localPosition,
      onDoubleTap: _eraserMode ? null : _handleDoubleTapZoom,
      child: fitWidth ? SizedBox(width: viewportWidth, child: imageStack) : imageStack,
    );
  }

  Widget _buildTopBar(AppThemePreset preset) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: preset.surface.withValues(alpha: 0.94),
        border: Border(bottom: BorderSide(color: preset.border)),
      ),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            onPressed: () => Navigator.of(context).pop(),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: preset.textPrimary,
                  ),
                ),
                Text(
                  'صفحه ${_currentPage + 1} از ${_pageIds.length} · ${_readingMode.labelFa}',
                  style: TextStyle(fontSize: 11, color: preset.textSecondary),
                ),
              ],
            ),
          ),
          // 1-tap Original / Persian toggle
          TextButton.icon(
            onPressed: () => setState(() => _showTranslation = !_showTranslation),
            style: TextButton.styleFrom(
              foregroundColor: _showTranslation ? preset.primary : preset.textSecondary,
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            icon: Icon(
              _showTranslation ? Icons.translate_rounded : Icons.image_outlined,
              size: 18,
            ),
            label: Text(
              _showTranslation ? 'فارسی' : 'اصلی',
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomBar(AppThemePreset preset) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: preset.surface.withValues(alpha: 0.95),
        border: Border(top: BorderSide(color: preset.border)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_pageIds.length > 1)
            Slider(
              value: _currentPage.toDouble().clamp(0, (_pageIds.length - 1).toDouble()),
              min: 0,
              max: (_pageIds.length - 1).toDouble(),
              divisions: _pageIds.length - 1,
              onChanged: (v) {
                final target = v.round();
                if (_readingMode.isHorizontal) {
                  _pageController?.jumpToPage(target);
                }
                _onPageChanged(target);
              },
            ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _ToolButton(
                  preset: preset,
                  icon: Icons.document_scanner_outlined,
                  label: 'اسکن صفحه',
                  onTap: _isProcessing ? null : _scanCurrentPage,
                ),
                const SizedBox(width: 8),
                _ToolButton(
                  preset: preset,
                  icon: Icons.auto_awesome_rounded,
                  label: 'ترجمه کل چپتر',
                  accent: true,
                  onTap: _isProcessing
                      ? null
                      : () => _scanAndTranslateChapter(retryFailedOnly: false),
                ),
                if (_hasFailedBubbles) ...[
                  const SizedBox(width: 8),
                  _ToolButton(
                    preset: preset,
                    icon: Icons.refresh_rounded,
                    label: 'تلاش مجدد',
                    onTap: _isProcessing
                        ? null
                        : () => _scanAndTranslateChapter(retryFailedOnly: true),
                  ),
                ],
                const SizedBox(width: 8),
                _ToolButton(
                  preset: preset,
                  icon: Icons.swap_horiz_rounded,
                  label: _readingMode == ReadingMode.horizontalRtl
                      ? 'RTL'
                      : (_readingMode == ReadingMode.horizontalLtr ? 'LTR' : 'عمودی'),
                  onTap: _cycleReadingMode,
                ),
                const SizedBox(width: 8),
                _ToolButton(
                  preset: preset,
                  icon: Icons.crop_free_rounded,
                  label: 'کادرها',
                  active: _highlightOutlines,
                  onTap: () =>
                      setState(() => _highlightOutlines = !_highlightOutlines),
                ),
                const SizedBox(width: 8),
                _ToolButton(
                  preset: preset,
                  icon: Icons.cleaning_services_outlined,
                  label: 'پاک‌کن لمسی',
                  active: _eraserMode,
                  onTap: () => setState(() => _eraserMode = !_eraserMode),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ToolButton extends StatelessWidget {
  const _ToolButton({
    required this.preset,
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
    this.accent = false,
  });

  final AppThemePreset preset;
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool active;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final bg = accent
        ? preset.primary
        : (active ? preset.primaryContainer : preset.surfaceElevated);
    final fg = accent
        ? preset.onPrimary
        : (active ? preset.primary : preset.textPrimary);

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: fg),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({
    required this.preset,
    required this.message,
    required this.onBack,
  });

  final AppThemePreset preset;
  final String message;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline_rounded, size: 46, color: preset.danger),
            const SizedBox(height: 14),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                height: 1.7,
                color: preset.textPrimary,
              ),
            ),
            const SizedBox(height: 18),
            FilledButton(
              onPressed: onBack,
              child: const Text('بازگشت به کتابخانه'),
            ),
          ],
        ),
      ),
    );
  }
}
