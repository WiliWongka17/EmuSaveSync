import 'dart:io';

/// Mengelola opsi "Start with Windows" melalui registry
/// HKCU\Software\Microsoft\Windows\CurrentVersion\Run.
///
/// Registry bersifat per-user per-PC, jadi setiap PC harus mengaktifkan opsi
/// ini sekali. Registry adalah source of truth; statusnya dicerminkan ke
/// SharedPreferences hanya untuk keperluan UI.
class StartupService {
  static const String _runKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const String _valueName = 'EmuSaveSync';

  /// Flag yang ditambahkan saat auto-start agar aplikasi langsung ke tray.
  static const String autostartFlag = '--autostart-hidden';

  bool get isSupported => Platform.isWindows;

  String get _executablePath => Platform.resolvedExecutable;

  /// Cek apakah entri auto-start ada di registry.
  Future<bool> isEnabled() async {
    if (!isSupported) return false;
    try {
      final result = await Process.run(
        'reg',
        ['query', _runKey, '/v', _valueName],
      );
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Tulis entri auto-start. Exe dijalankan dengan flag tray.
  Future<bool> enable() async {
    if (!isSupported) return false;
    try {
      final command = '"$_executablePath" $autostartFlag';
      final result = await Process.run(
        'reg',
        [
          'add',
          _runKey,
          '/v',
          _valueName,
          '/t',
          'REG_SZ',
          '/d',
          command,
          '/f',
        ],
      );
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Baca command yang terdaftar di registry (null bila belum ada).
  Future<String?> registeredCommand() async {
    if (!isSupported) return null;
    try {
      final result = await Process.run(
        'reg',
        ['query', _runKey, '/v', _valueName],
      );
      if (result.exitCode != 0) return null;
      final output = result.stdout.toString();
      final marker = output.indexOf('REG_SZ');
      if (marker == -1) return null;
      return output.substring(marker + 'REG_SZ'.length).trim();
    } catch (_) {
      return null;
    }
  }

  /// Pastikan entri yang ada menunjuk ke executable yang masih valid.
  ///
  /// Hanya menulis ulang bila exe lama sudah tidak ada (mis. aplikasi
  /// dipindah/di-update). Ini mencegah build debug menimpa entri build
  /// release yang masih valid.
  Future<bool> refresh() async {
    if (!isSupported) return false;
    final command = await registeredCommand();
    if (command == null) return false;

    var path = command;
    if (path.startsWith('"')) {
      final end = path.indexOf('"', 1);
      if (end != -1) path = path.substring(1, end);
    } else {
      final space = path.indexOf(' ');
      if (space != -1) path = path.substring(0, space);
    }

    if (File(path).existsSync()) return true;
    return enable();
  }

  /// Hapus entri auto-start. exitCode 1 berarti entri tidak ada (anggap sukses).
  Future<bool> disable() async {
    if (!isSupported) return false;
    try {
      final result = await Process.run(
        'reg',
        ['delete', _runKey, '/v', _valueName, '/f'],
      );
      return result.exitCode == 0 || result.exitCode == 1;
    } catch (_) {
      return false;
    }
  }
}
