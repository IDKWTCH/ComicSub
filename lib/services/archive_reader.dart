import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../core/constants.dart';
import '../core/security/path_security.dart';
import '../models/comic_models.dart';

/// Error surfaced when a specific archive format/variant (e.g., encrypted RAR5
/// `.cbr`) cannot be decoded directly on the current platform.
class ArchiveReadException implements Exception {
  const ArchiveReadException(this.messageFa, {this.technicalDetail});

  final String messageFa;
  final String? technicalDetail;

  @override
  String toString() => technicalDetail == null
      ? messageFa
      : '$messageFa ($technicalDetail)';
}

/// Abstract pluggable `.cbr` (RAR) decoder so native unrar/libarchive modules
/// can be plugged in cleanly without modifying reader code.
abstract class CbrDecoder {
  Future<List<String>> listEntries(String path);
  Future<Uint8List> readEntry(String path, String entryName);
}

/// Default `.cbr` decoder that delegates to Android native channel when
/// present, and reports a clear, actionable Persian message otherwise.
class NativeOrFallbackCbrDecoder implements CbrDecoder {
  NativeOrFallbackCbrDecoder({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(AppConstants.archiveChannel);

  final MethodChannel _channel;

  @override
  Future<List<String>> listEntries(String path) async {
    if (Platform.isAndroid) {
      try {
        final entries = await _channel.invokeListMethod<String>(
          'listCbrEntries',
          {'path': path},
        );
        if (entries != null) {
          return entries.where(PathSecurity.isSupportedImageEntry).toList();
        }
      } on PlatformException catch (e) {
        throw ArchiveReadException(
          'این نسخه از فایل CBR (احتمالاً RAR5 فشرده یا رمزدار) پشتیبانی نمی‌شود. لطفاً آن را به CBZ تبدیل کنید.',
          technicalDetail: e.message,
        );
      } on MissingPluginException {
        // Fall through to standard message.
      }
    }
    throw const ArchiveReadException(
      'برای خواندن فایل‌های CBR روی این دستگاه نیاز به مبدل RAR بومی است. برای سازگاری کامل، فایل را به فرمت CBZ (ZIP) تبدیل کنید.',
    );
  }

  @override
  Future<Uint8List> readEntry(String path, String entryName) async {
    if (!PathSecurity.isSafeArchiveEntryPath(entryName)) {
      throw const SecurityException('Unsafe CBR archive entry path.');
    }
    if (Platform.isAndroid) {
      try {
        final bytes = await _channel.invokeMethod<Uint8List>(
          'readCbrEntry',
          {'path': path, 'entry': entryName},
        );
        if (bytes != null) return bytes;
      } on PlatformException catch (e) {
        throw ArchiveReadException(
          'استخراج صفحه از فایل CBR ناموفق بود.',
          technicalDetail: e.message,
        );
      } on MissingPluginException {
        // Fall through.
      }
    }
    throw const ArchiveReadException(
      'استخراج مستقیم این فایل CBR پشتیبانی نمی‌شود. لطفاً از فرمت CBZ استفاده کنید.',
    );
  }
}

/// Reads comic pages directly from original storage paths without duplicating
/// entire archives into app cache. Enforces Zip Slip & decompression-bomb limits.
class ArchiveReader {
  ArchiveReader({
    MethodChannel? archiveChannel,
    CbrDecoder? cbrDecoder,
  })  : _channel =
            archiveChannel ?? const MethodChannel(AppConstants.archiveChannel),
        _cbrDecoder = cbrDecoder ?? NativeOrFallbackCbrDecoder();

  final MethodChannel _channel;
  final CbrDecoder _cbrDecoder;

  /// Lists sorted page identifiers for a `.cbz`, `.cbr`, `.pdf`, or folder.
  Future<List<String>> listPages(String sourcePath, ComicFormat format) async {
    switch (format) {
      case ComicFormat.folder:
        return _listFolderPages(sourcePath);
      case ComicFormat.cbz:
        return _listCbzPages(sourcePath);
      case ComicFormat.pdf:
        return _listPdfPages(sourcePath);
      case ComicFormat.cbr:
        final entries = await _cbrDecoder.listEntries(sourcePath);
        entries.sort(_naturalCompare);
        return entries;
    }
  }

  /// Reads raw bytes for a single page directly from the source archive/folder.
  Future<Uint8List> readPageBytes(
    String sourcePath,
    ComicFormat format,
    String pageId,
  ) async {
    switch (format) {
      case ComicFormat.folder:
        final safePath = PathSecurity.safeJoinInside(sourcePath, pageId);
        final file = File(safePath);
        if (!await file.exists()) {
          throw ArchiveReadException('تصویر صفحه پیدا نشد: $pageId');
        }
        final len = await file.length();
        if (len > AppConstants.maxSingleEntryBytes) {
          throw const ArchiveReadException(
            'حجم این صفحه بیش از حد مجاز امنیتی (40 مگابایت) است.',
          );
        }
        return file.readAsBytes();

      case ComicFormat.cbz:
        return _readCbzPage(sourcePath, pageId);

      case ComicFormat.pdf:
        final pageIndex = int.tryParse(pageId) ?? 0;
        return _renderPdfPage(sourcePath, pageIndex);

      case ComicFormat.cbr:
        return _cbrDecoder.readEntry(sourcePath, pageId);
    }
  }

  Future<List<String>> _listFolderPages(String folderPath) async {
    final dir = Directory(folderPath);
    if (!await dir.exists()) {
      throw const ArchiveReadException('پوشه انتخاب‌شده وجود ندارد یا قابل دسترس نیست.');
    }
    final pages = <String>[];
    await for (final entity in dir.list(recursive: false, followLinks: false)) {
      if (entity is File) {
        final name = p.basename(entity.path);
        final ext = p.extension(name).toLowerCase();
        if (!name.startsWith('.') && AppConstants.imageExtensions.contains(ext)) {
          pages.add(name);
        }
      }
    }
    pages.sort(_naturalCompare);
    return pages;
  }

  Future<List<String>> _listCbzPages(String cbzPath) async {
    // Prefer native streaming Android ZipFile (zero full-archive memory copy).
    if (Platform.isAndroid) {
      try {
        final nativeList = await _channel.invokeListMethod<String>(
          'listCbzEntries',
          {'path': cbzPath},
        );
        if (nativeList != null) {
          if (nativeList.length > AppConstants.maxArchiveEntries) {
            throw const ArchiveReadException(
              'تعداد فایل‌های داخل آرشیو بیش از حد مجاز امنیتی است.',
            );
          }
          final filtered =
              nativeList.where(PathSecurity.isSupportedImageEntry).toList();
          filtered.sort(_naturalCompare);
          return filtered;
        }
      } on MissingPluginException {
        // Fall through to pure Dart reader.
      }
    }

    final file = File(cbzPath);
    if (!await file.exists()) {
      throw const ArchiveReadException('فایل CBZ در مسیر انتخاب‌شده یافت نشد.');
    }

    final inputStream = InputFileStream(cbzPath);
    try {
      final archive = ZipDecoder().decodeStream(inputStream);
      if (archive.length > AppConstants.maxArchiveEntries) {
        throw const ArchiveReadException(
          'تعداد فایل‌های داخل آرشیو بیش از حد مجاز امنیتی است.',
        );
      }
      var totalBytes = 0;
      final pages = <String>[];
      for (final entry in archive) {
        if (!entry.isFile) continue;
        if (!PathSecurity.isSupportedImageEntry(entry.name)) continue;
        if (entry.size > AppConstants.maxSingleEntryBytes) continue;
        totalBytes += entry.size;
        if (totalBytes > AppConstants.maxTotalUncompressedBytes) {
          throw const ArchiveReadException(
            'حجم بازشده آرشیو بیش از حد مجاز امنیتی است (محافظت Zip Bomb).',
          );
        }
        pages.add(entry.name);
      }
      pages.sort(_naturalCompare);
      return pages;
    } finally {
      await inputStream.close();
    }
  }

  Future<Uint8List> _readCbzPage(String cbzPath, String entryName) async {
    if (!PathSecurity.isSafeArchiveEntryPath(entryName)) {
      throw const SecurityException('Unsafe archive entry blocked.');
    }
    if (Platform.isAndroid) {
      try {
        final bytes = await _channel.invokeMethod<Uint8List>(
          'readCbzEntry',
          {'path': cbzPath, 'entry': entryName},
        );
        if (bytes != null) return bytes;
      } on MissingPluginException {
        // Fall through to pure Dart reader.
      }
    }

    final inputStream = InputFileStream(cbzPath);
    try {
      final archive = ZipDecoder().decodeStream(inputStream);
      final target = archive.findFile(entryName);
      if (target == null) {
        throw ArchiveReadException('صفحه در آرشیو پیدا نشد: $entryName');
      }
      if (target.size > AppConstants.maxSingleEntryBytes) {
        throw const ArchiveReadException(
          'حجم این صفحه بیش از حد مجاز امنیتی (40 مگابایت) است.',
        );
      }
      final content = target.readBytes();
      if (content == null) {
        throw ArchiveReadException('خواندن بایت‌های صفحه ناموفق بود: $entryName');
      }
      return content;
    } finally {
      await inputStream.close();
    }
  }

  Future<List<String>> _listPdfPages(String pdfPath) async {
    if (Platform.isAndroid) {
      try {
        final count = await _channel.invokeMethod<int>(
          'getPdfPageCount',
          {'path': pdfPath},
        );
        if (count != null && count > 0) {
          return List<String>.generate(count, (i) => i.toString());
        }
      } on MissingPluginException {
        // Fall through.
      } on PlatformException catch (e) {
        throw ArchiveReadException(
          'باز کردن فایل PDF ناموفق بود.',
          technicalDetail: e.message,
        );
      }
    }
    throw const ArchiveReadException(
      'نمایش مستقیم PDF در حال حاضر روی اندروید فعال است. برای دسکتاپ لطفاً از CBZ یا پوشه تصاویر استفاده کنید.',
    );
  }

  /// Returns exact `(width, height)` dimensions for all PDF pages so the
  /// Drive-style continuous reader reserves exact heights before rendering
  /// (eliminating scroll jumps and layout teleporting).
  Future<List<({int width, int height})>> getPdfPageSizes(String pdfPath) async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw = await _channel.invokeListMethod<dynamic>(
        'getPdfPageSizes',
        {'path': pdfPath},
      );
      if (raw == null) return const [];
      return raw.whereType<Map>().map((m) {
        final w = (m['w'] as num?)?.toInt() ?? 1000;
        final h = (m['h'] as num?)?.toInt() ?? 1400;
        return (width: w < 1 ? 1000 : w, height: h < 1 ? 1400 : h);
      }).toList();
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  /// Renders a crisp vector-scaled vertical slice `[startY .. startY + height]`
  /// of a tall PDF page at full [targetWidth] resolution (Drive PDF Viewer style).
  Future<Uint8List?> renderPdfRegion({
    required String pdfPath,
    required int pageIndex,
    int targetWidth = 1440,
    required double startY,
    required double height,
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<Uint8List>(
        'renderPdfRegion',
        {
          'path': pdfPath,
          'pageIndex': pageIndex,
          'targetWidth': targetWidth,
          'startY': startY,
          'height': height,
        },
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<Uint8List> _renderPdfPage(String pdfPath, int pageIndex) async {
    if (Platform.isAndroid) {
      try {
        final bytes = await _channel.invokeMethod<Uint8List>(
          'renderPdfPage',
          {
            'path': pdfPath,
            'pageIndex': pageIndex,
            'targetWidth': 1440,
          },
        );
        if (bytes != null) return bytes;
      } on PlatformException catch (e) {
        throw ArchiveReadException(
          'رندر صفحه PDF ناموفق بود.',
          technicalDetail: e.message,
        );
      }
    }
    throw const ArchiveReadException(
      'رندر مستقیم PDF روی این پلتفرم در دسترس نیست.',
    );
  }

  /// Natural alphanumeric sorting so `page_2.jpg` comes before `page_10.jpg`.
  static int _naturalCompare(String a, String b) {
    final tokenRegex = RegExp(r'(\d+|\D+)');
    final ta = tokenRegex.allMatches(a.toLowerCase()).map((m) => m.group(0)!).toList();
    final tb = tokenRegex.allMatches(b.toLowerCase()).map((m) => m.group(0)!).toList();
    final len = ta.length < tb.length ? ta.length : tb.length;
    for (var i = 0; i < len; i++) {
      final na = int.tryParse(ta[i]);
      final nb = int.tryParse(tb[i]);
      if (na != null && nb != null) {
        final cmp = na.compareTo(nb);
        if (cmp != 0) return cmp;
      } else {
        final cmp = ta[i].compareTo(tb[i]);
        if (cmp != 0) return cmp;
      }
    }
    return ta.length.compareTo(tb.length);
  }
}
