import 'dart:convert';

import 'memo_trash_store.dart';
import 'models.dart';

class MemoBackupPack {
  const MemoBackupPack({
    required this.schema,
    required this.updatedAt,
    required this.memos,
    required this.trash,
    required this.settings,
    required this.windowStates,
    required this.windowOrder,
    this.appVersion = '',
    this.appBuild = '',
  });

  static const int currentSchema = 3;

  final int schema;
  final String updatedAt;
  final List<MemoSquare> memos;
  final List<MemoTrashEntry> trash;
  final MemoUiSettings settings;
  final Map<String, MemoWindowState> windowStates;
  final List<String> windowOrder;
  final String appVersion;
  final String appBuild;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'schema': schema,
      'updatedAt': updatedAt,
      'appVersion': appVersion,
      'appBuild': appBuild,
      'memos': memos.map((m) => m.toJson()).toList(growable: false),
      'trash': trash.map((e) => e.toJson()).toList(growable: false),
      'settings': settings.toJson(),
      'windowStates': windowStates.map(
        (key, value) => MapEntry(key, value.toJson()),
      ),
      'windowOrder': windowOrder,
    };
  }

  factory MemoBackupPack.fromJson(Map<String, dynamic> json) {
    final memos = (json['memos'] as List<dynamic>? ?? <dynamic>[])
        .whereType<Map>()
        .map((m) => MemoSquare.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    final trash = (json['trash'] as List<dynamic>? ?? <dynamic>[])
        .whereType<Map>()
        .map((m) => MemoTrashEntry.fromJson(Map<String, dynamic>.from(m)))
        .toList();

    final rawStates = json['windowStates'];
    final windowStates = <String, MemoWindowState>{};
    if (rawStates is Map<String, dynamic>) {
      rawStates.forEach((key, value) {
        if (value is Map) {
          windowStates[key] = MemoWindowState.fromJson(
            Map<String, dynamic>.from(value),
          );
        }
      });
    }

    final memoIds = memos.map((m) => m.id).toSet();
    windowStates.removeWhere((id, _) => !memoIds.contains(id));
    final order = (json['windowOrder'] as List<dynamic>? ?? <dynamic>[])
        .whereType<String>()
        .where(memoIds.contains)
        .toList();
    for (final id in windowStates.keys) {
      if (!order.contains(id)) {
        order.add(id);
      }
    }

    return MemoBackupPack(
      schema:
          (json['schema'] as num?)?.toInt() ??
          (json['version'] as num?)?.toInt() ??
          1,
      updatedAt:
          json['updatedAt'] as String? ??
          json['exportedAt'] as String? ??
          DateTime.now().toUtc().toIso8601String(),
      appVersion:
          json['appVersion'] as String? ??
          ((json['syncMeta'] is Map)
              ? (json['syncMeta'] as Map)['appVersion'] as String?
              : null) ??
          '',
      appBuild:
          json['appBuild'] as String? ??
          ((json['syncMeta'] is Map)
              ? (json['syncMeta'] as Map)['appBuild'] as String?
              : null) ??
          '',
      memos: memos,
      trash: trash,
      settings: json['settings'] is Map<String, dynamic>
          ? MemoUiSettings.fromJson(json['settings'] as Map<String, dynamic>)
          : MemoUiSettings.defaults(),
      windowStates: windowStates,
      windowOrder: order,
    );
  }
}

class MemoBackupCode {
  MemoBackupCode._();

  static String encode(MemoBackupPack pack) {
    final map = pack.toJson();
    final canonical = jsonEncode(map);
    map['checksum'] = _checksum(canonical);
    // Compact JSON keeps the copy/paste code shorter; older indented codes still decode.
    final raw = jsonEncode(map);
    return base64Encode(utf8.encode(raw));
  }

  static MemoBackupPack decode(String input) {
    final normalized = input.replaceAll(RegExp(r'\s+'), '');
    final decoded = utf8.decode(base64Decode(normalized));
    final map = jsonDecode(decoded) as Map<String, dynamic>;
    final expected = map.remove('checksum');
    if (expected is String) {
      final actual = _checksum(jsonEncode(map));
      if (actual != expected) {
        throw const FormatException('Backup checksum mismatch');
      }
    }
    return MemoBackupPack.fromJson(map);
  }

  static String _checksum(String raw) {
    var hash = 0xcbf29ce484222325;
    for (final unit in utf8.encode(raw)) {
      hash ^= unit;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }
}
