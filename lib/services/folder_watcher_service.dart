import 'dart:async';
import 'dart:io';
import '../models/game_profile.dart';

class FolderWatcherService {
  final Duration debounceDuration;
  final Future<void> Function(GameProfile game) onFolderSettled;

  final Map<String, StreamSubscription<FileSystemEvent>> _subscriptions = {};
  final Map<String, Timer> _debounceTimers = {};
  final Set<String> _pausedGameIds = {};

  FolderWatcherService({
    this.debounceDuration = const Duration(seconds: 5),
    required this.onFolderSettled,
  });

  /// Memulai pemantauan folder untuk seluruh daftar game aktif
  Future<void> watchGames(List<GameProfile> games) async {
    await disposeAll();
    for (final game in games) {
      await watchSingleGame(game);
    }
  }

  /// Memantau satu folder game secara rekursif
  Future<void> watchSingleGame(GameProfile game) async {
    await stopWatching(game.id);
    final dir = Directory(game.localPath);
    if (!await dir.exists()) return;

    // Abaikan file sementara/lock yang sering dibuat emulator saat berjalan
    bool isIgnoredFile(String path) {
      final lower = path.toLowerCase();
      return lower.endsWith('.tmp') ||
          lower.endsWith('.lock') ||
          lower.endsWith('.journal') ||
          lower.endsWith('.wal');
    }

    final sub = dir.watch(recursive: true).listen((event) {
      if (_pausedGameIds.contains(game.id)) return;
      if (isIgnoredFile(event.path)) return;

      // Reset timer setiap kali ada perubahan file baru di dalam folder
      _debounceTimers[game.id]?.cancel();
      _debounceTimers[game.id] = Timer(debounceDuration, () async {
        await onFolderSettled(game);
      });
    });

    _subscriptions[game.id] = sub;
  }

  /// Menjeda pemantauan sementara (wajib dipakai saat proses download/ekstrak dari Drive berlangsung agar tidak memicu loop upload)
  void pauseWatching(String gameId) {
    _pausedGameIds.add(gameId);
    _debounceTimers[gameId]?.cancel();
  }

  /// Melanjutkan pemantauan kembali setelah download/ekstrak selesai
  void resumeWatching(String gameId) {
    // Beri jeda 1 detik agar event write sistem operasi selesai sebelum watcher aktif kembali
    Future.delayed(const Duration(seconds: 1), () {
      _pausedGameIds.remove(gameId);
    });
  }

  Future<void> stopWatching(String gameId) async {
    _debounceTimers[gameId]?.cancel();
    _debounceTimers.remove(gameId);
    await _subscriptions[gameId]?.cancel();
    _subscriptions.remove(gameId);
  }

  Future<void> disposeAll() async {
    for (final timer in _debounceTimers.values) {
      timer.cancel();
    }
    _debounceTimers.clear();
    for (final sub in _subscriptions.values) {
      await sub.cancel();
    }
    _subscriptions.clear();
  }
}