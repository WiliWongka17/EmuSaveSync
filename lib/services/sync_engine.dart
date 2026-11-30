import 'dart:io';
import '../models/game_profile.dart';
import 'archive_service.dart';
import 'drive_service.dart';

enum SyncActionType {
  upToDate,
  pushedToCloud,
  pulledFromCloud,
  conflictDetected,
}

class SyncConflictInfo {
  final String localMd5;
  final DateTime localModifiedAt;
  final String cloudMd5;
  final DateTime cloudUpdatedAt;
  final String cloudDeviceName;
  final String cloudFileId;

  SyncConflictInfo({
    required this.localMd5,
    required this.localModifiedAt,
    required this.cloudMd5,
    required this.cloudUpdatedAt,
    required this.cloudDeviceName,
    required this.cloudFileId,
  });
}

class SyncResult {
  final SyncActionType action;
  final String message;
  final SyncConflictInfo? conflict;

  SyncResult({
    required this.action,
    required this.message,
    this.conflict,
  });
}

class BackupHistoryItem {
  final String fileId;
  final String checksumMd5;
  final DateTime uploadedAt;
  final String deviceName;

  BackupHistoryItem({
    required this.fileId,
    required this.checksumMd5,
    required this.uploadedAt,
    required this.deviceName,
  });

  factory BackupHistoryItem.fromJson(Map<String, dynamic> json) {
    return BackupHistoryItem(
      fileId: json['drive_file_id'] as String,
      checksumMd5: json['checksum_md5'] as String? ?? '',
      uploadedAt:
          DateTime.tryParse(json['uploaded_at'] ?? '') ?? DateTime.now().toUtc(),
      deviceName: json['device_name'] as String? ?? 'Unknown Device',
    );
  }
}

class CloudProfileSummary {
  final String id;
  final String title;
  final String lastDeviceName;
  final DateTime updatedAt;

  CloudProfileSummary({
    required this.id,
    required this.title,
    required this.lastDeviceName,
    required this.updatedAt,
  });
}

class SyncEngine {
  static const int maxRollingBackups = 5;

  final DriveSyncService driveService;
  final ArchiveService archiveService;
  final String deviceName;

  SyncEngine({
    required this.driveService,
    required this.archiveService,
    required this.deviceName,
  });

  Future<DateTime> _getLatestLocalModified(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return DateTime.fromMillisecondsSinceEpoch(0);

    DateTime latest = DateTime.fromMillisecondsSinceEpoch(0);
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) {
        final stat = await entity.stat();
        if (stat.modified.isAfter(latest)) {
          latest = stat.modified;
        }
      }
    }
    return latest.toUtc();
  }

  Future<SyncResult> smartSync(GameProfile game) async {
    final currentLocalMd5 =
        await archiveService.calculateFolderMd5(game.localPath);
    final manifest = await driveService.fetchManifest();
    final gamesMap = manifest['games'] as Map<String, dynamic>;
    final cloudData = gamesMap[game.id] as Map<String, dynamic>?;

    if (cloudData == null || cloudData['drive_file_id'] == null) {
      if (currentLocalMd5.isEmpty) {
        return SyncResult(
          action: SyncActionType.upToDate,
          message: 'Local folder is empty and no cloud data exists yet.',
        );
      }
      await forcePush(game, manifest: manifest, precomputedMd5: currentLocalMd5);
      return SyncResult(
        action: SyncActionType.pushedToCloud,
        message: 'Initial save for ${game.title} uploaded to Google Drive.',
      );
    }

    final cloudMd5 = cloudData['checksum_md5'] as String? ?? '';
    final cloudFileId = cloudData['drive_file_id'] as String;
    final cloudUpdatedAt =
        DateTime.tryParse(cloudData['updated_at'] ?? '') ?? DateTime.now().toUtc();
    final cloudDevice = cloudData['device_name'] as String? ?? 'Another Device';

    if (currentLocalMd5 == cloudMd5) {
      game.lastMd5 = currentLocalMd5;
      game.driveFileId = cloudFileId;
      game.lastSyncedAt = DateTime.now().toUtc();
      return SyncResult(
        action: SyncActionType.upToDate,
        message: '${game.title} is already up to date.',
      );
    }

    final localChanged = (game.lastMd5 == null)
        ? currentLocalMd5.isNotEmpty
        : (currentLocalMd5 != game.lastMd5);
    final cloudChanged =
        (game.lastMd5 == null) ? true : (cloudMd5 != game.lastMd5);

    if (localChanged && !cloudChanged) {
      await forcePush(game, manifest: manifest, precomputedMd5: currentLocalMd5);
      return SyncResult(
        action: SyncActionType.pushedToCloud,
        message: 'Local changes for ${game.title} uploaded to Google Drive.',
      );
    }

    if ((!localChanged && cloudChanged) || currentLocalMd5.isEmpty) {
      await forcePull(game, cloudFileId);
      return SyncResult(
        action: SyncActionType.pulledFromCloud,
        message: 'Latest save for ${game.title} downloaded from $cloudDevice.',
      );
    }

    final localModTime = await _getLatestLocalModified(game.localPath);
    return SyncResult(
      action: SyncActionType.conflictDetected,
      message: 'Save conflict detected for ${game.title}!',
      conflict: SyncConflictInfo(
        localMd5: currentLocalMd5,
        localModifiedAt: localModTime,
        cloudMd5: cloudMd5,
        cloudUpdatedAt: cloudUpdatedAt,
        cloudDeviceName: cloudDevice,
        cloudFileId: cloudFileId,
      ),
    );
  }

  Future<void> forcePush(
    GameProfile game, {
    Map<String, dynamic>? manifest,
    String? precomputedMd5,
  }) async {
    final currentMd5 = precomputedMd5 ??
        await archiveService.calculateFolderMd5(game.localPath);
    final zipFile = await archiveService.zipSaveFolder(game.localPath, game.id);

    final activeManifest = manifest ?? await driveService.fetchManifest();
    final gamesMap = activeManifest['games'] as Map<String, dynamic>;
    final existingGameData = gamesMap[game.id] as Map<String, dynamic>?;

    final fileId = await driveService.uploadSaveZip(zipFile, game.id, null);
    final now = DateTime.now().toUtc();

    final List<dynamic> historyList = List<dynamic>.from(
      existingGameData?['history'] as List<dynamic>? ?? [],
    );

    if (existingGameData != null &&
        existingGameData['drive_file_id'] != null &&
        historyList.isEmpty) {
      historyList.add({
        'drive_file_id': existingGameData['drive_file_id'],
        'checksum_md5': existingGameData['checksum_md5'] ?? '',
        'uploaded_at': existingGameData['updated_at'] ?? now.toIso8601String(),
        'device_name': existingGameData['device_name'] ?? 'Previous Device',
      });
    }

    historyList.insert(0, {
      'drive_file_id': fileId,
      'checksum_md5': currentMd5,
      'uploaded_at': now.toIso8601String(),
      'device_name': deviceName,
    });

    while (historyList.length > maxRollingBackups) {
      final oldestEntry = historyList.removeLast() as Map<String, dynamic>;
      final oldFileId = oldestEntry['drive_file_id'] as String?;
      if (oldFileId != null && oldFileId != fileId) {
        await driveService.deleteFile(oldFileId);
      }
    }

    gamesMap[game.id] = {
      'title': game.title,
      'drive_file_id': fileId,
      'checksum_md5': currentMd5,
      'updated_at': now.toIso8601String(),
      'device_name': deviceName,
      'history': historyList,
    };
    await driveService.saveManifest(activeManifest);

    game.driveFileId = fileId;
    game.lastMd5 = currentMd5;
    game.lastSyncedAt = now;
  }

  Future<void> forcePull(GameProfile game, String cloudFileId) async {
    await archiveService.createLocalBackup(game.localPath, game.id);
    final downloadedZip =
        await driveService.downloadSaveZip(cloudFileId, game.id);
    await archiveService.unzipSaveFolder(downloadedZip, game.localPath);

    final newMd5 = await archiveService.calculateFolderMd5(game.localPath);
    game.driveFileId = cloudFileId;
    game.lastMd5 = newMd5;
    game.lastSyncedAt = DateTime.now().toUtc();
  }

  Future<List<BackupHistoryItem>> getBackupHistory(String gameId) async {
    final manifest = await driveService.fetchManifest();
    final gamesMap = manifest['games'] as Map<String, dynamic>;
    final gameData = gamesMap[gameId] as Map<String, dynamic>?;
    if (gameData == null) return [];

    final rawHistory = gameData['history'] as List<dynamic>? ?? [];
    if (rawHistory.isEmpty && gameData['drive_file_id'] != null) {
      return [
        BackupHistoryItem(
          fileId: gameData['drive_file_id'] as String,
          checksumMd5: gameData['checksum_md5'] as String? ?? '',
          uploadedAt: DateTime.tryParse(gameData['updated_at'] ?? '') ??
              DateTime.now().toUtc(),
          deviceName: gameData['device_name'] as String? ?? 'Device',
        ),
      ];
    }

    return rawHistory
        .map((item) => BackupHistoryItem.fromJson(item as Map<String, dynamic>))
        .toList();
  }

  /// Mengambil daftar seluruh profil game yang tersimpan di sync_manifest.json pada Google Drive
  Future<List<CloudProfileSummary>> getCloudProfiles() async {
    final manifest = await driveService.fetchManifest();
    final gamesMap = manifest['games'] as Map<String, dynamic>? ?? {};

    final List<CloudProfileSummary> profiles = [];
    gamesMap.forEach((key, value) {
      if (value is Map<String, dynamic>) {
        profiles.add(
          CloudProfileSummary(
            id: key,
            title: value['title'] as String? ?? key,
            lastDeviceName: value['device_name'] as String? ?? 'Unknown Device',
            updatedAt: DateTime.tryParse(value['updated_at'] ?? '') ??
                DateTime.now().toUtc(),
          ),
        );
      }
    });

    profiles.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return profiles;
  }

  Future<void> deleteGameFromCloud(String gameId) async {
    final manifest = await driveService.fetchManifest();
    final gamesMap = manifest['games'] as Map<String, dynamic>;
    final gameData = gamesMap[gameId] as Map<String, dynamic>?;
    if (gameData == null) return;

    final Set<String> fileIdsToDelete = {};

    final activeFileId = gameData['drive_file_id'] as String?;
    if (activeFileId != null) {
      fileIdsToDelete.add(activeFileId);
    }

    final rawHistory = gameData['history'] as List<dynamic>? ?? [];
    for (final item in rawHistory) {
      if (item is Map<String, dynamic>) {
        final historyId = item['drive_file_id'] as String?;
        if (historyId != null) {
          fileIdsToDelete.add(historyId);
        }
      }
    }

    for (final fileId in fileIdsToDelete) {
      await driveService.deleteFile(fileId);
    }

    gamesMap.remove(gameId);
    await driveService.saveManifest(manifest);
  }
}