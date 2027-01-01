import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

import '../../core/constants.dart';
import '../../core/security/secure_storage.dart';
import '../../core/theme/app_theme.dart';
import '../../models/comic_models.dart';
import '../../services/archive_reader.dart';
import '../../services/gemini_translation_service.dart';
import '../../services/processing_pipeline.dart';
import '../../services/sidecar_repository.dart';
import '../widgets/bubble_edit_sheet.dart';
import '../widgets/bubble_overlay.dart';

/// Immutable GPU camera state updated at 120Hz via [ValueNotifier] with ZERO
/// full-tree `setState()` rebuilds or widget re-layouts.
class _CameraState {
  const _CameraState({
    this.scale = 1.0,
    this.docScrollY = 0.0,
    this.panX = 0.0,
    this.panY = 0.0,
  });

  final double scale;
  final double docScrollY;
  final double panX;
  final double panY;

  bool get isZoomed => scale > 1.03;

  _CameraState copyWith({
    double? scale,
    double? docScrollY,
    double? panX,
    double? panY,
  }) {
    return _CameraState(
      scale: scale ?? this.scale,
      docScrollY: docScrollY ?? this.docScrollY,
      panX: panX ?? this.panX,
      panY: panY ?? this.panY,
    );
  }
}

/// Precomputed unscaled cumulative layout table for continuous vertical mode.
class _VerticalLayout {
  const _VerticalLayout({
    required this.viewportWidth,
    required this.gap,
    required this.tops,
    required this.heights,
    required this.totalHeight,
  });

  final double viewportWidth;
  final double gap;
  final List<double> tops;
  final List<double> heights;
  final double totalHeight;
}

/// Exact aspect-ratio metadata for a page so vertical continuous scroll
/// allocates exact layout heights BEFORE decoding (zero layout jumping!).
class _PageSize {
  const _PageSize(this.width, this.height);
  final int width;
  final int height;
  double get aspectRatio => width / (height <= 0 ? 1 : height);
  bool get isTallStrip => height / (width <= 0 ? 1 : width) > 1.85;
}

/// Prepared high-DPI display representation for one comic/PDF page.
class _DisplayPage {
  const _DisplayPage({
    required this.size,
    required this.slices,
    this.fullBytes,
  });

  final _PageSize size;
  final List<({Uint8List bytes, int height})> slices;
  final Uint8List? fullBytes;

  double get aspectRatio => size.aspectRatio;
  bool get isTallStrip => size.isTallStrip;
}

/// Google Drive PDF Viewer-style comic & manhwa reader featuring:
/// - Razor-sharp width-scaled **tiled PDF rendering** (`1440px` wide even for
///   10-page stitched PDF strips!)
/// - Pre-allocated page heights for **zero-jump continuous vertical scrolling**
/// - Native **raw two-finger pinch-to-zoom + smooth pan** (`1.0x–5.0x`) with zero
///   gesture-arena fighting against `ListView`/`PageView`
/// - Focal-point animated double-tap zoom
/// - Exact `AspectRatio`-locked normalized bubble overlays (zero drift)
/// - Floating translucent Drive-style toolbars, page pill & rich options sheet
/// - Dim overlay (night reading), page-gap toggle, jump-to-page, brush size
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
    with TickerProviderStateMixin {
  List<String> _pageIds = const [];
  List<_PageSize> _pageSizes = const [];
  ComicSidecar? _sidecar;
  late ReadingMode _readingMode;
  int _currentPage = 0;

  bool _loading = true;
  String? _errorMessage;

  // Viewer preferences
  bool _showTranslation = true;
  bool _highlightOutlines = false;
  bool _eraserMode = false;
  bool _showControls = true;
  bool _showPageGaps = true; // Drive PDF Viewer style subtle separators
  double _dimOverlay = 0.0; // Night-reading dimming (0.0 .. 0.60)
  double _eraserRadius = 0.025;
  bool _isProcessing = false;
  bool _isTranslating = false;
  bool _cancelTranslation = false;
  String _statusText = '';

  // Lean display caches (keeps GPU/RAM bounded even on 10-page stitched PDF strips)
  static const int _maxCachedDisplayPages = 5;
  final Map<int, _DisplayPage> _displayPages = {};
  final Set<int> _loadingPages = {};
  final List<int> _preloadQueue = [];
  bool _preloadActive = false;

  double _lastViewportWidth = 400.0;
  double _lastViewportHeight = 800.0;
  int? _pendingStartPage;
  _VerticalLayout? _cachedVerticalLayout;

  // Lightweight notifiers avoid rebuilding the full ReaderScreen tree during scroll/zoom!
  final ValueNotifier<int> _pageNotifier = ValueNotifier<int>(0);
  final ValueNotifier<_CameraState> _cameraNotifier =
      ValueNotifier<_CameraState>(const _CameraState());
  Timer? _persistDebounce;

  // Controllers & keys
  PageController? _pageController;
  final GlobalKey _viewportKey = GlobalKey();

  // Zero-jump 120Hz GPU camera & inertial fling state
  _CameraState _baseCam = const _CameraState();
  double _initialPinchDist = 0.0;
  Offset _initialFocal = Offset.zero;
  double _pinchDocX = 0.0;
  double _pinchDocY = 0.0;
  Offset _lastSinglePos = Offset.zero;
  Offset _lastDoubleTapGlobal = Offset.zero;
  final Map<int, Offset> _activePointers = {};
  bool _didMultiTouch = false;
  bool _didDragScroll = false;
  double _dragDistance = 0.0;

  VelocityTracker? _velocityTracker;
  late final Ticker _flingTicker;
  FrictionSimulation? _flingSimX;
  FrictionSimulation? _flingSimY;
  double _lastFlingX = 0.0;
  double _lastFlingY = 0.0;

  late final AnimationController _zoomAnimController;
  _CameraState _animFromCam = const _CameraState();
  _CameraState _animToCam = const _CameraState();
  double _animDocX = 0.0;
  double _animDocY = 0.0;
  Offset _animFocal = Offset.zero;
  bool _animVerticalFocal = false;

  double get _scale => _cameraNotifier.value.scale;
  bool get _isZoomed => _cameraNotifier.value.isZoomed;

  String get _prettyTitle {
    return widget.item.title
        .replaceAll('_', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  @override
  void initState() {
    super.initState();
    _readingMode = widget.item.readingMode;
    _flingTicker = createTicker(_onFlingTick);
    _zoomAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(_onZoomAnimTick);
    _initReader();
  }

  @override
  void dispose() {
    _persistDebounce?.cancel();
    _flingTicker.dispose();
    _zoomAnimController.dispose();
    _pageNotifier.dispose();
    _cameraNotifier.dispose();
    _pageController?.dispose();
    widget.pipeline.clearCache();
    super.dispose();
  }

  void _stopFling() {
    if (_flingTicker.isActive) {
      _flingTicker.stop();
    }
    _flingSimX = null;
    _flingSimY = null;
  }

  void _onFlingTick(Duration elapsed) {
    final t = elapsed.inMicroseconds / 1e6;
    final simY = _flingSimY;
    final simX = _flingSimX;
    if (simY == null && simX == null) {
      _stopFling();
      return;
    }

    final cam = _cameraNotifier.value;
    var nextScrollY = cam.docScrollY;
    var nextPanX = cam.panX;
    var stillMoving = false;

    if (simY != null) {
      final pos = simY.x(t);
      final deltaY = pos - _lastFlingY;
      _lastFlingY = pos;
      nextScrollY -= deltaY / math.max(0.1, cam.scale);
      if (!simY.isDone(t)) stillMoving = true;
    }
    if (simX != null) {
      final pos = simX.x(t);
      final deltaX = pos - _lastFlingX;
      _lastFlingX = pos;
      nextPanX += deltaX;
      if (!simX.isDone(t)) stillMoving = true;
    }

    final viewport = Size(_lastViewportWidth, _lastViewportHeight);
    final clamped = _clampVerticalCamera(cam.scale, nextScrollY, nextPanX, viewport);
    _applyCamera(clamped);

    // Stop immediately if both axes hit bounds or friction settled.
    final hitY = (clamped.docScrollY - cam.docScrollY).abs() < 0.01;
    final hitX = (clamped.panX - cam.panX).abs() < 0.01;
    if (!stillMoving || (hitY && hitX)) {
      _stopFling();
    }
  }

  void _onZoomAnimTick() {
    if (!mounted) return;
    final t = Curves.easeOutCubic.transform(_zoomAnimController.value);
    final nextScale = ui.lerpDouble(_animFromCam.scale, _animToCam.scale, t)!;
    final viewport = Size(_lastViewportWidth, _lastViewportHeight);

    if (_readingMode == ReadingMode.verticalScroll && _animVerticalFocal) {
      final halfW = viewport.width * 0.5;
      final nextPanX = _animFocal.dx - halfW - (_animDocX - halfW) * nextScale;
      final nextScrollY = _animDocY - _animFocal.dy / math.max(0.1, nextScale);
      _applyCamera(
        _clampVerticalCamera(nextScale, nextScrollY, nextPanX, viewport),
      );
    } else {
      final nextPanX = ui.lerpDouble(_animFromCam.panX, _animToCam.panX, t)!;
      final nextPanY = ui.lerpDouble(_animFromCam.panY, _animToCam.panY, t)!;
      _applyCamera(
        _CameraState(
          scale: nextScale,
          docScrollY: _cameraNotifier.value.docScrollY,
          panX: nextPanX,
          panY: nextPanY,
        ),
      );
    }
  }

  void _applyCamera(_CameraState next) {
    final prev = _cameraNotifier.value;
    if (prev.scale == next.scale &&
        prev.docScrollY == next.docScrollY &&
        prev.panX == next.panX &&
        prev.panY == next.panY) {
      return;
    }
    _cameraNotifier.value = next;

    if (_readingMode == ReadingMode.verticalScroll) {
      _updateActivePageFromCamera(next);
    }
  }

  void _scheduleDebouncedPersist() {
    _persistDebounce?.cancel();
    _persistDebounce = Timer(const Duration(milliseconds: 650), () {
      if (mounted) unawaited(_persistProgress());
    });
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

      // Probe exact PDF page sizes up-front so vertical continuous scrolling
      // allocates exact layout heights BEFORE decoding (zero scroll jumping!).
      var pageSizes =
          List<_PageSize>.filled(pages.length, const _PageSize(1000, 1400));
      if (widget.item.format == ComicFormat.pdf) {
        final pdfSizes = await widget.archiveReader.getPdfPageSizes(
          widget.item.sourcePath,
        );
        if (pdfSizes.length == pages.length) {
          pageSizes = [
            for (final s in pdfSizes) _PageSize(s.width, s.height),
          ];
        }
      }

      final sidecar = await widget.sidecarRepository.loadOrCreateSidecar(
        sourcePath: widget.item.sourcePath,
        format: widget.item.format,
        defaultReadingMode: widget.item.readingMode,
      );

      final startPage = sidecar.lastPageIndex.clamp(0, pages.length - 1);
      _pageController?.dispose();
      _pageController = PageController(initialPage: startPage);
      _pageNotifier.value = startPage;
      _pendingStartPage = startPage > 0 ? startPage : null;

      setState(() {
        _pageIds = pages;
        _pageSizes = pageSizes;
        _cachedVerticalLayout = null;
        _sidecar = sidecar;
        _readingMode = sidecar.readingMode;
        _currentPage = startPage;
        _loading = false;
      });

      _schedulePreload(startPage);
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

  double get _pageGapPx => _showPageGaps ? 6.0 : 0.0;

  _VerticalLayout _getVerticalLayout(double viewportWidth) {
    final cached = _cachedVerticalLayout;
    final gap = _pageGapPx;
    if (cached != null &&
        (cached.viewportWidth - viewportWidth).abs() < 0.5 &&
        cached.gap == gap &&
        cached.heights.length == _pageIds.length) {
      return cached;
    }

    final tops = List<double>.filled(_pageIds.length, 0.0);
    final heights = List<double>.filled(_pageIds.length, 0.0);
    var acc = 0.0;
    for (var i = 0; i < _pageIds.length; i++) {
      final size = _displayPages[i]?.size ??
          (i < _pageSizes.length
              ? _pageSizes[i]
              : const _PageSize(1000, 1400));
      final rawRatio = size.aspectRatio;
      final safeRatio = (rawRatio.isFinite && rawRatio > 0.01)
          ? rawRatio
          : (1000.0 / 1400.0);
      final h = viewportWidth / safeRatio;
      tops[i] = acc;
      heights[i] = h;
      acc += h + gap;
    }

    final layout = _VerticalLayout(
      viewportWidth: viewportWidth,
      gap: gap,
      tops: tops,
      heights: heights,
      totalHeight: math.max(0.0, acc - gap),
    );
    _cachedVerticalLayout = layout;
    return layout;
  }

  void _updateActivePageFromCamera(_CameraState cam) {
    if (_pageIds.isEmpty) return;
    final layout = _getVerticalLayout(_lastViewportWidth);
    final focusDocY = cam.docScrollY + (_lastViewportHeight * 0.35) / cam.scale;
    var active = 0;
    for (var i = 0; i < layout.tops.length; i++) {
      if (focusDocY < layout.tops[i] + layout.heights[i] + layout.gap) {
        active = i;
        break;
      }
      active = i;
    }
    if (active != _currentPage) {
      _currentPage = active;
      _pageNotifier.value = active;
      _scheduleDebouncedPersist();
      _schedulePreload(active);
    }
  }

  void _jumpToVerticalPage(int index, {bool animate = true}) {
    if (_pageIds.isEmpty) return;
    _stopFling();
    final safeIdx = index.clamp(0, _pageIds.length - 1);
    final layout = _getVerticalLayout(_lastViewportWidth);
    final cam = _cameraNotifier.value;
    final viewport = Size(_lastViewportWidth, _lastViewportHeight);
    final target = _clampVerticalCamera(
      cam.scale,
      layout.tops[safeIdx],
      cam.panX,
      viewport,
    );

    _applyCamera(target);
    if (safeIdx != _currentPage) {
      _currentPage = safeIdx;
      _pageNotifier.value = safeIdx;
      _scheduleDebouncedPersist();
    }
    _schedulePreload(safeIdx);
  }

  /// Prioritized single-in-flight preload queue so fast scrolling ALWAYS renders
  /// the visible page first without flooding the native PDF renderer thread!
  void _schedulePreload(int centerIndex) {
    if (_pageIds.isEmpty) return;
    final maxAhead = math.min(2, widget.settings.lookaheadPages);
    final wanted = <int>[centerIndex];
    for (var d = 1; d <= maxAhead; d++) {
      if (centerIndex + d < _pageIds.length) wanted.add(centerIndex + d);
    }
    if (centerIndex - 1 >= 0) wanted.add(centerIndex - 1);

    _preloadQueue.removeWhere((p) => !wanted.contains(p));
    for (final p in wanted) {
      if (!_displayPages.containsKey(p) &&
          !_loadingPages.contains(p) &&
          !_preloadQueue.contains(p)) {
        _preloadQueue.add(p);
      }
    }
    // Sort by priority: visible page first, then closest ahead.
    _preloadQueue.sort((a, b) {
      if (a == centerIndex) return -1;
      if (b == centerIndex) return 1;
      return (a - centerIndex).abs().compareTo((b - centerIndex).abs());
    });

    if (!_preloadActive) {
      unawaited(_drainPreloadQueue());
    }
  }

  Future<void> _drainPreloadQueue() async {
    _preloadActive = true;
    try {
      while (_preloadQueue.isNotEmpty && mounted) {
        final next = _preloadQueue.removeAt(0);
        if ((next - _currentPage).abs() > 3) continue;
        await _ensurePageLoaded(next);
      }
    } finally {
      _preloadActive = false;
    }
  }

  Future<void> _ensurePageLoaded(int index) async {
    if (index < 0 || index >= _pageIds.length) return;
    if (_displayPages.containsKey(index) || _loadingPages.contains(index)) return;
    _loadingPages.add(index);

    try {
      _DisplayPage? prepared;

      if (widget.item.format == ComicFormat.pdf) {
        prepared = await _loadPdfDisplayPage(index);
      } else {
        final bytes = await widget.pipeline.getPageBytes(
          sourcePath: widget.item.sourcePath,
          format: widget.item.format,
          pageIds: _pageIds,
          pageIndex: index,
          lookahead: widget.settings.lookaheadPages,
        );
        prepared = await _prepareImageDisplayPage(bytes);
      }

      if (mounted && prepared != null) {
        final oldSize = index < _pageSizes.length ? _pageSizes[index] : null;
        final sizeChanged = oldSize == null ||
            oldSize.width != prepared.size.width ||
            oldSize.height != prepared.size.height;

        setState(() {
          _displayPages[index] = prepared!;
          if (index < _pageSizes.length) {
            _pageSizes[index] = prepared.size;
          }
          if (sizeChanged) {
            _cachedVerticalLayout = null;
          }
          // Lean LRU eviction keeps RAM/GPU smooth even on stitched 10-page PDF strips.
          while (_displayPages.length > _maxCachedDisplayPages) {
            int? furthestKey;
            var furthestDist = -1;
            for (final k in _displayPages.keys) {
              final dist = (k - _currentPage).abs();
              if (dist > furthestDist && k != index) {
                furthestDist = dist;
                furthestKey = k;
              }
            }
            if (furthestKey == null) break;
            _displayPages.remove(furthestKey);
          }
        });
      }
    } catch (_) {
      // Non-fatal; user can retry via rescan/scroll.
    } finally {
      _loadingPages.remove(index);
    }
  }

  /// Renders PDF pages **Google Drive PDF Viewer style**:
  /// crisp `1280px` width using vector-scaled `renderPdfRegion` tiles so even
  /// 10-page stitched PDF strips stay sharp without exhausting GPU RAM!
  Future<_DisplayPage?> _loadPdfDisplayPage(int index) async {
    final size = index < _pageSizes.length
        ? _pageSizes[index]
        : const _PageSize(1000, 1400);
    const targetWidth = 1280;
    final fullScaledH =
        ((size.height / math.max(1, size.width)) * targetWidth).round();

    if (fullScaledH <= 2600) {
      final bytes = await widget.archiveReader.readPageBytes(
        widget.item.sourcePath,
        ComicFormat.pdf,
        _pageIds[index],
      );
      return _DisplayPage(
        size: size,
        slices: [(bytes: bytes, height: math.max(1, fullScaledH))],
        fullBytes: bytes,
      );
    }

    // Tall stitched PDF page: render crisp vector tiles of ~2000px each!
    const tileTargetH = 2000;
    final numTiles = (fullScaledH / tileTargetH).ceil().clamp(2, 16);
    final slices = <({Uint8List bytes, int height})>[];
    for (var t = 0; t < numTiles; t++) {
      final startFrac = t / numTiles;
      final endFrac = math.min(1.0, (t + 1) / numTiles);
      final heightFrac = endFrac - startFrac;
      final sliceBytes = await widget.archiveReader.renderPdfRegion(
        pdfPath: widget.item.sourcePath,
        pageIndex: index,
        targetWidth: targetWidth,
        startY: startFrac,
        height: heightFrac,
      );
      if (sliceBytes == null) {
        // Fallback to single render if native tile call unavailable.
        final fallback = await widget.archiveReader.readPageBytes(
          widget.item.sourcePath,
          ComicFormat.pdf,
          _pageIds[index],
        );
        return _DisplayPage(
          size: size,
          slices: [(bytes: fallback, height: math.max(1, fullScaledH))],
          fullBytes: fallback,
        );
      }
      final approxSliceH = (heightFrac * fullScaledH).round().clamp(1, 2800);
      slices.add((bytes: sliceBytes, height: approxSliceH));
    }

    return _DisplayPage(size: size, slices: slices, fullBytes: null);
  }

  Future<_DisplayPage> _prepareImageDisplayPage(Uint8List rawBytes) async {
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
      // Fallback below.
    }

    if (width > 0 && height > 0 && height <= 3200) {
      return _DisplayPage(
        size: _PageSize(width, height),
        slices: [(bytes: rawBytes, height: height)],
        fullBytes: rawBytes,
      );
    }

    return Isolate.run(() {
      final decoded = img.decodeImage(rawBytes);
      if (decoded == null) {
        final safeH = height > 0 ? height : 1400;
        return _DisplayPage(
          size: _PageSize(width > 0 ? width : 1000, safeH),
          slices: [(bytes: rawBytes, height: safeH)],
          fullBytes: rawBytes,
        );
      }

      if (decoded.height <= 3200) {
        return _DisplayPage(
          size: _PageSize(decoded.width, decoded.height),
          slices: [(bytes: rawBytes, height: decoded.height)],
          fullBytes: rawBytes,
        );
      }

      const maxSliceHeight = 1900;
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
          bytes: Uint8List.fromList(img.encodeJpg(crop, quality: 94)),
          height: sliceH,
        ));
        y += sliceH;
      }

      return _DisplayPage(
        size: _PageSize(decoded.width, decoded.height),
        slices: slices,
        fullBytes: rawBytes,
      );
    });
  }

  /// Gets a crisp full-width byte image for OCR/detection (stitches PDF tiles
  /// when needed so YOLOv8m & ML Kit NEVER see a low-res squished PDF page!).
  Future<Uint8List?> _getCrispScanBytes(int index) async {
    await _ensurePageLoaded(index);
    final display = _displayPages[index];
    if (display?.fullBytes != null) return display!.fullBytes;
    if (display != null && display.slices.length > 1) {
      final sliceBytesList = display.slices.map((s) => s.bytes).toList();
      return Isolate.run(() {
        final parts = <img.Image>[];
        var totalH = 0;
        var maxW = 0;
        for (final b in sliceBytesList) {
          final decoded = img.decodeImage(b);
          if (decoded == null) continue;
          parts.add(decoded);
          totalH += decoded.height;
          if (decoded.width > maxW) maxW = decoded.width;
        }
        if (parts.isEmpty) return null;
        final canvas = img.Image(width: maxW, height: totalH);
        img.fill(canvas, color: img.ColorRgb8(255, 255, 255));
        var y = 0;
        for (final part in parts) {
          img.compositeImage(canvas, part, dstX: 0, dstY: y);
          y += part.height;
        }
        return Uint8List.fromList(img.encodeJpg(canvas, quality: 92));
      });
    }
    return widget.archiveReader.readPageBytes(
      widget.item.sourcePath,
      widget.item.format,
      _pageIds[index],
    );
  }

  // -------------------- Zoom & Gesture Engine --------------------

  _CameraState _clampVerticalCamera(
    double scale,
    double docScrollY,
    double panX,
    Size viewport,
  ) {
    final s = scale.clamp(1.0, 5.0);
    final layout = _getVerticalLayout(viewport.width);
    final maxPanX = viewport.width * (s - 1.0) * 0.5;
    final visibleDocH = viewport.height / s;
    final maxDocScrollY = math.max(0.0, layout.totalHeight - visibleDocH);
    return _CameraState(
      scale: s,
      docScrollY: docScrollY.clamp(0.0, maxDocScrollY),
      panX: s <= 1.001 ? 0.0 : panX.clamp(-maxPanX, maxPanX),
      panY: 0.0,
    );
  }

  Offset _clampHorizontalPan(Offset candidate, double targetScale, Size viewport) {
    if (targetScale <= 1.001) return Offset.zero;
    final maxX = viewport.width * (targetScale - 1.0) * 0.5;
    final maxY = viewport.height * (targetScale - 1.0) * 0.5;
    return Offset(
      candidate.dx.clamp(-maxX, maxX),
      candidate.dy.clamp(-maxY, maxY),
    );
  }

  Offset _globalToViewportLocal(Offset globalPos, Size viewport) {
    final box = _viewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) {
      return Offset(viewport.width * 0.5, viewport.height * 0.5);
    }
    return box.globalToLocal(globalPos);
  }

  void _animateZoom(
    double targetScale, {
    Offset? focalViewportPos,
  }) {
    _stopFling();
    final viewport = Size(_lastViewportWidth, _lastViewportHeight);
    final cam = _cameraNotifier.value;
    final clampedScale = targetScale.clamp(1.0, 5.0);
    final focal = focalViewportPos ??
        Offset(viewport.width * 0.5, viewport.height * 0.5);

    _animFromCam = cam;
    if (_readingMode == ReadingMode.verticalScroll) {
      final halfW = viewport.width * 0.5;
      _animDocX = (focal.dx - halfW - cam.panX) / math.max(0.1, cam.scale) + halfW;
      _animDocY = cam.docScrollY + focal.dy / math.max(0.1, cam.scale);
      _animFocal = focal;
      _animVerticalFocal = true;
      _animToCam = _CameraState(scale: clampedScale);
    } else {
      _animVerticalFocal = false;
      final center = Offset(viewport.width * 0.5, viewport.height * 0.5);
      final delta = focal - center;
      final nextPan = clampedScale <= 1.01
          ? Offset.zero
          : _clampHorizontalPan(-delta * (clampedScale - 1.0), clampedScale, viewport);
      _animToCam = _CameraState(
        scale: clampedScale,
        docScrollY: cam.docScrollY,
        panX: nextPan.dx,
        panY: nextPan.dy,
      );
    }
    _zoomAnimController.forward(from: 0);
  }

  void _resetZoom() => _animateZoom(1.0);

  void _setQuickZoom(double targetScale, Size viewport) {
    _animateZoom(targetScale <= 1.02 ? 1.0 : targetScale);
  }

  void _handleDoubleTapZoom(Size viewport) {
    final focal = _globalToViewportLocal(_lastDoubleTapGlobal, viewport);
    if (_scale > 1.2) {
      _animateZoom(1.0, focalViewportPos: focal);
      return;
    }
    _animateZoom(2.5, focalViewportPos: focal);
  }

  void _onPointerDown(PointerDownEvent event, Size viewport) {
    if (_eraserMode) return;
    _stopFling();
    _activePointers[event.pointer] = event.localPosition;
    if (_activePointers.length == 1) {
      _didMultiTouch = false;
      _didDragScroll = false;
      _dragDistance = 0.0;
      _lastSinglePos = event.localPosition;
      _velocityTracker = VelocityTracker.withKind(PointerDeviceKind.touch)
        ..addPosition(event.timeStamp, event.localPosition);
    } else if (_activePointers.length == 2) {
      _didMultiTouch = true;
      _didDragScroll = true;
      _velocityTracker = null;
      _zoomAnimController.stop();
      final pts = _activePointers.values.toList();
      _initialPinchDist = math.max(12.0, (pts[0] - pts[1]).distance);
      _initialFocal = (pts[0] + pts[1]) * 0.5;
      _baseCam = _cameraNotifier.value;
      final halfW = viewport.width * 0.5;
      _pinchDocX =
          (_initialFocal.dx - halfW - _baseCam.panX) / math.max(0.1, _baseCam.scale) +
              halfW;
      _pinchDocY = _baseCam.docScrollY + _initialFocal.dy / math.max(0.1, _baseCam.scale);
    }
  }

  void _onPointerMove(PointerMoveEvent event, Size viewport) {
    if (_eraserMode || !_activePointers.containsKey(event.pointer)) return;
    _activePointers[event.pointer] = event.localPosition;

    if (_activePointers.length >= 2) {
      final pts = _activePointers.values.toList();
      final currDist = math.max(12.0, (pts[0] - pts[1]).distance);
      final currFocal = (pts[0] + pts[1]) * 0.5;
      final nextScale =
          (_baseCam.scale * (currDist / _initialPinchDist)).clamp(1.0, 5.0);

      if (_readingMode == ReadingMode.verticalScroll) {
        final halfW = viewport.width * 0.5;
        final rawPanX = currFocal.dx - halfW - (_pinchDocX - halfW) * nextScale;
        final rawScrollY = _pinchDocY - currFocal.dy / math.max(0.1, nextScale);
        _applyCamera(
          _clampVerticalCamera(nextScale, rawScrollY, rawPanX, viewport),
        );
      } else {
        final center = Offset(viewport.width * 0.5, viewport.height * 0.5);
        final focalDelta = currFocal - _initialFocal;
        final scaleRatio = nextScale / math.max(0.1, _baseCam.scale);
        final baseOffsetFromCenter = _initialFocal - center;
        final basePan = Offset(_baseCam.panX, _baseCam.panY);
        final rawPan = (basePan - baseOffsetFromCenter) * scaleRatio +
            baseOffsetFromCenter +
            focalDelta;
        final clamped = _clampHorizontalPan(rawPan, nextScale, viewport);
        _applyCamera(
          _CameraState(
            scale: nextScale,
            panX: clamped.dx,
            panY: clamped.dy,
          ),
        );
      }
      return;
    }

    if (_didMultiTouch) return;

    final delta = event.localPosition - _lastSinglePos;
    _lastSinglePos = event.localPosition;
    _dragDistance += delta.distance;
    if (_dragDistance > 6.0) _didDragScroll = true;

    _velocityTracker?.addPosition(event.timeStamp, event.localPosition);

    final cam = _cameraNotifier.value;
    if (_readingMode == ReadingMode.verticalScroll) {
      // Silky 2D continuous scroll + horizontal pan at ANY zoom level (1.0x–5.0x)!
      final nextScrollY = cam.docScrollY - delta.dy / math.max(0.1, cam.scale);
      final nextPanX = cam.isZoomed ? cam.panX + delta.dx : 0.0;
      _applyCamera(
        _clampVerticalCamera(cam.scale, nextScrollY, nextPanX, viewport),
      );
    } else if (cam.isZoomed) {
      final clamped = _clampHorizontalPan(
        Offset(cam.panX + delta.dx, cam.panY + delta.dy),
        cam.scale,
        viewport,
      );
      _applyCamera(cam.copyWith(panX: clamped.dx, panY: clamped.dy));
    }
  }

  void _onPointerUp(PointerEvent event) {
    final wasSingle = _activePointers.length == 1;
    _activePointers.remove(event.pointer);
    if (_activePointers.length == 1) {
      _lastSinglePos = _activePointers.values.first;
      return;
    }
    if (_activePointers.isNotEmpty) return;

    final hadMulti = _didMultiTouch;
    _didMultiTouch = false;

    final cam = _cameraNotifier.value;
    if (cam.scale < 1.05 && cam.scale > 1.0) {
      final viewport = Size(_lastViewportWidth, _lastViewportHeight);
      if (_readingMode == ReadingMode.verticalScroll) {
        final anchorY = viewport.height * 0.5;
        final docY = cam.docScrollY + anchorY / math.max(0.1, cam.scale);
        _applyCamera(_clampVerticalCamera(1.0, docY - anchorY, 0.0, viewport));
      } else {
        _applyCamera(const _CameraState());
      }
    }

    // Launch smooth inertial fling after single-finger swipe in vertical mode.
    if (wasSingle &&
        !hadMulti &&
        _didDragScroll &&
        _readingMode == ReadingMode.verticalScroll &&
        _velocityTracker != null) {
      final velocity = _velocityTracker!.getVelocity().pixelsPerSecond;
      final vy = velocity.dy;
      final vx = cam.isZoomed ? velocity.dx : 0.0;
      if (vy.abs() > 85 || vx.abs() > 85) {
        _flingSimY = vy.abs() > 85 ? FrictionSimulation(0.135, 0.0, vy) : null;
        _flingSimX = vx.abs() > 85 ? FrictionSimulation(0.135, 0.0, vx) : null;
        _lastFlingX = 0.0;
        _lastFlingY = 0.0;
        if (!_flingTicker.isActive) {
          _flingTicker.start();
        }
      }
    }
    _velocityTracker = null;
  }

  void _handlePageTap(TapUpDetails details, double viewportWidth) {
    if (_eraserMode || _didMultiTouch || _didDragScroll) return;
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

  Future<void> _onHorizontalPageChanged(int index) async {
    if (index == _currentPage) return;
    _currentPage = index;
    _pageNotifier.value = index;
    unawaited(_ensurePageLoaded(index));
    if (index + 1 < _pageIds.length) unawaited(_ensurePageLoaded(index + 1));
    _resetZoom();
    _scheduleDebouncedPersist();
  }

  // -------------------- Persistence, OCR & Translation --------------------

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

  Future<void> _scanCurrentPage({bool forceRescan = false}) async {
    final sidecar = _sidecar;
    if (sidecar == null || _isProcessing) return;
    setState(() {
      _isProcessing = true;
      _statusText = 'در حال تشخیص بالون و OCR صفحه ${_currentPage + 1}...';
    });
    try {
      final bytes = await _getCrispScanBytes(_currentPage);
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

  Future<void> _scanAndTranslateChapter({
    bool retryFailedOnly = false,
    bool forceRetranslate = false,
    Set<int>? pageIndices,
    String? scopeLabel,
  }) async {
    final sidecar = _sidecar;
    if (sidecar == null || _isProcessing) return;

    final apiKey = await widget.secureStorage.readGeminiApiKey();
    if (apiKey == null || apiKey.isEmpty) {
      _showSnack('لطفاً ابتدا کلید Gemini API را در تنظیمات وارد کنید.');
      return;
    }

    final targetPages = pageIndices == null
        ? List<int>.generate(_pageIds.length, (i) => i)
        : (pageIndices
            .where((i) => i >= 0 && i < _pageIds.length)
            .toList()
          ..sort());
    if (targetPages.isEmpty) return;
    final targetPageSet = targetPages.toSet();
    final scopeTitle = scopeLabel ?? 'کل چپتر';

    setState(() {
      _isProcessing = true;
      _isTranslating = false;
      _cancelTranslation = false;
      _statusText = retryFailedOnly
          ? 'در حال تلاش مجدد برای بالون‌های ناموفق...'
          : 'بررسی متن استخراج‌شده ($scopeTitle)...';
    });

    try {
      final pages = Map<int, ComicPageData>.from(sidecar.pages);
      var workingSidecar = sidecar.copyWith(pages: pages);

      if (!retryFailedOnly) {
        for (var idx = 0; idx < targetPages.length; idx++) {
          final i = targetPages[idx];
          final existing = pages[i];
          // Skip pages already OCR'd — even if they had 0 bubbles (silent/cover pages)!
          if (existing != null && existing.processedWithModel.isNotEmpty) {
            continue;
          }
          if (mounted) {
            setState(() {
              _statusText =
                  'تشخیص و OCR صفحه ${i + 1} (${idx + 1} از ${targetPages.length})...';
            });
          }
          final bytes = await _getCrispScanBytes(i);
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
          // Persist OCR immediately after EACH page so a later API error NEVER forces re-OCR!
          workingSidecar = sidecar.copyWith(pages: Map<int, ComicPageData>.from(pages));
          await _saveSidecar(workingSidecar);
        }
      }

      final scopedBubbles = workingSidecar.allBubbles.where((b) {
        if (!targetPageSet.contains(b.pageIndex)) return false;
        return b.originalText.trim().isNotEmpty;
      }).toList();

      var alreadyTranslatedCount = 0;
      final targets = <ComicBubble>[];
      for (final b in scopedBubbles) {
        final hasValidFa =
            b.translatedText.trim().isNotEmpty && !b.translationFailed;
        if (retryFailedOnly) {
          if (b.translationFailed) targets.add(b);
        } else if (forceRetranslate) {
          targets.add(b);
        } else if (hasValidFa) {
          alreadyTranslatedCount++;
        } else {
          targets.add(b);
        }
      }

      if (targets.isEmpty) {
        _showSnack(
          retryFailedOnly
              ? 'مورد ناموفقی برای تلاش مجدد وجود ندارد.'
              : scopedBubbles.isEmpty
                  ? 'متن انگلیسی قابل ترجمه‌ای در $scopeTitle پیدا نشد.'
                  : 'همه بالون‌های $scopeTitle قبلاً ترجمه شده‌اند! (برای بازنویسی گزینه «بازنویسی» را بزنید.)',
        );
        return;
      }

      // Seed up to 3 already-translated lines right before the first target
      // bubble so 1-page / 5-page / resumed runs keep consistent tone & names.
      final firstTarget = targets.first;
      final priorTranslated = workingSidecar.allBubbles.where((b) {
        if (b.translatedText.trim().isEmpty || b.translationFailed) return false;
        if (b.originalText.trim().isEmpty) return false;
        if (b.pageIndex < firstTarget.pageIndex) return true;
        return b.pageIndex == firstTarget.pageIndex &&
            b.readingOrder < firstTarget.readingOrder;
      }).toList();
      final tailStart = math.max(
        0,
        priorTranslated.length - AppConstants.geminiContextTailSize,
      );
      final initialContext = priorTranslated
          .sublist(tailStart)
          .map((b) => [b.originalText.trim(), b.translatedText.trim()])
          .toList();

      final pacing = widget.settings.translationPacing;
      if (mounted) {
        setState(() {
          _isTranslating = true;
          _statusText = alreadyTranslatedCount > 0
              ? 'ادامه $scopeTitle: ${targets.length} بالون مانده ($alreadyTranslatedCount قبلاً ترجمه شده)...'
              : 'آماده‌سازی ${targets.length} بالون ($scopeTitle)...';
        });
      }

      Future<void> persistBatch(
        Map<String, String> batchTranslations,
        List<String> batchFailedIds,
      ) async {
        final failedSet = batchFailedIds.toSet();
        final updatedPages = <int, ComicPageData>{};
        for (final entry in workingSidecar.pages.entries) {
          var changed = false;
          final newBubbles = entry.value.bubbles.map((b) {
            final translated = batchTranslations[b.id];
            if (translated != null) {
              changed = true;
              return b.copyWith(
                translatedText: translated,
                translationFailed: false,
              );
            }
            if (failedSet.contains(b.id) && !b.translationFailed) {
              changed = true;
              return b.copyWith(translationFailed: true);
            }
            return b;
          }).toList();
          updatedPages[entry.key] = changed
              ? entry.value.copyWith(bubbles: newBubbles)
              : entry.value;
        }
        workingSidecar = workingSidecar.copyWith(pages: updatedPages);
        await _saveSidecar(workingSidecar);
      }

      final result = await widget.translationService.translateChapter(
        apiKey: apiKey,
        bubbles: targets,
        model: widget.settings.geminiModel,
        maxBubblesPerBatch: pacing.maxBubbles,
        maxCharsPerBatch: pacing.maxChars,
        batchDelay: pacing.delay,
        initialContext: initialContext,
        onBatchTranslated: persistBatch,
        isCancelled: () => _cancelTranslation,
        onProgress: (done, total) {
          if (mounted) {
            setState(() {
              _statusText = 'ترجمه و ذخیره دسته $done از $total ($scopeTitle)...';
            });
          }
        },
        onRateLimitWait: (waitSec, attempt, maxAttempts) {
          if (mounted) {
            setState(() {
              _statusText =
                  'محدودیت سرعت؛ ادامه خودکار تا $waitSec ثانیه ($attempt/$maxAttempts)...';
            });
          }
        },
      );

      final okCount = result.translations.length;
      final failCount = result.failedIds.length;
      final savedLocally = result.savedLocallyCount;
      final savedHint = savedLocally > 0
          ? ' ($savedLocally مورد تکراری/علامت بدون مصرف سهمیه)'
          : '';

      if (result.cancelled) {
        _showSnack(
          'ترجمه متوقف شد. $okCount بالون تا این لحظه ذخیره شده است$savedHint.',
        );
      } else {
        _showSnack(
          failCount == 0
              ? 'ترجمه $scopeTitle کامل شد! $okCount بالون ذخیره شد$savedHint.'
              : '$okCount بالون ترجمه شد$savedHint، $failCount مورد نیاز به تلاش مجدد دارد.',
        );
      }
    } on TranslationException catch (e) {
      _showSnack(e.messageFa);
    } catch (e) {
      _showSnack('خطا در ترجمه ($scopeTitle): $e');
    } finally {
      if (mounted) {
        setState(() {
          _isProcessing = false;
          _isTranslating = false;
          _cancelTranslation = false;
          _statusText = '';
        });
      }
    }
  }

  void _showTranslateScopeSheet() {
    if (_isProcessing || _pageIds.isEmpty) return;
    final preset = AppThemePreset.fromId(widget.settings.themeId);
    final currentIdx = _currentPage;
    final endFiveIdx = math.min(_pageIds.length - 1, currentIdx + 4);
    final fivePages = {
      for (var i = currentIdx; i <= endFiveIdx; i++) i,
    };
    final fiveCount = fivePages.length;

    int pendingCountFor(Set<int>? scope) {
      final bubbles = _sidecar?.allBubbles ?? const [];
      return bubbles.where((b) {
        if (b.originalText.trim().isEmpty) return false;
        if (scope != null && !scope.contains(b.pageIndex)) return false;
        return b.translatedText.trim().isEmpty || b.translationFailed;
      }).length;
    }

    final currentPending = pendingCountFor({currentIdx});
    final fivePending = pendingCountFor(fivePages);
    final chapterPending = pendingCountFor(null);

    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: preset.border,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              'محدوده ترجمه با Gemini',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: preset.textPrimary,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'متن‌های OCR شده و دسته‌های ترجمه‌شده همیشه ذخیره می‌شوند و دفعه بعد از ادامه پیش می‌روند.',
              style: TextStyle(
                fontSize: 11.5,
                height: 1.5,
                color: preset.textSecondary,
              ),
            ),
            const SizedBox(height: 14),
            _TranslateScopeTile(
              preset: preset,
              icon: Icons.article_outlined,
              title: 'ترجمه همین صفحه (صفحه ${currentIdx + 1})',
              subtitle: currentPending > 0
                  ? '$currentPending بالون ترجمه‌نشده آماده ارسال'
                  : 'سریع‌ترین و کم‌مصرف‌ترین گزینه برای سهمیه کلید',
              onTap: () {
                Navigator.pop(ctx);
                _scanAndTranslateChapter(
                  pageIndices: {currentIdx},
                  scopeLabel: 'صفحه ${currentIdx + 1}',
                );
              },
            ),
            const SizedBox(height: 8),
            _TranslateScopeTile(
              preset: preset,
              icon: Icons.layers_outlined,
              title: fiveCount > 1
                  ? 'ترجمه ۵ صفحه (صفحه ${currentIdx + 1} تا ${endFiveIdx + 1})'
                  : 'ترجمه صفحه باقی‌مانده (صفحه ${currentIdx + 1})',
              subtitle: fivePending > 0
                  ? '$fivePending بالون ترجمه‌نشده در این بازه'
                  : 'صفحه کنونی + حداکثر ۴ صفحه بعدی با حفظ پیوستگی لحن',
              highlighted: true,
              onTap: () {
                Navigator.pop(ctx);
                _scanAndTranslateChapter(
                  pageIndices: fivePages,
                  scopeLabel: fiveCount > 1
                      ? 'صفحات ${currentIdx + 1} تا ${endFiveIdx + 1}'
                      : 'صفحه ${currentIdx + 1}',
                );
              },
            ),
            const SizedBox(height: 8),
            _TranslateScopeTile(
              preset: preset,
              icon: Icons.auto_awesome_rounded,
              title: 'ترجمه کل چپتر (از ادامه)',
              subtitle: chapterPending > 0
                  ? '$chapterPending بالون ترجمه‌نشده در کل چپتر'
                  : 'صفحات قبلی و دسته‌های انجام‌شده رد می‌شوند',
              onTap: () {
                Navigator.pop(ctx);
                _scanAndTranslateChapter(scopeLabel: 'کل چپتر');
              },
            ),
            if (_hasFailedBubbles) ...[
              const SizedBox(height: 8),
              _TranslateScopeTile(
                preset: preset,
                icon: Icons.refresh_rounded,
                title: 'تلاش مجدد برای بالون‌های ناموفق',
                subtitle: 'فقط مواردی که قبلاً خطا داده‌اند دوباره ارسال می‌شوند',
                onTap: () {
                  Navigator.pop(ctx);
                  _scanAndTranslateChapter(
                    retryFailedOnly: true,
                    scopeLabel: 'موارد ناموفق',
                  );
                },
              ),
            ],
            const SizedBox(height: 6),
            TextButton.icon(
              onPressed: () {
                Navigator.pop(ctx);
                _scanAndTranslateChapter(
                  pageIndices: {currentIdx},
                  forceRetranslate: true,
                  scopeLabel: 'صفحه ${currentIdx + 1}',
                );
              },
              icon: const Icon(Icons.replay_rounded, size: 17),
              label: Text('بازنویسی ترجمه همین صفحه (صفحه ${currentIdx + 1})'),
            ),
          ],
        ),
      ),
    );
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

  void _setReadingMode(ReadingMode next) {
    if (next == _readingMode) return;
    _resetZoom();
    setState(() {
      _readingMode = next;
      if (next.isHorizontal) {
        _pageController?.dispose();
        _pageController = PageController(initialPage: _currentPage);
      }
    });
    if (next == ReadingMode.verticalScroll) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _jumpToVerticalPage(_currentPage, animate: false);
      });
    }
    unawaited(_persistProgress());
  }

  void _cycleReadingMode() {
    final modes = ReadingMode.values;
    final next = modes[(modes.indexOf(_readingMode) + 1) % modes.length];
    _setReadingMode(next);
    _showSnack('حالت نمایش: ${next.labelFa}');
  }

  void _showJumpToPageDialog() {
    final controller = TextEditingController(text: '${_currentPage + 1}');
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('پرش به صفحه'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          autofocus: true,
          textAlign: TextAlign.center,
          decoration: InputDecoration(hintText: '۱ تا ${_pageIds.length}'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('انصراف'),
          ),
          FilledButton(
            onPressed: () {
              final n = int.tryParse(controller.text.trim());
              Navigator.pop(ctx);
              if (n != null && n >= 1 && n <= _pageIds.length) {
                final target = n - 1;
                if (_readingMode.isHorizontal) {
                  _pageController?.jumpToPage(target);
                  unawaited(_onHorizontalPageChanged(target));
                } else {
                  _jumpToVerticalPage(target);
                }
              }
            },
            child: const Text('برو'),
          ),
        ],
      ),
    ).whenComplete(controller.dispose);
  }

  void _openReaderOptions(Size viewport) {
    final preset = AppThemePreset.fromId(widget.settings.themeId);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          void sync(VoidCallback fn) {
            setState(fn);
            setSheetState(() {});
          }

          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 26),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: preset.border,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Text(
                  'گزینه‌های مطالعه',
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w700,
                    color: preset.textPrimary,
                  ),
                ),
                const SizedBox(height: 14),
                Text('حالت نمایش', style: TextStyle(fontSize: 12, color: preset.textSecondary)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final mode in ReadingMode.values)
                      ChoiceChip(
                        label: Text(mode.labelFa),
                        selected: _readingMode == mode,
                        onSelected: (_) {
                          _setReadingMode(mode);
                          setSheetState(() {});
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                Text('بزرگ‌نمایی سریع', style: TextStyle(fontSize: 12, color: preset.textSecondary)),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final z in const [1.0, 1.5, 2.0, 3.0])
                      ChoiceChip(
                        label: Text('${(z * 100).round()}%'),
                        selected: (_scale - z).abs() < 0.1,
                        onSelected: (_) {
                          _setQuickZoom(z, viewport);
                          Navigator.pop(ctx);
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('فاصله ظریف بین صفحات (سبک Drive PDF)'),
                  value: _showPageGaps,
                  onChanged: (v) => sync(() => _showPageGaps = v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('نمایش کادر تشخیص بالون‌ها'),
                  value: _highlightOutlines,
                  onChanged: (v) => sync(() => _highlightOutlines = v),
                ),
                const SizedBox(height: 6),
                Text(
                  'نور ملایم شب (فیلتر تاریک): ${(_dimOverlay * 100).round()}%',
                  style: TextStyle(fontSize: 12, color: preset.textSecondary),
                ),
                Slider(
                  value: _dimOverlay,
                  min: 0.0,
                  max: 0.60,
                  onChanged: (v) => sync(() => _dimOverlay = v),
                ),
                Text(
                  'اندازه قلم پاک‌کن لمسی: ${(_eraserRadius * 1000).round()}',
                  style: TextStyle(fontSize: 12, color: preset.textSecondary),
                ),
                Slider(
                  value: _eraserRadius,
                  min: 0.01,
                  max: 0.06,
                  onChanged: (v) => sync(() => _eraserRadius = v),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () {
                          Navigator.pop(ctx);
                          _showJumpToPageDialog();
                        },
                        icon: const Icon(Icons.find_in_page_outlined, size: 18),
                        label: const Text('پرش به صفحه'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _isProcessing
                            ? null
                            : () {
                                Navigator.pop(ctx);
                                _scanCurrentPage(forceRescan: true);
                              },
                        icon: const Icon(Icons.document_scanner_outlined, size: 18),
                        label: const Text('اسکن مجدد صفحه'),
                      ),
                    ),
                  ],
                ),
                if (_hasFailedBubbles) ...[
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _isProcessing
                          ? null
                          : () {
                              Navigator.pop(ctx);
                              _scanAndTranslateChapter(retryFailedOnly: true);
                            },
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('تلاش مجدد برای بالون‌های ناموفق'),
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: TextButton.icon(
                    onPressed: _isProcessing
                        ? null
                        : () {
                            Navigator.pop(ctx);
                            _scanAndTranslateChapter(forceRetranslate: true);
                          },
                    icon: const Icon(Icons.replay_rounded, size: 17),
                    label: const Text('ترجمه مجدد کل چپتر (بازنویسی)'),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  bool get _hasFailedBubbles =>
      _sidecar?.allBubbles.any((b) => b.translationFailed) ?? false;

  // -------------------- UI Build --------------------

  @override
  Widget build(BuildContext context) {
    final preset = AppThemePreset.fromId(widget.settings.themeId);

    return Scaffold(
      backgroundColor: preset.background,
      body: SafeArea(
        child: _loading
            ? Center(child: CircularProgressIndicator(color: preset.primary))
            : _errorMessage != null
                ? _ErrorView(
                    preset: preset,
                    message: _errorMessage!,
                    onBack: () => Navigator.of(context).pop(),
                  )
                : LayoutBuilder(
                    builder: (context, constraints) {
                      final viewport = Size(
                        constraints.maxWidth,
                        constraints.maxHeight,
                      );
                      _lastViewportWidth = viewport.width;
                      _lastViewportHeight = viewport.height;

                      if (_pendingStartPage != null &&
                          _readingMode == ReadingMode.verticalScroll &&
                          _pageIds.isNotEmpty) {
                        final startIdx =
                            _pendingStartPage!.clamp(0, _pageIds.length - 1);
                        _pendingStartPage = null;
                        final capturedViewport = viewport;
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (!mounted ||
                              _readingMode != ReadingMode.verticalScroll ||
                              _pageIds.isEmpty) {
                            return;
                          }
                          final layout = _getVerticalLayout(capturedViewport.width);
                          final initialCam = _clampVerticalCamera(
                            1.0,
                            layout.tops[startIdx],
                            0.0,
                            capturedViewport,
                          );
                          _cameraNotifier.value = initialCam;
                        });
                      }

                      return Stack(
                        children: [
                          // Reader surface with raw 2-finger pinch + 120Hz GPU continuous zoomed scroll
                          Positioned.fill(
                            child: Listener(
                              key: _viewportKey,
                              behavior: HitTestBehavior.translucent,
                              onPointerDown: (e) => _onPointerDown(e, viewport),
                              onPointerMove: (e) => _onPointerMove(e, viewport),
                              onPointerUp: _onPointerUp,
                              onPointerCancel: _onPointerUp,
                              child: ClipRect(
                                child: _readingMode == ReadingMode.verticalScroll
                                    ? _buildVerticalReader(preset, viewport)
                                    : ValueListenableBuilder<_CameraState>(
                                        valueListenable: _cameraNotifier,
                                        builder: (_, cam, child) => Transform(
                                          alignment: Alignment.center,
                                          transform: (cam.scale <= 1.001 &&
                                                  cam.panX == 0 &&
                                                  cam.panY == 0)
                                              ? Matrix4.identity()
                                              : (Matrix4.identity()
                                                ..translateByDouble(
                                                  cam.panX,
                                                  cam.panY,
                                                  0.0,
                                                  1.0,
                                                )
                                                ..scaleByDouble(
                                                  cam.scale,
                                                  cam.scale,
                                                  1.0,
                                                  1.0,
                                                )),
                                          child: child,
                                        ),
                                        child: _buildHorizontalReader(
                                          preset,
                                          viewport,
                                        ),
                                      ),
                              ),
                            ),
                          ),

                          // Night-reading dim filter
                          if (_dimOverlay > 0.01)
                            Positioned.fill(
                              child: IgnorePointer(
                                child: ColoredBox(
                                  color: Colors.black.withValues(alpha: _dimOverlay),
                                ),
                              ),
                            ),

                          // Google Drive-style floating page pill (zero full-tree rebuilds!)
                          Positioned(
                            top: _showControls ? 74 : 14,
                            right: 14,
                            child: GestureDetector(
                              onTap: _showJumpToPageDialog,
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 11,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.68),
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(
                                    color: Colors.white.withValues(alpha: 0.14),
                                  ),
                                ),
                                child: ValueListenableBuilder<int>(
                                  valueListenable: _pageNotifier,
                                  builder: (_, pageIdx, _) => Text(
                                    '${pageIdx + 1} / ${_pageIds.length}',
                                    textDirection: TextDirection.ltr,
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),

                          // Zoom indicator pill (Positioned directly inside Stack!)
                          Positioned(
                            top: _showControls ? 74 : 14,
                            left: 14,
                            child: ValueListenableBuilder<_CameraState>(
                              valueListenable: _cameraNotifier,
                              builder: (_, cam, _) {
                                if (!cam.isZoomed) return const SizedBox.shrink();
                                return GestureDetector(
                                  onTap: _resetZoom,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: preset.primary.withValues(alpha: 0.90),
                                      borderRadius: BorderRadius.circular(20),
                                    ),
                                    child: Text(
                                      '${(cam.scale * 100).round()}% · ↺',
                                      textDirection: TextDirection.ltr,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: preset.onPrimary,
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),

                          // Floating glass-dark top bar
                          AnimatedPositioned(
                            duration: const Duration(milliseconds: 200),
                            curve: Curves.easeOutCubic,
                            top: _showControls ? 8 : -84,
                            left: 10,
                            right: 10,
                            child: _buildFloatingTopBar(preset, viewport),
                          ),

                          // Floating glass-dark bottom bar
                          AnimatedPositioned(
                            duration: const Duration(milliseconds: 200),
                            curve: Curves.easeOutCubic,
                            bottom: _showControls ? 10 : -150,
                            left: 10,
                            right: 10,
                            child: _buildFloatingBottomBar(preset, viewport),
                          ),

                          // Processing pill
                          if (_isProcessing)
                            Positioned(
                              top: _showControls ? 112 : 52,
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
                                      if (_isTranslating) ...[
                                        const SizedBox(width: 8),
                                        InkWell(
                                          onTap: _cancelTranslation
                                              ? null
                                              : () {
                                                  setState(() {
                                                    _cancelTranslation = true;
                                                    _statusText =
                                                        'در حال توقف ایمن...';
                                                  });
                                                },
                                          borderRadius:
                                              BorderRadius.circular(14),
                                          child: Padding(
                                            padding: const EdgeInsets.all(2),
                                            child: Icon(
                                              Icons.close_rounded,
                                              size: 16,
                                              color: _cancelTranslation
                                                  ? preset.textSecondary
                                                  : preset.danger,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
      ),
    );
  }

  Widget _buildVerticalReader(AppThemePreset preset, Size viewport) {
    final layout = _getVerticalLayout(viewport.width);
    const bufferDocY = 260.0;

    return ValueListenableBuilder<_CameraState>(
      valueListenable: _cameraNotifier,
      builder: (context, cam, _) {
        final visTop = cam.docScrollY - bufferDocY;
        final visBot = cam.docScrollY + (viewport.height / math.max(0.1, cam.scale)) + bufferDocY;
        final screenLeftX = cam.panX - viewport.width * (cam.scale - 1.0) * 0.5;
        final scaledW = viewport.width * cam.scale;

        final children = <Widget>[];
        for (var i = 0; i < layout.tops.length; i++) {
          final topDoc = layout.tops[i];
          final heightDoc = layout.heights[i];
          final botDoc = topDoc + heightDoc;
          if (botDoc < visTop || topDoc > visBot) continue;

          final screenTopY = (topDoc - cam.docScrollY) * cam.scale;
          final scaledH = heightDoc * cam.scale;

          children.add(
            Positioned(
              key: ValueKey('vpage_$i'),
              left: screenLeftX,
              top: screenTopY,
              width: scaledW,
              height: scaledH,
              child: FittedBox(
                fit: BoxFit.fill,
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: viewport.width,
                  height: heightDoc,
                  child: _buildPageCanvas(
                    i,
                    preset,
                    viewport: viewport,
                    fitWidth: true,
                  ),
                ),
              ),
            ),
          );
        }

        return Stack(
          clipBehavior: Clip.hardEdge,
          children: children,
        );
      },
    );
  }

  Widget _buildHorizontalReader(AppThemePreset preset, Size viewport) {
    return ValueListenableBuilder<_CameraState>(
      valueListenable: _cameraNotifier,
      builder: (context, cam, _) {
        final lockScroll =
            _eraserMode || cam.isZoomed || _activePointers.length >= 2;
        return PageView.builder(
          controller: _pageController,
          reverse: _readingMode == ReadingMode.horizontalRtl,
          physics: lockScroll
              ? const NeverScrollableScrollPhysics()
              : const PageScrollPhysics(),
          itemCount: _pageIds.length,
          onPageChanged: _onHorizontalPageChanged,
          itemBuilder: (context, index) {
            _schedulePreload(index);
            final display = _displayPages[index];
            final isTall = display?.isTallStrip ?? false;
            final content = _buildPageCanvas(
              index,
              preset,
              viewport: viewport,
              fitWidth: isTall,
            );
            return isTall
                ? SingleChildScrollView(
                    physics: lockScroll
                        ? const NeverScrollableScrollPhysics()
                        : const BouncingScrollPhysics(),
                    child: content,
                  )
                : Center(child: content);
          },
        );
      },
    );
  }

  Widget _buildPageCanvas(
    int index,
    AppThemePreset preset, {
    required Size viewport,
    required bool fitWidth,
  }) {
    final display = _displayPages[index];
    final pageData = _sidecar?.pages[index];
    final fallbackSize = index < _pageSizes.length
        ? _pageSizes[index]
        : const _PageSize(1000, 1400);
    final size = display?.size ?? fallbackSize;

    // Separate RepaintBoundaries for image texture & BubbleOverlay so zooming
    // and scrolling reuse cached GPU textures at 120Hz with zero re-rasterizing!
    final content = AspectRatio(
      aspectRatio: size.aspectRatio,
      child: display == null
          ? ColoredBox(
              color: preset.surface,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(
                      color: preset.primary,
                      strokeWidth: 2,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'صفحه ${index + 1}',
                      style: TextStyle(fontSize: 12, color: preset.textSecondary),
                    ),
                  ],
                ),
              ),
            )
          : Stack(
              fit: StackFit.expand,
              children: [
                RepaintBoundary(
                  child: display.slices.length == 1
                      ? Image.memory(
                          display.slices.first.bytes,
                          fit: BoxFit.fill,
                          filterQuality: FilterQuality.medium,
                          gaplessPlayback: true,
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final slice in display.slices)
                              Expanded(
                                flex: slice.height,
                                child: Image.memory(
                                  slice.bytes,
                                  fit: BoxFit.fill,
                                  filterQuality: FilterQuality.medium,
                                  gaplessPlayback: true,
                                ),
                              ),
                          ],
                        ),
                ),
                Positioned.fill(
                  child: RepaintBoundary(
                    child: BubbleOverlay(
                      pageData: pageData,
                      showTranslation: _showTranslation,
                      eraserMode: _eraserMode,
                      highlightOutlines: _highlightOutlines,
                      activeEraserRadius: _eraserRadius,
                      onBubbleTap: _openBubbleEdit,
                      onEraserStroke: (stroke) => _addEraserStroke(index, stroke),
                    ),
                  ),
                ),
              ],
            ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) => _handlePageTap(details, viewport.width),
      onDoubleTapDown: (details) => _lastDoubleTapGlobal = details.globalPosition,
      onDoubleTap: _eraserMode ? null : () => _handleDoubleTapZoom(viewport),
      child: fitWidth ? SizedBox(width: viewport.width, child: content) : content,
    );
  }

  Widget _buildFloatingTopBar(AppThemePreset preset, Size viewport) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: BoxDecoration(
        color: preset.surface.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: preset.border.withValues(alpha: 0.9)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_rounded, size: 22),
            onPressed: () => Navigator.of(context).pop(),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _prettyTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textDirection: TextDirection.ltr,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: preset.textPrimary,
                  ),
                ),
                Text(
                  _readingMode.labelFa,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10.5, color: preset.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          // Clean segmented 1-tap Original / Persian pill
          InkWell(
            onTap: () => setState(() => _showTranslation = !_showTranslation),
            borderRadius: BorderRadius.circular(20),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: _showTranslation
                    ? preset.primaryContainer
                    : preset.surfaceElevated,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: _showTranslation ? preset.primary : preset.border,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _showTranslation ? Icons.translate_rounded : Icons.image_outlined,
                    size: 15,
                    color: _showTranslation ? preset.primary : preset.textSecondary,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    _showTranslation ? 'فارسی' : 'اصلی',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: _showTranslation ? preset.primary : preset.textPrimary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.more_vert_rounded, size: 22),
            tooltip: 'گزینه‌های بیشتر',
            onPressed: () => _openReaderOptions(viewport),
          ),
        ],
      ),
    );
  }

  Widget _buildFloatingBottomBar(AppThemePreset preset, Size viewport) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: preset.surface.withValues(alpha: 0.93),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: preset.border.withValues(alpha: 0.9)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.4),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_pageIds.length > 1)
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3.5,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                activeTrackColor: preset.primary,
                inactiveTrackColor: preset.border,
                thumbColor: preset.primary,
              ),
              child: ValueListenableBuilder<int>(
                valueListenable: _pageNotifier,
                builder: (_, pageIdx, _) => Slider(
                  value: pageIdx
                      .toDouble()
                      .clamp(0, (_pageIds.length - 1).toDouble()),
                  min: 0,
                  max: (_pageIds.length - 1).toDouble(),
                  onChanged: (v) {
                    final target = v.round();
                    if (_readingMode.isHorizontal) {
                      _pageController?.jumpToPage(target);
                      unawaited(_onHorizontalPageChanged(target));
                    } else {
                      _jumpToVerticalPage(target, animate: false);
                    }
                  },
                ),
              ),
            ),
          const SizedBox(height: 2),
          Row(
            children: [
              _CompactAction(
                preset: preset,
                icon: Icons.document_scanner_outlined,
                label: 'اسکن',
                onTap: _isProcessing ? null : _scanCurrentPage,
              ),
              _CompactAction(
                preset: preset,
                icon: Icons.auto_awesome_rounded,
                label: 'ترجمه',
                accent: true,
                onTap: _isProcessing ? null : _showTranslateScopeSheet,
              ),
              _CompactAction(
                preset: preset,
                icon: _readingMode == ReadingMode.verticalScroll
                    ? Icons.view_day_outlined
                    : Icons.swap_horiz_rounded,
                label: _readingMode == ReadingMode.verticalScroll
                    ? 'پیوسته'
                    : (_readingMode.isRtl ? 'RTL' : 'LTR'),
                onTap: _cycleReadingMode,
              ),
              _CompactAction(
                preset: preset,
                icon: Icons.cleaning_services_outlined,
                label: 'پاک‌کن',
                active: _eraserMode,
                onTap: () => setState(() => _eraserMode = !_eraserMode),
              ),
              _CompactAction(
                preset: preset,
                icon: Icons.tune_rounded,
                label: 'گزینه‌ها',
                onTap: () => _openReaderOptions(viewport),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CompactAction extends StatelessWidget {
  const _CompactAction({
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
        : (active ? preset.primaryContainer : Colors.transparent);
    final fg = accent
        ? preset.onPrimary
        : (active ? preset.primary : preset.textPrimary);

    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 19, color: fg),
                  const SizedBox(height: 2),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ],
              ),
            ),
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

class _TranslateScopeTile extends StatelessWidget {
  const _TranslateScopeTile({
    required this.preset,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.highlighted = false,
  });

  final AppThemePreset preset;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: highlighted ? preset.primaryContainer : preset.surface,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: highlighted ? preset.primary : preset.border,
            ),
          ),
          child: Row(
            children: [
              Icon(
                icon,
                size: 22,
                color: highlighted ? preset.primary : preset.textPrimary,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: preset.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: preset.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_left_rounded,
                size: 20,
                color: preset.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

