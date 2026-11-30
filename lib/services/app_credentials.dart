import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Kredensial OAuth client untuk Google Drive.
///
/// Nilai dibaca berurutan (prioritas dari atas ke bawah):
/// 1. Environment variable `GCLOUD_CLIENT_ID` / `GCLOUD_CLIENT_SECRET`.
/// 2. File `secrets.json` di working directory (saat `flutter run`).
/// 3. File `secrets.json` di samping executable (saat build release).
/// 4. Nilai yang di-embed langsung di kode (fallback untuk distribusi publik).
///
/// Nilai fallback (poin 4) boleh di-commit ke repository jika aplikasi
/// didistribusikan secara publik, karena Google memang memperlakukan client
/// secret desktop app sebagai "not a secret". Scope yang digunakan hanya
/// `drive.appdata` sehingga risikonya terbatas.
class AppCredentials {
  const AppCredentials({required this.clientId, required this.clientSecret});

  final String clientId;
  final String clientSecret;

  // NAMA environment variable — BUKAN nilai kredensial.
  static const String envClientId = 'GCLOUD_CLIENT_ID';
  static const String envClientSecret = 'GCLOUD_CLIENT_SECRET';
  static const String fileName = 'secrets.json';

  // --- Nilai hardcode untuk distribusi publik ---
  // Dipakai bila tidak ada env var dan tidak ada secrets.json.
  // Aman di-commit untuk OAuth client bertipe Desktop app.
  static const String _fallbackClientId =
      'put yours id here';
  static const String _fallbackClientSecret = 'put yours secret here';

  static AppCredentials? _cached;
  static bool _loaded = false;

  /// Null bila kredensial belum dikonfigurasi sama sekali.
  static Future<AppCredentials?> load() async {
    if (_loaded) return _cached;
    _loaded = true;
    _cached = _fromEnvironment() ?? await _fromFile() ?? _fallback();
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
        final map =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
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

  /// Fallback: nilai yang di-embed langsung di kode.
  /// Digunakan saat tidak ada env var maupun file secrets.json.
  static AppCredentials? _fallback() {
    if (_fallbackClientId.contains('xxxxx') ||
        _fallbackClientSecret.contains('xxxxx')) {
      // Placeholder belum diganti → anggap belum dikonfigurasi.
      return null;
    }
    return const AppCredentials(
      clientId: _fallbackClientId,
      clientSecret: _fallbackClientSecret,
    );
  }
}
