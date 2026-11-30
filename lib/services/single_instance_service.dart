import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

enum SingleInstanceStatus {
  /// Proses ini adalah instance utama dan boleh menjalankan aplikasi.
  primary,

  /// Sudah ada instance lain yang berjalan.
  alreadyRunning,

  /// Lock tidak bisa dibuat (mis. masalah permission). Aplikasi tetap
  /// dijalankan agar tidak memblokir user.
  unavailable,
}

/// Menjamin hanya satu instance aplikasi yang berjalan.
///
/// Instance utama memegang lock file (`instance.lock`) sekaligus membuka port
/// localhost kecil. Saat user membuka aplikasi lagi, instance kedua mengirim
/// pesan "SHOW" ke port tersebut supaya jendela yang sudah ada muncul kembali,
/// lalu instance kedua keluar.
class SingleInstanceService {
  SingleInstanceService._();

  static const int _port = 47821;
  static const String _handshake = 'EMUSAVESYNC/1';

  SingleInstanceStatus _status = SingleInstanceStatus.unavailable;
  SingleInstanceStatus get status => _status;

  /// True bila instance kedua berhasil meminta instance utama menampilkan
  /// jendelanya. Dipakai untuk memutuskan apakah perlu menampilkan pesan.
  bool _showRequestSent = false;
  bool get showRequestSent => _showRequestSent;

  RandomAccessFile? _lockFile;
  ServerSocket? _server;
  final StreamController<void> _showRequests =
      StreamController<void>.broadcast();

  /// Stream yang memancar saat instance lain meminta jendela ditampilkan.
  Stream<void> get showRequests => _showRequests.stream;

  static Future<SingleInstanceService> acquire() async {
    final service = SingleInstanceService._();
    await service._init();
    return service;
  }

  Future<void> _init() async {
    try {
      final dir = await _lockDirectory();
      await dir.create(recursive: true);
      final file = File(p.join(dir.path, 'instance.lock'));
      final raf = await file.open(mode: FileMode.append);
      try {
        await raf.lock(FileLock.exclusive);
      } on FileSystemException {
        // Lock dipegang proses lain → ini instance kedua.
        await raf.close();
        _status = SingleInstanceStatus.alreadyRunning;
        _showRequestSent = await _requestShowWithRetry();
        return;
      }
      _lockFile = raf;
      _status = SingleInstanceStatus.primary;
      await _startShowServer();
    } catch (_) {
      // Fail open: jangan cegah aplikasi jalan hanya karena lock gagal dibuat.
      _status = SingleInstanceStatus.unavailable;
    }
  }

  Future<Directory> _lockDirectory() async {
    try {
      return await getApplicationSupportDirectory();
    } catch (_) {
      final base = Platform.environment['LOCALAPPDATA'] ??
          Platform.environment['APPDATA'] ??
          Directory.systemTemp.path;
      return Directory(p.join(base, 'EmuSaveSync'));
    }
  }

  Future<void> _startShowServer() async {
    try {
      _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, _port);
      _server!.listen((socket) {
        socket.setOption(SocketOption.tcpNoDelay, true);
        socket.listen(
          (data) {
            final message = utf8.decode(data, allowMalformed: true);
            if (message.contains('SHOW') && !_showRequests.isClosed) {
              _showRequests.add(null);
            }
            socket.destroy();
          },
          onError: (_) => socket.destroy(),
          cancelOnError: true,
        );
      });
    } catch (_) {
      // Port dipakai aplikasi lain: single-instance tetap aman lewat lock file,
      // hanya fitur "fokuskan jendela" yang tidak tersedia.
      _server = null;
    }
  }

  static Future<bool> _requestShowWithRetry() async {
    // Instance utama mungkin baru saja mengambil lock dan belum siap
    // menerima koneksi, jadi coba beberapa kali.
    for (var attempt = 0; attempt < 5; attempt++) {
      if (await _requestShow()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return false;
  }

  static Future<bool> _requestShow() async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        _port,
        timeout: const Duration(milliseconds: 400),
      );
      socket.write('$_handshake SHOW\n');
      await socket.flush();
      return true;
    } catch (_) {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  Future<void> dispose() async {
    await _server?.close();
    _server = null;
    if (!_showRequests.isClosed) {
      await _showRequests.close();
    }
    try {
      await _lockFile?.unlock();
    } catch (_) {
      // Abaikan: proses tetap melepas lock saat keluar.
    }
    await _lockFile?.close();
    _lockFile = null;
  }
}
