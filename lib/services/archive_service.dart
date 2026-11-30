import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class ArchiveService {
  /// Menghitung MD5 gabungan seluruh file dalam folder save
  Future<String> calculateFolderMd5(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return '';

    final entities = await dir.list(recursive: true).toList();
    final files = entities.whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    final digestList = <int>[];
    for (final file in files) {
      final bytes = await file.readAsBytes();
      final hash = md5.convert(bytes);
      digestList.addAll(hash.bytes);
    }
    return md5.convert(digestList).toString();
  }

  /// Mengompres folder save emulator menjadi file .zip sementara
  Future<File> zipSaveFolder(String sourceDirPath, String gameId) async {
    final tempDir = await getTemporaryDirectory();
    final zipPath = p.join(tempDir.path, '${gameId}_upload.zip');
    final zipFile = File(zipPath);
    if (await zipFile.exists()) await zipFile.delete();

    final encoder = ZipFileEncoder();
    encoder.create(zipPath);
    await encoder.addDirectory(Directory(sourceDirPath), includeDirName: false);
    encoder.close();

    return zipFile;
  }

  /// Membuat backup lokal sebelum menimpa save folder dengan data dari cloud
  Future<void> createLocalBackup(String sourceDirPath, String gameId) async {
    final sourceDir = Directory(sourceDirPath);
    if (!await sourceDir.exists()) return;

    final appDocDir = await getApplicationDocumentsDirectory();
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final backupDir = Directory(p.join(appDocDir.path, 'EmuSaveBackups', gameId));
    await backupDir.create(recursive: true);

    final backupZipPath = p.join(backupDir.path, 'backup_$timestamp.zip');
    final encoder = ZipFileEncoder();
    encoder.create(backupZipPath);
    await encoder.addDirectory(sourceDir, includeDirName: false);
    encoder.close();
  }

  /// Mengekstrak file .zip dari Drive ke folder emulator
  Future<void> unzipSaveFolder(File zipFile, String targetDirPath) async {
    final targetDir = Directory(targetDirPath);
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    final bytes = await zipFile.readAsBytes();
    final archive = ZipDecoder().decodeBytes(bytes);
    final root = p.normalize(targetDirPath);

    for (final file in archive) {
      // Cegah zip-slip: tolak entri yang keluar dari folder tujuan.
      final entryName = file.name.replaceAll('\\', '/');
      final outPath = p.normalize(p.join(root, entryName));
      if (outPath != root && !p.isWithin(root, outPath)) {
        continue;
      }

      if (file.isFile) {
        final outFile = File(outPath);
        await outFile.create(recursive: true);
        final data = file.content as List<int>;
        await outFile.writeAsBytes(data);
      } else {
        await Directory(outPath).create(recursive: true);
      }
    }
  }
}