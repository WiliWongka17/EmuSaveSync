import 'dart:convert';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:googleapis_auth/auth_io.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_credentials.dart';

/// Dilempar saat OAuth client ID/secret belum dikonfigurasi.
class MissingCredentialsException implements Exception {
  const MissingCredentialsException();

  @override
  String toString() =>
      'Google OAuth credentials are not configured. Set GCLOUD_CLIENT_ID and '
      'GCLOUD_CLIENT_SECRET, or create secrets.json (see secrets.example.json).';
}

class DesktopAuthService {
  static const _scopes = [drive.DriveApi.driveAppdataScope];
  static const _credsKey = 'google_drive_credentials';

  Future<ClientId> _resolveClientId() async {
    final credentials = await AppCredentials.load();
    if (credentials == null) {
      throw const MissingCredentialsException();
    }
    return ClientId(credentials.clientId, credentials.clientSecret);
  }

  /// Mencoba memuat sesi login tersimpan, atau membuka browser jika belum login
  Future<AutoRefreshingAuthClient?> getAuthClient({bool interactive = true}) async {
    final clientId = await _resolveClientId();
    final prefs = await SharedPreferences.getInstance();
    final savedJson = prefs.getString(_credsKey);

    if (savedJson != null) {
      final map = jsonDecode(savedJson);
      final credentials = AccessCredentials(
        AccessToken(
          map['accessToken']['type'],
          map['accessToken']['data'],
          DateTime.parse(map['accessToken']['expiry']),
        ),
        map['refreshToken'],
        List<String>.from(map['scopes']),
      );

      final client = autoRefreshingClient(clientId, credentials, http.Client());
      client.credentialUpdates.listen((newCreds) => _saveCredentials(newCreds));
      return client;
    }

    if (!interactive) return null;

    final client = await clientViaUserConsent(
      clientId,
      _scopes,
      (String url) async {
        final uri = Uri.parse(url);
        if (await canLaunchUrl(uri)) {
          await launchUrl(uri);
        }
      },
    );

    await _saveCredentials(client.credentials);
    client.credentialUpdates.listen((newCreds) => _saveCredentials(newCreds));
    return client;
  }

  Future<void> _saveCredentials(AccessCredentials creds) async {
    final prefs = await SharedPreferences.getInstance();
    final data = {
      'accessToken': {
        'type': creds.accessToken.type,
        'data': creds.accessToken.data,
        'expiry': creds.accessToken.expiry.toIso8601String(),
      },
      'refreshToken': creds.refreshToken,
      'scopes': creds.scopes,
    };
    await prefs.setString(_credsKey, jsonEncode(data));
  }

  Future<void> signOut() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_credsKey);
  }
}