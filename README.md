# ComicSub (کمیک‌ساب)

A privacy-first, cross-platform comic and manga reader with **100% on-device** speech-bubble detection, offline OCR, smart interior cleaning, and Persian (RTL) auto-typesetting. Powered by **Flutter + Native Android (Kotlin)**.

---

## Privacy & Security Architecture

- **100% On-Device Processing:** Archive decoding (`.cbz`, `.cbr`, `.pdf`, image folders), bubble detection (`ONNX Runtime` + NNAPI/CPU), secondary contour refinement, offline Latin OCR (`Google ML Kit`), reading-order sorting (RTL/LTR), border-color cleaning, and Persian typesetting all run locally on your device.
- **Text-Only Translation:** Only extracted English dialogue text (never comic images or page bytes) is transmitted over HTTPS to the **Gemini API** using your personal key in the `x-goog-api-key` header.
- **Android Hardening:**
  - API key encrypted with **Android Keystore (`AES-256-GCM`)** (StrongBox-backed when supported).
  - `android:allowBackup="false"`, `android:fullBackupContent="false"`, and strict `data_extraction_rules.xml`.
  - `android:usesCleartextTraffic="false"` + `network_security_config.xml` (system trust anchors only).
  - **R8 / ProGuard** code shrinking, obfuscation, and verbose/debug log stripping for release builds.
  - **Zero hardcoded secrets & zero silent debug-key fallback** for release builds.
  - Archive **Zip Slip** & **decompression-bomb** guards (`40 MB/page`, `2000 entries`, `800 MB` max).
  - Non-destructive `.comicsub.json` sidecar storage — original comic images are never modified.

---

## Project Structure

```
lib/
  core/
    constants.dart
    platform_bridge.dart
    security/
      path_security.dart
      secure_storage.dart
    theme/
      app_theme.dart
  models/
    comic_models.dart
  services/
    archive_reader.dart
    bubble_detector.dart
    bubble_cleaner.dart
    gemini_translation_service.dart
    ocr_service.dart
    persian_typesetter.dart
    processing_pipeline.dart
    reading_order_sorter.dart
    sidecar_repository.dart
  ui/
    screens/
      library_screen.dart
      reader_screen.dart
      settings_screen.dart
    widgets/
      bubble_edit_sheet.dart
      bubble_overlay.dart
      onboarding_card.dart
android/
  app/src/main/kotlin/dev/comicsub/comicsub/
    MainActivity.kt
    KeystoreHelper.kt
    ArchiveChannelHandler.kt
    OcrChannelHandler.kt
    BubbleDetectorChannelHandler.kt
  app/src/main/res/xml/
    network_security_config.xml
    data_extraction_rules.xml
  app/proguard-rules.pro
assets/
  fonts/          # Vazirmatn-Regular.ttf, Vazirmatn-Bold.ttf, Lalezar-Regular.ttf
  models/         # Optional bubble_detector.onnx
test/
  persian_typesetter_test.dart
  sidecar_and_sorting_test.dart
  gemini_parser_test.dart
  widget_test.dart
.github/workflows/build.yml
```

---

## Setup Guide

### 1. Offline Persian Fonts (Already Bundled)
The OFL-licensed fonts are already included in `assets/fonts/`:
- `assets/fonts/Vazirmatn-Regular.ttf` & `Vazirmatn-Bold.ttf` (dialogue)
- `assets/fonts/Lalezar-Regular.ttf` (shouts / impact / captions)

### 2. Optional Bubble Detection Model (`.onnx`)
Drop a quantized `YOLOv8n` / `YOLOv11n` model trained for comic/manga speech bubbles at:
- `assets/models/bubble_detector.onnx` (bundled at build time), **OR**
- Pick it at runtime from **تنظیمات → انتخاب فایل مدل `.onnx`**.

**Expected tensor contract:**
- Input: `[1, 3, 640, 640]` float32 RGB `[0.0, 1.0]` letterboxed
- Output: `[1, 4 + num_classes, num_anchors]` or `[1, num_anchors, 4 + num_classes]`
- Classes: `0 = speech_bubble`, `1 = narration_box`, `2 = thought_bubble`

Without an `.onnx` model, ComicSub automatically uses its deterministic classical-CV connected-component fallback detector.

> **1-Click Google Colab Export:** [![Open In Colab](https://colab.research.google.com/assets/colab-badge.svg)](https://colab.research.google.com/github/IDKWTCH/ComicSub/blob/main/tools/export_bubble_detector_colab.ipynb)
> Opens [`tools/export_bubble_detector_colab.ipynb`](tools/export_bubble_detector_colab.ipynb), exports `ogkalu/comic-speech-bubble-detector-yolov8m` (Apache-2.0, trained on ~8k Manga/Webtoon/Manhua/Western pages) to `bubble_detector.onnx` (`1×3×640×640`, `opset=12`), verifies it with ONNX Runtime, and downloads it automatically.

### 3. Gemini API Key (In-App)
1. Open ComicSub → **تنظیمات (Settings)**.
2. Paste your personal Gemini API key into **کلید شخصی Gemini**.
3. Tap **ذخیره امن کلید** — the key is encrypted immediately inside Android Keystore (`AES-256-GCM`).

### 4. GitHub Secrets for Signed Release APKs
Add these 4 repository secrets under **Settings → Secrets and variables → Actions**:
- `ANDROID_KEYSTORE_BASE64` — base64-encoded contents of your `.jks` release keystore
- `ANDROID_KEYSTORE_PASSWORD` — keystore password
- `ANDROID_KEY_ALIAS` — key alias inside the keystore
- `ANDROID_KEY_PASSWORD` — key password

Generate a release keystore locally (never commit it!):
```bash
keytool -genkey -v -keystore comicsub-release.jks -keyalg RSA -keysize 4096 -validity 10000 -alias comicsub
base64 -w 0 comicsub-release.jks
```

Until those 4 secrets are added:
- **Tag pushes (`v*`)** fail intentionally (strict zero-fallback policy).
- **Branch pushes / manual runs** produce an explicitly named preview artifact (`ComicSub-preview-debug-arm64-v8a`) while keeping `release` build signing strictly locked.

---

## Local Development

```bash
flutter pub get
flutter analyze --fatal-infos
flutter test
```

## Themes
1. **Obsidian + Amber** (کهربایی سینمایی)
2. **Slate Navy + Ice Blue** (شب قطبی)
3. **True Black OLED + Emerald** (مشکی مطلق OLED)
