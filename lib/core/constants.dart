/// Application-wide constants for ComicSub.
class AppConstants {
  AppConstants._();

  static const String appName = 'ComicSub';
  static const String appNameFa = 'کمیک‌ساب';
  static const String sidecarExtension = '.comicsub.json';
  static const int sidecarSchemaVersion = 1;

  // Platform channel names (match native Android Kotlin MainActivity)
  static const String keystoreChannel = 'dev.comicsub/keystore';
  static const String storageChannel = 'dev.comicsub/storage';
  static const String archiveChannel = 'dev.comicsub/archive';
  static const String ocrChannel = 'dev.comicsub/ocr';
  static const String detectorChannel = 'dev.comicsub/detector';

  // Supported comic formats
  static const Set<String> imageExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
  };
  static const Set<String> archiveExtensions = {
    '.cbz',
    '.cbr',
    '.pdf',
  };

  // Pipeline & memory safety bounds
  static const int defaultLookaheadPages = 3;
  static const int maxInferenceDimension = 1280;
  static const int maxThumbnailDimension = 360;
  static const int maxRenderDimension = 2048;

  // Archive security limits (anti-Zip-Bomb)
  static const int maxArchiveEntries = 2000;
  static const int maxSingleEntryBytes = 40 * 1024 * 1024; // 40 MB per page
  static const int maxTotalUncompressedBytes = 800 * 1024 * 1024; // 800 MB total

  // Default detector parameters
  static const double defaultConfidenceThreshold = 0.35;
  static const double defaultIouThreshold = 0.45;
  static const int defaultModelInputSize = 640;

  // OCR crop preprocessing
  static const double ocrCropPaddingRatio = 0.08;
  static const int ocrTargetMinHeightPx = 120;
  static const double ocrUpscaleFactor = 2.0;

  // Gemini API (strictly HTTPS, text-only payload)
  static const String geminiApiHost = 'generativelanguage.googleapis.com';
  static const String defaultGeminiModel = 'gemini-3.5-flash-lite';
  static const int geminiMaxCharsPerBatch = 4000;
  static const int geminiMaxBubblesPerBatch = 32;
  static const int geminiContextTailSize = 3;
  static const Duration geminiBatchDelay = Duration(milliseconds: 4500);
  static const Duration geminiMaxBackoffDelay = Duration(seconds: 75);
  static const int geminiMaxRateLimitRetries = 3;
  static const Duration geminiTimeout = Duration(seconds: 60);

  // Fonts bundled offline
  static const String fontDialogue = 'Vazirmatn';
  static const String fontShout = 'Lalezar';
}
