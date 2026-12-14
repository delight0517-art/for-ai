import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// Maximum supported attachment size: 5 GiB (5,368,709,120 bytes).
const int kForAiMaxAttachmentBytes = 5 * 1024 * 1024 * 1024;

/// Maximum raw size uploaded via Blue Cloud small-blob fallback: 3 MiB.
const int kForAiSmallBlobMaxBytes = 3 * 1024 * 1024;

/// Number of days deleted note tombstones are retained.
const int kForAiTombstoneRetentionDays = 90;

String formatForAiByteSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
  final mb = kb / 1024;
  if (mb < 1024) return '${mb.toStringAsFixed(1)} MB';
  final gb = mb / 1024;
  return '${gb.toStringAsFixed(2)} GB';
}

class ForAiAttachment {
  final String id;
  final String name;
  final int sizeBytes;
  final String mimeType;
  final String? sha256;
  final String storage; // 'gdrive' | 'bluecloud_blob' | 'local'
  final String? driveFileId;
  final String? driveFolderId;
  final String? driveWebUrl;
  final String? blobId;
  final String? localPath;
  final DateTime? uploadedAt;
  final String status; // 'pending' | 'uploading' | 'uploaded' | 'failed' | 'local'

  const ForAiAttachment({
    required this.id,
    required this.name,
    required this.sizeBytes,
    this.mimeType = 'application/octet-stream',
    this.sha256,
    this.storage = 'local',
    this.driveFileId,
    this.driveFolderId,
    this.driveWebUrl,
    this.blobId,
    this.localPath,
    this.uploadedAt,
    this.status = 'local',
  });

  bool get isCloudReady =>
      (storage == 'gdrive' && (driveFileId ?? '').isNotEmpty) ||
      (storage == 'bluecloud_blob' && (blobId ?? '').isNotEmpty);

  String get formattedSize => formatForAiByteSize(sizeBytes);

  Map<String, dynamic> toJson({bool includeLocalPath = true}) {
    final map = <String, dynamic>{
      'id': id,
      'name': name,
      'sizeBytes': sizeBytes,
      'mimeType': mimeType,
      'storage': storage,
      'status': status,
    };
    if (sha256 != null && sha256!.isNotEmpty) map['sha256'] = sha256;
    if (driveFileId != null && driveFileId!.isNotEmpty) {
      map['driveFileId'] = driveFileId;
    }
    if (driveFolderId != null && driveFolderId!.isNotEmpty) {
      map['driveFolderId'] = driveFolderId;
    }
    if (driveWebUrl != null && driveWebUrl!.isNotEmpty) {
      map['driveWebUrl'] = driveWebUrl;
    }
    if (blobId != null && blobId!.isNotEmpty) map['blobId'] = blobId;
    if (includeLocalPath && localPath != null && localPath!.isNotEmpty) {
      map['localPath'] = localPath;
    }
    if (uploadedAt != null) map['uploadedAt'] = uploadedAt!.toUtc().toIso8601String();
    return map;
  }

  factory ForAiAttachment.fromJson(Map<String, dynamic> json) {
    final sizeRaw = json['sizeBytes'] ?? json['size'] ?? 0;
    final parsedSize = sizeRaw is int
        ? sizeRaw
        : int.tryParse(sizeRaw.toString()) ?? 0;
    final uploadedRaw = json['uploadedAt']?.toString();
    return ForAiAttachment(
      id: json['id']?.toString().trim().isNotEmpty == true
          ? json['id'].toString().trim()
          : const Uuid().v4(),
      name: json['name']?.toString() ?? json['fileName']?.toString() ?? 'file',
      sizeBytes: parsedSize < 0 ? 0 : parsedSize,
      mimeType: json['mimeType']?.toString() ?? 'application/octet-stream',
      sha256: json['sha256']?.toString(),
      storage: json['storage']?.toString() ??
          ((json['driveFileId']?.toString().isNotEmpty ?? false)
              ? 'gdrive'
              : (json['blobId']?.toString().isNotEmpty ?? false)
                  ? 'bluecloud_blob'
                  : 'local'),
      driveFileId: json['driveFileId']?.toString(),
      driveFolderId: json['driveFolderId']?.toString(),
      driveWebUrl: json['driveWebUrl']?.toString(),
      blobId: json['blobId']?.toString(),
      localPath: json['localPath']?.toString(),
      uploadedAt:
          uploadedRaw != null ? DateTime.tryParse(uploadedRaw) : null,
      status: json['status']?.toString() ??
          (((json['driveFileId']?.toString().isNotEmpty ?? false) ||
                  (json['blobId']?.toString().isNotEmpty ?? false))
              ? 'uploaded'
              : 'local'),
    );
  }

  ForAiAttachment copyWith({
    String? name,
    int? sizeBytes,
    String? mimeType,
    String? sha256,
    String? storage,
    String? driveFileId,
    String? driveFolderId,
    String? driveWebUrl,
    String? blobId,
    String? localPath,
    DateTime? uploadedAt,
    String? status,
  }) {
    return ForAiAttachment(
      id: id,
      name: name ?? this.name,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      mimeType: mimeType ?? this.mimeType,
      sha256: sha256 ?? this.sha256,
      storage: storage ?? this.storage,
      driveFileId: driveFileId ?? this.driveFileId,
      driveFolderId: driveFolderId ?? this.driveFolderId,
      driveWebUrl: driveWebUrl ?? this.driveWebUrl,
      blobId: blobId ?? this.blobId,
      localPath: localPath ?? this.localPath,
      uploadedAt: uploadedAt ?? this.uploadedAt,
      status: status ?? this.status,
    );
  }
}

class ForAiTombstone {
  final String id;
  final DateTime deletedAt;

  const ForAiTombstone({required this.id, required this.deletedAt});

  Map<String, dynamic> toJson() => {
        'id': id,
        'deletedAt': deletedAt.toUtc().toIso8601String(),
      };

  factory ForAiTombstone.fromJson(dynamic raw) {
    if (raw is String) {
      return ForAiTombstone(id: raw, deletedAt: DateTime.now());
    }
    final map = raw as Map<String, dynamic>;
    return ForAiTombstone(
      id: map['id']?.toString() ?? '',
      deletedAt: DateTime.tryParse(map['deletedAt']?.toString() ?? '') ??
          DateTime.now(),
    );
  }
}

class ForAiNote {
  final String id;
  String title;
  String body;
  List<String> imagePaths;
  List<ForAiAttachment> attachments;
  List<String> removedAttachmentIds;
  DateTime updatedAt;
  DateTime createdAt;
  String? lastModifiedByDevice;
  String? lastModifiedByPlatform;

  ForAiNote({
    required this.id,
    required this.title,
    required this.body,
    this.imagePaths = const [],
    this.attachments = const [],
    this.removedAttachmentIds = const [],
    required this.updatedAt,
    required this.createdAt,
    this.lastModifiedByDevice,
    this.lastModifiedByPlatform,
  });

  Map<String, dynamic> toJson({bool includeLocalPaths = true}) => {
        'id': id,
        'title': title,
        'body': body,
        'imagePaths': imagePaths,
        'attachments': attachments
            .map((a) => a.toJson(includeLocalPath: includeLocalPaths))
            .toList(),
        if (removedAttachmentIds.isNotEmpty)
          'removedAttachmentIds': removedAttachmentIds,
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        'createdAt': createdAt.toUtc().toIso8601String(),
        if (lastModifiedByDevice != null && lastModifiedByDevice!.isNotEmpty)
          'lastModifiedByDevice': lastModifiedByDevice,
        if (lastModifiedByPlatform != null &&
            lastModifiedByPlatform!.isNotEmpty)
          'lastModifiedByPlatform': lastModifiedByPlatform,
      };

  factory ForAiNote.fromJson(Map<String, dynamic> json) => ForAiNote(
        id: json['id'] as String? ?? const Uuid().v4(),
        title: json['title'] as String? ?? '',
        body: json['body'] as String? ?? '',
        imagePaths: (json['imagePaths'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            [],
        attachments: (json['attachments'] as List<dynamic>?)
                ?.whereType<Map>()
                .map(
                  (e) => ForAiAttachment.fromJson(
                    Map<String, dynamic>.from(e),
                  ),
                )
                .toList() ??
            [],
        removedAttachmentIds: (json['removedAttachmentIds'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .where((e) => e.isNotEmpty)
                .toList() ??
            [],
        updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? '') ??
            DateTime.now(),
        createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ??
            DateTime.now(),
        lastModifiedByDevice: json['lastModifiedByDevice']?.toString(),
        lastModifiedByPlatform: json['lastModifiedByPlatform']?.toString(),
      );

  ForAiNote copyWith({
    String? title,
    String? body,
    List<String>? imagePaths,
    List<ForAiAttachment>? attachments,
    List<String>? removedAttachmentIds,
    DateTime? updatedAt,
    String? lastModifiedByDevice,
    String? lastModifiedByPlatform,
  }) {
    return ForAiNote(
      id: id,
      title: title ?? this.title,
      body: body ?? this.body,
      imagePaths: imagePaths ?? List.from(this.imagePaths),
      attachments: attachments ?? List.from(this.attachments),
      removedAttachmentIds:
          removedAttachmentIds ?? List.from(this.removedAttachmentIds),
      updatedAt: updatedAt ?? DateTime.now(),
      createdAt: createdAt,
      lastModifiedByDevice: lastModifiedByDevice ?? this.lastModifiedByDevice,
      lastModifiedByPlatform:
          lastModifiedByPlatform ?? this.lastModifiedByPlatform,
    );
  }
}

class ForAiNoteStore {
  static const _key = 'for_ai_multi_notes_v1';
  static const updateAuditNoteId = '520e4b00-8c5d-4e48-9a74-068cacf00001';
  static const updateAuditNoteTitle = 'For AI 업데이트 상태';
  static const _activeNoteIdKey = 'for_ai_active_note_id_v1';
  static const _deletedKey = 'for_ai_deleted_notes_v1';
  static const _deviceIdKey = 'for_ai_device_id_v1';
  static const _syncRevisionKey = 'for_ai_notes_sync_revision_v1';
  static const _blueCloudBaseKey = 'for_ai_bluecloud_common_base_v1';
  static Future<void> _blueCloudCheckpointQueue = Future<void>.value();

  @visibleForTesting
  static void resetCheckpointQueueForTest() {
    _blueCloudCheckpointQueue = Future<void>.value();
  }

  static const String defaultWelcomeTitle = '새로운 앱 아이디어';
  static const String defaultWelcomeBody =
      '생각나는 아이디어나 추가하고 싶은 기능을 여기에 자유롭게 적어보세요.\n\n'
      '• AI가 자동으로 어떤 앱인지 분석하고 완료/미완료 목록을 정돈해 줍니다.\n'
      '• Ctrl+N (macOS: Cmd+N) 또는 좌상단 버튼으로 새 노트를 추가할 수 있습니다.\n'
      '• 최대 5GB 파일 첨부 및 동일 계정 Mac/Windows 실시간 동기화를 지원합니다.';

  static bool isPureWelcomeNote(ForAiNote note) {
    return note.title == defaultWelcomeTitle &&
        note.body.trim() == defaultWelcomeBody.trim() &&
        note.attachments.isEmpty &&
        note.imagePaths.isEmpty;
  }

  /// Drops untouched default onboarding dummy notes once real synced/user notes exist.
  static List<ForAiNote> pruneUntouchedWelcomeNotesWhenRealExist(List<ForAiNote> notes) {
    if (notes.length <= 1) return notes;
    final hasRealNote = notes.any((n) => !isPureWelcomeNote(n));
    if (!hasRealNote) return [notes.first];
    return notes.where((n) => !isPureWelcomeNote(n)).toList();
  }

  static Future<List<ForAiNote>> loadNotes() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null || raw.trim().isEmpty) {
      // Default initial welcome note
      final initial = ForAiNote(
        id: const Uuid().v4(),
        title: defaultWelcomeTitle,
        body: defaultWelcomeBody,
        updatedAt: DateTime.now(),
        createdAt: DateTime.now(),
      );
      await saveNotes([initial]);
      return [initial];
    }
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      final notes = list
          .map((item) => ForAiNote.fromJson(item as Map<String, dynamic>))
          .toList();
      notes.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      return notes.isNotEmpty
          ? notes
          : [
              ForAiNote(
                id: const Uuid().v4(),
                title: '새로운 메모',
                body: '',
                updatedAt: DateTime.now(),
                createdAt: DateTime.now(),
              )
            ];
    } catch (_) {
      return [];
    }
  }

  static Future<void> saveNotes(List<ForAiNote> notes) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = jsonEncode(notes.map((n) => n.toJson()).toList());
    await prefs.setString(_key, raw);
  }

  /// Adds a generated update record without replacing unreadable or user notes.
  /// Called before the app UI starts, so there cannot be a concurrent editor
  /// write from this process while the list is read and saved.
  static Future<bool> appendUpdateAudit({
    required String entry,
    required DateTime now,
  }) async {
    final eventMarker = entry.split('\n').first.trim();
    if (eventMarker.isEmpty || !eventMarker.startsWith('<!-- for-ai-update:')) {
      return false;
    }

    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    final notes = <ForAiNote>[];
    if (raw != null && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! List) return false;
        notes.addAll(
          decoded.map(
            (item) => ForAiNote.fromJson(item as Map<String, dynamic>),
          ),
        );
      } on Object {
        return false;
      }
    }

    final index = notes.indexWhere((note) => note.id == updateAuditNoteId);
    if (index >= 0) {
      final current = notes[index];
      if (current.body.contains(eventMarker)) return true;
      notes[index] = current.copyWith(
        body: current.body.trim().isEmpty
            ? entry
            : '${current.body.trimRight()}\n\n$entry',
        updatedAt: now,
        lastModifiedByPlatform: 'macOS',
      );
    } else {
      notes.add(
        ForAiNote(
          id: updateAuditNoteId,
          title: updateAuditNoteTitle,
          body: entry,
          updatedAt: now,
          createdAt: now,
          lastModifiedByPlatform: 'macOS',
        ),
      );
    }
    notes.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final saved = await prefs.setString(
      _key,
      jsonEncode(notes.map((note) => note.toJson()).toList()),
    );
    return saved;
  }

  static List<String> reorderImagePaths(
    List<String> imagePaths,
    int oldIndex,
    int newIndex,
  ) {
    if (oldIndex < 0 || oldIndex >= imagePaths.length ||
        newIndex < 0 || newIndex >= imagePaths.length || oldIndex == newIndex) {
      return List<String>.from(imagePaths);
    }
    final reordered = List<String>.from(imagePaths);
    final moved = reordered.removeAt(oldIndex);
    reordered.insert(newIndex, moved);
    return reordered;
  }

  static Future<String?> getActiveNoteId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_activeNoteIdKey);
  }

  static Future<void> setActiveNoteId(String id) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_activeNoteIdKey, id);
  }

  static List<ForAiTombstone> pruneTombstones(
    List<ForAiTombstone> items, {
    DateTime? now,
  }) {
    final cutoff = (now ?? DateTime.now()).subtract(
      const Duration(days: kForAiTombstoneRetentionDays),
    );
    final map = <String, ForAiTombstone>{};
    for (final item in items) {
      if (item.id.isEmpty || item.deletedAt.isBefore(cutoff)) continue;
      final existing = map[item.id];
      if (existing == null || item.deletedAt.isAfter(existing.deletedAt)) {
        map[item.id] = item;
      }
    }
    final result = map.values.toList()
      ..sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    return result;
  }

  static Future<List<ForAiTombstone>> loadDeletedNotes() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_deletedKey);
    if (raw == null || raw.trim().isEmpty) return [];
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      return pruneTombstones(decoded.map(ForAiTombstone.fromJson).toList());
    } catch (_) {
      return [];
    }
  }

  static Future<void> saveDeletedNotes(List<ForAiTombstone> items) async {
    final prefs = await SharedPreferences.getInstance();
    final pruned = pruneTombstones(items);
    await prefs.setString(
      _deletedKey,
      jsonEncode(pruned.map((e) => e.toJson()).toList()),
    );
  }

  static Future<String> getOrCreateDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString(_deviceIdKey);
    if (existing != null && existing.trim().isNotEmpty) return existing;
    final generated = 'forai_${const Uuid().v4().replaceAll('-', '').substring(0, 16)}';
    await prefs.setString(_deviceIdKey, generated);
    return generated;
  }

  static Future<int> getLastSyncRevision() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_syncRevisionKey) ?? 0;
  }

  static Future<void> setLastSyncRevision(int revision) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_syncRevisionKey, revision);
  }

  static Future<void> advanceBlueCloudRevision(int revision) {
    final write = _blueCloudCheckpointQueue.then((_) async {
      if (revision > await getLastSyncRevision()) {
        await setLastSyncRevision(revision);
      }
    });
    _blueCloudCheckpointQueue = write.catchError((Object _) {});
    return write;
  }

  static Future<List<ForAiNote>> loadBlueCloudCommonBase() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_blueCloudBaseKey);
    if (raw == null || raw.trim().isEmpty) return const <ForAiNote>[];
    try {
      final values = jsonDecode(raw) as List<dynamic>;
      return values
          .whereType<Map>()
          .map((value) => ForAiNote.fromJson(Map<String, dynamic>.from(value)))
          .toList();
    } catch (_) {
      return const <ForAiNote>[];
    }
  }

  static Future<void> saveBlueCloudCommonBase(List<ForAiNote> notes) async {
    final prefs = await SharedPreferences.getInstance();
    final snapshot = notes
        .map((note) => <String, dynamic>{
          'id': note.id,
          'title': note.title,
          'body': note.body,
          'imagePaths': note.imagePaths,
          'updatedAt': note.updatedAt.toUtc().toIso8601String(),
          'createdAt': note.createdAt.toUtc().toIso8601String(),
        })
        .toList(growable: false);
    await prefs.setString(_blueCloudBaseKey, jsonEncode(snapshot));
  }

  static Future<void> saveBlueCloudCheckpoint(
    List<ForAiNote> notes,
    int revision,
  ) {
    final write = _blueCloudCheckpointQueue.then((_) async {
      if (revision < await getLastSyncRevision()) return;
      await saveBlueCloudCommonBase(notes);
      await setLastSyncRevision(revision);
    });
    _blueCloudCheckpointQueue = write.catchError((Object _) {});
    return write;
  }

  static List<ForAiAttachment> _mergeAttachments(
    List<ForAiAttachment> localList,
    List<ForAiAttachment> remoteList,
    Set<String> removedIds,
  ) {
    final byId = <String, ForAiAttachment>{};
    for (final att in localList) {
      if (removedIds.contains(att.id)) continue;
      byId[att.id] = att;
    }
    for (final remote in remoteList) {
      if (removedIds.contains(remote.id)) continue;
      final local = byId[remote.id];
      if (local == null) {
        byId[remote.id] = remote;
        continue;
      }
      final preferRemoteCloud = remote.isCloudReady || !local.isCloudReady;
      byId[remote.id] = ForAiAttachment(
        id: remote.id,
        name: remote.name.isNotEmpty ? remote.name : local.name,
        sizeBytes: remote.sizeBytes > 0 ? remote.sizeBytes : local.sizeBytes,
        mimeType: remote.mimeType != 'application/octet-stream'
            ? remote.mimeType
            : local.mimeType,
        sha256: (remote.sha256 ?? '').isNotEmpty ? remote.sha256 : local.sha256,
        storage: preferRemoteCloud ? remote.storage : local.storage,
        driveFileId: (remote.driveFileId ?? '').isNotEmpty
            ? remote.driveFileId
            : local.driveFileId,
        driveFolderId: (remote.driveFolderId ?? '').isNotEmpty
            ? remote.driveFolderId
            : local.driveFolderId,
        driveWebUrl: (remote.driveWebUrl ?? '').isNotEmpty
            ? remote.driveWebUrl
            : local.driveWebUrl,
        blobId: (remote.blobId ?? '').isNotEmpty ? remote.blobId : local.blobId,
        // Always retain local filesystem path if this device owns/downloaded the file.
        localPath:
            (local.localPath ?? '').isNotEmpty ? local.localPath : remote.localPath,
        uploadedAt: remote.uploadedAt ?? local.uploadedAt,
        status: (remote.status == 'uploaded' || local.status == 'uploaded')
            ? 'uploaded'
            : remote.status,
      );
    }
    return byId.values.toList();
  }

  /// Bidirectionally merge local and remote notes by updatedAt, retaining
  /// local attachment paths, unioning attachments, honoring tombstones, and
  /// protecting against accidental empty-remote overwrites.
  static List<ForAiNote> mergeNotes({
    required List<ForAiNote> localNotes,
    required List<ForAiNote> remoteNotes,
    List<ForAiTombstone> tombstones = const [],
  }) {
    final activeTombstones = pruneTombstones(tombstones);
    final tombstoneMap = <String, DateTime>{
      for (final t in activeTombstones) t.id: t.deletedAt,
    };

    if (remoteNotes.isEmpty && tombstoneMap.isEmpty) {
      final copy = List<ForAiNote>.from(localNotes)
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      return copy;
    }

    final localById = <String, ForAiNote>{for (final n in localNotes) n.id: n};
    final remoteById = <String, ForAiNote>{
      for (final n in remoteNotes) n.id: n,
    };
    final allIds = <String>{...localById.keys, ...remoteById.keys};
    final merged = <ForAiNote>[];

    for (final id in allIds) {
      final l = localById[id];
      final r = remoteById[id];
      late final ForAiNote winner;
      if (l != null && r == null) {
        winner = l;
      } else if (l == null && r != null) {
        winner = r;
      } else {
        final localNewer = l!.updatedAt.isAfter(r!.updatedAt);
        final primary = localNewer ? l : r;
        final secondary = localNewer ? r : l;
        final earlierCreated = l.createdAt.isBefore(r.createdAt)
            ? l.createdAt
            : r.createdAt;
        final removedSet = <String>{
          ...primary.removedAttachmentIds,
          ...secondary.removedAttachmentIds,
        };
        final mergedAttachments = _mergeAttachments(
          l.attachments,
          r.attachments,
          removedSet,
        );
        final mergedImages = primary.imagePaths.isNotEmpty
            ? List<String>.from(primary.imagePaths)
            : List<String>.from(secondary.imagePaths);
        winner = ForAiNote(
          id: id,
          title: primary.title,
          body: primary.body,
          imagePaths: mergedImages,
          attachments: mergedAttachments,
          removedAttachmentIds: removedSet.toList(),
          updatedAt: primary.updatedAt,
          createdAt: earlierCreated,
          lastModifiedByDevice:
              primary.lastModifiedByDevice ?? secondary.lastModifiedByDevice,
          lastModifiedByPlatform:
              primary.lastModifiedByPlatform ?? secondary.lastModifiedByPlatform,
        );
      }

      final deletedAt = tombstoneMap[id];
      if (deletedAt != null && !winner.updatedAt.isAfter(deletedAt)) {
        continue;
      }
      merged.add(winner);
    }

    merged.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return merged;
  }
}
