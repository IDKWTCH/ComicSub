import '../core/constants.dart';

/// Supported input formats.
enum ComicFormat {
  cbz('cbz', 'CBZ'),
  cbr('cbr', 'CBR'),
  pdf('pdf', 'PDF'),
  folder('folder', 'پوشه');

  const ComicFormat(this.id, this.label);
  final String id;
  final String label;

  static ComicFormat fromId(String? id) {
    for (final f in values) {
      if (f.id == id) return f;
    }
    return ComicFormat.cbz;
  }

  static ComicFormat? fromPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.cbz') || lower.endsWith('.zip')) return ComicFormat.cbz;
    if (lower.endsWith('.cbr') || lower.endsWith('.rar')) return ComicFormat.cbr;
    if (lower.endsWith('.pdf')) return ComicFormat.pdf;
    return null;
  }
}

/// Comic reading direction & layout mode.
enum ReadingMode {
  verticalScroll('vertical', 'اسکرول عمودی (وبتون)'),
  horizontalLtr('ltr', 'چپ به راست (کمیک غربی)'),
  horizontalRtl('rtl', 'راست به چپ (مانگا)');

  const ReadingMode(this.id, this.labelFa);
  final String id;
  final String labelFa;

  bool get isHorizontal => this != ReadingMode.verticalScroll;
  bool get isRtl => this == ReadingMode.horizontalRtl;

  static ReadingMode fromId(String? id) {
    for (final m in values) {
      if (m.id == id) return m;
    }
    return ReadingMode.horizontalRtl;
  }
}

/// Semantic bubble class detected by ONNX detector or fallback CV.
enum BubbleType {
  speechBubble('speech_bubble', 'بالون دیالوگ'),
  narrationBox('narration_box', 'کادر راوی'),
  thoughtBubble('thought_bubble', 'بالون فکر');

  const BubbleType(this.id, this.labelFa);
  final String id;
  final String labelFa;

  bool get isElliptical =>
      this == BubbleType.speechBubble || this == BubbleType.thoughtBubble;

  static BubbleType fromId(String? id) {
    switch (id) {
      case 'narration_box':
      case 'caption':
        return BubbleType.narrationBox;
      case 'thought_bubble':
        return BubbleType.thoughtBubble;
      default:
        return BubbleType.speechBubble;
    }
  }
}

/// Visual contour shape used for interior cleaning fill & Persian text fitting.
enum BubbleShape {
  auto('auto', 'خودکار'),
  ellipse('ellipse', 'بیضی / دایره'),
  roundedRect('rounded_rect', 'مستطیل گرد'),
  rect('rect', 'مستطیل تخت');

  const BubbleShape(this.id, this.labelFa);
  final String id;
  final String labelFa;

  static BubbleShape fromId(String? id) {
    for (final s in values) {
      if (s.id == id) return s;
    }
    return BubbleShape.auto;
  }
}

/// Normalized rectangle in `[0.0, 1.0]` page coordinates so overlays remain
/// perfectly aligned across zoom levels, downsampling ratios, and DPIs.
class NormalizedRect {
  const NormalizedRect({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  final double left;
  final double top;
  final double width;
  final double height;

  double get right => left + width;
  double get bottom => top + height;
  double get centerX => left + width * 0.5;
  double get centerY => top + height * 0.5;
  double get area => width * height;

  NormalizedRect clamped() {
    final l = left.clamp(0.0, 1.0);
    final t = top.clamp(0.0, 1.0);
    final w = width.clamp(0.0, 1.0 - l);
    final h = height.clamp(0.0, 1.0 - t);
    return NormalizedRect(left: l, top: t, width: w, height: h);
  }

  NormalizedRect copyWith({
    double? left,
    double? top,
    double? width,
    double? height,
  }) {
    return NormalizedRect(
      left: left ?? this.left,
      top: top ?? this.top,
      width: width ?? this.width,
      height: height ?? this.height,
    ).clamped();
  }

  double iou(NormalizedRect other) {
    final interLeft = left > other.left ? left : other.left;
    final interTop = top > other.top ? top : other.top;
    final interRight = right < other.right ? right : other.right;
    final interBottom = bottom < other.bottom ? bottom : other.bottom;
    final interW = (interRight - interLeft).clamp(0.0, 1.0);
    final interH = (interBottom - interTop).clamp(0.0, 1.0);
    final interArea = interW * interH;
    final union = area + other.area - interArea;
    if (union <= 0.0) return 0.0;
    return interArea / union;
  }

  Map<String, dynamic> toJson() => {
        'l': double.parse(left.toStringAsFixed(5)),
        't': double.parse(top.toStringAsFixed(5)),
        'w': double.parse(width.toStringAsFixed(5)),
        'h': double.parse(height.toStringAsFixed(5)),
      };

  factory NormalizedRect.fromJson(Map<String, dynamic> json) {
    return NormalizedRect(
      left: (json['l'] as num?)?.toDouble() ?? 0.0,
      top: (json['t'] as num?)?.toDouble() ?? 0.0,
      width: (json['w'] as num?)?.toDouble() ?? 0.0,
      height: (json['h'] as num?)?.toDouble() ?? 0.0,
    ).clamped();
  }
}

/// Normalized `(x, y)` coordinate for polygon masks or manual eraser strokes.
class NormalizedPoint {
  const NormalizedPoint(this.x, this.y);
  final double x;
  final double y;

  Map<String, dynamic> toJson() => {
        'x': double.parse(x.toStringAsFixed(5)),
        'y': double.parse(y.toStringAsFixed(5)),
      };

  factory NormalizedPoint.fromJson(Map<String, dynamic> json) {
    return NormalizedPoint(
      ((json['x'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0),
      ((json['y'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0),
    );
  }
}

/// Touch eraser/mask brush stroke for complex textured comic bubbles.
class EraserStroke {
  const EraserStroke({
    required this.points,
    required this.radiusNormalized,
    required this.colorArgb,
  });

  final List<NormalizedPoint> points;
  final double radiusNormalized;
  final int colorArgb;

  Map<String, dynamic> toJson() => {
        'points': points.map((p) => p.toJson()).toList(),
        'radius': double.parse(radiusNormalized.toStringAsFixed(5)),
        'color': colorArgb,
      };

  factory EraserStroke.fromJson(Map<String, dynamic> json) {
    final pts = (json['points'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(NormalizedPoint.fromJson)
        .toList();
    return EraserStroke(
      points: pts,
      radiusNormalized:
          ((json['radius'] as num?)?.toDouble() ?? 0.025).clamp(0.005, 0.15),
      colorArgb: (json['color'] as num?)?.toInt() ?? 0xFFFFFFFF,
    );
  }
}

/// A single detected/edited comic speech bubble or caption box.
class ComicBubble {
  const ComicBubble({
    required this.id,
    required this.pageIndex,
    required this.rect,
    required this.type,
    required this.confidence,
    this.readingOrder = 0,
    this.polygonMask = const [],
    this.originalText = '',
    this.translatedText = '',
    this.backgroundColorArgb = 0xFFFFFFFF,
    this.textColorArgb = 0xFF141414,
    this.innerPaddingRatio = 0.07,
    this.featherRatio = 0.08,
    this.fontFamily = AppConstants.fontDialogue,
    this.fontSizeOverride,
    this.isShout = false,
    this.translationFailed = false,
    this.manualOverride = false,
    this.shape = BubbleShape.auto,
  });

  final String id;
  final int pageIndex;
  final NormalizedRect rect;
  final BubbleType type;
  final double confidence;
  final int readingOrder;
  final List<NormalizedPoint> polygonMask;
  final String originalText;
  final String translatedText;
  final int backgroundColorArgb;
  final int textColorArgb;
  final double innerPaddingRatio;
  final double featherRatio;
  final String fontFamily;
  final double? fontSizeOverride;
  final bool isShout;
  final bool translationFailed;
  final bool manualOverride;
  final BubbleShape shape;

  /// Resolves the concrete bubble shape (handles legacy sidecars without `shape`).
  BubbleShape get effectiveShape {
    if (shape != BubbleShape.auto) return shape;
    if (type == BubbleType.narrationBox) return BubbleShape.rect;
    // Default speech/thought bubbles to soft roundedRect instead of cramped oval
    // so both oval bubbles and manhwa rounded boxes fit cleanly with extra room.
    return BubbleShape.roundedRect;
  }

  ComicBubble copyWith({
    String? id,
    int? pageIndex,
    NormalizedRect? rect,
    BubbleType? type,
    double? confidence,
    int? readingOrder,
    List<NormalizedPoint>? polygonMask,
    String? originalText,
    String? translatedText,
    int? backgroundColorArgb,
    int? textColorArgb,
    double? innerPaddingRatio,
    double? featherRatio,
    String? fontFamily,
    double? fontSizeOverride,
    bool clearFontSizeOverride = false,
    bool? isShout,
    bool? translationFailed,
    bool? manualOverride,
    BubbleShape? shape,
  }) {
    return ComicBubble(
      id: id ?? this.id,
      pageIndex: pageIndex ?? this.pageIndex,
      rect: rect ?? this.rect,
      type: type ?? this.type,
      confidence: confidence ?? this.confidence,
      readingOrder: readingOrder ?? this.readingOrder,
      polygonMask: polygonMask ?? this.polygonMask,
      originalText: originalText ?? this.originalText,
      translatedText: translatedText ?? this.translatedText,
      backgroundColorArgb: backgroundColorArgb ?? this.backgroundColorArgb,
      textColorArgb: textColorArgb ?? this.textColorArgb,
      innerPaddingRatio: innerPaddingRatio ?? this.innerPaddingRatio,
      featherRatio: featherRatio ?? this.featherRatio,
      fontFamily: fontFamily ?? this.fontFamily,
      fontSizeOverride: clearFontSizeOverride
          ? null
          : (fontSizeOverride ?? this.fontSizeOverride),
      isShout: isShout ?? this.isShout,
      translationFailed: translationFailed ?? this.translationFailed,
      manualOverride: manualOverride ?? this.manualOverride,
      shape: shape ?? this.shape,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'pageIndex': pageIndex,
        'rect': rect.toJson(),
        'type': type.id,
        'confidence': double.parse(confidence.toStringAsFixed(4)),
        'readingOrder': readingOrder,
        'polygonMask': polygonMask.map((p) => p.toJson()).toList(),
        'originalText': originalText,
        'translatedText': translatedText,
        'backgroundColorArgb': backgroundColorArgb,
        'textColorArgb': textColorArgb,
        'innerPaddingRatio': innerPaddingRatio,
        'featherRatio': featherRatio,
        'fontFamily': fontFamily,
        if (fontSizeOverride != null) 'fontSizeOverride': fontSizeOverride,
        'isShout': isShout,
        'translationFailed': translationFailed,
        'manualOverride': manualOverride,
        'shape': shape.id,
      };

  factory ComicBubble.fromJson(Map<String, dynamic> json) {
    final rectMap = json['rect'];
    final poly = (json['polygonMask'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(NormalizedPoint.fromJson)
        .toList();
    return ComicBubble(
      id: (json['id'] as String?) ?? '',
      pageIndex: (json['pageIndex'] as num?)?.toInt() ?? 0,
      rect: rectMap is Map<String, dynamic>
          ? NormalizedRect.fromJson(rectMap)
          : const NormalizedRect(left: 0, top: 0, width: 0.1, height: 0.1),
      type: BubbleType.fromId(json['type'] as String?),
      confidence: (json['confidence'] as num?)?.toDouble() ?? 0.0,
      readingOrder: (json['readingOrder'] as num?)?.toInt() ?? 0,
      polygonMask: poly,
      originalText: (json['originalText'] as String?) ?? '',
      translatedText: (json['translatedText'] as String?) ?? '',
      backgroundColorArgb:
          (json['backgroundColorArgb'] as num?)?.toInt() ?? 0xFFFFFFFF,
      textColorArgb: (json['textColorArgb'] as num?)?.toInt() ?? 0xFF141414,
      innerPaddingRatio:
          ((json['innerPaddingRatio'] as num?)?.toDouble() ?? 0.07)
              .clamp(0.02, 0.30),
      featherRatio:
          ((json['featherRatio'] as num?)?.toDouble() ?? 0.08).clamp(0.0, 0.25),
      fontFamily:
          (json['fontFamily'] as String?) ?? AppConstants.fontDialogue,
      fontSizeOverride: (json['fontSizeOverride'] as num?)?.toDouble(),
      isShout: (json['isShout'] as bool?) ?? false,
      translationFailed: (json['translationFailed'] as bool?) ?? false,
      manualOverride: (json['manualOverride'] as bool?) ?? false,
      shape: BubbleShape.fromId(json['shape'] as String?),
    );
  }
}

/// Persisted overlay data for one comic page inside `.comicsub.json`.
class ComicPageData {
  const ComicPageData({
    required this.pageIndex,
    this.pageName = '',
    this.bubbles = const [],
    this.eraserStrokes = const [],
    this.processedWithModel = '',
  });

  final int pageIndex;
  final String pageName;
  final List<ComicBubble> bubbles;
  final List<EraserStroke> eraserStrokes;
  final String processedWithModel;

  ComicPageData copyWith({
    int? pageIndex,
    String? pageName,
    List<ComicBubble>? bubbles,
    List<EraserStroke>? eraserStrokes,
    String? processedWithModel,
  }) {
    return ComicPageData(
      pageIndex: pageIndex ?? this.pageIndex,
      pageName: pageName ?? this.pageName,
      bubbles: bubbles ?? this.bubbles,
      eraserStrokes: eraserStrokes ?? this.eraserStrokes,
      processedWithModel: processedWithModel ?? this.processedWithModel,
    );
  }

  Map<String, dynamic> toJson() => {
        'pageIndex': pageIndex,
        'pageName': pageName,
        'bubbles': bubbles.map((b) => b.toJson()).toList(),
        'eraserStrokes': eraserStrokes.map((s) => s.toJson()).toList(),
        'processedWithModel': processedWithModel,
      };

  factory ComicPageData.fromJson(Map<String, dynamic> json) {
    final bubbles = (json['bubbles'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(ComicBubble.fromJson)
        .toList();
    final strokes = (json['eraserStrokes'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(EraserStroke.fromJson)
        .toList();
    return ComicPageData(
      pageIndex: (json['pageIndex'] as num?)?.toInt() ?? 0,
      pageName: (json['pageName'] as String?) ?? '',
      bubbles: bubbles,
      eraserStrokes: strokes,
      processedWithModel: (json['processedWithModel'] as String?) ?? '',
    );
  }
}

/// Non-destructive `.comicsub.json` sidecar file storing all detected bubbles,
/// translations, overrides, and reading progress without touching source images.
class ComicSidecar {
  const ComicSidecar({
    this.schemaVersion = AppConstants.sidecarSchemaVersion,
    required this.comicId,
    required this.title,
    required this.sourcePath,
    required this.format,
    this.readingMode = ReadingMode.horizontalRtl,
    this.lastPageIndex = 0,
    this.pages = const {},
    this.updatedAtIso = '',
  });

  final int schemaVersion;
  final String comicId;
  final String title;
  final String sourcePath;
  final ComicFormat format;
  final ReadingMode readingMode;
  final int lastPageIndex;
  final Map<int, ComicPageData> pages;
  final String updatedAtIso;

  List<ComicBubble> get allBubbles {
    final keys = pages.keys.toList()..sort();
    final out = <ComicBubble>[];
    for (final k in keys) {
      out.addAll(pages[k]?.bubbles ?? const []);
    }
    return out;
  }

  ComicSidecar copyWith({
    int? schemaVersion,
    String? comicId,
    String? title,
    String? sourcePath,
    ComicFormat? format,
    ReadingMode? readingMode,
    int? lastPageIndex,
    Map<int, ComicPageData>? pages,
    String? updatedAtIso,
  }) {
    return ComicSidecar(
      schemaVersion: schemaVersion ?? this.schemaVersion,
      comicId: comicId ?? this.comicId,
      title: title ?? this.title,
      sourcePath: sourcePath ?? this.sourcePath,
      format: format ?? this.format,
      readingMode: readingMode ?? this.readingMode,
      lastPageIndex: lastPageIndex ?? this.lastPageIndex,
      pages: pages ?? this.pages,
      updatedAtIso: updatedAtIso ?? this.updatedAtIso,
    );
  }

  Map<String, dynamic> toJson() => {
        'schemaVersion': schemaVersion,
        'comicId': comicId,
        'title': title,
        'sourcePath': sourcePath,
        'format': format.id,
        'readingMode': readingMode.id,
        'lastPageIndex': lastPageIndex,
        'updatedAtIso': updatedAtIso,
        'pages': {
          for (final entry in pages.entries)
            entry.key.toString(): entry.value.toJson(),
        },
      };

  factory ComicSidecar.fromJson(Map<String, dynamic> json) {
    final rawPages = json['pages'];
    final pages = <int, ComicPageData>{};
    if (rawPages is Map<String, dynamic>) {
      for (final entry in rawPages.entries) {
        final idx = int.tryParse(entry.key);
        if (idx != null && entry.value is Map<String, dynamic>) {
          pages[idx] =
              ComicPageData.fromJson(entry.value as Map<String, dynamic>);
        }
      }
    }
    return ComicSidecar(
      schemaVersion:
          (json['schemaVersion'] as num?)?.toInt() ??
              AppConstants.sidecarSchemaVersion,
      comicId: (json['comicId'] as String?) ?? '',
      title: (json['title'] as String?) ?? '',
      sourcePath: (json['sourcePath'] as String?) ?? '',
      format: ComicFormat.fromId(json['format'] as String?),
      readingMode: ReadingMode.fromId(json['readingMode'] as String?),
      lastPageIndex: (json['lastPageIndex'] as num?)?.toInt() ?? 0,
      pages: pages,
      updatedAtIso: (json['updatedAtIso'] as String?) ?? '',
    );
  }
}

/// Library entry metadata displayed on the Home/Library screen.
class ComicLibraryItem {
  const ComicLibraryItem({
    required this.id,
    required this.title,
    required this.sourcePath,
    required this.format,
    required this.pageCount,
    this.lastPageIndex = 0,
    this.readingMode = ReadingMode.horizontalRtl,
    this.lastOpenedIso = '',
  });

  final String id;
  final String title;
  final String sourcePath;
  final ComicFormat format;
  final int pageCount;
  final int lastPageIndex;
  final ReadingMode readingMode;
  final String lastOpenedIso;

  ComicLibraryItem copyWith({
    int? lastPageIndex,
    ReadingMode? readingMode,
    String? lastOpenedIso,
    int? pageCount,
  }) {
    return ComicLibraryItem(
      id: id,
      title: title,
      sourcePath: sourcePath,
      format: format,
      pageCount: pageCount ?? this.pageCount,
      lastPageIndex: lastPageIndex ?? this.lastPageIndex,
      readingMode: readingMode ?? this.readingMode,
      lastOpenedIso: lastOpenedIso ?? this.lastOpenedIso,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'sourcePath': sourcePath,
        'format': format.id,
        'pageCount': pageCount,
        'lastPageIndex': lastPageIndex,
        'readingMode': readingMode.id,
        'lastOpenedIso': lastOpenedIso,
      };

  factory ComicLibraryItem.fromJson(Map<String, dynamic> json) {
    return ComicLibraryItem(
      id: (json['id'] as String?) ?? '',
      title: (json['title'] as String?) ?? 'کمیک',
      sourcePath: (json['sourcePath'] as String?) ?? '',
      format: ComicFormat.fromId(json['format'] as String?),
      pageCount: (json['pageCount'] as num?)?.toInt() ?? 0,
      lastPageIndex: (json['lastPageIndex'] as num?)?.toInt() ?? 0,
      readingMode: ReadingMode.fromId(json['readingMode'] as String?),
      lastOpenedIso: (json['lastOpenedIso'] as String?) ?? '',
    );
  }
}

/// Rate-limit pacing profile for Gemini API chapter translation.
enum TranslationPacingPreset {
  safeFree(
    'safe_free',
    'رایگان / امن',
    '۲۸ حباب در بسته • ۶.۵ ثانیه فاصله',
    maxBubbles: 28,
    maxChars: 3400,
    delayMs: 6500,
  ),
  balanced(
    'balanced',
    'متعادل (پیشنهادی)',
    '۳۲ حباب در بسته • ۴.۵ ثانیه فاصله',
    maxBubbles: 32,
    maxChars: 4000,
    delayMs: 4500,
  ),
  fastPaid(
    'fast_paid',
    'سریع (کلید پولی)',
    '۴۵ حباب در بسته • ۱.۲ ثانیه فاصله',
    maxBubbles: 45,
    maxChars: 5500,
    delayMs: 1200,
  );

  const TranslationPacingPreset(
    this.id,
    this.labelFa,
    this.subtitleFa, {
    required this.maxBubbles,
    required this.maxChars,
    required this.delayMs,
  });

  final String id;
  final String labelFa;
  final String subtitleFa;
  final int maxBubbles;
  final int maxChars;
  final int delayMs;

  Duration get delay => Duration(milliseconds: delayMs);

  static TranslationPacingPreset fromId(String? id) {
    for (final p in values) {
      if (p.id == id) return p;
    }
    return TranslationPacingPreset.balanced;
  }
}

/// Non-secret user preferences persisted locally (API key is stored separately
/// in Android Keystore AES-256-GCM).
class AppSettings {
  const AppSettings({
    this.themeId = 'obsidian_amber',
    this.geminiModel = AppConstants.defaultGeminiModel,
    this.translationPacing = TranslationPacingPreset.balanced,
    this.confidenceThreshold = AppConstants.defaultConfidenceThreshold,
    this.iouThreshold = AppConstants.defaultIouThreshold,
    this.lookaheadPages = AppConstants.defaultLookaheadPages,
    this.defaultReadingMode = ReadingMode.horizontalRtl,
    this.customModelPath = '',
    this.onboardingDismissed = false,
  });

  final String themeId;
  final String geminiModel;
  final TranslationPacingPreset translationPacing;
  final double confidenceThreshold;
  final double iouThreshold;
  final int lookaheadPages;
  final ReadingMode defaultReadingMode;
  final String customModelPath;
  final bool onboardingDismissed;

  AppSettings copyWith({
    String? themeId,
    String? geminiModel,
    TranslationPacingPreset? translationPacing,
    double? confidenceThreshold,
    double? iouThreshold,
    int? lookaheadPages,
    ReadingMode? defaultReadingMode,
    String? customModelPath,
    bool? onboardingDismissed,
  }) {
    return AppSettings(
      themeId: themeId ?? this.themeId,
      geminiModel: geminiModel ?? this.geminiModel,
      translationPacing: translationPacing ?? this.translationPacing,
      confidenceThreshold: confidenceThreshold ?? this.confidenceThreshold,
      iouThreshold: iouThreshold ?? this.iouThreshold,
      lookaheadPages: lookaheadPages ?? this.lookaheadPages,
      defaultReadingMode: defaultReadingMode ?? this.defaultReadingMode,
      customModelPath: customModelPath ?? this.customModelPath,
      onboardingDismissed: onboardingDismissed ?? this.onboardingDismissed,
    );
  }

  Map<String, dynamic> toJson() => {
        'themeId': themeId,
        'geminiModel': geminiModel,
        'translationPacing': translationPacing.id,
        'confidenceThreshold': confidenceThreshold,
        'iouThreshold': iouThreshold,
        'lookaheadPages': lookaheadPages,
        'defaultReadingMode': defaultReadingMode.id,
        'customModelPath': customModelPath,
        'onboardingDismissed': onboardingDismissed,
      };

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    return AppSettings(
      themeId: (json['themeId'] as String?) ?? 'obsidian_amber',
      geminiModel:
          (json['geminiModel'] as String?) ?? AppConstants.defaultGeminiModel,
      translationPacing: TranslationPacingPreset.fromId(
        json['translationPacing'] as String?,
      ),
      confidenceThreshold: ((json['confidenceThreshold'] as num?)?.toDouble() ??
              AppConstants.defaultConfidenceThreshold)
          .clamp(0.10, 0.90),
      iouThreshold: ((json['iouThreshold'] as num?)?.toDouble() ??
              AppConstants.defaultIouThreshold)
          .clamp(0.15, 0.85),
      lookaheadPages:
          ((json['lookaheadPages'] as num?)?.toInt() ??
                  AppConstants.defaultLookaheadPages)
              .clamp(1, 5),
      defaultReadingMode: ReadingMode.fromId(json['defaultReadingMode'] as String?),
      customModelPath: (json['customModelPath'] as String?) ?? '',
      onboardingDismissed: (json['onboardingDismissed'] as bool?) ?? false,
    );
  }
}
