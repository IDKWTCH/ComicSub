import 'package:material_ui/material_ui.dart';

import 'core/platform_bridge.dart';
import 'core/security/secure_storage.dart';
import 'core/theme/app_theme.dart';
import 'models/comic_models.dart';
import 'services/archive_reader.dart';
import 'services/bubble_detector.dart';
import 'services/gemini_translation_service.dart';
import 'services/ocr_service.dart';
import 'services/sidecar_repository.dart';
import 'ui/screens/library_screen.dart';

class ComicSubApp extends StatefulWidget {
  const ComicSubApp({
    super.key,
    required this.initialSettings,
    required this.sidecarRepository,
    required this.secureStorage,
    required this.platformBridge,
  });

  final AppSettings initialSettings;
  final SidecarRepository sidecarRepository;
  final SecureStorage secureStorage;
  final PlatformBridge platformBridge;

  @override
  State<ComicSubApp> createState() => _ComicSubAppState();
}

class _ComicSubAppState extends State<ComicSubApp> {
  late AppSettings _settings;
  final ArchiveReader _archiveReader = ArchiveReader();
  final BubbleDetector _bubbleDetector = BubbleDetector();
  final OcrService _ocrService = OcrService();
  final GeminiTranslationService _translationService =
      GeminiTranslationService();

  @override
  void initState() {
    super.initState();
    _settings = widget.initialSettings;
  }

  @override
  void dispose() {
    _translationService.dispose();
    super.dispose();
  }

  Future<void> _onSettingsChanged(AppSettings updated) async {
    setState(() => _settings = updated);
    await widget.sidecarRepository.saveSettings(updated);
  }

  @override
  Widget build(BuildContext context) {
    final preset = AppThemePreset.fromId(_settings.themeId);

    return MaterialApp(
      title: 'کمیک‌ساب - ComicSub',
      debugShowCheckedModeBanner: false,
      locale: const Locale('fa', 'IR'),
      supportedLocales: const [Locale('fa', 'IR'), Locale('en', 'US')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: preset.toThemeData(),
      builder: (context, child) {
        return Directionality(
          textDirection: TextDirection.rtl,
          child: child ?? const SizedBox.shrink(),
        );
      },
      home: LibraryScreen(
        settings: _settings,
        onSettingsChanged: _onSettingsChanged,
        secureStorage: widget.secureStorage,
        platformBridge: widget.platformBridge,
        sidecarRepository: widget.sidecarRepository,
        archiveReader: _archiveReader,
        bubbleDetector: _bubbleDetector,
        ocrService: _ocrService,
        translationService: _translationService,
      ),
    );
  }
}
