import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/platform_bridge.dart';
import '../../core/security/secure_storage.dart';
import '../../core/theme/app_theme.dart';
import '../../models/comic_models.dart';
import '../../services/archive_reader.dart';
import '../../services/bubble_detector.dart';
import '../../services/gemini_translation_service.dart';
import '../../services/ocr_service.dart';
import '../../services/processing_pipeline.dart';
import '../../services/sidecar_repository.dart';
import '../widgets/onboarding_card.dart';
import 'reader_screen.dart';
import 'settings_screen.dart';

/// Main 100% Persian RTL library screen.
class LibraryScreen extends StatefulWidget {
  const LibraryScreen({
    super.key,
    required this.settings,
    required this.onSettingsChanged,
    required this.secureStorage,
    required this.platformBridge,
    required this.sidecarRepository,
    required this.archiveReader,
    required this.bubbleDetector,
    required this.ocrService,
    required this.translationService,
  });

  final AppSettings settings;
  final ValueChanged<AppSettings> onSettingsChanged;
  final SecureStorage secureStorage;
  final PlatformBridge platformBridge;
  final SidecarRepository sidecarRepository;
  final ArchiveReader archiveReader;
  final BubbleDetector bubbleDetector;
  final OcrService ocrService;
  final GeminiTranslationService translationService;

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  List<ComicLibraryItem> _items = [];
  bool _hasApiKey = false;
  bool _hasPermission = true;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    widget.platformBridge.setExternalFileHandler((path) {
      if (mounted) {
        _addAndOpenPath(path);
      }
    });
    _loadInitial();
  }

  @override
  void dispose() {
    widget.platformBridge.setExternalFileHandler(null);
    super.dispose();
  }

  Future<void> _loadInitial() async {
    final items = await widget.sidecarRepository.loadLibrary();
    final hasKey = await widget.secureStorage.hasGeminiApiKey();
    final hasPerm = await widget.platformBridge.hasAllFilesPermission();
    final intentFile = await widget.platformBridge.getInitialIntentFile();
    if (!mounted) return;
    setState(() {
      _items = items;
      _hasApiKey = hasKey;
      _hasPermission = hasPerm;
      _loading = false;
    });
    if (intentFile != null && intentFile.isNotEmpty) {
      await _addAndOpenPath(intentFile);
    }
  }

  Future<void> _openComicFile() async {
    final picked = await widget.platformBridge.pickComicFile();
    if (picked != null && picked.isNotEmpty) {
      await _addAndOpenPath(picked);
      return;
    }
    // Desktop fallback or cancelled picker -> offer direct path input dialog.
    if (!Platform.isAndroid && mounted) {
      await _showPathDialog(isFolder: false);
    }
  }

  Future<void> _openComicFolder() async {
    final picked = await widget.platformBridge.pickComicFolder();
    if (picked != null && picked.isNotEmpty) {
      await _addAndOpenPath(picked, forceFolder: true);
      return;
    }
    if (!Platform.isAndroid && mounted) {
      await _showPathDialog(isFolder: true);
    }
  }

  Future<void> _showPathDialog({required bool isFolder}) async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isFolder ? 'مسیر پوشه کمیک' : 'مسیر فایل کمیک'),
        content: TextField(
          controller: controller,
          textDirection: TextDirection.ltr,
          decoration: InputDecoration(
            hintText: isFolder ? r'C:\Comics\Chapter1' : r'C:\Comics\issue1.cbz',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('انصراف'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('باز کردن'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result != null && result.isNotEmpty) {
      await _addAndOpenPath(result, forceFolder: isFolder);
    }
  }

  Future<void> _addAndOpenPath(String path, {bool forceFolder = false}) async {
    final format = forceFolder
        ? ComicFormat.folder
        : (ComicFormat.fromPath(path) ?? ComicFormat.cbz);
    final id = SidecarRepository.computeComicId(path);
    final rawTitle = format == ComicFormat.folder
        ? p.basename(path)
        : p.basenameWithoutExtension(path);
    final title = rawTitle.replaceAll('_', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

    var existingIndex = _items.indexWhere((e) => e.id == id);
    final item = existingIndex >= 0
        ? _items[existingIndex]
        : ComicLibraryItem(
            id: id,
            title: title.isEmpty ? 'کمیک' : title,
            sourcePath: path,
            format: format,
            pageCount: 0,
            readingMode: widget.settings.defaultReadingMode,
            lastOpenedIso: DateTime.now().toUtc().toIso8601String(),
          );

    if (existingIndex < 0) {
      final updated = [item, ..._items];
      setState(() => _items = updated);
      await widget.sidecarRepository.saveLibrary(updated);
    }

    if (!mounted) return;
    await _openReader(item);
  }

  Future<void> _openReader(ComicLibraryItem item) async {
    final pipeline = ProcessingPipeline(
      archiveReader: widget.archiveReader,
      bubbleDetector: widget.bubbleDetector,
      ocrService: widget.ocrService,
    );
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ReaderScreen(
          item: item,
          settings: widget.settings,
          archiveReader: widget.archiveReader,
          pipeline: pipeline,
          sidecarRepository: widget.sidecarRepository,
          secureStorage: widget.secureStorage,
          translationService: widget.translationService,
          onProgressUpdated: (updatedItem) async {
            final next = _items
                .map((e) => e.id == updatedItem.id ? updatedItem : e)
                .toList();
            if (mounted) setState(() => _items = next);
            await widget.sidecarRepository.saveLibrary(next);
          },
        ),
      ),
    );
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsScreen(
          settings: widget.settings,
          secureStorage: widget.secureStorage,
          platformBridge: widget.platformBridge,
          bubbleDetector: widget.bubbleDetector,
          onSettingsChanged: widget.onSettingsChanged,
        ),
      ),
    );
    final hasKey = await widget.secureStorage.hasGeminiApiKey();
    if (mounted) setState(() => _hasApiKey = hasKey);
  }

  Future<void> _removeItem(ComicLibraryItem item) async {
    final next = _items.where((e) => e.id != item.id).toList();
    setState(() => _items = next);
    await widget.sidecarRepository.saveLibrary(next);
  }

  @override
  Widget build(BuildContext context) {
    final preset = AppThemePreset.fromId(widget.settings.themeId);

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: preset.primaryContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(Icons.auto_stories_rounded, color: preset.primary, size: 20),
            ),
            const SizedBox(width: 10),
            const Text('کمیک‌ساب'),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'تنظیمات',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _openSettings,
          ),
        ],
      ),
      body: _loading
          ? Center(child: CircularProgressIndicator(color: preset.primary))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (!widget.settings.onboardingDismissed)
                  OnboardingCard(
                    preset: preset,
                    hasApiKey: _hasApiKey,
                    hasOnnxModel: widget.settings.customModelPath.isNotEmpty,
                    onOpenSettings: _openSettings,
                    onDismiss: () => widget.onSettingsChanged(
                      widget.settings.copyWith(onboardingDismissed: true),
                    ),
                  ),

                if (Platform.isAndroid && !_hasPermission)
                  Container(
                    margin: const EdgeInsets.only(bottom: 14),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: preset.surface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: preset.border),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.folder_open_rounded, color: preset.primary),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'برای خواندن مستقیم آرشیوها بدون کپی در حافظه موقت، دسترسی فایل‌ها را فعال کنید.',
                            style: TextStyle(fontSize: 12, color: preset.textSecondary),
                          ),
                        ),
                        TextButton(
                          onPressed: () async {
                            final granted =
                                await widget.platformBridge.requestAllFilesPermission();
                            if (mounted) setState(() => _hasPermission = granted);
                          },
                          child: const Text('فعال‌سازی'),
                        ),
                      ],
                    ),
                  ),

                // Primary Open Actions
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _openComicFile,
                        style: FilledButton.styleFrom(
                          backgroundColor: preset.primary,
                          foregroundColor: preset.onPrimary,
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                        icon: const Icon(Icons.file_open_outlined, size: 19),
                        label: const Text(
                          'باز کردن فایل',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _openComicFolder,
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          side: BorderSide(color: preset.border),
                        ),
                        icon: const Icon(Icons.folder_outlined, size: 19),
                        label: const Text(
                          'باز کردن پوشه',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  children: [
                    for (final label in const ['CBZ', 'CBR', 'PDF', 'JPG/PNG/WEBP'])
                      Chip(
                        visualDensity: VisualDensity.compact,
                        label: Text(label, textDirection: TextDirection.ltr),
                      ),
                  ],
                ),
                const SizedBox(height: 20),

                Text(
                  'کتابخانه اخیر',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: preset.textPrimary,
                  ),
                ),
                const SizedBox(height: 10),

                if (_items.isEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 42, horizontal: 20),
                    decoration: BoxDecoration(
                      color: preset.surface,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: preset.border),
                    ),
                    child: Column(
                      children: [
                        Icon(Icons.menu_book_outlined, size: 42, color: preset.textSecondary),
                        const SizedBox(height: 12),
                        Text(
                          'هنوز کمیکی اضافه نکرده‌اید',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: preset.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'یک فایل CBZ، CBR، PDF یا پوشه تصاویر انتخاب کنید تا خواندن و ترجمه هوشمند فارسی شروع شود.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12.5, height: 1.6, color: preset.textSecondary),
                        ),
                      ],
                    ),
                  )
                else
                  for (final item in _items)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: InkWell(
                        onTap: () => _openReader(item),
                        borderRadius: BorderRadius.circular(14),
                        child: Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: preset.surface,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: preset.border),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 44,
                                height: 56,
                                decoration: BoxDecoration(
                                  color: preset.primaryContainer,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  item.format.label,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color: preset.primary,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700,
                                        color: preset.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      item.pageCount > 0
                                          ? 'آخرین صفحه: ${item.lastPageIndex + 1} از ${item.pageCount}'
                                          : item.readingMode.labelFa,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: preset.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                icon: Icon(Icons.close, size: 18, color: preset.textSecondary),
                                tooltip: 'حذف از فهرست',
                                onPressed: () => _removeItem(item),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
              ],
            ),
    );
  }
}
