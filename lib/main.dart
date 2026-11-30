import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';
import 'models/game_profile.dart';
import 'services/archive_service.dart';
import 'services/auth_service.dart';
import 'services/drive_service.dart';
import 'services/folder_watcher_service.dart';
import 'services/single_instance_service.dart';
import 'services/startup_service.dart';
import 'services/sync_engine.dart';
import 'theme/app_theme.dart';

const String kAppVersion = 'v1.0.0';

bool get _isDesktop =>
    Platform.isWindows || Platform.isLinux || Platform.isMacOS;

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  // Saat dijalankan oleh Windows auto-start, jangan tampilkan jendela:
  // aplikasi langsung hidup di System Tray dan menjalankan auto-sync.
  final startHidden = args.contains(StartupService.autostartFlag);

  // Cek instance lain sebelum jendela sempat ditampilkan. Instance kedua akan
  // memfokuskan jendela yang sudah ada lalu keluar.
  final singleInstance = await SingleInstanceService.acquire();
  final isSecondary =
      singleInstance.status == SingleInstanceStatus.alreadyRunning;

  if (_isDesktop) {
    await windowManager.ensureInitialized();

    const windowOptions = WindowOptions(
      size: Size(480, 740),
      minimumSize: Size(420, 560),
      center: true,
      title: 'EmuSaveSync',
    );

    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      if (!isSecondary && !startHidden) {
        await windowManager.show();
        await windowManager.focus();
      }
      // Instance kedua (fallback pesan) harus bisa ditutup biasa.
      await windowManager.setPreventClose(!isSecondary);
    });
  }

  if (isSecondary) {
    // Instance utama sudah diminta menampilkan jendelanya, atau ini autostart
    // yang tidak perlu UI: keluar diam-diam tanpa sempat menggambar frame.
    if (singleInstance.showRequestSent || startHidden) {
      exit(0);
    }
    runApp(const AlreadyRunningApp());
    return;
  }

  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'EmuSaveSync',
    theme: AppTheme.lightTheme,
    home: SyncDashboardScreen(singleInstance: singleInstance),
  ));
}

/// Jendela fallback saat instance kedua tidak bisa menghubungi instance utama.
class AlreadyRunningApp extends StatelessWidget {
  const AlreadyRunningApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'EmuSaveSync',
      theme: AppTheme.lightTheme,
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.info_outline_rounded,
                  size: 40,
                  color: AppColors.mintGreen,
                ),
                const SizedBox(height: 16),
                const Text(
                  'EmuSaveSync is already running.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Look for its icon in the system tray (bottom-right of the '
                  'taskbar).',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: () => exit(0),
                  child: const Text('Close'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class SyncDashboardScreen extends StatefulWidget {
  const SyncDashboardScreen({super.key, this.singleInstance});

  final SingleInstanceService? singleInstance;

  @override
  State<SyncDashboardScreen> createState() => _SyncDashboardScreenState();
}

class _SyncDashboardScreenState extends State<SyncDashboardScreen>
    with WindowListener, TrayListener {
  final _authService = DesktopAuthService();
  final _archiveService = ArchiveService();
  final _startupService = StartupService();
  final _searchController = TextEditingController();

  late final FolderWatcherService _watcherService;
  SyncEngine? _syncEngine;
  List<GameProfile> _games = [];
  final List<String> _activityLogs = [];
  String _statusLog = 'Ready. Please sign in to Google Drive.';
  String _searchQuery = '';
  bool _isBusy = false;
  bool _autoSyncEnabled = true;
  bool _startWithWindows = false;
  bool _isLogExpanded = false;

  // Interval polling metadata cloud di background (2 menit)
  static const Duration _pollInterval = Duration(minutes: 2);
  Timer? _autoSyncTimer;
  StreamSubscription<void>? _showRequestSub;

  @override
  void initState() {
    super.initState();
    if (_isDesktop) {
      windowManager.addListener(this);
      trayManager.addListener(this);
      _initSystemTray();
    }
    _appendLog('Started on ${Platform.localHostname} ($kAppVersion).');

    _watcherService = FolderWatcherService(
      debounceDuration: const Duration(seconds: 5),
      onFolderSettled: (game) async {
        if (!_autoSyncEnabled || _syncEngine == null) return;
        if (_isBusy) {
          _setStatus(
              'Changes detected in ${game.title}, waiting for current sync...');
          return;
        }
        _setStatus('Auto-Sync: File changes detected in ${game.title}...');
        await _runSmartSync(game);
      },
    );
    _initApp();
    // Instance lain minta jendela ini ditampilkan (user membuka app lagi).
    _showRequestSub =
        widget.singleInstance?.showRequests.listen((_) => _restoreFromTray());
  }

  @override
  void dispose() {
    _autoSyncTimer?.cancel();
    _showRequestSub?.cancel();
    _searchController.dispose();
    if (_isDesktop) {
      windowManager.removeListener(this);
      trayManager.removeListener(this);
    }
    _watcherService.disposeAll();
    super.dispose();
  }

  /// Memulai auto-sync: pull sekali saat launch + polling tiap 2 menit.
  void _startAutoSyncService() {
    _autoSyncTimer?.cancel();
    if (!_autoSyncEnabled || _syncEngine == null) return;
    // Auto-Pull on Launch
    _runBackgroundAutoSync();
    // Polling berkala di background (saat aplikasi aktif di System Tray)
    _autoSyncTimer = Timer.periodic(_pollInterval, (_) {
      _runBackgroundAutoSync();
    });
  }

  void _stopAutoSyncService() {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
  }

  /// Pengecekan cloud senyap: unduh bila cloud lebih baru, tanpa memblokir UI.
  /// Konflik hanya dicatat di log (tidak memunculkan dialog agar tidak merebut fokus).
  Future<void> _runBackgroundAutoSync() async {
    if (!_autoSyncEnabled || _syncEngine == null || _isBusy) return;
    setState(() => _isBusy = true);
    try {
      for (final game in List<GameProfile>.from(_games)) {
        if (!mounted) return;
        _watcherService.pauseWatching(game.id);
        try {
          final result = await _syncEngine!.smartSync(game);
          if (result.action != SyncActionType.upToDate) {
            await _saveLocalGames();
            _setStatus(result.message);
          }
        } catch (e) {
          debugPrint('Background auto-sync error for ${game.title}: $e');
        } finally {
          _watcherService.resumeWatching(game.id);
        }
      }
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  /// Potong hash MD5 agar aman dipakai di UI (hindari RangeError).
  String _shortHash(String hash) {
    if (hash.isEmpty) return '-';
    return hash.length > 8 ? hash.substring(0, 8) : hash;
  }

  void _appendLog(String message) {
    final now = DateTime.now();
    final timeStr =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    _activityLogs.insert(0, '[$timeStr] $message');
    if (_activityLogs.length > 30) {
      _activityLogs.removeLast();
    }
  }

  void _setStatus(String message) {
    setState(() {
      _statusLog = message;
      _appendLog(message);
    });
  }

  Future<void> _initSystemTray() async {
    if (!_isDesktop) return;

    // Path ikon harus absolut & benar di build release. Pakai aset yang
    // dibundel ke <exe>/data/flutter_assets/assets/app_icon.ico.
    final bundledIcon = p.join(
      File(Platform.resolvedExecutable).parent.path,
      'data',
      'flutter_assets',
      'assets',
      'app_icon.ico',
    );
    final iconPath =
        File(bundledIcon).existsSync() ? bundledIcon : 'assets/app_icon.ico';
    await trayManager.setIcon(iconPath);
    await trayManager.setToolTip('EmuSaveSync - Auto-Sync Active');

    final menu = Menu(
      items: [
        MenuItem(key: 'show_window', label: 'Open EmuSaveSync'),
        MenuItem(key: 'sync_all', label: 'Sync All Now'),
        MenuItem.separator(),
        MenuItem(key: 'exit_app', label: 'Quit'),
      ],
    );
    await trayManager.setContextMenu(menu);
  }

  Future<void> _restoreFromTray() async {
    if (!_isDesktop) return;
    await windowManager.show();
    await windowManager.focus();
  }

  Future<void> _hideToTray() async {
    if (!_isDesktop) return;
    await windowManager.hide();
  }

  Future<void> _quitApplication() async {
    await _watcherService.disposeAll();
    await widget.singleInstance?.dispose();
    if (_isDesktop) {
      await trayManager.destroy();
      await windowManager.setPreventClose(false);
      await windowManager.close();
    }
  }

  @override
  void onWindowMinimize() {
    _hideToTray();
  }

  @override
  void onWindowClose() {
    _hideToTray();
  }

  @override
  void onTrayIconMouseDown() {
    _restoreFromTray();
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    switch (menuItem.key) {
      case 'show_window':
        await _restoreFromTray();
        break;
      case 'sync_all':
        if (_syncEngine != null && !_isBusy && _games.isNotEmpty) {
          for (final g in _games) {
            await _runSmartSync(g);
          }
        }
        break;
      case 'exit_app':
        await _quitApplication();
        break;
    }
  }

  Future<void> _initApp() async {
    await _loadLocalGames();
    await _refreshStartupState();
    try {
      final client = await _authService.getAuthClient(interactive: false);
      if (client != null) {
        setState(() {
          _syncEngine = SyncEngine(
            driveService: DriveSyncService(client),
            archiveService: _archiveService,
            deviceName: Platform.localHostname,
          );
        });
        _setStatus('Connected to Google Drive (${Platform.localHostname}).');
        if (_autoSyncEnabled && _isDesktop) {
          await _watcherService.watchGames(_games);
        }
        _startAutoSyncService();
      }
    } on MissingCredentialsException catch (e) {
      _setStatus('$e');
    } catch (e) {
      _setStatus('Google Drive init failed: $e');
    }
  }

  Future<void> _loadLocalGames() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('saved_games_list');
    final autoSyncPref = prefs.getBool('auto_sync_enabled') ?? true;
    if (raw != null) {
      final list = jsonDecode(raw) as List;
      setState(() {
        _games = list.map((e) => GameProfile.fromJson(e)).toList();
        _autoSyncEnabled = autoSyncPref;
      });
    } else {
      setState(() => _autoSyncEnabled = autoSyncPref);
    }
  }

  Future<void> _saveLocalGames() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'saved_games_list',
      jsonEncode(_games.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> _toggleAutoSync(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('auto_sync_enabled', value);
    setState(() => _autoSyncEnabled = value);
    _setStatus(
      value
          ? 'Auto-Sync enabled: Watching ${_games.length} save folder(s).'
          : 'Auto-Sync disabled.',
    );

    if (_isDesktop) {
      await trayManager.setToolTip(
        value
            ? 'EmuSaveSync - Auto-Sync Active'
            : 'EmuSaveSync - Auto-Sync Inactive',
      );
    }

    if (value && _syncEngine != null && _isDesktop) {
      await _watcherService.watchGames(_games);
    } else {
      await _watcherService.disposeAll();
    }

    if (value) {
      _startAutoSyncService();
    } else {
      _stopAutoSyncService();
    }
  }

  /// Sinkronkan toggle dengan registry (source of truth), sekaligus
  /// memperbaiki path bila aplikasi dipindah atau di-update.
  Future<void> _refreshStartupState() async {
    if (!_startupService.isSupported) return;
    await _startupService.refresh();
    final enabled = await _startupService.isEnabled();
    if (!mounted) return;
    setState(() => _startWithWindows = enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('start_with_windows', enabled);
  }

  Future<void> _toggleStartWithWindows(bool value) async {
    if (!_startupService.isSupported || _isBusy) return;
    setState(() => _isBusy = true);
    try {
      final ok = value
          ? await _startupService.enable()
          : await _startupService.disable();
      if (!ok) {
        _setStatus(
          'Failed to ${value ? 'enable' : 'disable'} Start with Windows.',
        );
        return;
      }
      if (!mounted) return;
      setState(() => _startWithWindows = value);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('start_with_windows', value);
      _setStatus(
        value
            ? 'Start with Windows enabled: app will start hidden in the tray after login.'
            : 'Start with Windows disabled.',
      );
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _handleLogin() async {
    setState(() => _isBusy = true);
    _setStatus('Opening browser for Google Sign-In...');
    try {
      final client = await _authService.getAuthClient(interactive: true);
      if (client != null) {
        setState(() {
          _syncEngine = SyncEngine(
            driveService: DriveSyncService(client),
            archiveService: _archiveService,
            deviceName: Platform.localHostname,
          );
        });
        _setStatus('Signed in! Connected (${Platform.localHostname}).');
        if (_autoSyncEnabled && _isDesktop) {
          await _watcherService.watchGames(_games);
        }
        _startAutoSyncService();
      }
    } catch (e) {
      _setStatus('Sign-in failed: $e');
    } finally {
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _openLocalFolder(String folderPath) async {
    final dir = Directory(folderPath);
    if (!await dir.exists()) {
      _setStatus('Folder not found: $folderPath');
      return;
    }

    if (Platform.isWindows) {
      await Process.run('explorer.exe', [folderPath]);
    } else if (Platform.isMacOS) {
      await Process.run('open', [folderPath]);
    } else if (Platform.isLinux) {
      await Process.run('xdg-open', [folderPath]);
    }
  }

  Future<void> _addGameDialog() async {
    final titleController = TextEditingController();
    String? selectedPath;
    String? importedCloudId;
    List<CloudProfileSummary> availableCloudProfiles = [];
    bool isLoadingCloud = _syncEngine != null;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          if (isLoadingCloud) {
            isLoadingCloud = false;
            _syncEngine!.getCloudProfiles().then((profiles) {
              final existingIds = _games.map((g) => g.id).toSet();
              final missingLocally =
                  profiles.where((p) => !existingIds.contains(p.id)).toList();
              if (ctx.mounted) {
                setDialogState(() {
                  availableCloudProfiles = missingLocally;
                });
              }
            }).catchError((_) {});
          }

          // Filter daftar cloud berdasarkan ketikan di Game Title (jika belum ada yang dipilih)
          final query = titleController.text.trim().toLowerCase();
          final filteredCloudProfiles = (importedCloudId == null && query.isNotEmpty)
              ? availableCloudProfiles
                  .where((p) => p.title.toLowerCase().contains(query))
                  .toList()
              : availableCloudProfiles;

          return AlertDialog(
            title: const Text('Add Game Save Profile'),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (availableCloudProfiles.isNotEmpty) ...[
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'Import from Google Drive',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: AppColors.textSecondary,
                            ),
                          ),
                          Text(
                            '${filteredCloudProfiles.length} available',
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: AppColors.textMuted,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (filteredCloudProfiles.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 6),
                          child: Text(
                            'No matching cloud profile. Saving will create a new profile.',
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.textMuted,
                            ),
                          ),
                        )
                      else
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 130),
                          child: SingleChildScrollView(
                            child: Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: filteredCloudProfiles.map((cloudItem) {
                                final isSelected = importedCloudId == cloudItem.id;
                                return ChoiceChip(
                                  label: Text(
                                    cloudItem.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  selected: isSelected,
                                  selectedColor: AppColors.mintGreen,
                                  backgroundColor: AppColors.surface,
                                  labelStyle: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: isSelected
                                        ? AppColors.charcoal
                                        : AppColors.textPrimary,
                                  ),
                                  side: BorderSide(
                                    color: isSelected
                                        ? AppColors.charcoal.withValues(alpha: 0.3)
                                        : AppColors.border,
                                  ),
                                  onSelected: (selected) {
                                    setDialogState(() {
                                      if (selected) {
                                        importedCloudId = cloudItem.id;
                                        titleController.text = cloudItem.title;
                                      } else {
                                        importedCloudId = null;
                                        titleController.clear();
                                      }
                                    });
                                  },
                                );
                              }).toList(),
                            ),
                          ),
                        ),
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
                        child: Divider(height: 1),
                      ),
                    ],
                    TextField(
                      controller: titleController,
                      onChanged: (_) {
                        setDialogState(() {
                          if (importedCloudId != null) {
                            importedCloudId = null;
                          }
                        });
                      },
                      decoration: const InputDecoration(
                        labelText: 'Game Title',
                        hintText: 'Type to search cloud or create new...',
                      ),
                    ),
                    const SizedBox(height: 16),
                    OutlinedButton.icon(
                      icon: const Icon(Icons.folder_open,
                          color: AppColors.softViolet),
                      label: Text(
                        selectedPath ?? 'Select Emulator Save Folder',
                        overflow: TextOverflow.ellipsis,
                      ),
                      onPressed: () async {
                        final path = await FilePicker.platform.getDirectoryPath();
                        if (path != null) {
                          setDialogState(() => selectedPath = path);
                        }
                      },
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () async {
                  if (titleController.text.isNotEmpty && selectedPath != null) {
                    final id = importedCloudId ??
                        titleController.text
                            .toLowerCase()
                            .replaceAll(RegExp(r'[^a-z0-9]'), '_');
                    final newGame = GameProfile(
                      id: id,
                      title: titleController.text,
                      localPath: selectedPath!,
                    );
                    setState(() => _games.add(newGame));
                    await _saveLocalGames();
                    _setStatus(importedCloudId != null
                        ? 'Imported cloud profile: ${newGame.title}.'
                        : 'Added new profile: ${newGame.title}.');
                    if (_autoSyncEnabled && _syncEngine != null && _isDesktop) {
                      await _watcherService.watchSingleGame(newGame);
                    }
                    if (ctx.mounted) Navigator.pop(ctx);
                  }
                },
                child: const Text('Save'),
              ),
            ],
          );
        },
      ),
    );
    titleController.dispose();
  }

  Future<void> _confirmDeleteGameDialog(GameProfile game) async {
    bool deleteCloudBackup = false;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          icon: const Icon(
            Icons.delete_forever_rounded,
            color: AppColors.coralRed,
            size: 38,
          ),
          title: Text('Delete Profile: ${game.title}?'),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'This profile will be removed from this device. Your local save files on disk will remain untouched.',
                ),
                if (_syncEngine != null) ...[
                  const SizedBox(height: 12),
                  CheckboxListTile(
                    value: deleteCloudBackup,
                    activeColor: AppColors.coralRed,
                    checkColor: AppColors.pureWhite,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: const Text(
                      'Also delete all cloud backups on Google Drive',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    subtitle: const Text(
                      'Permanently deletes all backup versions (v1–v5) from the cloud.',
                      style: TextStyle(
                          fontSize: 12, color: AppColors.textSecondary),
                    ),
                    onChanged: (val) {
                      setDialogState(() => deleteCloudBackup = val ?? false);
                    },
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.coralRed,
                foregroundColor: AppColors.pureWhite,
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Delete'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true) return;

    await _watcherService.stopWatching(game.id);

    if (deleteCloudBackup && _syncEngine != null) {
      setState(() => _isBusy = true);
      _setStatus('Deleting profile & cloud data for ${game.title}...');
      try {
        await _syncEngine!.deleteGameFromCloud(game.id);
      } catch (e) {
        _setStatus('Failed to delete cloud data: $e');
      } finally {
        if (mounted) setState(() => _isBusy = false);
      }
    }

    setState(() => _games.removeWhere((item) => item == game));
    _setStatus(
      deleteCloudBackup
          ? 'Profile ${game.title} and cloud backups deleted.'
          : 'Profile ${game.title} removed from this device.',
    );
    await _saveLocalGames();
  }

  Future<void> _runSmartSync(GameProfile game) async {
    if (_syncEngine == null) return;
    _watcherService.pauseWatching(game.id);
    setState(() => _isBusy = true);
    _setStatus('Syncing ${game.title}...');

    try {
      final result = await _syncEngine!.smartSync(game);

      if (result.action == SyncActionType.conflictDetected &&
          result.conflict != null) {
        if (_isDesktop) {
          final isVisible = await windowManager.isVisible();
          if (!isVisible) {
            await _restoreFromTray();
          }
        }
        setState(() => _isBusy = false);
        await _showConflictDialog(game, result.conflict!);
      } else {
        _setStatus(result.message);
        await _saveLocalGames();
      }
    } catch (e) {
      _setStatus('Sync error for ${game.title}: $e');
    } finally {
      _watcherService.resumeWatching(game.id);
      if (mounted) setState(() => _isBusy = false);
    }
  }

  Future<void> _showConflictDialog(
      GameProfile game, SyncConflictInfo conflict) async {
    final choice = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        icon: const Icon(
          Icons.warning_amber_rounded,
          color: AppColors.coralRed,
          size: 38,
        ),
        title: Text('Save Conflict: ${game.title}'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Both local and Google Drive saves have changed since the last sync. Choose which version to keep:',
              ),
              const SizedBox(height: 14),
              Container(
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppColors.softViolet, width: 1.5),
                ),
                child: ListTile(
                  leading:
                      const Icon(Icons.devices, color: AppColors.softViolet),
                  title: Text(
                    'Local Version (${Platform.localHostname})',
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 13.5,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  subtitle: Text(
                    'Modified: ${conflict.localModifiedAt.toLocal().toString().split('.').first}\nMD5: ${_shortHash(conflict.localMd5)}...',
                    style: const TextStyle(
                        color: AppColors.textSecondary, fontSize: 12),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Container(
                decoration: BoxDecoration(
                  color: AppColors.mintGreen.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                      color: AppColors.charcoal.withValues(alpha: 0.25)),
                ),
                child: ListTile(
                  leading: const Icon(Icons.cloud, color: AppColors.charcoal),
                  title: Text(
                    'Cloud Version (${conflict.cloudDeviceName})',
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 13.5,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  subtitle: Text(
                    'Uploaded: ${conflict.cloudUpdatedAt.toLocal().toString().split('.').first}\nMD5: ${_shortHash(conflict.cloudMd5)}...',
                    style: const TextStyle(
                        color: AppColors.textSecondary, fontSize: 12),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: const Text('Defer'),
          ),
          OutlinedButton(
            onPressed: () => Navigator.pop(ctx, 'cloud'),
            child: const Text('Use Cloud'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'local'),
            child: const Text('Use Local'),
          ),
        ],
      ),
    );

    if (choice == 'local') {
      setState(() => _isBusy = true);
      _setStatus('Overwriting cloud with local save for ${game.title}...');
      await _syncEngine!.forcePush(game);
      await _saveLocalGames();
      setState(() => _isBusy = false);
      _setStatus('Conflict resolved: Local save for ${game.title} uploaded.');
    } else if (choice == 'cloud') {
      setState(() => _isBusy = true);
      _setStatus(
          'Backing up local files & downloading cloud save for ${game.title}...');
      await _syncEngine!.forcePull(game, conflict.cloudFileId);
      await _saveLocalGames();
      setState(() => _isBusy = false);
      _setStatus(
          'Conflict resolved: Cloud save for ${game.title} applied (local backup saved).');
    } else {
      _setStatus('Sync for ${game.title} deferred.');
    }
  }

  Future<void> _showBackupHistoryDialog(GameProfile game) async {
    if (_syncEngine == null) return;
    setState(() => _isBusy = true);
    _setStatus('Fetching cloud backup history for ${game.title}...');

    List<BackupHistoryItem> history = [];
    try {
      history = await _syncEngine!.getBackupHistory(game.id);
    } catch (e) {
      setState(() => _isBusy = false);
      _setStatus('Failed to fetch backup history: $e');
      return;
    }

    setState(() => _isBusy = false);
    _setStatus('Showing ${history.length} backup version(s) for ${game.title}.');

    if (!mounted) return;

    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.history, color: AppColors.softViolet, size: 34),
        title: Text('Backup History: ${game.title}'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460, maxHeight: 360),
          child: SizedBox(
            width: double.maxFinite,
            child: history.isEmpty
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                        'No cloud backups found on Google Drive for this game yet.'),
                  )
                : ListView.separated(
                    shrinkWrap: true,
                    itemCount: history.length,
                    separatorBuilder: (_, _) => const Divider(height: 12),
                    itemBuilder: (ctx, index) {
                      final item = history[index];
                      final isLatest = index == 0;
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        leading: CircleAvatar(
                          backgroundColor: isLatest
                              ? AppColors.mintGreen
                              : AppColors.surfaceElevated,
                          child: Text(
                            'v${history.length - index}',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 13,
                              color: isLatest
                                  ? AppColors.charcoal
                                  : AppColors.textSecondary,
                            ),
                          ),
                        ),
                        title: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${item.uploadedAt.toLocal()}'.split('.').first,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 13,
                                  color: AppColors.textPrimary,
                                ),
                              ),
                            ),
                            if (isLatest)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: AppColors.mintGreen,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: const Text(
                                  'Active',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: AppColors.charcoal,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        subtitle: Text(
                          'Device: ${item.deviceName} • MD5: ${_shortHash(item.checksumMd5)}',
                          style: const TextStyle(
                              fontSize: 11.5, color: AppColors.textSecondary),
                        ),
                        trailing: OutlinedButton(
                          onPressed: () async {
                            Navigator.pop(ctx);
                            _watcherService.pauseWatching(game.id);
                            try {
                              setState(() => _isBusy = true);
                              _setStatus(
                                  'Restoring version ${item.uploadedAt.toLocal()} for ${game.title}...');
                              await _syncEngine!.forcePull(game, item.fileId);
                              await _saveLocalGames();
                              setState(() => _isBusy = false);
                              _setStatus(
                                  'Successfully restored ${game.title} from backup.');
                            } finally {
                              _watcherService.resumeWatching(game.id);
                            }
                          },
                          child: const Text('Restore'),
                        ),
                      );
                    },
                  ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  /// Kartu Game Adaptif dengan Garis Indikator Kiri Presisi
  Widget _buildGameCard(GameProfile game) {
    final hasSynced = game.lastSyncedAt != null;

    return Card(
      clipBehavior: Clip.antiAlias,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Garis indikator kiri menyatu presisi dengan lengkungan Card
            Container(
              width: 5,
              color: hasSynced ? AppColors.mintGreen : AppColors.statusOffline,
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Baris 1: Judul Game + Tombol Sync Utama + Menu Opsi
                    Row(
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: AppColors.pureWhite,
                            borderRadius: BorderRadius.circular(9),
                            border: Border.all(color: AppColors.border),
                          ),
                          child: const Icon(
                            Icons.save_rounded,
                            color: AppColors.softViolet,
                            size: 18,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            game.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 15.5,
                              color: AppColors.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 8),
                            minimumSize: const Size(0, 34),
                          ),
                          icon: const Icon(Icons.sync, size: 16),
                          label: const Text('Sync'),
                          onPressed: (_syncEngine == null || _isBusy)
                              ? null
                              : () => _runSmartSync(game),
                        ),
                        PopupMenuButton<String>(
                          enabled: !_isBusy,
                          iconColor: AppColors.textPrimary,
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 36, minHeight: 36),
                          tooltip: 'Profile Options',
                          onSelected: (value) async {
                            if (value == 'delete') {
                              await _confirmDeleteGameDialog(game);
                              return;
                            }
                            if (_syncEngine == null) return;

                            _watcherService.pauseWatching(game.id);
                            try {
                              if (value == 'force_push') {
                                setState(() => _isBusy = true);
                                _setStatus(
                                    'Force pushing local save for ${game.title} to Drive...');
                                await _syncEngine!.forcePush(game);
                                await _saveLocalGames();
                                setState(() => _isBusy = false);
                                _setStatus(
                                    'Local save for ${game.title} uploaded to Drive.');
                              } else if (value == 'force_pull') {
                                setState(() => _isBusy = true);
                                _setStatus(
                                    'Checking cloud save for ${game.title}...');
                                final manifest = await _syncEngine!.driveService
                                    .fetchManifest();
                                final cloudFileId = manifest['games']?[game.id]
                                    ?['drive_file_id'] as String?;

                                if (cloudFileId != null) {
                                  await _syncEngine!.forcePull(game, cloudFileId);
                                  await _saveLocalGames();
                                  setState(() => _isBusy = false);
                                  _setStatus(
                                      'Cloud save for ${game.title} downloaded.');
                                } else {
                                  setState(() => _isBusy = false);
                                  _setStatus(
                                      'No cloud data found on Google Drive for ${game.title}.');
                                }
                              }
                            } finally {
                              _watcherService.resumeWatching(game.id);
                            }
                          },
                          itemBuilder: (ctx) => [
                            PopupMenuItem(
                              value: 'force_push',
                              enabled: _syncEngine != null,
                              child: const ListTile(
                                leading: Icon(Icons.cloud_upload,
                                    color: AppColors.softViolet),
                                title: Text('Force Push (Overwrite Cloud)'),
                                contentPadding: EdgeInsets.zero,
                              ),
                            ),
                            PopupMenuItem(
                              value: 'force_pull',
                              enabled: _syncEngine != null,
                              child: const ListTile(
                                leading: Icon(Icons.cloud_download,
                                    color: AppColors.charcoal),
                                title: Text('Force Pull (Overwrite Local)'),
                                contentPadding: EdgeInsets.zero,
                              ),
                            ),
                            const PopupMenuDivider(),
                            const PopupMenuItem(
                              value: 'delete',
                              child: ListTile(
                                leading: Icon(Icons.delete_outline,
                                    color: AppColors.coralRed),
                                title: Text(
                                  'Delete Profile',
                                  style: TextStyle(color: AppColors.coralRed),
                                ),
                                contentPadding: EdgeInsets.zero,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),

                    const SizedBox(height: 6),

                    // Baris 2: Path Folder Lokal
                    Text(
                      game.localPath,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.textSecondary,
                      ),
                    ),

                    const SizedBox(height: 10),

                    // Baris 3: Lencana Status Waktu Sync & Aksi Sekunder (Folder + History)
                    Row(
                      children: [
                        Flexible(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: hasSynced
                                  ? AppColors.mintGreen
                                  : AppColors.surfaceElevated,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  hasSynced
                                      ? Icons.check_circle_rounded
                                      : Icons.schedule_rounded,
                                  size: 12.5,
                                  color: hasSynced
                                      ? AppColors.charcoal
                                      : AppColors.textSecondary,
                                ),
                                const SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    hasSynced
                                        ? game.lastSyncedAt!
                                            .toLocal()
                                            .toString()
                                            .split('.')
                                            .first
                                        : 'Not synced yet',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: hasSynced
                                          ? AppColors.charcoal
                                          : AppColors.textSecondary,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (_isDesktop)
                          _buildCompactActionChip(
                            icon: Icons.folder_open_rounded,
                            label: 'Folder',
                            onTap: () => _openLocalFolder(game.localPath),
                          ),
                        if (_isDesktop) const SizedBox(width: 6),
                        _buildCompactActionChip(
                          icon: Icons.history_rounded,
                          label: 'History',
                          onTap: (_syncEngine == null || _isBusy)
                              ? null
                              : () => _showBackupHistoryDialog(game),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactActionChip({
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
  }) {
    final disabled = onTap == null;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(7),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: AppColors.pureWhite,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: AppColors.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 13.5,
              color: disabled ? AppColors.textMuted : AppColors.textPrimary,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: disabled ? AppColors.textMuted : AppColors.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Panel Footer Log Aktivitas + Nomor Versi
  Widget _buildActivityConsole() {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      height: _isLogExpanded ? 160 : 40,
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(
          top: BorderSide(color: AppColors.border, width: 1),
        ),
      ),
      child: Column(
        children: [
          InkWell(
            onTap: () => setState(() => _isLogExpanded = !_isLogExpanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  if (_isBusy)
                    const Padding(
                      padding: EdgeInsets.only(right: 8),
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppColors.softViolet,
                        ),
                      ),
                    )
                  else
                    const Padding(
                      padding: EdgeInsets.only(right: 8),
                      child: Icon(
                        Icons.terminal_rounded,
                        size: 15,
                        color: AppColors.softViolet,
                      ),
                    ),
                  Expanded(
                    child: Text(
                      _statusLog,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    kAppVersion,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textMuted,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    _isLogExpanded
                        ? Icons.keyboard_arrow_down_rounded
                        : Icons.keyboard_arrow_up_rounded,
                    size: 18,
                    color: AppColors.textSecondary,
                  ),
                ],
              ),
            ),
          ),
          if (_isLogExpanded) ...[
            const Divider(height: 1),
            Expanded(
              child: ListView.builder(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                itemCount: _activityLogs.length,
                itemBuilder: (ctx, idx) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(
                    _activityLogs[idx],
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isConnected = _syncEngine != null;

    final filteredGames = _games.where((g) {
      if (_searchQuery.isEmpty) return true;
      return g.title.toLowerCase().contains(_searchQuery.toLowerCase()) ||
          g.localPath.toLowerCase().contains(_searchQuery.toLowerCase());
    }).toList();

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: AppColors.softViolet,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Icon(
                Icons.sports_esports_rounded,
                color: AppColors.charcoal,
                size: 18,
              ),
            ),
            const SizedBox(width: 10),
            const Flexible(
              child: Text(
                'EmuSaveSync',
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 8),
            // Indikator titik status koneksi (Hijau = Connected, Merah = Disconnected)
            Tooltip(
              message: isConnected
                  ? 'Connected to Google Drive'
                  : 'Disconnected from Google Drive',
              child: Container(
                width: 11,
                height: 11,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: isConnected
                      ? AppColors.mintGreen
                      : AppColors.coralRed,
                  border: Border.all(
                    color: AppColors.charcoal.withValues(alpha: 0.35),
                    width: 1.2,
                  ),
                ),
              ),
            ),
          ],
        ),
        actions: [
          if (Platform.isWindows)
            IconButton(
              tooltip: _startWithWindows
                  ? 'Start with Windows: On (click to disable)'
                  : 'Start with Windows: Off (click to enable)',
              icon: Icon(
                Icons.rocket_launch_rounded,
                size: 20,
                color: _startWithWindows
                    ? AppColors.mintGreen
                    : AppColors.textMuted,
              ),
              onPressed: _isBusy
                  ? null
                  : () => _toggleStartWithWindows(!_startWithWindows),
            ),
          if (_isDesktop) ...[
            const Text(
              'Auto',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(width: 4),
            Switch(
              value: _autoSyncEnabled,
              onChanged: isConnected ? _toggleAutoSync : null,
            ),
          ],
          if (!isConnected)
            Padding(
              padding: const EdgeInsets.only(right: 12, left: 4),
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
                onPressed: _isBusy ? null : _handleLogin,
                icon: const Icon(Icons.login, size: 16),
                label: const Text('Sign In'),
              ),
            )
          else
            IconButton(
              tooltip: 'Sign Out',
              icon: const Icon(Icons.logout_rounded,
                  color: AppColors.coralRed, size: 20),
              onPressed: _isBusy
                  ? null
                  : () async {
                      _stopAutoSyncService();
                      await _watcherService.disposeAll();
                      await _authService.signOut();
                      setState(() => _syncEngine = null);
                      _setStatus('Signed out from Google Drive.');
                    },
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: Column(
                  children: [
                    // Bar Pencarian & Tombol Tambah + Sync Semua
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
                      child: Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _searchController,
                              onChanged: (val) =>
                                  setState(() => _searchQuery = val),
                              decoration: InputDecoration(
                                hintText: 'Search games...',
                                prefixIcon: const Icon(
                                  Icons.search_rounded,
                                  size: 19,
                                  color: AppColors.textMuted,
                                ),
                                suffixIcon: _searchQuery.isNotEmpty
                                    ? IconButton(
                                        icon: const Icon(Icons.close, size: 16),
                                        onPressed: () {
                                          _searchController.clear();
                                          setState(() => _searchQuery = '');
                                        },
                                      )
                                    : null,
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Tooltip(
                            message: 'Sync All Games',
                            child: OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 11, vertical: 11),
                                minimumSize: const Size(0, 40),
                              ),
                              onPressed:
                                  (!isConnected || _isBusy || _games.isEmpty)
                                      ? null
                                      : () async {
                                          for (final g in _games) {
                                            await _runSmartSync(g);
                                          }
                                        },
                              child: const Icon(Icons.sync_rounded,
                                  size: 18, color: AppColors.charcoal),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 11),
                            ),
                            onPressed: _addGameDialog,
                            icon: const Icon(Icons.add, size: 18),
                            label: const Text('Add'),
                          ),
                        ],
                      ),
                    ),

                    // Daftar Kartu Save Game
                    Expanded(
                      child: filteredGames.isEmpty
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.all(16),
                                      decoration: BoxDecoration(
                                        color: AppColors.surface,
                                        shape: BoxShape.circle,
                                        border:
                                            Border.all(color: AppColors.border),
                                      ),
                                      child: Icon(
                                        _games.isEmpty
                                            ? Icons.videogame_asset_off_rounded
                                            : Icons.search_off_rounded,
                                        size: 36,
                                        color: AppColors.textMuted,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    Text(
                                      _games.isEmpty
                                          ? 'No game save profiles yet'
                                          : 'No games matching "$_searchQuery"',
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        fontSize: 15.5,
                                        fontWeight: FontWeight.w700,
                                        color: AppColors.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      _games.isEmpty
                                          ? 'Click "+ Add" to select an emulator save folder.'
                                          : 'Try another keyword or clear the search filter.',
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        color: AppColors.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            )
                          : ListView.separated(
                              padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                              itemCount: filteredGames.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 10),
                              itemBuilder: (ctx, idx) =>
                                  _buildGameCard(filteredGames[idx]),
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Footer Status Log
          _buildActivityConsole(),
        ],
      ),
    );
  }
}