import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_theme.dart';

/// Beginner-friendly Persian onboarding card explaining the 100% local privacy
/// model, Gemini API key setup, and optional ONNX bubble-detection model.
class OnboardingCard extends StatelessWidget {
  const OnboardingCard({
    super.key,
    required this.preset,
    required this.hasApiKey,
    required this.hasOnnxModel,
    required this.onOpenSettings,
    required this.onDismiss,
  });

  final AppThemePreset preset;
  final bool hasApiKey;
  final bool hasOnnxModel;
  final VoidCallback onOpenSettings;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: preset.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: preset.primary.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: preset.primaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(Icons.shield_outlined, color: preset.primary, size: 20),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'شروع سریع کمیک‌ساب (حریم خصوصی کامل)',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: preset.textPrimary,
                  ),
                ),
              ),
              IconButton(
                icon: Icon(Icons.close, size: 18, color: preset.textSecondary),
                tooltip: 'بستن راهنما',
                onPressed: onDismiss,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            'تمام مراحل پردازش تصویر (باز کردن فایل، تشخیص بالون، OCR، پاک‌سازی و حروف‌چینی فارسی) صد درصد روی دستگاه انجام می‌شود. فقط متن انگلیسی استخراج‌شده برای ترجمه به جمینی ارسال می‌شود.',
            style: TextStyle(
              fontSize: 12.5,
              height: 1.6,
              color: preset.textSecondary,
            ),
          ),
          const SizedBox(height: 14),
          _StepRow(
            preset: preset,
            done: hasApiKey,
            title: '۱. وارد کردن کلید Gemini API',
            subtitle: hasApiKey
                ? 'کلید به‌صورت رمزنگاری‌شده در Keystore ذخیره شده است.'
                : 'برای ترجمه هوشمند کل چپتر با لحن یکپارچه فارسی.',
          ),
          const SizedBox(height: 8),
          _StepRow(
            preset: preset,
            done: hasOnnxModel,
            title: '۲. بارگذاری مدل تشخیص بالون ONNX (اختیاری)',
            subtitle: hasOnnxModel
                ? 'مدل عصبی محلی فعال است.'
                : 'بدون مدل هم برنامه با الگوریتم پردازش تصویر داخلی کار می‌کند.',
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: onOpenSettings,
              style: FilledButton.styleFrom(
                backgroundColor: preset.primary,
                foregroundColor: preset.onPrimary,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                padding: const EdgeInsets.symmetric(vertical: 11),
              ),
              icon: const Icon(Icons.tune_rounded, size: 18),
              label: const Text(
                'رفتن به تنظیمات',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StepRow extends StatelessWidget {
  const _StepRow({
    required this.preset,
    required this.done,
    required this.title,
    required this.subtitle,
  });

  final AppThemePreset preset;
  final bool done;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          done ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
          size: 18,
          color: done ? preset.success : preset.primary,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: preset.textPrimary,
                ),
              ),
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
      ],
    );
  }
}
