import 'package:material_ui/material_ui.dart';

import '../../core/constants.dart';
import '../../core/platform_bridge.dart';
import '../../core/security/path_security.dart';
import '../../core/security/secure_storage.dart';
import '../../core/theme/app_theme.dart';
import '../../models/comic_models.dart';
import '../../services/bubble_detector.dart';

/// 100% Persian RTL settings screen for:
/// - Gemini API Key (Android Keystore AES-256-GCM)
/// - Optional `.onnx` bubble detector model loader
/// - 3 professional dark theme presets
/// - Detection threshold / NMS / lookahead cache tuning
/// - Clear Temp Cache button
/// - Strict privacy & security summary
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.settings,
    required this.secureStorage,
    required this.platformBridge,
    required this.bubbleDetector,
    required this.onSettingsChanged,
  });

  final AppSettings settings;
  final SecureStorage secureStorage;
  final PlatformBridge platformBridge;
  final BubbleDetector bubbleDetector;
  final ValueChanged<AppSettings> onSettingsChanged;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final TextEditingController _apiKeyController = TextEditingController();
  late AppSettings _settings;
  String _maskedKey = '';
  bool _isHardwareBacked = false;
  String _backendInfo = 'classical-cv-fallback';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _settings = widget.settings;
    _loadStatus();
  }

  @override
  void dispose() {
    _apiKeyController.dispose();
    super.dispose();
  }

  Future<void> _loadStatus() async {
    final key = await widget.secureStorage.readGeminiApiKey();
    final hw = await widget.secureStorage.isHardwareBacked;
    final backend = await widget.bubbleDetector.getActiveBackendName();
    if (!mounted) return;
    setState(() {
      _maskedKey = key == null ? '' : PathSecurity.maskSecret(key);
      _isHardwareBacked = hw;
      _backendInfo = backend;
    });
  }

  void _updateSettings(AppSettings updated) {
    setState(() => _settings = updated);
    widget.onSettingsChanged(updated);
  }

  Future<void> _saveApiKey() async {
    final key = _apiKeyController.text.trim();
    if (key.isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.secureStorage.saveGeminiApiKey(key);
      _apiKeyController.clear();
      await _loadStatus();
      _showSnack('کلید Gemini API به‌صورت امن ذخیره شد.');
    } catch (_) {
      _showSnack('ذخیره کلید با خطا مواجه شد.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteApiKey() async {
    await widget.secureStorage.deleteGeminiApiKey();
    await _loadStatus();
    _showSnack('کلید Gemini API حذف شد.');
  }

  Future<void> _pickOnnxModel() async {
    final picked = await widget.platformBridge.pickModelFile();
    if (picked == null || picked.isEmpty) {
      _showSnack('مدلی انتخاب نشد. فایل باید پسوند .onnx داشته باشد.');
      return;
    }
    setState(() => _busy = true);
    try {
      final loaded = await widget.bubbleDetector.loadModel(modelPath: picked);
      _updateSettings(_settings.copyWith(customModelPath: picked));
      await _loadStatus();
      _showSnack(
        loaded
            ? 'مدل ONNX با موفقیت بارگذاری و فعال شد.'
            : 'فایل انتخاب شد اما بارگذاری ONNX انجام نشد. حالت پشتیبان فعال است.',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clearCache() async {
    setState(() => _busy = true);
    try {
      final freedBytes = await widget.platformBridge.clearTempCache();
      final mb = freedBytes / (1024 * 1024);
      final label = mb >= 1.0
          ? '${mb.toStringAsFixed(1)} مگابایت'
          : '${(freedBytes / 1024).round()} کیلوبایت';
      _showSnack('حافظه موقت پاک شد ($label آزاد شد).');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final preset = AppThemePreset.fromId(_settings.themeId);

    return Scaffold(
      appBar: AppBar(title: const Text('تنظیمات')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // Privacy Summary Banner
          _SectionCard(
            preset: preset,
            title: 'حریم خصوصی و امنیت',
            icon: Icons.verified_user_outlined,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '• تصاویر و صفحات کمیک هرگز از دستگاه خارج نمی‌شوند.\n'
                  '• تشخیص بالون، OCR، پاک‌سازی و حروف‌چینی فارسی کاملاً آفلاین است.\n'
                  '• فقط متن انگلیسی استخراج‌شده از طریق HTTPS (با هدر x-goog-api-key) برای ترجمه به Gemini API ارسال می‌شود.\n'
                  '• بدون هیچ‌گونه آمارگیری، ردیاب یا ترافیک HTTP ناامن.',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.75,
                    color: preset.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Gemini API Key
          _SectionCard(
            preset: preset,
            title: 'کلید Gemini API (فقط ترجمه متن)',
            icon: Icons.key_rounded,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      _isHardwareBacked ? Icons.lock_rounded : Icons.lock_outline,
                      size: 15,
                      color: preset.success,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _isHardwareBacked
                            ? 'رمزنگاری سخت‌افزاری Android Keystore (AES-256-GCM)'
                            : 'نگهداری امن در حافظه محلی (روی اندروید با Keystore رمز می‌شود)',
                        style: TextStyle(fontSize: 11.5, color: preset.textSecondary),
                      ),
                    ),
                  ],
                ),
                if (_maskedKey.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: preset.primaryContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _maskedKey,
                            textDirection: TextDirection.ltr,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: preset.textPrimary,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: Icon(Icons.delete_outline, color: preset.danger, size: 18),
                          tooltip: 'حذف کلید',
                          onPressed: _deleteApiKey,
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                TextField(
                  controller: _apiKeyController,
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  textDirection: TextDirection.ltr,
                  decoration: const InputDecoration(
                    hintText: 'AIza...',
                    labelText: 'کلید شخصی Gemini',
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton(
                        onPressed: _busy ? null : _saveApiKey,
                        style: FilledButton.styleFrom(
                          backgroundColor: preset.primary,
                          foregroundColor: preset.onPrimary,
                        ),
                        child: const Text('ذخیره امن کلید'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text('مدل ترجمه Gemini', style: TextStyle(fontSize: 12, color: preset.textSecondary)),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final model in const [
                      AppConstants.defaultGeminiModel,
                      'gemini-3.8-flash',
                      'gemini-4-hydrogen',
                    ])
                      ChoiceChip(
                        label: Text(model, textDirection: TextDirection.ltr),
                        selected: _settings.geminiModel == model,
                        onSelected: (_) => _updateSettings(
                          _settings.copyWith(geminiModel: model),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Text(
                  'سرعت ارسال و جلوگیری از محدودیت (Rate Limit)',
                  style: TextStyle(fontSize: 12, color: preset.textSecondary),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final pacing in TranslationPacingPreset.values)
                      ChoiceChip(
                        label: Text(pacing.labelFa),
                        selected: _settings.translationPacing == pacing,
                        onSelected: (_) => _updateSettings(
                          _settings.copyWith(translationPacing: pacing),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '${_settings.translationPacing.subtitleFa}\n'
                  '• متن‌های تکراری و علامت‌گذاری‌ها بدون مصرف سهمیه تکمیل می‌شوند و هر بسته بلافاصله ذخیره می‌شود.',
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.55,
                    color: preset.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // ONNX Bubble Detector
          _SectionCard(
            preset: preset,
            title: 'مدل تشخیص بالون (روی دستگاه)',
            icon: Icons.auto_awesome_mosaic_outlined,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'موتور فعال: $_backendInfo',
                  style: TextStyle(fontSize: 12.5, color: preset.primary),
                ),
                const SizedBox(height: 6),
                Text(
                  'می‌توانید فایل مدل YOLOv8n/YOLOv11n با پسوند .onnx (حدود ۵ تا ۱۵ مگابایت) را انتخاب کنید. در نبود مدل، الگوریتم پردازش تصویر داخلی فعال است.',
                  style: TextStyle(fontSize: 12, height: 1.6, color: preset.textSecondary),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _pickOnnxModel,
                  icon: const Icon(Icons.upload_file_rounded, size: 18),
                  label: const Text('انتخاب فایل مدل .onnx'),
                ),
                const SizedBox(height: 12),
                Text(
                  'آستانه اطمینان تشخیص: ${(_settings.confidenceThreshold * 100).round()}%',
                  style: TextStyle(fontSize: 12, color: preset.textSecondary),
                ),
                Slider(
                  value: _settings.confidenceThreshold,
                  min: 0.15,
                  max: 0.85,
                  divisions: 14,
                  onChanged: (v) => _updateSettings(
                    _settings.copyWith(confidenceThreshold: v),
                  ),
                ),
                Text(
                  'آستانه حذف هم‌پوشانی (NMS IoU): ${(_settings.iouThreshold * 100).round()}%',
                  style: TextStyle(fontSize: 12, color: preset.textSecondary),
                ),
                Slider(
                  value: _settings.iouThreshold,
                  min: 0.20,
                  max: 0.80,
                  divisions: 12,
                  onChanged: (v) => _updateSettings(
                    _settings.copyWith(iouThreshold: v),
                  ),
                ),
                Text(
                  'پیش‌بارگذاری صفحات بعدی (Lookahead Cache): ${_settings.lookaheadPages} صفحه',
                  style: TextStyle(fontSize: 12, color: preset.textSecondary),
                ),
                Slider(
                  value: _settings.lookaheadPages.toDouble(),
                  min: 1,
                  max: 5,
                  divisions: 4,
                  onChanged: (v) => _updateSettings(
                    _settings.copyWith(lookaheadPages: v.round()),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Themes
          _SectionCard(
            preset: preset,
            title: 'پوسته تاریک',
            icon: Icons.palette_outlined,
            child: Column(
              children: [
                for (final themeOption in AppThemePreset.values) ...[
                  _ThemeOptionTile(
                    option: themeOption,
                    selected: themeOption.id == _settings.themeId,
                    onTap: () => _updateSettings(
                      _settings.copyWith(themeId: themeOption.id),
                    ),
                  ),
                  if (themeOption != AppThemePreset.values.last)
                    const SizedBox(height: 8),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),

          // Default Reading Mode + Clear Cache
          _SectionCard(
            preset: preset,
            title: 'حالت مطالعه و حافظه موقت',
            icon: Icons.cleaning_services_outlined,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'حالت پیش‌فرض مطالعه',
                  style: TextStyle(fontSize: 12, color: preset.textSecondary),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final mode in ReadingMode.values)
                      ChoiceChip(
                        label: Text(mode.labelFa),
                        selected: _settings.defaultReadingMode == mode,
                        onSelected: (_) => _updateSettings(
                          _settings.copyWith(defaultReadingMode: mode),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _clearCache,
                    icon: const Icon(Icons.delete_sweep_outlined),
                    label: const Text('پاک‌سازی حافظه موقت (Clear Temp Cache)'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.preset,
    required this.title,
    required this.icon,
    required this.child,
  });

  final AppThemePreset preset;
  final String title;
  final IconData icon;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: preset.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: preset.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: preset.primary),
              const SizedBox(width: 8),
              Text(
                title,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  color: preset.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}

class _ThemeOptionTile extends StatelessWidget {
  const _ThemeOptionTile({
    required this.option,
    required this.selected,
    required this.onTap,
  });

  final AppThemePreset option;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: option.background,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? option.primary : option.border,
            width: selected ? 2 : 1,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                color: option.primary,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    option.titleFa,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: option.textPrimary,
                    ),
                  ),
                  Text(
                    option.subtitleFa,
                    textDirection: TextDirection.ltr,
                    style: TextStyle(fontSize: 11, color: option.textSecondary),
                  ),
                ],
              ),
            ),
            if (selected)
              Icon(Icons.check_circle_rounded, color: option.primary, size: 20),
          ],
        ),
      ),
    );
  }
}
