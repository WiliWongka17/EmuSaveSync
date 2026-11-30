import 'dart:convert';
import 'dart:io';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:googleapis_auth/auth_io.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

typedef JsonMap = Map<String, dynamic>;

class DriveSyncService {
  final drive.DriveApi _driveApi;
  static const String _manifestFileName = 'sync_manifest.json';

  DriveSyncService(AutoRefreshingAuthClient client)
      : _driveApi = drive.DriveApi(client);

  Future<String?> _findFileId(String fileName) async {
    final fileList = await _driveApi.files.list(
      spaces: 'appDataFolder',
      q: "name = '$fileName' and trashed = false",
      $fields: 'files(id, name)',
    );
    final files = fileList.files;
    if (files != null && files.isNotEmpty) {
      return files.first.id;
    }
    return null;
  }

  Future<JsonMap> fetchManifest() async {
    final fileId = await _findFileId(_manifestFileName);
    if (fileId == null) {
      return <String, dynamic>{
        'schema_version': 1,
        'games': <String, dynamic>{},
      };
    }

    final response = await _driveApi.files.get(
      fileId,
      downloadOptions: drive.DownloadOptions.fullMedia,
    );
    final media = response as drive.Media;

    final jsonString = await utf8.decoder.bind(media.stream).join();
    return jsonDecode(jsonString) as JsonMap;
  }

  Future<void> saveManifest(JsonMap manifestData) async {
    final jsonBytes = utf8.encode(jsonEncode(manifestData));
    final media = drive.Media(Stream.value(jsonBytes), jsonBytes.length);
    final existingId = await _findFileId(_manifestFileName);

    if (existingId != null) {
      await _driveApi.files.update(drive.File(), existingId, uploadMedia: media);
    } else {
      final fileMetadata = drive.File()
        ..name = _manifestFileName
        ..parents = <String>['appDataFolder'];
      await _driveApi.files.create(fileMetadata, uploadMedia: media);
    }
  }

  Future<String> uploadSaveZip(
      File zipFile, String gameId, String? ignoredExistingFileId) async {
    final timestamp = DateTime.now().toUtc().millisecondsSinceEpoch;
    final media = drive.Media(zipFile.openRead(), await zipFile.length());

    final metadata = drive.File()
      ..name = '${gameId}_$timestamp.zip'
      ..parents = <String>['appDataFolder'];
    final created = await _driveApi.files.create(
      metadata,
      uploadMedia: media,
      $fields: 'id',
    );
    return created.id!;
  }

  Future<void> deleteFile(String fileId) async {
    try {
      await _driveApi.files.delete(fileId);
    } catch (_) {
      // Abaikan jika file sudah terhapus
    }
  }

  Future<File> downloadSaveZip(String fileId, String gameId) async {
    final response = await _driveApi.files.get(
      fileId,
      downloadOptions: drive.DownloadOptions.fullMedia,
    );
    final media = response as drive.Media;

    final tempDir = await getTemporaryDirectory();
    final outFile = File(p.join(tempDir.path, '${gameId}_download.zip'));
    final sink = outFile.openWrite();
    await media.stream.pipe(sink);
    await sink.close();

    return outFile;
  }
}