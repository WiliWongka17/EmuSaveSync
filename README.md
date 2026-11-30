# EmuSaveSync

Sinkronisasi save game emulator antar-PC lewat Google Drive, dengan auto-sync
saat aplikasi berjalan dan opsi **Start with Windows**.

## Fitur

- Smart sync berbasis MD5: upload, download, atau deteksi konflik.
- Auto-sync saat aplikasi dibuka + polling cloud setiap 2 menit.
- Folder watcher dengan debounce 5 detik.
- Backup lokal sebelum menimpa save (maks. 5 versi per game).
- System tray + opsi Start with Windows (langsung ke tray saat boot).
- Single-instance: membuka aplikasi dua kali hanya memunculkan jendela yang ada.

## Setup Google Drive (sekali saja)

1. Buka [Google Cloud Console](https://console.cloud.google.com/).
2. Buat project, lalu aktifkan **Google Drive API**.
3. Buka **APIs & Services → Credentials → Create credentials → OAuth client ID**.
4. Pilih tipe **Desktop app**, lalu salin **Client ID** dan **Client secret**.

## Menyimpan kredensial (JANGAN di-commit)

Pilih salah satu cara berikut. Aplikasi membaca environment variable lebih dulu,
lalu file `secrets.json`.

### A. Environment variable

PowerShell:

```powershell
$env:GCLOUD_CLIENT_ID = "xxxx.apps.googleusercontent.com"
$env:GCLOUD_CLIENT_SECRET = "GOCSPX-xxxx"
flutter run -d windows
```

Agar permanen untuk user Windows:

```powershell
setx GCLOUD_CLIENT_ID "xxxx.apps.googleusercontent.com"
setx GCLOUD_CLIENT_SECRET "GOCSPX-xxxx"
```

### B. File `secrets.json`

```powershell
Copy-Item secrets.example.json secrets.json
notepad secrets.json
```

Isi:

```json
{
  "clientId": "xxxx.apps.googleusercontent.com",
  "clientSecret": "GOCSPX-xxxx"
}
```

`secrets.json` dan `.env` sudah masuk `.gitignore`. Untuk build release,
letakkan `secrets.json` di folder yang sama dengan `emu_save_sync.exe`.

### C. Fallback hardcode (sudah aktif, untuk distribusi publik)

`lib/services/app_credentials.dart` sudah berisi `_fallbackClientId` dan
`_fallbackClientSecret` yang di-hardcode. Jadi exe hasil build bisa login
**tanpa env var dan tanpa `secrets.json`**.

Untuk mengganti ke OAuth client lain, edit langsung kedua konstanta tersebut.
Gunakan client bertipe **Desktop app** yang dibuat khusus untuk rilis publik.

Prioritas pembacaan: **env var → `secrets.json` → fallback hardcode**.

> Jika mengubah `app_credentials.dart`, lakukan `flutter build windows --release`
> ulang — exe lama tidak akan otomatis memakai kredensial baru.

## Menjalankan

```powershell
flutter pub get
flutter run -d windows
```

## Build release

```powershell
flutter build windows --release
```

Hasil: `build\windows\x64\runner\Release\emu_save_sync.exe`.

## Keamanan

- **Jangan pernah commit** `secrets.json` atau `.env`.
- Jika client secret pernah ter-commit atau terekspos, **reset/rotate** di
  Google Cloud Console → Credentials → OAuth client → *Reset secret*.
- Token akses/refresh disimpan di `SharedPreferences` setelah login, bukan di
  dalam repository.

## Verifikasi

```powershell
flutter analyze
flutter test
```
