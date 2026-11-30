class GameProfile {
  final String id;
  final String title;
  final String localPath;
  String? driveFileId;
  String? lastMd5;
  DateTime? lastSyncedAt;

  GameProfile({
    required this.id,
    required this.title,
    required this.localPath,
    this.driveFileId,
    this.lastMd5,
    this.lastSyncedAt,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'localPath': localPath,
        'driveFileId': driveFileId,
        'lastMd5': lastMd5,
        'lastSyncedAt': lastSyncedAt?.toIso8601String(),
      };

  factory GameProfile.fromJson(Map<String, dynamic> json) => GameProfile(
        id: json['id'],
        title: json['title'],
        localPath: json['localPath'],
        driveFileId: json['driveFileId'],
        lastMd5: json['lastMd5'],
        lastSyncedAt: json['lastSyncedAt'] != null
            ? DateTime.parse(json['lastSyncedAt'])
            : null,
      );
}