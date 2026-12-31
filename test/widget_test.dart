import 'package:comicsub/app.dart';
import 'package:comicsub/core/platform_bridge.dart';
import 'package:comicsub/core/security/secure_storage.dart';
import 'package:comicsub/models/comic_models.dart';
import 'package:comicsub/services/sidecar_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakeSidecarRepository extends SidecarRepository {
  @override
  Future<List<ComicLibraryItem>> loadLibrary() async => const [];

  @override
  Future<void> saveLibrary(List<ComicLibraryItem> items) async {}

  @override
  Future<AppSettings> loadSettings() async => const AppSettings();

  @override
  Future<void> saveSettings(AppSettings settings) async {}
}

void main() {
  testWidgets('ComicSub renders Persian RTL library screen and onboarding card',
      (WidgetTester tester) async {
    final bridge = PlatformBridge();
    final repo = _FakeSidecarRepository();
    await tester.pumpWidget(
      ComicSubApp(
        initialSettings: const AppSettings(),
        sidecarRepository: repo,
        secureStorage: SecureStorage(),
        platformBridge: bridge,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('کمیک‌ساب'), findsOneWidget);
    expect(find.text('باز کردن فایل'), findsOneWidget);
    expect(find.text('باز کردن پوشه'), findsOneWidget);

    final dir = tester.element(find.text('کمیک‌ساب'));
    expect(Directionality.of(dir), equals(TextDirection.rtl));
  });
}
