import 'package:material_ui/material_ui.dart';

import 'app.dart';
import 'core/platform_bridge.dart';
import 'core/security/secure_storage.dart';
import 'services/sidecar_repository.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final platformBridge = PlatformBridge();
  final secureStorage = SecureStorage();
  final sidecarRepository = SidecarRepository(bridge: platformBridge);
  final initialSettings = await sidecarRepository.loadSettings();

  runApp(
    ComicSubApp(
      initialSettings: initialSettings,
      sidecarRepository: sidecarRepository,
      secureStorage: secureStorage,
      platformBridge: platformBridge,
    ),
  );
}
