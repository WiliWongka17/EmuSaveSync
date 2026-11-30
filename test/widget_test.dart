// Basic tests for emu_save_sync.
//
// NOTE: SyncDashboardScreen calls desktop plugins (window_manager/tray_manager)
// in initState, so widget tests of the full app are unreliable on CI. These
// tests cover the pure model logic instead.

import 'package:flutter_test/flutter_test.dart';

import 'package:emu_save_sync/models/game_profile.dart';

void main() {
  test('GameProfile JSON round-trip preserves fields', () {
    final game = GameProfile(
      id: 'pokemon_emerald',
      title: 'Pokemon Emerald',
      localPath: r'C:\saves\emerald',
      driveFileId: 'abc123',
      lastMd5: 'deadbeef',
      lastSyncedAt: DateTime.utc(2026, 1, 2, 3, 4, 5),
    );

    final restored = GameProfile.fromJson(game.toJson());

    expect(restored.id, game.id);
    expect(restored.title, game.title);
    expect(restored.localPath, game.localPath);
    expect(restored.driveFileId, game.driveFileId);
    expect(restored.lastMd5, game.lastMd5);
    expect(restored.lastSyncedAt, game.lastSyncedAt);
  });

  test('GameProfile handles null optional fields', () {
    final restored = GameProfile.fromJson({
      'id': 'g1',
      'title': 'Game 1',
      'localPath': '/tmp/g1',
      'driveFileId': null,
      'lastMd5': null,
      'lastSyncedAt': null,
    });

    expect(restored.driveFileId, isNull);
    expect(restored.lastMd5, isNull);
    expect(restored.lastSyncedAt, isNull);
  });
}
