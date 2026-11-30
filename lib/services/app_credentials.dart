import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Kredensial OAuth client untuk Google Drive.
///
/// Nilai TIDAK boleh di-commit ke repository. Sumber dibaca berurutan:
/// 1. Environment variable `GCLOUD_CLIENT_ID` / `GCLOUD_CLIENT_SECRET`.
/// 2. File `secrets.json` di working directory (saat `flutter run`).
/// 3. File `secrets.json` di samping executable (saat build release).
///
/// Contoh isi `secrets.json` (lihat `secrets.example.json`):
/// ```json
/// {
///   "clientId": "xxxx.apps.googleusercontent.com",
///   "clientSecret": "GOCSPX-xxxx"
/// }
/// ```
class AppCredentials {
  const AppCredentials({required this.clientId, required this.clientSecret});

  final String clientId;
  final String clientSecret;

  static const String envClientId = 'GCLOUD_CLIENT_ID';
  static const String envClientSecret = 'GCLOUD_CLIENT_SECRET';
  static const String fileName = 'secrets.json';

  static AppCredentials? _cached;
  static bool _loaded = false;

  /// Null bila kredensial belum dikonfigurasi.
  static Future<AppCredentials?> load() async {
    if (_loaded) return _cached;
    _loaded = true;
    _cached = _fromEnvironment() ?? await _fromFile();
    return _cached;
  }

  static AppCredentials? _fromEnvironment() {
    final id = Platform.environment[envClientId]?.trim() ?? '';
    final secret = Platform.environment[envClientSecret]?.trim() ?? '';
    if (id.isEmpty || secret.isEmpty) return null;
    return AppCredentials(clientId: id, clientSecret: secret);
  }

  static Future<AppCredentials?> _fromFile() async {
    for (final file in _candidateFiles()) {
      if (!file.existsSync()) continue;
      try {
        final map = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        final id = (map['clientId'] as String?)?.trim() ?? '';
        final secret = (map['clientSecret'] as String?)?.trim() ?? '';
        if (id.isNotEmpty && secret.isNotEmpty) {
          return AppCredentials(clientId: id, clientSecret: secret);
        }
      } catch (_) {
        // File rusak / bukan JSON: coba kandidat berikutnya.
      }
    }
    return null;
  }

  static Iterable<File> _candidateFiles() sync* {
    yield File(p.join(Directory.current.path, fileName));
    yield File(p.join(File(Platform.resolvedExecutable).parent.path, fileName));
  }
}
