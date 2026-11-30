# emu_save_sync — AGENTS.md

This file contains high-signal, repo-specific guidance for future OpenCode sessions.
Every line answers: "Would an agent likely miss this without help?" If not, it's left out.

## Developer Commands

| Command | Description |
|---|---|
| `flutter pub get` | Install/update dependencies (run after changing `pubspec.yaml`). |
| `flutter analyze` | Run the Dart analyzer (respects `analysis_options.yaml`). |
| `flutter test` | Run the test suite (currently only `test/widget_test.dart`). |
| `flutter run` | Launch the app on the default connected device/emulator. |

## Project Structure

| Directory | Purpose |
|---|---|
| `lib/main.dart` | Single-file app: entrypoint, `SyncDashboardScreen` (all UI + state), tray/window handling, and auto-sync orchestration. **Auto-sync lives here**: `_startAutoSyncService()` does an auto-pull on launch then `Timer.periodic(_pollInterval = Duration(minutes: 2))` calling `_runBackgroundAutoSync()` (silent, respects `_isBusy`, pauses watcher per game). `_stopAutoSyncService()` cancels it. |
| `lib/models/game_profile.dart` | Data model for a game profile with `id`, `title`, `localPath`, `driveFileId`, `lastMd5`, `lastSyncedAt`. Includes `toJson()` / `fromJson()` for serialisation. |
| `lib/services/sync_engine.dart` | Core sync logic. `smartSync(GameProfile)` compares local MD5 vs cloud checksum and returns a `SyncResult` with action: `upToDate`, `pushedToCloud`, `pulledFromCloud`, or `conflictDetected`. |
| `lib/services/archive_service.dart` | MD5 hashing of folders (`calculateFolderMd5`), zip creation (`zipSaveFolder`), zip extraction (`unzipSaveFolder`), and local backup (`createLocalBackup`). Backups are stored under `EmuSaveBackups\{gameId}` in the app documents directory. |
| `lib/services/drive_service.dart` | Google Drive API wrapper. Requires an `AutoRefreshingAuthClient` (see `auth_service.dart`). Manifest file is `sync_manifest.json` stored in `appDataFolder`. |
| `lib/services/folder_watcher_service.dart` | Recursive file system watcher with 5-second debounce. Pauses automatically during download/extract operations (via `pauseWatching`/`resumeWatching`) to avoid upload loops. |
| `lib/services/startup_service.dart` | Windows "Start with Windows" via `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` (value name `EmuSaveSync`). Uses `reg.exe` through `Process.run` — no native/FFI dependency. Registry is the source of truth; `SharedPreferences['start_with_windows']` only mirrors it. `refresh()` repairs a stale exe path (only when the old exe no longer exists). |
| `lib/services/single_instance_service.dart` | Single-instance guard: `FileLock.exclusive` on `%APPDATA%\com.example\emu_save_sync\instance.lock` (fail-open if the lock cannot be created). The primary also listens on `127.0.0.1:47821`; a second launch sends `SHOW`, so the primary restores its tray window, then the second process exits. |
| `windows/runner/flutter_window.cpp` | Stock Flutter runner **modified**: `HasAutostartHiddenFlag()` skips the usual `SetNextFrameCallback(...Show())` when launched with `--autostart-hidden`, so autostart boots tray-only. Do not revert this to the template version. |
| `lib/theme/app_theme.dart` | App colors (`AppColors`) and `ThemeData` using `fustat` (Google Fonts). Color semantics: `statusSynced` = mintGreen, `statusWarning` = coralRed, `statusDanger` = coralRed, `statusOffline` = muted gray. |

## Sync Flow (the "real" entrypoint)

1. `SyncEngine.smartSync(game)` is the decision engine:
   - If no cloud data → initial `forcePush` (uploads local save).
   - If MD5 matches → `upToDate`.
   - If local changed only → `forcePush` uploads to Cloud.
   - If cloud changed only → `forcePull` downloads from Cloud.
   - If both changed → `conflictDetected` with `SyncConflictInfo`.
2. `forcePush(game)` zips the local folder, uploads to Drive, and rolls back history (max 5 backups).
3. `forcePull(game, cloudFileId)` creates a local backup first, then downloads and extracts the zip.
4. Auto-sync orchestration lives in `_SyncDashboardScreenState` (`lib/main.dart`). Manual and background syncs are mutually exclusive via `_isBusy`; background sync pauses each game's folder watcher while it runs.

> **Order matters**: `lint -> analyze -> test` is the recommended verification sequence, though only `flutter test` and `flutter analyze` are typically needed for quick checks.

## Auth & Environment

- **Google Drive auth** is handled by `DesktopAuthService` (`lib/services/auth_service.dart`).
  - OAuth client ID/secret for the public release client ARE intentionally embedded in source (Desktop-app client secret is non-confidential per Google). `AppCredentials` (`lib/services/app_credentials.dart`) reads `GCLOUD_CLIENT_ID`/`GCLOUD_CLIENT_SECRET` first, then `secrets.json` (working directory, then next to the exe), then an embedded fallback constant `_fallbackClientId`/`_fallbackClientSecret`. The fallback now contains real hardcode values for the public release client, so built exe works without any external config. Keep env var *names* in `envClientId`/`envClientSecret`; put actual credential values only in `_fallbackClientId`/`_fallbackClientSecret`.
  - Never commit `secrets.json` or `.env` (both are gitignored). Use `secrets.example.json` as the template.
  - Missing credentials throw `MissingCredentialsException`; `_initApp()` catches it and shows a status message instead of crashing.
  - Access/refresh tokens are persisted in `SharedPreferences` under key `google_drive_credentials` (the client secret is never stored there).
  - On first run, `getAuthClient(interactive: true)` opens a browser for OAuth consent.
- The app **requires** `googleapis`, `googleapis_auth`, and `http` packages (already in `pubspec.yaml`).
- `FolderWatcherService` can be `paused` via `pauseWatching(gameId)` during cloud operations to prevent change events from triggering unnecessary uploads.

## Startup (Start with Windows)

- Toggle lives in the AppBar (`Icons.rocket_launch_rounded`, Windows only) → `_toggleStartWithWindows()` → `StartupService.enable()/disable()`.
- The registry entry is `"<exe path>" --autostart-hidden`. `main(List<String> args)` checks that flag and skips `windowManager.show()`, so auto-start boots straight into the System Tray while `_startAutoSyncService()` runs.
- **Also required**: `windows/runner/flutter_window.cpp` must skip its default first-frame `Show()` when the flag is present; otherwise the stock runner shows the window anyway and the Dart-side check alone is useless.
- Registry is **per-user per-PC**: every machine needs the toggle enabled once. It is not bundled into an installer.
- Enabling from a `flutter run`/debug build registers the build-dir exe path; use a release build for real deployment.
- `StartupService.refresh()` runs on launch and rewrites the entry only if the registered exe path no longer exists (prevents a debug build from clobbering a valid release entry).
- A second launch while the app is already running (including from the autostart entry) is handled by `SingleInstanceService`: the second process exits without showing a window.

## Single Instance

- `SingleInstanceService.acquire()` is called in `main()` **before** `windowManager.waitUntilReadyToShow`, so a secondary process never draws a frame.
- Primary → holds the lock file + binds `127.0.0.1:47821`. `SyncDashboardScreen` subscribes to `showRequests` and calls `_restoreFromTray()`.
- Secondary → `showRequestSent` = true ⇒ `exit(0)`; otherwise the `AlreadyRunningApp` fallback window is shown.
- Do not replace the lock file with a plain "is file present" check — the file always exists; only the OS lock distinguishes a running instance.
- `_quitApplication()` disposes the service (closes the server, unlocks the file).

## Testing Quirks

- `test/widget_test.dart` covers `GameProfile` JSON round-trip only. Full-app widget tests are unreliable because `SyncDashboardScreen.initState` touches desktop plugins (`window_manager`/`tray_manager`).
- No integration tests or service mocks exist yet. If adding Drive-dependent tests, credentials must be pre-seeded in `SharedPreferences`.

## What to Avoid / Gotchas

- **Do not** run manual sync (`_runSmartSync`) and background auto-sync (`_runBackgroundAutoSync`) concurrently for the same game — both mutate `GameProfile` MD5 state. The `_isBusy` flag guards this; keep it.
- The **folder watcher** is paused automatically during download/extract (see `FolderWatcherService.pauseWatching`/`resumeWatching`). Manual pause/resume is also available if needed.
- `calculateFolderMd5` hashes `all files recursively`; include/exclude folders in `analysis_options.yaml` if the analyzer flags `build/`, `android/`, etc. (already excluded).
- Rolling backups: max 5 kept per game. If a 6th is added, the oldest is deleted and its Drive file is deleted too.
- `shared_preferences` values are lost if the user clears app data — re-authenticate after a clean install.