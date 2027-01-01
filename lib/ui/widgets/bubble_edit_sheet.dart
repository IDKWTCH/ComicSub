import 'package:material_ui/material_ui.dart';

import '../../core/constants.dart';
import '../../core/theme/app_theme.dart';
import '../../models/comic_models.dart';

/// Lightweight bottom sheet allowing manual per-bubble editing of Persian/English
/// text, font family (`Vazirmatn`/`Lalezar`), font size override, background fill
/// color, inner padding, position/size nudges, or deletion.
class BubbleEditSheet extends StatefulWidget {
  const BubbleEditSheet({
    super.key,
    required this.bubble,
    required this.preset,
    required this.onSave,
    required this.onDelete,
  });

  final ComicBubble bubble;
  final AppThemePreset preset;
  final ValueChanged<ComicBubble> onSave;
  final VoidCallback onDelete;

  @override
  State<BubbleEditSheet> createState() => _BubbleEditSheetState();
}

class _BubbleEditSheetState extends State<BubbleEditSheet> {
  late final TextEditingController _faController;
  late final TextEditingController _enController;
  late String _fontFamily;
  late int _bgColorArgb;
  late int _textColorArgb;
  late double _paddingRatio;
  late double? _fontSizeOverride;
  late NormalizedRect _rect;
  late BubbleType _type;
  late BubbleShape _shape;

  static const List<int> _fillPalette = [
    0xFFFFFFFF, // Classic White
    0xFFF4EFE4, // Warm Paper
    0xFFFEF3C7, // Caption Cream
    0xFF1A1A1F, // Dark Bubble
    0xFFE8EEF5, // Soft Ice
  ];

  @override
  void initState() {
    super.initState();
    _faController = TextEditingController(text: widget.bubble.translatedText);
    _enController = TextEditingController(text: widget.bubble.originalText);
    _fontFamily = widget.bubble.fontFamily;
    _bgColorArgb = widget.bubble.backgroundColorArgb;
    _textColorArgb = widget.bubble.textColorArgb;
    _paddingRatio = widget.bubble.innerPaddingRatio;
    _fontSizeOverride = widget.bubble.fontSizeOverride;
    _rect = widget.bubble.rect;
    _type = widget.bubble.type;
    _shape = widget.bubble.shape;
  }

  @override
  void dispose() {
    _faController.dispose();
    _enController.dispose();
    super.dispose();
  }

  void _pickFill(int argb) {
    final r = (argb >> 16) & 0xFF;
    final g = (argb >> 8) & 0xFF;
    final b = argb & 0xFF;
    final lum = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0;
    setState(() {
      _bgColorArgb = argb;
      _textColorArgb = lum < 0.45 ? 0xFFF5F3EE : 0xFF141414;
    });
  }

  void _commit() {
    widget.onSave(
      widget.bubble.copyWith(
        originalText: _enController.text.trim(),
        translatedText: _faController.text.trim(),
        fontFamily: _fontFamily,
        isShout: _fontFamily == AppConstants.fontShout,
        backgroundColorArgb: _bgColorArgb,
        textColorArgb: _textColorArgb,
        innerPaddingRatio: _paddingRatio,
        fontSizeOverride: _fontSizeOverride,
        clearFontSizeOverride: _fontSizeOverride == null,
        rect: _rect,
        type: _type,
        shape: _shape,
        translationFailed: false,
        manualOverride: true,
      ),
    );
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.preset;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 38,
                height: 4,
                margin: const EdgeInsets.only(bottom: 14),
                decoration: BoxDecoration(
                  color: p.border,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Row(
              children: [
                Text(
                  'ویرایش بالون #${widget.bubble.readingOrder + 1}',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: p.textPrimary,
                  ),
                ),
                const Spacer(),
                IconButton(
                  onPressed: () {
                    Navigator.of(context).pop();
                    widget.onDelete();
                  },
                  icon: Icon(Icons.delete_outline, color: p.danger, size: 20),
                  tooltip: 'حذف بالون',
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text('متن فارسی', style: TextStyle(fontSize: 12, color: p.textSecondary)),
            const SizedBox(height: 6),
            TextField(
              controller: _faController,
              maxLines: 3,
              textDirection: TextDirection.rtl,
              decoration: const InputDecoration(hintText: 'ترجمه فارسی را وارد یا ویرایش کنید...'),
            ),
            const SizedBox(height: 12),
            Text('متن اصلی انگلیسی (OCR)', style: TextStyle(fontSize: 12, color: p.textSecondary)),
            const SizedBox(height: 6),
            TextField(
              controller: _enController,
              maxLines: 2,
              textDirection: TextDirection.ltr,
              style: const TextStyle(fontSize: 13),
              decoration: const InputDecoration(hintText: 'Original English text...'),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                ChoiceChip(
                  label: const Text('دیالوگ (وزیرمتن)'),
                  selected: _fontFamily == AppConstants.fontDialogue,
                  onSelected: (_) => setState(() => _fontFamily = AppConstants.fontDialogue),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  label: const Text(
                    'فریاد (لاله‌زار)',
                    style: TextStyle(fontFamily: AppConstants.fontShout),
                  ),
                  selected: _fontFamily == AppConstants.fontShout,
                  onSelected: (_) => setState(() => _fontFamily = AppConstants.fontShout),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text('شکل بالون', style: TextStyle(fontSize: 12, color: p.textSecondary)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final option in BubbleShape.values)
                  ChoiceChip(
                    label: Text(option.labelFa),
                    selected: _shape == option,
                    onSelected: (_) => setState(() {
                      _shape = option;
                      if (option == BubbleShape.rect) {
                        _type = BubbleType.narrationBox;
                      } else if (option == BubbleShape.ellipse) {
                        _type = BubbleType.speechBubble;
                      }
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            Text('رنگ پس‌زمینه بالون', style: TextStyle(fontSize: 12, color: p.textSecondary)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 10,
              children: [
                for (final argb in _fillPalette)
                  GestureDetector(
                    onTap: () => _pickFill(argb),
                    child: Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: Color(argb),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: _bgColorArgb == argb ? p.primary : p.border,
                          width: _bgColorArgb == argb ? 2.5 : 1,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Text(
                  'فاصله داخلی: ${(_paddingRatio * 100).round()}%',
                  style: TextStyle(fontSize: 12, color: p.textSecondary),
                ),
                Expanded(
                  child: Slider(
                    value: _paddingRatio,
                    min: 0.04,
                    max: 0.24,
                    onChanged: (v) => setState(() => _paddingRatio = v),
                  ),
                ),
              ],
            ),
            Row(
              children: [
                Text(
                  _fontSizeOverride == null
                      ? 'اندازه فونت: خودکار'
                      : 'اندازه فونت: ${_fontSizeOverride!.round()}',
                  style: TextStyle(fontSize: 12, color: p.textSecondary),
                ),
                Expanded(
                  child: Slider(
                    value: _fontSizeOverride ?? 14.0,
                    min: 6.0,
                    max: 36.0,
                    onChanged: (v) => setState(() => _fontSizeOverride = v),
                  ),
                ),
                if (_fontSizeOverride != null)
                  TextButton(
                    onPressed: () => setState(() => _fontSizeOverride = null),
                    child: const Text('خودکار'),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text('جابه‌جایی و اندازه بالون', style: TextStyle(fontSize: 12, color: p.textSecondary)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _NudgeButton(
                  icon: Icons.arrow_upward,
                  onTap: () => setState(() => _rect = _rect.copyWith(top: _rect.top - 0.01)),
                ),
                _NudgeButton(
                  icon: Icons.arrow_downward,
                  onTap: () => setState(() => _rect = _rect.copyWith(top: _rect.top + 0.01)),
                ),
                _NudgeButton(
                  icon: Icons.arrow_back,
                  onTap: () => setState(() => _rect = _rect.copyWith(left: _rect.left - 0.01)),
                ),
                _NudgeButton(
                  icon: Icons.arrow_forward,
                  onTap: () => setState(() => _rect = _rect.copyWith(left: _rect.left + 0.01)),
                ),
                _NudgeButton(
                  icon: Icons.add,
                  onTap: () => setState(
                    () => _rect = _rect.copyWith(
                      width: _rect.width + 0.015,
                      height: _rect.height + 0.015,
                    ),
                  ),
                ),
                _NudgeButton(
                  icon: Icons.remove,
                  onTap: () => setState(
                    () => _rect = _rect.copyWith(
                      width: (_rect.width - 0.015).clamp(0.05, 1.0),
                      height: (_rect.height - 0.015).clamp(0.04, 1.0),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _commit,
                style: FilledButton.styleFrom(
                  backgroundColor: p.primary,
                  foregroundColor: p.onPrimary,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
                icon: const Icon(Icons.check_rounded),
                label: const Text('ذخیره تغییرات', style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NudgeButton extends StatelessWidget {
  const _NudgeButton({required this.icon, required this.onTap});
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 38,
      height: 36,
      child: OutlinedButton(
        onPressed: onTap,
        style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
        child: Icon(icon, size: 18),
      ),
    );
  }
}
