import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../data/for_ai_note_store.dart';
import 'blue_cloud_sync_debug_log.dart';
import 'for_ai_mac_connection.dart';
import 'for_ai_three_way_note_merge.dart';

class ForAiHandoffTask {
  final String id;
  final String title;
  final String instructions;
  final String project;
  final String sourceDevice;
  final String sourcePlatform;
  final String targetPlatform;
  final String targetDevice;
  final String? noteId;
  final String
  status; // 'pending' | 'in_progress' | 'completed' | 'cancelled' | 'failed'
  final List<ForAiAttachment> attachments;
  final String resultSummary;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? completedAt;

  const ForAiHandoffTask({
    required this.id,
    required this.title,
    required this.instructions,
    this.project = 'general',
    this.sourceDevice = '',
    this.sourcePlatform = '',
    this.targetPlatform = 'any',
    this.targetDevice = '',
    this.noteId,
    this.status = 'pending',
    this.attachments = const [],
    this.resultSummary = '',
    required this.createdAt,
    required this.updatedAt,
    this.completedAt,
  });

  factory ForAiHandoffTask.fromJson(Map<String, dynamic> json) {
    return ForAiHandoffTask(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      instructions: json['instructions']?.toString() ?? '',
      project: json['project']?.toString() ?? 'general',
      sourceDevice: json['sourceDevice']?.toString() ?? '',
      sourcePlatform: json['sourcePlatform']?.toString() ?? '',
      targetPlatform: json['targetPlatform']?.toString() ?? 'any',
      targetDevice: json['targetDevice']?.toString() ?? '',
      noteId: json['noteId']?.toString(),
      status: json['status']?.toString() ?? 'pending',
      attachments:
          (json['attachments'] as List<dynamic>?)
              ?.whereType<Map>()
              .map(
                (e) => ForAiAttachment.fromJson(Map<String, dynamic>.from(e)),
              )
              .toList() ??
          const [],
      resultSummary: json['resultSummary']?.toString() ?? '',
      createdAt:
          DateTime.tryParse(json['createdAt']?.toString() ?? '') ??
          DateTime.now(),
      updatedAt:
          DateTime.tryParse(json['updatedAt']?.toString() ?? '') ??
          DateTime.now(),
      completedAt: json['completedAt'] != null
          ? DateTime.tryParse(json['completedAt'].toString())
          : null,
    );
  }

  Map<String, dynamic> toJson({bool includeLocalPaths = false}) => {
    'id': id,
    'title': title,
    'instructions': instructions,
    'project': project,
    'sourceDevice': sourceDevice,
    'sourcePlatform': sourcePlatform,
    'targetPlatform': targetPlatform,
    if (targetDevice.isNotEmpty) 'targetDevice': targetDevice,
    if (noteId != null && noteId!.isNotEmpty) 'noteId': noteId,
    'status': status,
    'attachments': attachments
        .map((a) => a.toJson(includeLocalPath: includeLocalPaths))
        .toList(),
    if (resultSummary.isNotEmpty) 'resultSummary': resultSummary,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (completedAt != null)
      'completedAt': completedAt!.toUtc().toIso8601String(),
  };
}

class BlueCloudSyncResult {
  final List<ForAiNote> notes;
  final List<ForAiTombstone> deletedIds;
  final int revision;
  final DateTime? updatedAt;
  final DateTime syncedAt;

  const BlueCloudSyncResult({
    required this.notes,
    required this.deletedIds,
    required this.revision,
    required this.updatedAt,
    required this.syncedAt,
  });
}

/// Blue Cloud authentication, bidirectional note synchronization, small-blob
/// fallback attachments (<= 3 MiB), and cross-device AI agent handoff client.
class ForAiRouterAccountStatus {
  const ForAiRouterAccountStatus({
    required this.id,
    this.label,
    this.model,
    this.provider,
    this.availability = 'unknown',
    this.remainingPercent,
    this.enabled = true,
    this.failureReason,
    this.rank,
  });

  final String id;
  final String? label;
  final String? model;
  final String? provider;
  final String availability;
  final num? remainingPercent;
  final bool enabled;
  final String? failureReason;
  final int? rank;

  /// Returns whether this account can currently serve requests.
  /// A `null` quota is treated as eligible when [availability] is healthy.
  bool get isEligible {
    if (!enabled) return false;
    final norm = availability.trim().toLowerCase();
    if (norm != 'available' &&
        norm != 'healthy' &&
        norm != 'ready' &&
        norm != 'ok') {
      return false;
    }
    if (failureReason != null && failureReason!.trim().isNotEmpty) {
      return false;
    }
    if (remainingPercent != null && remainingPercent! <= 0) {
      return false;
    }
    return true;
  }

  factory ForAiRouterAccountStatus.fromJson(Map<String, dynamic> json) {
    final rawQuota = json['remainingPercent'] ?? json['quotaPercent'];
    final num? quota = rawQuota is num ? rawQuota : null;
    final rawModel = json['model']?.toString().trim();
    String? resolvedModel = (rawModel != null && rawModel.isNotEmpty)
        ? rawModel
        : null;
    if (resolvedModel == null && json['models'] is List) {
      for (final item in json['models'] as List) {
        final candidate = item is Map
            ? item['id']?.toString().trim()
            : item?.toString().trim();
        if (candidate != null && candidate.isNotEmpty) {
          resolvedModel = candidate;
          break;
        }
      }
    }
    final rawLabel = (json['label'] ?? json['name'] ?? json['profileName'])
        ?.toString()
        .trim();
    final rawProvider = json['provider']?.toString().trim();
    final rawFailure = json['failureReason']?.toString().trim();
    final rawAvail = json['availability']?.toString().trim() ?? '';
    final authState = (json['authState']?.toString() ?? '')
        .trim()
        .toLowerCase();
    final needsAuth =
        json['authRequired'] == true ||
        json['requiresAuth'] == true ||
        json['authenticated'] == false ||
        authState == 'required' ||
        authState == 'expired' ||
        authState == 'unauthenticated' ||
        authState == 'invalid';
    final normalizedAvail = needsAuth
        ? 'authentication_required'
        : (rawAvail.isNotEmpty ? rawAvail.toLowerCase() : 'unknown');
    return ForAiRouterAccountStatus(
      id: (json['id'] ?? json['accountId'] ?? '').toString().trim(),
      label: (rawLabel != null && rawLabel.isNotEmpty) ? rawLabel : null,
      model: resolvedModel,
      provider: (rawProvider != null && rawProvider.isNotEmpty)
          ? rawProvider
          : null,
      availability: normalizedAvail,
      remainingPercent: quota,
      enabled: json['enabled'] != false,
      failureReason: (rawFailure != null && rawFailure.isNotEmpty)
          ? rawFailure
          : null,
      rank:
          (json['rank'] as num?)?.toInt() ??
          (json['priority'] as num?)?.toInt(),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    if (label != null) 'label': label,
    if (model != null) 'model': model,
    if (provider != null) 'provider': provider,
    'availability': availability,
    'remainingPercent': remainingPercent,
    'enabled': enabled,
    if (failureReason != null) 'failureReason': failureReason,
    if (rank != null) 'rank': rank,
  };
}

class ForAiRouterPrioritySnapshot {
  const ForAiRouterPrioritySnapshot({
    required this.accountId,
    required this.accountIds,
    required this.revision,
    required this.updatedAt,
    required this.deviceId,
    required this.isCloudCurrent,
    this.accounts = const <ForAiRouterAccountStatus>[],
    this.thresholdPercent,
    this.chainRevision,
  });

  final String accountId;
  final List<String> accountIds;
  final int revision;
  final String updatedAt;
  final String deviceId;
  final bool isCloudCurrent;
  final List<ForAiRouterAccountStatus> accounts;
  final double? thresholdPercent;
  final int? chainRevision;

  static int? parseRevisionFromChainPayload(Map<String, dynamic>? payload) {
    if (payload == null) return null;
    final raw =
        payload['revision'] ??
        payload['chainRevision'] ??
        payload['routerRevision'] ??
        payload['_rev'] ??
        payload['rev'] ??
        (payload['accountRouter'] is Map
            ? ((payload['accountRouter'] as Map)['revision'] ??
                  (payload['accountRouter'] as Map)['chainRevision'] ??
                  (payload['accountRouter'] as Map)['_rev'])
            : null);
    return raw is num ? raw.toInt() : null;
  }

  static List<ForAiRouterAccountStatus> parseAccountsFromChainPayload(
    Map<String, dynamic>? payload,
  ) {
    if (payload == null) return const <ForAiRouterAccountStatus>[];
    List<dynamic>? rawList;
    if (payload['accounts'] is List) {
      rawList = payload['accounts'] as List;
    } else if (payload['accountRouter'] is Map &&
        (payload['accountRouter'] as Map)['accounts'] is List) {
      rawList = (payload['accountRouter'] as Map)['accounts'] as List;
    } else if (payload['chain'] is List) {
      rawList = payload['chain'] as List;
    }
    if (rawList == null) return const <ForAiRouterAccountStatus>[];
    final indexed = <(int order, ForAiRouterAccountStatus status)>[];
    for (var i = 0; i < rawList.length; i++) {
      final entry = rawList[i];
      if (entry is Map) {
        final status = ForAiRouterAccountStatus.fromJson(
          Map<String, dynamic>.from(entry),
        );
        if (status.id.isNotEmpty) {
          indexed.add((i, status));
        }
      }
    }
    indexed.sort((a, b) {
      final rankA = a.$2.rank;
      final rankB = b.$2.rank;
      if (rankA != null && rankB != null && rankA != rankB) {
        return rankA.compareTo(rankB);
      }
      if (rankA != null && rankB == null) return -1;
      if (rankA == null && rankB != null) return 1;
      return a.$1.compareTo(b.$1);
    });
    return List<ForAiRouterAccountStatus>.unmodifiable(
      indexed.map((entry) => entry.$2),
    );
  }

  factory ForAiRouterPrioritySnapshot.fromJson(
    Map<String, dynamic> json, {
    required String accountId,
    required bool isCloudCurrent,
  }) {
    final parsedAccounts = parseAccountsFromChainPayload(json);
    final rawIds = json['accountIds'];
    final explicitIds = rawIds is List
        ? rawIds
              .map((value) => value.toString())
              .where((value) => value.isNotEmpty)
              .toList(growable: false)
        : const <String>[];
    final ids = explicitIds.isNotEmpty
        ? explicitIds
        : parsedAccounts.map((a) => a.id).toList(growable: false);
    final rawThreshold = json['thresholdPercent'] ?? json['threshold'];
    return ForAiRouterPrioritySnapshot(
      accountId: accountId,
      accountIds: List<String>.unmodifiable(ids),
      revision:
          (json['_rev'] as num?)?.toInt() ??
          (json['rev'] as num?)?.toInt() ??
          0,
      updatedAt: json['updatedAt']?.toString() ?? '',
      deviceId: json['deviceId']?.toString() ?? '',
      isCloudCurrent: isCloudCurrent,
      accounts: parsedAccounts,
      thresholdPercent: rawThreshold is num ? rawThreshold.toDouble() : null,
      chainRevision:
          (json['chainRevision'] as num?)?.toInt() ??
          (json['routerRevision'] as num?)?.toInt(),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'accountId': accountId,
    '_rev': revision,
    'accountIds': accountIds,
    'updatedAt': updatedAt,
    'deviceId': deviceId,
    if (accounts.isNotEmpty)
      'accounts': accounts.map((a) => a.toJson()).toList(growable: false),
    if (thresholdPercent != null) 'thresholdPercent': thresholdPercent,
    if (chainRevision != null) 'chainRevision': chainRevision,
  };

  ForAiRouterPrioritySnapshot copyWith({
    List<String>? accountIds,
    List<ForAiRouterAccountStatus>? accounts,
    int? revision,
    bool? isCloudCurrent,
    double? thresholdPercent,
    int? chainRevision,
  }) => ForAiRouterPrioritySnapshot(
    accountId: accountId,
    accountIds: accountIds ?? this.accountIds,
    revision: revision ?? this.revision,
    updatedAt: updatedAt,
    deviceId: deviceId,
    isCloudCurrent: isCloudCurrent ?? this.isCloudCurrent,
    accounts: accounts ?? this.accounts,
    thresholdPercent: thresholdPercent ?? this.thresholdPercent,
    chainRevision: chainRevision ?? this.chainRevision,
  );
}

class ForAiRouterPriorityConflict implements Exception {
  const ForAiRouterPriorityConflict(this.latest);
  final ForAiRouterPrioritySnapshot latest;
}

class BlueCloudSyncService {
  BlueCloudSyncService({
    http.Client? client,
    BlueCloudSyncDebugLog? debugLog,
  }) : _client = client ?? _sharedClient,
       debugLog = debugLog ?? BlueCloudSyncDebugLog.instance;

  static final http.Client _sharedClient = http.Client();
  final http.Client _client;
  final BlueCloudSyncDebugLog debugLog;
  Future<void> _notesSyncQueue = Future<void>.value();
  static const int _maxNotesSyncAttempts = 4;

  Future<T> _enqueueNotesSync<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _notesSyncQueue = _notesSyncQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static const String _apiBase = 'https://brainwire-f2gf.onrender.com';
  static const String _tokenKey = 'bluecloud_token';
  static const String _userKey = 'bluecloud_username';
  static const String _userIdKey = 'bluecloud_cloud_user_id';
  static const String _lastSyncKey = 'bluecloud_last_sync_time';
  static const String routerPriorityAppId = 'for_ai_router_priority_v1';

  static String routerPriorityCacheKey(String accountId) {
    final normalized = accountId.trim();
    if (normalized.isEmpty) {
      throw ArgumentError.value(accountId, 'accountId', 'must not be empty');
    }
    return '${routerPriorityAppId}_account_${Uri.encodeComponent(normalized)}';
  }

  Future<ForAiRouterPrioritySnapshot> readRouterPriority() async {
    final prefs = await SharedPreferences.getInstance();
    final accountId = prefs.getString(_userIdKey)?.trim() ?? '';
    if (accountId.isEmpty) {
      throw Exception('Blue Cloud 계정 정보를 확인할 수 없습니다. 다시 로그인해주세요.');
    }
    final cacheKey = routerPriorityCacheKey(accountId);
    final cached = _readRouterPriorityCache(
      prefs.getString(cacheKey),
      accountId: accountId,
    );
    final token = await _requireToken();
    http.Response response;
    try {
      response = await _client
          .get(
            Uri.parse('$_apiBase/api/cloud-state/$routerPriorityAppId'),
            headers: buildHeaders(token: token),
          )
          .timeout(const Duration(seconds: 12));
    } on SocketException {
      if (cached != null) return cached.copyWith(isCloudCurrent: false);
      rethrow;
    } on TimeoutException {
      if (cached != null) return cached.copyWith(isCloudCurrent: false);
      rethrow;
    } on http.ClientException {
      if (cached != null) return cached.copyWith(isCloudCurrent: false);
      rethrow;
    }
    if (response.statusCode != 200) {
      throw Exception(_extractErrorMessage(response, '라우터 우선순위를 읽지 못했습니다'));
    }
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    final state = body['state'] as Map<String, dynamic>?;
    final snapshot = ForAiRouterPrioritySnapshot.fromJson(
      state ?? const <String, dynamic>{},
      accountId: accountId,
      isCloudCurrent: true,
    );
    await prefs.setString(cacheKey, jsonEncode(snapshot.toJson()));
    return snapshot;
  }

  Future<ForAiRouterPrioritySnapshot> writeRouterPriority({
    required List<String> accountIds,
    required int expectedRevision,
    String? deviceId,
  }) async {
    final normalized = accountIds.map((id) => id.trim()).toList();
    if (normalized.length > 32 ||
        normalized.any((id) => id.isEmpty || id.length > 160) ||
        normalized.toSet().length != normalized.length ||
        expectedRevision < 0) {
      throw ArgumentError('Invalid account priority order or revision.');
    }
    final prefs = await SharedPreferences.getInstance();
    final accountId = prefs.getString(_userIdKey)?.trim() ?? '';
    if (accountId.isEmpty) {
      throw Exception('Blue Cloud 계정 정보를 확인할 수 없습니다. 다시 로그인해주세요.');
    }
    final token = await _requireToken();
    final resolvedDeviceId =
        deviceId ?? await ForAiNoteStore.getOrCreateDeviceId();
    final response = await _client
        .put(
          Uri.parse('$_apiBase/api/cloud-state/$routerPriorityAppId'),
          headers: buildHeaders(token: token, isJson: true),
          body: jsonEncode({
            '_rev': expectedRevision,
            'accountIds': normalized,
            'deviceId': resolvedDeviceId,
          }),
        )
        .timeout(const Duration(seconds: 12));
    if (_isRevisionConflict(response)) {
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      final latest = ForAiRouterPrioritySnapshot.fromJson(
        (body['state'] as Map?)?.cast<String, dynamic>() ?? const {},
        accountId: accountId,
        isCloudCurrent: true,
      );
      await prefs.setString(
        routerPriorityCacheKey(accountId),
        jsonEncode(latest.toJson()),
      );
      throw ForAiRouterPriorityConflict(latest);
    }
    if (response.statusCode != 200) {
      throw Exception(_extractErrorMessage(response, '라우터 우선순위를 저장하지 못했습니다'));
    }
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    final snapshot = ForAiRouterPrioritySnapshot.fromJson(
      (body['state'] as Map?)?.cast<String, dynamic>() ?? const {},
      accountId: accountId,
      isCloudCurrent: true,
    );
    await prefs.setString(
      routerPriorityCacheKey(accountId),
      jsonEncode(snapshot.toJson()),
    );
    return snapshot;
  }

  ForAiRouterPrioritySnapshot? _readRouterPriorityCache(
    String? raw, {
    required String accountId,
  }) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return ForAiRouterPrioritySnapshot.fromJson(
          Map<String, dynamic>.from(decoded),
          accountId: accountId,
          isCloudCurrent: false,
        );
      }
    } catch (_) {}
    return null;
  }

  /// Reads the locally cached Router priority snapshot without hitting the network.
  static Future<ForAiRouterPrioritySnapshot?> readCachedRouterPriority({
    String? accountId,
    SharedPreferences? prefs,
  }) async {
    final sp = prefs ?? await SharedPreferences.getInstance();
    final resolvedAccountId =
        (accountId ?? sp.getString(_userIdKey))?.trim() ?? '';
    if (resolvedAccountId.isEmpty) return null;
    final raw = sp.getString(routerPriorityCacheKey(resolvedAccountId));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return ForAiRouterPrioritySnapshot.fromJson(
          Map<String, dynamic>.from(decoded),
          accountId: resolvedAccountId,
          isCloudCurrent: false,
        );
      }
    } catch (_) {}
    return null;
  }

  static String get _browserUserAgent => Platform.isWindows
      ? 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
      : 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  /// Standard Blue Cloud HTTP headers (includes Chrome User-Agent to avoid Cloudflare 429).
  static Map<String, String> buildHeaders({
    String? token,
    bool isJson = false,
  }) {
    final headers = <String, String>{
      'User-Agent': _browserUserAgent,
      'Accept': 'application/json',
      'X-Cloud-App': 'for-ai',
    };
    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    if (isJson) {
      headers['Content-Type'] = 'application/json';
    }
    return headers;
  }

  String _currentPlatformName() {
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'mac';
    if (Platform.isIOS) return 'ios';
    if (Platform.isAndroid) return 'android';
    return Platform.operatingSystem;
  }

  String _extractErrorMessage(http.Response res, String fallback) {
    try {
      final body = jsonDecode(res.body);
      if (body is Map<String, dynamic>) {
        final msg = body['message']?.toString().trim();
        if (msg != null && msg.isNotEmpty) return msg;
        final err = body['error']?.toString().trim();
        if (err != null && err.isNotEmpty) return '$fallback ($err)';
      }
    } catch (_) {}
    return '$fallback (HTTP ${res.statusCode})';
  }

  bool _isRevisionConflict(http.Response res) {
    if (res.statusCode != 409) return false;
    try {
      final body = jsonDecode(res.body);
      return body is Map && body['error'] == 'revision_conflict';
    } catch (_) {
      return false;
    }
  }

  Future<String> _requireToken() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString(_tokenKey)?.trim() ?? '';
    if (token.isEmpty) {
      throw Exception('Blue Cloud 계정에 먼저 로그인해주세요.');
    }
    return token;
  }

  Future<bool> hasActiveToken() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString(_tokenKey)?.trim() ?? '';
    return token.isNotEmpty;
  }

  /// Check if user has an existing saved Blue Cloud session and verify it
  Future<Map<String, String>?> signInSilently() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString(_tokenKey);
    final user = prefs.getString(_userKey);
    final userId = prefs.getString(_userIdKey);

    if (token == null || token.isEmpty) {
      if (user != null && user.isNotEmpty) {
        return {'username': user, 'userId': userId ?? ''};
      }
      return null;
    }

    try {
      final res = await _client
          .get(
            Uri.parse('$_apiBase/api/auth/me'),
            headers: buildHeaders(token: token),
          )
          .timeout(const Duration(seconds: 8));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final userData = data['user'] as Map<String, dynamic>? ?? data;
        final username = userData['username']?.toString() ?? '';
        final cloudUserId = userData['cloudUserId']?.toString() ?? '';
        await prefs.setString(_userKey, username);
        if (cloudUserId.isNotEmpty) {
          await prefs.setString(_userIdKey, cloudUserId);
        }
        return {'username': username, 'userId': cloudUserId};
      } else if (res.statusCode == 401) {
        await prefs.remove(_tokenKey);
        unawaited(clearMirroredForAiCloudTokenOnBridge());
        return null;
      }
    } catch (_) {
      if (user != null && user.isNotEmpty) {
        return {'username': user, 'userId': userId ?? ''};
      }
    }
    return null;
  }

  /// Login with Blue Cloud credentials (username/email and password)
  Future<Map<String, String>> signIn(
    String usernameOrEmail,
    String password,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final res = await http
          .post(
            Uri.parse('$_apiBase/api/auth/login'),
            headers: buildHeaders(isJson: true),
            body: jsonEncode({
              'username': usernameOrEmail.trim(),
              'password': password.trim(),
            }),
          )
          .timeout(const Duration(seconds: 12));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final token = data['token']?.toString() ?? '';
        final user = data['user'] as Map<String, dynamic>?;
        final name = user?['username']?.toString() ?? usernameOrEmail.trim();
        final userId = user?['cloudUserId']?.toString() ?? '';

        await prefs.setString(_tokenKey, token);
        await prefs.setString(_userKey, name);
        if (userId.isNotEmpty) await prefs.setString(_userIdKey, userId);
        unawaited(mirrorForAiCloudTokenToBridge(token));
        return {'username': name, 'userId': userId};
      } else {
        throw Exception(_extractErrorMessage(res, '로그인 실패'));
      }
    } catch (e) {
      if (e is Exception) rethrow;
      throw Exception('Blue Cloud 서버에 연결할 수 없습니다: $e');
    }
  }

  /// Sign out from Blue Cloud
  Future<void> signOut() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_tokenKey);
    await prefs.remove(_userKey);
    await prefs.remove(_userIdKey);
    unawaited(clearMirroredForAiCloudTokenOnBridge());
  }

  static const _notebookCacheKey = 'bluecloud_notes_remote_snapshot_v1';

  String _notebookScope(String token) =>
      sha256.convert(utf8.encode(token)).toString();

  Map<String, dynamic>? _cachedNotebook(SharedPreferences prefs, String token) {
    final encoded = prefs.getString(_notebookCacheKey);
    if (encoded == null) return null;
    try {
      final entry = jsonDecode(encoded) as Map<String, dynamic>;
      if (entry['scope'] != _notebookScope(token)) return null;
      final snapshot = entry['state'] as Map<String, dynamic>;
      _notebookRows(snapshot, 'notes');
      _notebookRows(snapshot, 'deletedIds');
      if (snapshot['revision'] is int) return snapshot;
    } catch (_) {
      // A missing or unreadable base is repaired with a regular full pull.
    }
    return null;
  }

  Uri _notesUri(Map<String, dynamic>? base) =>
      Uri.parse('$_apiBase/api/user/notes-sync').replace(
        queryParameters: base == null
            ? null
            : {
                'sinceRevision': base['revision'].toString(),
                'sinceUpdatedAt': base['updatedAt']?.toString() ?? '',
              },
      );

  List<Map<String, dynamic>> _notebookRows(
    Map<String, dynamic> data,
    String key,
  ) {
    final rows = data[key];
    if (rows is! List ||
        rows.any(
          (row) =>
              row is! Map ||
              row['id'] is! String ||
              (row['id'] as String).isEmpty,
        )) {
      throw const FormatException('Invalid Blue Cloud note snapshot');
    }
    return rows.map((row) => Map<String, dynamic>.from(row as Map)).toList();
  }

  Map<String, dynamic> _decodeNotebook(
    http.Response response,
    Map<String, dynamic>? base,
  ) {
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    if (data['revision'] is! int || (data['revision'] as int) < 0) {
      throw const FormatException('Missing Blue Cloud note revision');
    }
    final notes = _notebookRows(data, 'notes');
    final deleted = _notebookRows(data, 'deletedIds');
    var result = {...data, 'notes': notes, 'deletedIds': deleted};
    if (data['delta'] == true) {
      if (base == null ||
          data['baseRevision'] != base['revision'] ||
          (data['revision'] as int) < (base['revision'] as int)) {
        throw const FormatException(
          'Blue Cloud note delta does not match its base',
        );
      }
      List<Map<String, dynamic>> apply(
        String key,
        String removals,
        List<Map<String, dynamic>> upserts,
      ) {
        final removed = data[removals];
        if (removed is! List || removed.any((id) => id is! String)) {
          throw const FormatException('Invalid Blue Cloud note removals');
        }
        final rows = {
          for (final row in _notebookRows(base, key)) row['id'] as String: row,
        };
        for (final id in removed.cast<String>()) {
          rows.remove(id);
        }
        for (final row in upserts) {
          rows[row['id'] as String] = row;
        }
        return rows.values.toList();
      }

      result = {
        ...data,
        'notes': apply('notes', 'removedNoteIds', notes),
        'deletedIds': apply('deletedIds', 'removedDeletedIds', deleted),
      };
    }
    // Retain the exact server base, never the local three-way merge result.
    return {
      'revision': result['revision'],
      'updatedAt': result['updatedAt'],
      'notes': result['notes'],
      'deletedIds': result['deletedIds'],
    };
  }

  Future<Map<String, dynamic>> _readNotebook(
    String token,
    Map<String, dynamic>? base,
  ) async {
    final res = await _client
        .get(_notesUri(base), headers: buildHeaders(token: token))
        .timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) {
      throw Exception(_extractErrorMessage(res, '클라우드 노트 불러오기 실패'));
    }
    return _decodeNotebook(res, base);
  }

  List<ForAiNote> _baseNotes(Map<String, dynamic> snapshot) =>
      _notebookRows(snapshot, 'notes').map(ForAiNote.fromJson).toList();

  Future<void> _rememberNotebook(
    SharedPreferences prefs,
    String token,
    Map<String, dynamic> snapshot,
  ) async {
    if (prefs.getString(_tokenKey) != token) {
      throw StateError('Blue Cloud account changed during sync');
    }
    final current = _cachedNotebook(prefs, token);
    if (current != null) {
      final revision = snapshot['revision'] as int;
      final priorRevision = current['revision'] as int;
      if (revision < priorRevision ||
          (revision == priorRevision &&
              snapshot['updatedAt'] == current['updatedAt'])) {
        return;
      }
    }
    await prefs.setString(
      _notebookCacheKey,
      jsonEncode({'scope': _notebookScope(token), 'state': snapshot}),
    );
  }

  bool _sameNoteContent(ForAiNote previous, ForAiNote next) =>
      previous.title == next.title &&
      previous.body == next.body &&
      previous.createdAt.isAtSameMomentAs(next.createdAt) &&
      listEquals(previous.imagePaths, next.imagePaths) &&
      listEquals(previous.removedAttachmentIds, next.removedAttachmentIds) &&
      jsonEncode(
            previous.attachments
                .map((item) => item.toJson(includeLocalPath: false))
                .toList(),
          ) ==
          jsonEncode(
            next.attachments
                .map((item) => item.toJson(includeLocalPath: false))
                .toList(),
          );

  BlueCloudSyncResult _parseSyncResponse(
    Map<String, dynamic> data,
    List<ForAiNote> localNotesFallback, {
    List<ForAiTombstone> localTombstones = const [],
    List<ForAiNote> baseNotes = const [],
  }) {
    final remoteNotes = ((data['notes'] as List<dynamic>?) ?? [])
        .whereType<Map>()
        .map((e) => ForAiNote.fromJson(Map<String, dynamic>.from(e)))
        .toList();
    final remoteTombstones = ((data['deletedIds'] as List<dynamic>?) ?? [])
        .map(ForAiTombstone.fromJson)
        .toList();
    final combinedTombstones = ForAiNoteStore.pruneTombstones([
      ...remoteTombstones,
      ...localTombstones,
    ]);
    final merged = ForAiThreeWayNoteMerge.mergeNotes(
      baseNotes: baseNotes,
      localNotes: localNotesFallback,
      remoteNotes: remoteNotes,
      tombstones: combinedTombstones,
    );
    final revision = (data['revision'] as num?)?.toInt() ?? 0;
    final updatedAt = data['updatedAt'] != null
        ? DateTime.tryParse(data['updatedAt'].toString())
        : null;
    return BlueCloudSyncResult(
      notes: merged,
      deletedIds: combinedTombstones,
      revision: revision,
      updatedAt: updatedAt,
      syncedAt: DateTime.now(),
    );
  }

  /// Bidirectionally sync notes and tombstones with Brainwire `/api/user/notes-sync`.
  Future<BlueCloudSyncResult> syncNotes(
    List<ForAiNote> notes, {
    List<ForAiTombstone> deletedNotes = const [],
    String? deviceId,
    String trigger = 'service_sync',
  }) => _enqueueNotesSync(
    () => _syncNotesUnlocked(
      notes,
      deletedNotes: deletedNotes,
      deviceId: deviceId,
      trigger: trigger,
    ),
  );

  Future<List<ForAiNote>> _resolveCommonBaseNotes(
    Map<String, dynamic>? cached,
  ) async {
    final storedBase = await ForAiNoteStore.loadBlueCloudCommonBase();
    if (cached == null) return storedBase;
    final cachedNotes = _baseNotes(cached);
    if (storedBase.isEmpty) return cachedNotes;
    final baseById = <String, ForAiNote>{
      for (final note in cachedNotes) note.id: note,
    };
    for (final note in storedBase) {
      baseById[note.id] = note;
    }
    return baseById.values.toList();
  }

  Future<BlueCloudSyncResult> _syncNotesUnlocked(
    List<ForAiNote> notes, {
    List<ForAiTombstone> deletedNotes = const [],
    String? deviceId,
    String trigger = 'service_sync',
  }) async {
    final token = await _requireToken();
    final prefs = await SharedPreferences.getInstance();
    final resolvedDeviceId =
        deviceId ?? await ForAiNoteStore.getOrCreateDeviceId();

    await prefs.setString(
      'bluecloud_local_notes_backup',
      jsonEncode(notes.map((n) => n.toJson()).toList()),
    );

    final cached = _cachedNotebook(prefs, token);
    var baseNotes = await _resolveCommonBaseNotes(cached);
    var snapshot = await _readNotebook(token, cached);
    debugLog.record(
      trigger: trigger,
      stage: 'pull_read',
      revision: (snapshot['revision'] as num?)?.toInt(),
      detail:
          'remoteNotes=${_notebookRows(snapshot, 'notes').length}, cached=${cached != null}',
    );
    var local = notes;
    var tombstones = deletedNotes;
    BlueCloudSyncResult? result;

    for (var attempt = 0; attempt < _maxNotesSyncAttempts; attempt++) {
      final preflight = _parseSyncResponse(
        snapshot,
        local,
        localTombstones: tombstones,
        baseNotes: baseNotes,
      );
      final remoteNotes = _baseNotes(snapshot);
      final remoteById = {for (final note in remoteNotes) note.id: note};
      final remoteTombstones = {
        for (final row in _notebookRows(snapshot, 'deletedIds'))
          (row['id'] as String): ForAiTombstone.fromJson(row),
      };
      final changedNotes = preflight.notes.where((note) {
        final previous = remoteById[note.id];
        return previous == null || !_sameNoteContent(previous, note);
      }).toList();
      final changedDeletes = preflight.deletedIds.where((item) {
        final previous = remoteTombstones[item.id];
        return previous == null || item.deletedAt.isAfter(previous.deletedAt);
      }).toList();

      debugLog.record(
        trigger: trigger,
        stage: 'preflight_merge',
        revision: preflight.revision,
        attempt: attempt + 1,
        detail:
            'base=${baseNotes.length}, local=${local.length}, remote=${remoteNotes.length}, changedNotes=${changedNotes.length}, changedDeletes=${changedDeletes.length}',
      );

      if (prefs.getString(_tokenKey) != token) {
        throw StateError('Blue Cloud account changed during sync');
      }
      if (changedNotes.isEmpty && changedDeletes.isEmpty) {
        result = preflight;
        debugLog.record(
          trigger: trigger,
          stage: 'push_no_op',
          revision: preflight.revision,
          attempt: attempt + 1,
        );
        break;
      }

      debugLog.record(
        trigger: trigger,
        stage: 'push_post',
        revision: preflight.revision,
        attempt: attempt + 1,
        detail: 'changedNotes=${changedNotes.length}, changedDeletes=${changedDeletes.length}',
      );
      final res = await _client
          .post(
            _notesUri(snapshot),
            headers: buildHeaders(token: token, isJson: true),
            body: jsonEncode({
              'notes': changedNotes
                  .map((n) => n.toJson(includeLocalPaths: false))
                  .toList(),
              'deletedIds': changedDeletes.map((d) => d.toJson()).toList(),
              'expectedRevision': preflight.revision,
              'deviceId': resolvedDeviceId,
              'platform': _currentPlatformName(),
              'updatedAt': DateTime.now().toUtc().toIso8601String(),
            }),
          )
          .timeout(const Duration(seconds: 30));

      if (_isRevisionConflict(res) && attempt < _maxNotesSyncAttempts - 1) {
        debugLog.record(
          trigger: trigger,
          stage: 'revision_conflict',
          revision: preflight.revision,
          attempt: attempt + 1,
          reason: '409_revision_conflict',
        );
        baseNotes = remoteNotes;
        snapshot = await _readNotebook(token, snapshot);
        local = preflight.notes;
        tombstones = preflight.deletedIds;
        continue;
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw Exception(_extractErrorMessage(res, '노트 동기화 실패'));
      }
      snapshot = _decodeNotebook(res, snapshot);
      result = _parseSyncResponse(
        snapshot,
        preflight.notes,
        localTombstones: preflight.deletedIds,
        baseNotes: remoteNotes,
      );
      break;
    }

    if (result == null) {
      debugLog.record(
        trigger: trigger,
        stage: 'sync_failed',
        reason: 'max_conflict_retries_exceeded',
      );
      throw Exception('노트 동기화 충돌 재시도 횟수를 초과했습니다.');
    }
    await _rememberNotebook(prefs, token, snapshot);
    await ForAiNoteStore.saveBlueCloudCheckpoint(result.notes, result.revision);
    await prefs.setString(
      _lastSyncKey,
      result.syncedAt.toUtc().toIso8601String(),
    );
    return result;
  }

  /// Pull latest notes and tombstones from Brainwire `/api/user/notes-sync`.
  Future<BlueCloudSyncResult> pullNotes({
    List<ForAiNote> mergeWithLocal = const [],
    List<ForAiTombstone> localTombstones = const [],
    String trigger = 'service_pull',
  }) => _enqueueNotesSync(
    () => _pullNotesUnlocked(
      mergeWithLocal: mergeWithLocal,
      localTombstones: localTombstones,
      trigger: trigger,
    ),
  );

  Future<BlueCloudSyncResult> _pullNotesUnlocked({
    List<ForAiNote> mergeWithLocal = const [],
    List<ForAiTombstone> localTombstones = const [],
    String trigger = 'service_pull',
  }) async {
    final token = await _requireToken();
    final prefs = await SharedPreferences.getInstance();
    final cached = _cachedNotebook(prefs, token);
    final baseNotes = await _resolveCommonBaseNotes(cached);
    final snapshot = await _readNotebook(token, cached);
    debugLog.record(
      trigger: trigger,
      stage: 'pull_read',
      revision: (snapshot['revision'] as num?)?.toInt(),
      detail:
          'remoteNotes=${_notebookRows(snapshot, 'notes').length}, cached=${cached != null}',
    );
    final result = _parseSyncResponse(
      snapshot,
      mergeWithLocal,
      localTombstones: localTombstones,
      baseNotes: baseNotes,
    );
    await _rememberNotebook(prefs, token, snapshot);
    await prefs.setString(
      _lastSyncKey,
      result.syncedAt.toUtc().toIso8601String(),
    );
    await ForAiNoteStore.advanceBlueCloudRevision(result.revision);
    return result;
  }

  /// Legacy compatibility wrapper — pushes notes & surfaces real errors.
  Future<void> uploadNotes(List<ForAiNote> notes) async {
    final deleted = await ForAiNoteStore.loadDeletedNotes();
    await syncNotes(notes, deletedNotes: deleted);
  }

  /// Legacy compatibility wrapper — pulls notes & surfaces real errors.
  Future<List<ForAiNote>> downloadNotes() async {
    final res = await pullNotes();
    return res.notes;
  }

  Future<String?> getLastSyncTime() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_lastSyncKey);
  }

  /// Upload small file (<= 3 MiB) to Blue Cloud `/api/for-ai/blobs`.
  Future<ForAiAttachment> uploadSmallBlob(
    File file, {
    ForAiAttachment? existing,
  }) async {
    final token = await _requireToken();
    final sizeBytes = await file.length();
    if (sizeBytes > kForAiSmallBlobMaxBytes) {
      throw Exception('3 MiB를 초과하는 파일은 Google Drive(최대 5 GiB)를 통해 업로드해야 합니다.');
    }
    final bytes = await file.readAsBytes();
    final fileSha = sha256.convert(bytes).toString();
    final fileName =
        existing?.name ??
        file.uri.pathSegments.lastWhere(
          (s) => s.isNotEmpty,
          orElse: () => 'file',
        );

    final res = await http
        .post(
          Uri.parse('$_apiBase/api/for-ai/blobs'),
          headers: buildHeaders(token: token, isJson: true),
          body: jsonEncode({
            'fileName': fileName,
            'mimeType': existing?.mimeType ?? 'application/octet-stream',
            'dataBase64': base64Encode(bytes),
            'sha256': fileSha,
          }),
        )
        .timeout(const Duration(seconds: 30));

    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception(_extractErrorMessage(res, '소용량 파일 업로드 실패'));
    }

    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return ForAiAttachment(
      id: existing?.id ?? data['blobId'].toString(),
      name: fileName,
      sizeBytes: sizeBytes,
      mimeType:
          existing?.mimeType ??
          data['mimeType']?.toString() ??
          'application/octet-stream',
      sha256: fileSha,
      storage: 'bluecloud_blob',
      blobId: data['blobId'].toString(),
      localPath: file.path,
      uploadedAt:
          DateTime.tryParse(data['createdAt']?.toString() ?? '') ??
          DateTime.now(),
      status: 'uploaded',
    );
  }

  /// Download small blob from Blue Cloud `/api/for-ai/blobs/:blobId?raw=1`.
  Future<File> downloadSmallBlob({
    required String blobId,
    required String destinationPath,
    String? expectedSha256,
  }) async {
    final token = await _requireToken();
    final res = await http
        .get(
          Uri.parse('$_apiBase/api/for-ai/blobs/$blobId?raw=1'),
          headers: buildHeaders(token: token),
        )
        .timeout(const Duration(seconds: 30));

    if (res.statusCode != 200) {
      throw Exception(_extractErrorMessage(res, '첨부 파일 다운로드 실패'));
    }

    final bytes = res.bodyBytes;
    if (expectedSha256 != null && expectedSha256.isNotEmpty) {
      final actual = sha256.convert(bytes).toString().toLowerCase();
      if (actual != expectedSha256.toLowerCase()) {
        throw Exception('다운로드된 파일의 SHA-256 해시가 일치하지 않습니다.');
      }
    }

    final dest = File(destinationPath);
    await dest.parent.create(recursive: true);
    final part = File('$destinationPath.part');
    await part.writeAsBytes(bytes, flush: true);
    if (await dest.exists()) await dest.delete();
    await part.rename(dest.path);
    return dest;
  }

  /// List cross-device AI agent handoffs for the signed-in account.
  Future<List<ForAiHandoffTask>> listHandoffs({
    String? targetPlatform,
    String? status,
  }) async {
    final token = await _requireToken();
    final params = <String, String>{};
    if (targetPlatform != null && targetPlatform.isNotEmpty) {
      params['target'] = targetPlatform;
    }
    if (status != null && status.isNotEmpty) {
      params['status'] = status;
    }
    final uri = Uri.parse(
      '$_apiBase/api/for-ai/handoffs',
    ).replace(queryParameters: params.isEmpty ? null : params);

    final res = await http
        .get(uri, headers: buildHeaders(token: token))
        .timeout(const Duration(seconds: 20));

    if (res.statusCode != 200) {
      throw Exception(_extractErrorMessage(res, '전달함 조회 실패'));
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final list = (data['handoffs'] as List<dynamic>?) ?? const [];
    return list
        .whereType<Map>()
        .map((e) => ForAiHandoffTask.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  /// Create a cross-device AI agent handoff task with optional <= 5 GiB attachments.
  Future<ForAiHandoffTask> createHandoff({
    required String title,
    required String instructions,
    String project = 'general',
    String targetPlatform = 'any',
    String? sourceDevice,
    String? noteId,
    List<ForAiAttachment> attachments = const [],
  }) async {
    final token = await _requireToken();
    final resolvedDevice =
        sourceDevice ?? await ForAiNoteStore.getOrCreateDeviceId();

    final res = await http
        .post(
          Uri.parse('$_apiBase/api/for-ai/handoffs'),
          headers: buildHeaders(token: token, isJson: true),
          body: jsonEncode({
            'title': title,
            'instructions': instructions,
            'project': project,
            'sourceDevice': resolvedDevice,
            'sourcePlatform': _currentPlatformName(),
            'targetPlatform': targetPlatform,
            if (noteId != null && noteId.isNotEmpty) 'noteId': noteId,
            'attachments': attachments
                .map((a) => a.toJson(includeLocalPath: false))
                .toList(),
          }),
        )
        .timeout(const Duration(seconds: 20));

    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception(_extractErrorMessage(res, '에이전트 전달 생성 실패'));
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return ForAiHandoffTask.fromJson(
      Map<String, dynamic>.from(data['handoff'] as Map),
    );
  }

  Future<ForAiHandoffTask> updateHandoff(
    String id, {
    String? status,
    String? resultSummary,
    List<ForAiAttachment>? attachments,
  }) async {
    final token = await _requireToken();
    final payload = <String, dynamic>{};
    if (status != null) payload['status'] = status;
    if (resultSummary != null) payload['resultSummary'] = resultSummary;
    if (attachments != null) {
      payload['attachments'] = attachments
          .map((a) => a.toJson(includeLocalPath: false))
          .toList();
    }

    final res = await http
        .patch(
          Uri.parse('$_apiBase/api/for-ai/handoffs/$id'),
          headers: buildHeaders(token: token, isJson: true),
          body: jsonEncode(payload),
        )
        .timeout(const Duration(seconds: 20));

    if (res.statusCode != 200) {
      throw Exception(_extractErrorMessage(res, '에이전트 전달 업데이트 실패'));
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return ForAiHandoffTask.fromJson(
      Map<String, dynamic>.from(data['handoff'] as Map),
    );
  }

  Future<void> deleteHandoff(String id) async {
    final token = await _requireToken();
    final res = await http
        .delete(
          Uri.parse('$_apiBase/api/for-ai/handoffs/$id'),
          headers: buildHeaders(token: token),
        )
        .timeout(const Duration(seconds: 15));

    if (res.statusCode != 200) {
      throw Exception(_extractErrorMessage(res, '에이전트 전달 삭제 실패'));
    }
  }
}
