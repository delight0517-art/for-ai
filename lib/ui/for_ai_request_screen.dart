import 'dart:convert';
import 'dart:io';
import 'dart:async';

import 'package:app_bug_report/app_bug_report.dart' show AppBugReport;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../data/for_ai_account_storage.dart';
import '../data/for_ai_target_devices.dart';
import '../services/blue_cloud_sync_service.dart';
import '../services/for_ai_mac_connection.dart';
import '../services/bug_report.dart';
import '../services/for_ai_cloud_draft_images.dart';
import '../services/event_log.dart';
import '../services/for_ai_model_settings_service.dart';
import '../services/for_ai_onlychat_bridge.dart';
import '../data/memo_safety_net.dart';
import 'for_ai_authorship_text_controller.dart';
import 'for_ai_chatgpt_settings_screen.dart';
import 'for_ai_model_settings_screen.dart';
import 'for_ai_voice_notes.dart';
import 'quick_note_screen.dart';
import 'for_ai_connector_screen.dart';
import 'for_ai_feedback_history_screen.dart';
import 'for_ai_risesync_history_screen.dart';
import '../services/google_drive_sync_service.dart';
import '../services/for_ai_chatgpt_service.dart';
import 'package:desktop_drop/desktop_drop.dart';

const _forAiFeedbackOutboxKey = 'for_ai_feedback_outbox_v1';
const _forAiFeedbackDeviceKey = 'for_ai_feedback_device_id_v1';
const _forAiCloudApi = 'https://brainwire-f2gf.onrender.com';
const _forAiCloudTokenKey = 'bluecloud_token';
const _forAiCloudUserIdKey = 'bluecloud_cloud_user_id';
const _forAiDraftDeviceKey = 'for_ai_draft_device_id_v1';
const _forAiDraftClearedAfterSubmitKey = 'for_ai_draft_cleared_after_submit_v1';

bool canApplyForAiDraftResponse({
  required String requestAccountId,
  required String? activeAccountId,
  required String? storedAccountId,
}) =>
    requestAccountId.isNotEmpty &&
    requestAccountId == activeAccountId &&
    requestAccountId == storedAccountId;

@visibleForTesting
bool canApplyForAiCloudSessionResponse({
  required int requestRevision,
  required int activeRevision,
}) => requestRevision == activeRevision;

@visibleForTesting
bool canClearForAiExpiredSession({
  required int requestRevision,
  required int activeRevision,
  required String requestToken,
  required String? activeToken,
}) =>
    requestRevision == activeRevision &&
    requestToken.isNotEmpty &&
    requestToken == activeToken;

bool _forAiFeedbackRetrying = false;
bool _forAiDiagnosticSending = false;
final _forAiFeedbackOutboxRevision = ValueNotifier<int>(0);
Timer? _forAiFeedbackRetryTimer;

void _feedbackOutboxChanged() {
  _forAiFeedbackOutboxRevision.value++;
}

void _scheduleForAiFeedbackRetry(Duration delay) {
  _forAiFeedbackRetryTimer?.cancel();
  _forAiFeedbackRetryTimer = Timer(delay, () {
    _forAiFeedbackRetryTimer = null;
    unawaited(retryForAiFeedbackOutbox(schedulePendingRetry: true));
  });
}

@visibleForTesting
void cancelForAiFeedbackRetryTimer() {
  _forAiFeedbackRetryTimer?.cancel();
  _forAiFeedbackRetryTimer = null;
}

Future<void> _scheduleStoredFeedbackRetry({
  Duration minimumDelay = Duration.zero,
}) async {
  final prefs = await SharedPreferences.getInstance();
  final accountId = prefs.getString(_forAiCloudUserIdKey);
  if (accountId == null || accountId.isEmpty) return;
  final token = await readForAiCloudToken(prefs);
  if (token == null || token.isEmpty) return;
  final key = forAiAccountStorageKey(_forAiFeedbackOutboxKey, accountId);
  final rows = await _readForAiFeedbackOutbox(prefs, key: key);
  if (rows.isEmpty) return;
  final readyAt = DateTime.tryParse(rows.first['notBefore'] as String? ?? '');
  final delay = readyAt == null
      ? Duration.zero
      : readyAt.difference(DateTime.now());
  _scheduleForAiFeedbackRetry(
    delay.isNegative || delay < minimumDelay ? minimumDelay : delay,
  );
}

Future<void> openForAiDiagnosticFeedback() async {
  if (_forAiDiagnosticSending) return;
  _forAiDiagnosticSending = true;
  try {
    await BugReport.restore();
    final context = AppBugReport.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final prefs = await SharedPreferences.getInstance();
    final cloudUserId = prefs.getString(_forAiCloudUserIdKey);
    final token = await readForAiCloudToken(prefs);
    if (!messenger.mounted) return;
    if (cloudUserId == null ||
        cloudUserId.isEmpty ||
        token == null ||
        token.isEmpty) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Blue Cloud 로그인 후 오류를 보낼 수 있어요.')),
      );
      return;
    }
    final report = BugReport.redact(
      BugReport.latest.value ??
          await MemoSafetyNet.readLogTail(maxChars: 14000),
    );
    if (report.trim().isEmpty) return;
    final outboxKey = forAiAccountStorageKey(
      _forAiFeedbackOutboxKey,
      cloudUserId,
    );
    final rows = await _readForAiFeedbackOutbox(prefs, key: outboxKey);
    if (!messenger.mounted) return;
    final pendingBugReportId = BugReport.pendingId;
    if (pendingBugReportId != null &&
        rows.any((row) => row['pendingBugReportId'] == pendingBugReportId)) {
      messenger.showSnackBar(
        const SnackBar(content: Text('이 오류는 이미 전송 대기함에 있어요.')),
      );
      return;
    }
    if (rows.length >= 20) {
      messenger.showSnackBar(
        const SnackBar(content: Text('전송 대기함이 가득 차서 오류를 저장하지 못했어요.')),
      );
      return;
    }
    final deviceKey = forAiAccountStorageKey(
      _forAiFeedbackDeviceKey,
      cloudUserId,
    );
    final deviceId = prefs.getString(deviceKey) ?? const Uuid().v4();
    await prefs.setString(deviceKey, deviceId);
    rows.add(<String, Object>{
      'appId': 'for_ai',
      'appName': 'For AI',
      'platform': Platform.operatingSystem,
      'kind': 'bug',
      'message': report.length <= 20000
          ? report
          : '${report.substring(0, 19970)}\n[긴 로그 일부 생략]',
      'deviceId': deviceId,
      'clientSubmissionId': const Uuid().v4(),
      'pendingBugReportId': ?pendingBugReportId,
      'requiresAuth': true,
    });
    if (!await prefs.setString(outboxKey, jsonEncode(rows))) {
      throw Exception('로컬 저장에 실패해 오류를 보관하지 못했어요.');
    }
    await BugReport.queueForDelivery(pendingBugReportId);
    if (!messenger.mounted) return;
    _feedbackOutboxChanged();
    unawaited(retryForAiFeedbackOutbox());
    messenger.showSnackBar(
      const SnackBar(content: Text('오류를 전송 대기함에 저장했어요. 연결되면 자동으로 다시 보냅니다.')),
    );
  } catch (_) {
    final context = AppBugReport.navigatorKey.currentContext;
    if (context != null && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('오류를 보관하지 못했어요. 잠시 후 다시 시도해 주세요.')),
      );
    }
  } finally {
    _forAiDiagnosticSending = false;
  }
}

String _mimeTypeForExtension(String extension) => switch (extension) {
  'png' => 'image/png',
  'webp' => 'image/webp',
  'heic' || 'heif' => 'image/heic',
  _ => 'image/jpeg',
};

Future<List<Map<String, dynamic>>> _readForAiFeedbackOutbox(
  SharedPreferences prefs, {
  String key = _forAiFeedbackOutboxKey,
}) async {
  final raw = prefs.getString(key);
  if (raw == null) return [];
  try {
    return (jsonDecode(raw) as List)
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
  } catch (_) {
    return [];
  }
}

bool _isForAiRoutingSubmission(Map<String, dynamic> submission) {
  return submission['taskRouting'] is Map ||
      submission['selectedRoute'] is Map ||
      submission['accountRouterModelSelection'] != null ||
      submission['accountPriorityOrder'] is List ||
      submission['kind'] == 'feature_request';
}

/// Re-checks the latest `aieb` `account-chain` (and Blue Cloud priority
/// snapshot fallback) before creating or dispatching an iOS/mobile AI request,
/// skipping `authentication_required` accounts, falling back to `available`
/// accounts, and recovering to primary rank when normalized.
Future<void> applyFreshAccountChainToSubmission(
  Map<String, dynamic> submission, {
  required String accountId,
  required SharedPreferences prefs,
  ForAiOnlyChatBridge? routerBridge,
  BlueCloudSyncService? syncService,
  bool refreshBlueCloudPriority = true,
  bool? isDesktopOverride,
}) async {
  final settings = await ForAiModelSettingsService.load(
    accountId: accountId,
    prefs: prefs,
  );
  final rawTaskRouting = submission['taskRouting'];
  final taskRouting = rawTaskRouting is Map
      ? Map<String, dynamic>.from(rawTaskRouting)
      : <String, dynamic>{};

  final cachedPriority = await BlueCloudSyncService.readCachedRouterPriority(
    accountId: accountId,
    prefs: prefs,
  );
  ForAiRouterPrioritySnapshot? livePriority;
  if (refreshBlueCloudPriority) {
    try {
      final candidate = await (syncService ??
              BlueCloudSyncService(client: http.Client()))
          .readRouterPriority();
      if (candidate.isCloudCurrent || candidate.accounts.isNotEmpty) {
        livePriority = candidate;
      }
    } catch (_) {
      // Offline or unauthenticated priority refresh falls back to cache/aieb.
    }
  }
  final effectivePriority =
      (livePriority != null && livePriority.isCloudCurrent)
          ? livePriority
          : (livePriority ?? cachedPriority);

  List<String> effectivePriorityOrder = const <String>[];
  if (effectivePriority != null && effectivePriority.accountIds.isNotEmpty) {
    effectivePriorityOrder = effectivePriority.accountIds;
  } else if (taskRouting['accountPriorityOrder'] is List) {
    effectivePriorityOrder = (taskRouting['accountPriorityOrder'] as List)
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  } else if (submission['accountPriorityOrder'] is List) {
    effectivePriorityOrder = (submission['accountPriorityOrder'] as List)
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }
  final int? effectivePriorityRevision =
      effectivePriority?.revision ??
      (taskRouting['routerPriorityRevision'] as num?)?.toInt();

  final selectedModelLabel = taskRouting['selectedModelLabel']?.toString();
  final String? preferredModel;
  if (selectedModelLabel == kForAiAutomaticRouterModel) {
    preferredModel = null;
  } else {
    final configured =
        taskRouting['configuredAccountRouterModelSelection']?.toString().trim();
    final existing =
        (configured != null && configured.isNotEmpty)
            ? configured
            : (taskRouting['accountRouterModelSelection']?.toString().trim() ??
                  submission['accountRouterModelSelection']?.toString().trim());
    preferredModel =
        (existing == null ||
            existing.isEmpty ||
            existing == kForAiAutomaticRouterModel)
        ? null
        : existing;
  }

  final allowFallback = taskRouting['enableAccountFallback'] is bool
      ? taskRouting['enableAccountFallback'] as bool
      : settings.enableAccountFallback;
  final autoRecover = taskRouting['autoRecoverPrimaryAccount'] is bool
      ? taskRouting['autoRecoverPrimaryAccount'] as bool
      : settings.autoRecoverPrimaryAccount;

  final endpoint = ForAiModelSettings.normalizeAiebRouterEndpoint(
    settings.aiebRouterEndpoint,
  );
  final isDesktop =
      isDesktopOverride ??
      (Platform.isMacOS || Platform.isWindows || Platform.isLinux);
  final hasEnvRouter =
      Platform.environment['FOR_AI_AIEB_API']?.trim().isNotEmpty ?? false;
  final shouldFetchAieb =
      routerBridge != null || endpoint != null || isDesktop || hasEnvRouter;
  final bridge = routerBridge ?? ForAiOnlyChatBridge();
  final fallbackChainPayload =
      ForAiOnlyChatBridge.accountChainPayloadFromPrioritySnapshot(
        effectivePriority,
      );

  final resolution = await bridge.resolveAccountChainRoute(
    preferredModel: preferredModel,
    scopeKey: 'for_ai_request_${accountId.trim()}',
    routerEndpoint: endpoint,
    accountPriorityOrder: effectivePriorityOrder,
    allowFallback: allowFallback,
    autoRecover: autoRecover,
    fallbackChainPayload: fallbackChainPayload,
    skipNetworkFetch: !shouldFetchAieb,
  );

  if (preferredModel != null) {
    taskRouting['configuredAccountRouterModelSelection'] = preferredModel;
  }
  if (effectivePriorityOrder.isNotEmpty) {
    taskRouting['accountPriorityOrder'] = effectivePriorityOrder;
    submission['accountPriorityOrder'] = effectivePriorityOrder;
  }
  if (effectivePriorityRevision != null) {
    taskRouting['routerPriorityRevision'] = effectivePriorityRevision;
  }

  if (resolution.hasChainData) {
    final routeJson = resolution.toJson();
    submission['selectedRoute'] = routeJson;
    taskRouting['selectedRoute'] = routeJson;

    String? effectiveModelSelection = preferredModel;
    if (!resolution.allUnavailable &&
        resolution.selectedModel != null &&
        resolution.selectedModel!.trim().isNotEmpty) {
      effectiveModelSelection = resolution.selectedModel!.trim();
    }
    if (effectiveModelSelection != null && effectiveModelSelection.isNotEmpty) {
      submission['accountRouterModelSelection'] = effectiveModelSelection;
      taskRouting['accountRouterModelSelection'] = effectiveModelSelection;
    }
    if (resolution.accountId != null &&
        resolution.accountId!.trim().isNotEmpty) {
      final selectedAccountId = resolution.accountId!.trim();
      submission['selectedAccountId'] = selectedAccountId;
      taskRouting['selectedAccountId'] = selectedAccountId;
    }
  }

  if (taskRouting.isNotEmpty) {
    submission['taskRouting'] = taskRouting;
  }
}

Future<void> retryForAiFeedbackOutbox({
  bool schedulePendingRetry = false,
  bool refreshAccountChain = true,
  Set<String> skipRefreshSubmissionIds = const <String>{},
  ForAiOnlyChatBridge? routerBridge,
  BlueCloudSyncService? syncService,
}) async {
  if (_forAiFeedbackRetrying) return;
  _forAiFeedbackRetrying = true;
  try {
    final prefs = await SharedPreferences.getInstance();
    final token = await readForAiCloudToken(prefs);
    final cloudUserId = prefs.getString(_forAiCloudUserIdKey);
    // Requests must remain attached to the authenticated Blue Cloud account.
    if (token == null ||
        token.isEmpty ||
        cloudUserId == null ||
        cloudUserId.isEmpty) {
      return;
    }
    final outboxKey = forAiAccountStorageKey(
      _forAiFeedbackOutboxKey,
      cloudUserId,
    );
    final rows = await _readForAiFeedbackOutbox(prefs, key: outboxKey);
    while (rows.isNotEmpty) {
      final readyAt = DateTime.tryParse(
        rows.first['notBefore'] as String? ?? '',
      );
      if (readyAt != null && DateTime.now().isBefore(readyAt)) break;
      final headers = <String, String>{
        'Content-Type': 'application/json',
        'X-Cloud-App': 'for-ai',
      };
      headers['Authorization'] = 'Bearer $token';
      final submission = Map<String, dynamic>.from(rows.first)
        ..remove('requiresAuth')
        ..remove('notBefore');
      final submissionId = submission['clientSubmissionId']?.toString();
      final shouldRefresh =
          refreshAccountChain &&
          (submissionId == null ||
              !skipRefreshSubmissionIds.contains(submissionId));
      if (shouldRefresh && _isForAiRoutingSubmission(submission)) {
        await applyFreshAccountChainToSubmission(
          submission,
          accountId: cloudUserId,
          prefs: prefs,
          routerBridge: routerBridge,
          syncService: syncService,
        );
      }
      final pendingBugReportId =
          submission.remove('pendingBugReportId') as String?;
      final imagePaths =
          (submission.remove('attachmentPaths') as List?)
              ?.whereType<Map>()
              .map((image) => Map<String, dynamic>.from(image))
              .toList() ??
          <Map<String, dynamic>>[];
      if (imagePaths.isNotEmpty) {
        final attachedImages = <String>[];
        var encodedLength = 0;
        for (final image in imagePaths) {
          final path = image['path'] as String?;
          if (path == null) {
            throw const FileSystemException('Missing attachment path');
          }
          final bytes = await File(path).readAsBytes();
          final encoded = base64Encode(bytes);
          encodedLength += encoded.length;
          if (encodedLength > 3500000) break;
          final mimeType = image['mimeType'] as String? ?? 'image/jpeg';
          attachedImages.add('data:$mimeType;base64,$encoded');
        }
        if (attachedImages.length != imagePaths.length) break;
        submission['attachedImages'] = attachedImages;
      }
      try {
        final response = await http
            .post(
              Uri.parse('$_forAiCloudApi/api/feedback/submit'),
              headers: headers,
              body: jsonEncode(submission),
            )
            .timeout(const Duration(seconds: 3));
        if (response.statusCode != 200) break;
        final receipt = jsonDecode(response.body);
        if (receipt is! Map ||
            receipt['ok'] != true ||
            receipt['id'] is! String ||
            (receipt['id'] as String).isEmpty) {
          break;
        }
        if (pendingBugReportId != null) {
          await BugReport.acknowledge(pendingBugReportId);
        }
        final current = await _readForAiFeedbackOutbox(prefs, key: outboxKey);
        current.removeWhere(
          (row) =>
              row['clientSubmissionId'] == submission['clientSubmissionId'],
        );
        if (!await prefs.setString(outboxKey, jsonEncode(current))) break;
        _feedbackOutboxChanged();
        rows
          ..clear()
          ..addAll(current);
      } catch (_) {
        break;
      }
    }
  } catch (_) {
    // Keep pending feedback for the next app-wide retry.
  } finally {
    _forAiFeedbackRetrying = false;
    if (schedulePendingRetry) {
      await _scheduleStoredFeedbackRetry(
        minimumDelay: const Duration(minutes: 5),
      );
    }
  }
}

enum ForAiTargetApp {
  autoIdea('idea', '✨ 아이디어 (OnlyChat 자동 판별)'),
  errandRadar('errand_radar', '챙겨줘 (Errand Radar)'),
  forAi('for_ai', 'For AI (메모)'),
  detox('detox', '디톡스 (Detox)');

  const ForAiTargetApp(this.id, this.label);
  final String id;
  final String label;
}

class ForAiRequestScreen extends StatefulWidget {
  const ForAiRequestScreen({
    super.key,
    this.memoBoardBuilder,
    this.openDiagnosticsOnStart = false,
    this.syncService,
  });

  final WidgetBuilder? memoBoardBuilder;
  final bool openDiagnosticsOnStart;
  final BlueCloudSyncService? syncService;

  @override
  State<ForAiRequestScreen> createState() => _ForAiRequestScreenState();
}

class _ForAiRequestScreenState extends State<ForAiRequestScreen> {
  static const _draftKey = 'for_ai_request_draft_v1';
  final _title = TextEditingController(text: '새 For AI 작업 요청');
  final ForAiAuthorshipTextController _body =
      ForAiAuthorshipTextController();
  final _picker = ImagePicker();
  final List<XFile> _images = <XFile>[];
  bool _saving = false;
  bool _isSubmittingFeedback = false;
  int _pendingFeedbackCount = 0;
  bool _draftClearMarkerActive = false;
  bool _syncingDraft = false;
  int _draftEditRevision = 0;
  int _cloudSessionRevision = 0;
  int _voiceNotesRevision = 0;
  Timer? _draftLocalSaveTimer;
  Future<void> _draftLocalSaveTail = Future<void>.value();
  Timer? _voiceNotesSyncTimer;
  String? _cloudUsername;
  String? _cloudUserId;
  ForAiTargetApp _selectedApp = ForAiTargetApp.autoIdea;
  String _draftSyncStatus = '초안은 이 기기에 저장됩니다.';
  Map<String, dynamic>? _cloudDraftConflict;
  int _cloudDraftRevision = 0;
  late final GoogleDriveSyncService _driveService = GoogleDriveSyncService();
  late final BlueCloudSyncService _syncService =
      widget.syncService ?? BlueCloudSyncService(client: http.Client());
  String? _googleDriveEmail;
  bool _isDriveSyncing = false;
  String _driveSyncStatus = 'Google Drive 동기화 대기 중';
  @override
  void initState() {
    super.initState();
    _forAiFeedbackOutboxRevision.addListener(_refreshPendingFeedbackCount);
    unawaited(_refreshPendingFeedbackCount());
    unawaited(_restoreGoogleDriveSession());
    unawaited(
      _restoreCloudSession().then((_) {
        if (mounted && widget.openDiagnosticsOnStart) {
          return _openFeedback(diagnostics: true);
        }
      }),
    );
  }

  Future<void> _restoreGoogleDriveSession() async {
    try {
      final account = await _driveService.signInSilently();
      if (account != null && mounted) {
        setState(() {
          _googleDriveEmail = account.email;
          _driveSyncStatus = 'Google Drive 연결됨 (${account.email})';
        });
      }
    } catch (_) {}
  }

  Future<void> _syncToGoogleDriveNow({bool silent = false}) async {
    if (_isDriveSyncing) return;
    setState(() => _isDriveSyncing = true);
    try {
      var account =
          _driveService.currentUser ?? await _driveService.signInSilently();
      account ??= await _driveService.signInInteractive();
      if (account == null) {
        if (!silent && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Google 계정 로그인이 취소되었습니다.')),
          );
        }
        return;
      }
      if (mounted) setState(() => _googleDriveEmail = account!.email);

      final ideaPayload = jsonEncode(<String, dynamic>{
        'app': '1 for ai',
        'platform': Platform.operatingSystem,
        'syncedAt': DateTime.now().toUtc().toIso8601String(),
        'title': _title.text.trim(),
        'body': _body.text.trim(),
        'targetApp': _selectedApp.id,
        'imagesCount': _images.length,
      });

      await _driveService.uploadLatestBackup(
        payload: ideaPayload,
        filename: 'for_ai_ideas_drive_latest.json',
      );

      if (mounted) {
        final now = DateTime.now();
        setState(() {
          _driveSyncStatus =
              'Google Drive 동기화 완료 (${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')})';
        });
        if (!silent) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'Google Drive API로 모든 디바이스에 동기화되었습니다! (${account.email})',
              ),
            ),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => _driveSyncStatus = 'Google Drive 동기화 실패');
        if (!silent) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('Google Drive 동기화 오류: $e')));
        }
      }
    } finally {
      if (mounted) setState(() => _isDriveSyncing = false);
    }
  }

  bool _isAiOrganizing = false;
  bool _isDragActive = false;

  Future<void> _handleDroppedFiles(List<XFile> files) async {
    if (files.isEmpty) return;
    final imageExts = {'png', 'jpg', 'jpeg', 'webp', 'gif', 'heic', 'bmp'};
    final droppedImages = <XFile>[];
    final textBuffers = <String>[];

    for (final item in files) {
      final path = item.path;
      final ext = path.split('.').last.toLowerCase();
      if (imageExts.contains(ext)) {
        if (_images.length + droppedImages.length < 5) {
          droppedImages.add(item);
        }
      } else {
        try {
          final file = File(path);
          if (await file.exists()) {
            final content = await file.readAsString();
            final name = item.name.isNotEmpty
                ? item.name
                : path.split('/').last;
            textBuffers.add('--- [드롭된 파일: $name] ---\n$content');
          }
        } catch (_) {
          // ignore unreadable/binary files
        }
      }
    }

    if (droppedImages.isNotEmpty) {
      final directory = await getApplicationSupportDirectory();
      final attachmentDirectory = Directory(
        '${directory.path}/for_ai_request_attachments',
      );
      await attachmentDirectory.create(recursive: true);
      final saved = <XFile>[];
      for (final image in droppedImages) {
        final ext = image.path.split('.').last.toLowerCase();
        final targetPath =
            '${attachmentDirectory.path}/${const Uuid().v4()}.$ext';
        await File(image.path).copy(targetPath);
        saved.add(XFile(targetPath, mimeType: _mimeTypeForExtension(ext)));
      }
      if (mounted) {
        setState(() => _images.addAll(saved));
      }
    }

    if (textBuffers.isNotEmpty) {
      if (mounted) {
        setState(() {
          final joined = textBuffers.join('\n\n');
          if (_body.text.trim().isEmpty) {
            _body.text = joined;
          } else {
            _body.text = '${_body.text.trimRight()}\n\n$joined';
          }
        });
      }
    }

    unawaited(_onDraftEdited());
    if (mounted) {
      final total = droppedImages.length + textBuffers.length;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '파일 $total개를 드롭하여 추가했어요! (사진: ${droppedImages.length}개, 텍스트: ${textBuffers.length}개)',
          ),
        ),
      );
    }
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('클립보드에 복사된 텍스트가 없어요.')));
      }
      return;
    }
    setState(() {
      if (_body.text.trim().isEmpty) {
        _body.text = text;
      } else {
        _body.text = '${_body.text.trimRight()}\n\n--- [추가된 아이디어] ---\n$text';
      }
    });
    unawaited(_onDraftEdited());
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('클립보드 내용을 추가했어요! (Ctrl+V)')));
    }
  }

  Future<void> _aiOrganizeNote() async {
    final raw = _body.text.trim();
    if (raw.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('정리할 노트 내용을 먼저 입력해 주세요.')));
      }
      return;
    }

    setState(() => _isAiOrganizing = true);
    try {
      final gptService = ForAiChatGptService();
      final hasGpt = await gptService.isConnected();
      String organized;

      if (hasGpt) {
        organized = await gptService.organizeTaskNote(raw);
      } else {
        organized = _localSmartOrganize(raw);
      }

      final lines = organized.split('\n');
      String? extractedTitle;
      for (final line in lines) {
        final trimmed = line.trim();
        if (trimmed.startsWith('# ') ||
            trimmed.startsWith('📌 앱: ') ||
            trimmed.startsWith('📌 ')) {
          extractedTitle = trimmed
              .replaceAll(RegExp(r'^[#📌\s]+(앱:\s*)?'), '')
              .trim();
          break;
        }
      }

      setState(() {
        _body.text = organized;
        if (extractedTitle != null && extractedTitle.isNotEmpty) {
          _title.text = extractedTitle;
        }
      });
      unawaited(_onDraftEdited());

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('✨ AI가 완료/미완료 사항 및 앱 타이틀을 일목요연하게 정돈했어요!'),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('AI 정리 오류: $e')));
      }
    } finally {
      if (mounted) setState(() => _isAiOrganizing = false);
    }
  }

  String _localSmartOrganize(String input) {
    final rawLines = input
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();

    if (rawLines.isEmpty) return input;

    final completedTasks = <String>[];
    final pendingTasks = <String>[];
    final generalNotes = <String>[];
    String? detectedAppTitle;

    for (final line in rawLines) {
      final clean = line
          .replaceAll(RegExp(r'^[-*•\d.]+\s*'), '')
          .replaceAll(RegExp(r'^\[[ xX]\]\s*'), '')
          .trim();
      if (clean.isEmpty) continue;

      final lower = clean.toLowerCase();

      if (detectedAppTitle == null) {
        if (lower.contains('챙겨줘') || lower.contains('errand')) {
          detectedAppTitle = '챙겨줘 (Errand Radar)';
        } else if (lower.contains('디톡스') || lower.contains('detox')) {
          detectedAppTitle = '디톡스 (Detox)';
        } else if (lower.contains('포모도로') || lower.contains('pomodoro')) {
          detectedAppTitle = '포모도로 타이머';
        } else if (lower.contains('클래스넷') || lower.contains('classnet')) {
          detectedAppTitle = '홍익대 클래스넷 어시스턴트';
        } else if (clean.startsWith('앱:') || clean.startsWith('프로젝트:')) {
          detectedAppTitle = clean.replaceFirst(RegExp(r'^(앱|프로젝트):\s*'), '');
        }
      }

      final isCompleted =
          line.contains('[x]') ||
          line.contains('[X]') ||
          lower.contains('완료') ||
          lower.contains('끝남') ||
          lower.contains('해결') ||
          lower.contains('구현 완료') ||
          lower.contains('done') ||
          lower.contains('fixed') ||
          lower.endsWith('함') ||
          lower.endsWith('했음');

      final isPending =
          line.contains('[ ]') ||
          lower.contains('해야') ||
          lower.contains('할것') ||
          lower.contains('예정') ||
          lower.contains('추가') ||
          lower.contains('개선') ||
          lower.contains('수정') ||
          lower.contains('버그') ||
          lower.contains('todo') ||
          lower.contains('미완료') ||
          lower.contains('필요');

      if (isCompleted && !isPending) {
        completedTasks.add(clean);
      } else if (isPending) {
        pendingTasks.add(clean);
      } else {
        generalNotes.add(clean);
      }
    }

    final buffer = StringBuffer();
    final title =
        detectedAppTitle ??
        (rawLines.first.length > 25
            ? '${rawLines.first.substring(0, 25)}…'
            : rawLines.first);
    buffer.writeln('📌 앱: $title');
    buffer.writeln();

    if (pendingTasks.isNotEmpty) {
      buffer.writeln('--- ⏳ 진행해야 할 작업 (To-Do) ---');
      for (final task in pendingTasks) {
        buffer.writeln('- [ ] $task');
      }
      buffer.writeln();
    }

    if (completedTasks.isNotEmpty) {
      buffer.writeln('--- ✅ 완료된 사항 (Completed) ---');
      for (final task in completedTasks) {
        buffer.writeln('- [x] $task');
      }
      buffer.writeln();
    }

    if (generalNotes.isNotEmpty) {
      buffer.writeln('--- 💡 핵심 메모 및 아이디어 ---');
      for (final note in generalNotes) {
        buffer.writeln('• $note');
      }
    }

    return buffer.toString().trimRight();
  }

  Future<void> _restoreFromGoogleDriveNow() async {
    if (_isDriveSyncing) return;
    setState(() => _isDriveSyncing = true);
    try {
      var account =
          _driveService.currentUser ?? await _driveService.signInSilently();
      account ??= await _driveService.signInInteractive();
      if (account == null) return;
      if (mounted) setState(() => _googleDriveEmail = account!.email);

      final raw = await _driveService.downloadLatestBackup(
        filename: 'for_ai_ideas_drive_latest.json',
      );
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final remoteTitle = data['title'] as String? ?? '';
      final remoteBody = data['body'] as String? ?? '';

      if (mounted) {
        setState(() {
          if (remoteTitle.isNotEmpty) _title.text = remoteTitle;
          if (remoteBody.isNotEmpty) _body.text = remoteBody;
          _driveSyncStatus = 'Google Drive에서 최신 아이디어를 불러왔습니다.';
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('다른 디바이스의 최신 노트를 가져왔습니다.')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Google Drive에서 가져오기 실패: $e')));
      }
    } finally {
      if (mounted) setState(() => _isDriveSyncing = false);
    }
  }

  @override
  void dispose() {
    _forAiFeedbackOutboxRevision.removeListener(_refreshPendingFeedbackCount);
    _draftLocalSaveTimer?.cancel();
    unawaited(_persistDraftSnapshot(_draftSnapshot(), _cloudUserId));
    _voiceNotesSyncTimer?.cancel();
    _title.dispose();
    _body.dispose();
    super.dispose();
  }

  Future<void> _refreshPendingFeedbackCount() async {
    final prefs = await SharedPreferences.getInstance();
    final accountId = _cloudUserId ?? prefs.getString(_forAiCloudUserIdKey);
    final rows = await _readForAiFeedbackOutbox(
      prefs,
      key: forAiAccountStorageKey(_forAiFeedbackOutboxKey, accountId),
    );
    if (mounted && _pendingFeedbackCount != rows.length) {
      setState(() => _pendingFeedbackCount = rows.length);
    }
  }

  Future<void> _openFeedbackOutbox() async {
    final prefs = await SharedPreferences.getInstance();
    final accountId = _cloudUserId ?? prefs.getString(_forAiCloudUserIdKey);
    final key = forAiAccountStorageKey(_forAiFeedbackOutboxKey, accountId);
    var rows = await _readForAiFeedbackOutbox(prefs, key: key);
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) {
          Future<void> reload() async {
            rows = await _readForAiFeedbackOutbox(prefs, key: key);
            if (context.mounted) setSheetState(() {});
            _feedbackOutboxChanged();
          }

          Future<void> deleteRow(Map<String, dynamic> row) async {
            if (_forAiFeedbackRetrying) return;
            final nextRows = rows.toList();
            nextRows.removeWhere(
              (item) => item['clientSubmissionId'] == row['clientSubmissionId'],
            );
            if (!await prefs.setString(key, jsonEncode(nextRows))) return;
            rows = nextRows;
            final paths = (row['attachmentPaths'] as List?) ?? const [];
            final support = await getApplicationSupportDirectory();
            final ownedPrefix = '${support.path}/for_ai_request_attachments/';
            for (final pathRow in paths.whereType<Map>()) {
              final path = pathRow['path'] as String?;
              if (path != null && path.startsWith(ownedPrefix)) {
                try {
                  await File(path).delete();
                } catch (_) {}
              }
            }
            await reload();
          }

          Future<void> sendNow() async {
            if (_forAiFeedbackRetrying || rows.isEmpty) return;
            for (final row in rows) {
              row.remove('notBefore');
            }
            if (!await prefs.setString(key, jsonEncode(rows))) return;
            await reload();
            unawaited(retryForAiFeedbackOutbox().then((_) => reload()));
          }

          return SafeArea(
            child: Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.68,
                child: Column(
                  children: <Widget>[
                    ListTile(
                      title: const Text('전송 대기함'),
                      subtitle: Text('${rows.length}개 · 이 기기에 저장된 요청'),
                      trailing: TextButton.icon(
                        onPressed: rows.isEmpty || _forAiFeedbackRetrying
                            ? null
                            : sendNow,
                        icon: const Icon(Icons.sync),
                        label: const Text('지금 전송'),
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: rows.isEmpty
                          ? const Center(child: Text('대기 중인 요청이 없어요.'))
                          : ListView.builder(
                              itemCount: rows.length,
                              itemBuilder: (context, index) {
                                final row = rows[index];
                                final message = row['message'] as String? ?? '';
                                final title =
                                    row['title'] as String? ??
                                    (message.split('\n').first.trim().isEmpty
                                        ? 'For AI 요청'
                                        : message.split('\n').first.trim());
                                final attachments =
                                    (row['attachmentPaths'] as List?)?.length ??
                                    0;
                                final notBefore = DateTime.tryParse(
                                  row['notBefore'] as String? ?? '',
                                )?.toLocal();
                                return ListTile(
                                  title: Text(
                                    title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    '${message.replaceAll('\n', ' ')}${attachments > 0 ? '\n사진 $attachments장' : ''}${notBefore == null ? '' : '\n전송 예약 ${notBefore.hour.toString().padLeft(2, '0')}:${notBefore.minute.toString().padLeft(2, '0')}'}',
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  isThreeLine:
                                      attachments > 0 || notBefore != null,
                                  trailing: IconButton(
                                    tooltip: '대기 항목 삭제',
                                    onPressed: _forAiFeedbackRetrying
                                        ? null
                                        : () => deleteRow(row),
                                    icon: const Icon(Icons.delete_outline),
                                  ),
                                );
                              },
                            ),
                    ),
                    const Padding(
                      padding: EdgeInsets.all(16),
                      child: Text('전송에 실패한 항목은 대기함에 남아 다시 시도할 수 있어요.'),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _restoreDraft({
    String? cloudUserId,
    int? sessionRevision,
  }) async {
    final draftEditRevision = _draftEditRevision;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(forAiAccountStorageKey(_draftKey, cloudUserId));
    if (!mounted || raw == null) return;
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final title = data['title'] as String? ?? _title.text;
      final body = data['body'] as String? ?? '';
      final savedImages =
          (data['images'] as List?)?.whereType<Map>() ?? const [];
      final images = <XFile>[];
      for (final raw in savedImages) {
        final image = Map<String, dynamic>.from(raw);
        final path = image['path'] as String?;
        if (path != null && await File(path).exists()) {
          images.add(XFile(path, mimeType: image['mimeType'] as String?));
        }
      }
      if (!mounted ||
          _draftEditRevision != draftEditRevision ||
          (sessionRevision != null &&
              !canApplyForAiCloudSessionResponse(
                requestRevision: sessionRevision,
                activeRevision: _cloudSessionRevision,
              ))) {
        return;
      }
      _title.text = title;
      _body.text = body;
      _images
        ..clear()
        ..addAll(images);
      setState(() {});
    } catch (_) {
      // A damaged draft should never block the note screen.
    }
  }

  Future<void> _restoreCloudSession() async {
    final sessionRevision = _cloudSessionRevision;
    final prefs = await SharedPreferences.getInstance();
    if (!mounted ||
        !canApplyForAiCloudSessionResponse(
          requestRevision: sessionRevision,
          activeRevision: _cloudSessionRevision,
        )) {
      return;
    }
    final savedUserId = prefs.getString(_forAiCloudUserIdKey);
    _cloudUserId = savedUserId;
    _draftClearMarkerActive =
        prefs.getBool(
          forAiAccountStorageKey(_forAiDraftClearedAfterSubmitKey, savedUserId),
        ) ==
        true;
    await _restoreDraft(
      cloudUserId: savedUserId,
      sessionRevision: sessionRevision,
    );
    final initialTitle = _title.text;
    final initialBody = _body.text;
    final initialDraftEditRevision = _draftEditRevision;
    final token =
        await readForAiCloudToken(prefs) ?? await restoreForAiMacSession(prefs);
    if (token == null ||
        token.isEmpty ||
        !canApplyForAiCloudSessionResponse(
          requestRevision: sessionRevision,
          activeRevision: _cloudSessionRevision,
        )) {
      return;
    }
    try {
      final response = await http
          .get(
            Uri.parse('$_forAiCloudApi/api/auth/me'),
            headers: <String, String>{
              'Authorization': 'Bearer $token',
              'X-Cloud-App': 'for-ai',
            },
          )
          .timeout(const Duration(seconds: 5));
      if (!canApplyForAiCloudSessionResponse(
        requestRevision: sessionRevision,
        activeRevision: _cloudSessionRevision,
      )) {
        return;
      }
      if (response.statusCode == 401) {
        final activeToken = await readForAiCloudToken(prefs);
        if (!mounted ||
            !canClearForAiExpiredSession(
              requestRevision: sessionRevision,
              activeRevision: _cloudSessionRevision,
              requestToken: token,
              activeToken: activeToken,
            )) {
          return;
        }
        await clearForAiCloudToken(prefs);
        if (!mounted ||
            !canApplyForAiCloudSessionResponse(
              requestRevision: sessionRevision,
              activeRevision: _cloudSessionRevision,
            ) ||
            prefs.getString(_forAiCloudTokenKey) != null ||
            prefs.getString(_forAiCloudUserIdKey) != savedUserId) {
          return;
        }
        await prefs.remove(_forAiCloudUserIdKey);
        await _restoreDraft(sessionRevision: sessionRevision);
        return;
      }
      if (response.statusCode != 200) {
        // An offline check does not invalidate the last authenticated account.
        _cloudUserId = prefs.getString(_forAiCloudUserIdKey);
        await _restoreDraft(
          cloudUserId: _cloudUserId,
          sessionRevision: sessionRevision,
        );
        return;
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final user = data['user'] is Map
          ? Map<String, dynamic>.from(data['user'] as Map)
          : data;
      final cloudUserId = user['cloudUserId']?.toString();
      if (cloudUserId == null || cloudUserId.isEmpty) {
        await _restoreDraft(sessionRevision: sessionRevision);
        return;
      }
      await prefs.setString(_forAiCloudUserIdKey, cloudUserId);
      if (Platform.isMacOS) {
        final macTarget = await ensureForAiMacTargetDevice(prefs, cloudUserId);
        if (!canApplyForAiCloudSessionResponse(
          requestRevision: sessionRevision,
          activeRevision: _cloudSessionRevision,
        )) {
          return;
        }
        await syncForAiMacConnector(
          deviceId: macTarget['id']!,
          cloudToken: token,
          cloudUserId: cloudUserId,
          username: user['username'] as String?,
        );
      }
      if (!mounted ||
          !canApplyForAiCloudSessionResponse(
            requestRevision: sessionRevision,
            activeRevision: _cloudSessionRevision,
          )) {
        return;
      }
      setState(() {
        _cloudUserId = cloudUserId;
        _cloudUsername = user['username'] as String?;
      });
      final unchanged =
          _draftEditRevision == initialDraftEditRevision &&
          _title.text == initialTitle &&
          _body.text == initialBody;
      if (unchanged) {
        await _restoreDraft(
          cloudUserId: cloudUserId,
          sessionRevision: sessionRevision,
        );
      }
      await _refreshPendingFeedbackCount();
      unawaited(_scheduleStoredFeedbackRetry());
      unawaited(retryForAiFeedbackOutbox());
      unawaited(_syncRouterPriorityForAccount(cloudUserId));
      if (unchanged) unawaited(_syncCloudDraft());
    } catch (_) {
      if (!canApplyForAiCloudSessionResponse(
        requestRevision: sessionRevision,
        activeRevision: _cloudSessionRevision,
      )) {
        return;
      }
      // Network failures do not mean the saved session token is invalid.
      _cloudUserId = prefs.getString(_forAiCloudUserIdKey);
      if (_cloudUserId != null && Platform.isMacOS) {
        final macTarget = await ensureForAiMacTargetDevice(prefs, _cloudUserId);
        if (!canApplyForAiCloudSessionResponse(
          requestRevision: sessionRevision,
          activeRevision: _cloudSessionRevision,
        )) {
          return;
        }
        await syncForAiMacConnector(
          deviceId: macTarget['id']!,
          cloudToken: token,
          cloudUserId: _cloudUserId,
        );
      }
      await _restoreDraft(
        cloudUserId: _cloudUserId,
        sessionRevision: sessionRevision,
      );
      if (!canApplyForAiCloudSessionResponse(
        requestRevision: sessionRevision,
        activeRevision: _cloudSessionRevision,
      )) {
        return;
      }
    }
  }

  Future<void> _openCloudLogin() async {
    final result = await showDialog<Map<String, String>>(
      context: context,
      builder: (_) => const _ForAiCloudLoginDialog(),
    );
    if (result == null ||
        result['username']!.isEmpty ||
        result['password']!.isEmpty) {
      return;
    }
    final sessionRevision = ++_cloudSessionRevision;
    try {
      final response = await http.post(
        Uri.parse('$_forAiCloudApi/api/auth/login'),
        headers: <String, String>{
          'Content-Type': 'application/json',
          'X-Cloud-App': 'for-ai',
        },
        body: jsonEncode(result),
      );
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      if (response.statusCode != 200) {
        throw Exception(data['error'] ?? '로그인에 실패했어요.');
      }
      final user = Map<String, dynamic>.from(data['user'] as Map);
      final cloudUserId = user['cloudUserId']?.toString();
      if (cloudUserId == null || cloudUserId.isEmpty) {
        throw Exception('Blue Cloud 응답에 계정 ID가 없어 로그인 상태를 저장하지 못했어요.');
      }
      final prefs = await SharedPreferences.getInstance();
      if (!mounted ||
          !canApplyForAiCloudSessionResponse(
            requestRevision: sessionRevision,
            activeRevision: _cloudSessionRevision,
          )) {
        return;
      }
      await _writeDraftForUser(prefs, _cloudUserId);
      if (!canApplyForAiCloudSessionResponse(
        requestRevision: sessionRevision,
        activeRevision: _cloudSessionRevision,
      )) {
        return;
      }
      await prefs.setString(_forAiCloudTokenKey, data['token'] as String);
      if (!canApplyForAiCloudSessionResponse(
        requestRevision: sessionRevision,
        activeRevision: _cloudSessionRevision,
      )) {
        return;
      }
      await prefs.setString(_forAiCloudUserIdKey, cloudUserId);
      if (Platform.isMacOS) {
        final macTarget = await ensureForAiMacTargetDevice(prefs, cloudUserId);
        if (!canApplyForAiCloudSessionResponse(
          requestRevision: sessionRevision,
          activeRevision: _cloudSessionRevision,
        )) {
          return;
        }
        if (!canApplyForAiCloudSessionResponse(
          requestRevision: sessionRevision,
          activeRevision: _cloudSessionRevision,
        )) {
          return;
        }
        await syncForAiMacConnector(
          deviceId: macTarget['id']!,
          cloudToken: data['token'] as String?,
          cloudUserId: cloudUserId,
          username: user['username'] as String?,
        );
      }
      if (!mounted ||
          !canApplyForAiCloudSessionResponse(
            requestRevision: sessionRevision,
            activeRevision: _cloudSessionRevision,
          )) {
        return;
      }
      setState(() {
        _cloudUserId = cloudUserId;
        _cloudUsername = user['username'] as String?;
        _title.text = '새 For AI 작업 요청';
        _body.clear();
        _images.clear();
      });
      await _restoreDraft(
        cloudUserId: cloudUserId,
        sessionRevision: sessionRevision,
      );
      unawaited(retryForAiFeedbackOutbox());
      unawaited(_syncRouterPriorityForAccount(cloudUserId));
      unawaited(_syncCloudDraft());
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            Platform.isMacOS
                ? 'Blue Cloud에 연결됐어요. (내 Mac 자동 동기화 완료)'
                : 'Blue Cloud에 연결됐어요.',
          ),
        ),
      );
    } catch (error) {
      if (!mounted ||
          !canApplyForAiCloudSessionResponse(
            requestRevision: sessionRevision,
            activeRevision: _cloudSessionRevision,
          )) {
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('$error')));
    }
  }

  Future<void> _openFeedback({bool diagnostics = false}) async {
    if (_cloudUserId == null || _cloudUserId!.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Blue Cloud 로그인 후 피드백을 보낼 수 있어요.')),
      );
      return;
    }
    if (diagnostics) await BugReport.restore();
    final diagnosticReport = diagnostics
        ? BugReport.redact(
            BugReport.latest.value ??
                await MemoSafetyNet.readLogTail(maxChars: 14000),
          )
        : '';
    final pendingBugReportId = diagnostics ? BugReport.pendingId : null;
    if (!mounted) return;
    final message = await showDialog<String>(
      context: context,
      builder: (dialogContext) => _ForAiFeedbackDialog(
        diagnostics: diagnostics,
        diagnosticReport: diagnosticReport,
      ),
    );
    if (message == null) return;
    final text = [
      message.trim(),
      if (diagnostics) diagnosticReport,
    ].where((s) => s.isNotEmpty).join('\n\n');
    if (text.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final outboxKey = forAiAccountStorageKey(
        _forAiFeedbackOutboxKey,
        _cloudUserId,
      );
      final rows = await _readForAiFeedbackOutbox(prefs, key: outboxKey);
      if (rows.length >= 20) throw Exception('전송 대기 중인 피드백이 가득 찼어요.');
      final deviceId =
          prefs.getString(
            forAiAccountStorageKey(_forAiFeedbackDeviceKey, _cloudUserId),
          ) ??
          const Uuid().v4();
      await prefs.setString(
        forAiAccountStorageKey(_forAiFeedbackDeviceKey, _cloudUserId),
        deviceId,
      );
      final submissionId = const Uuid().v4();
      rows.add(<String, Object>{
        'appId': 'for_ai',
        'appName': 'For AI',
        'platform': Platform.operatingSystem,
        'kind': diagnostics ? 'bug' : 'feature_request',
        'message': text.length <= 20000
            ? text
            : '${text.substring(0, 19970)}\n[긴 로그 일부 생략]',
        'deviceId': deviceId,
        'clientSubmissionId': submissionId,
        'pendingBugReportId': ?pendingBugReportId,
        'requiresAuth': true,
      });
      if (!await prefs.setString(outboxKey, jsonEncode(rows))) {
        throw Exception('로컬 저장에 실패해 전송하지 않았어요.');
      }
      _feedbackOutboxChanged();
      await _refreshPendingFeedbackCount();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('피드백을 이 기기에 저장했어요. 전송 대기함에서 확인·삭제할 수 있어요.'),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  Future<void> _pickImages() async {
    final picked = await _picker.pickMultiImage(
      imageQuality: 75,
      maxWidth: 1600,
      maxHeight: 1600,
    );
    if (!mounted || picked.isEmpty) return;
    final room = 5 - _images.length;
    if (room <= 0) return;
    final directory = await getApplicationSupportDirectory();
    final attachmentDirectory = Directory(
      '${directory.path}/for_ai_request_attachments',
    );
    await attachmentDirectory.create(recursive: true);
    final saved = <XFile>[];
    for (final image in picked.take(room)) {
      final originalExtension = image.path.split('.').last.toLowerCase();
      final extension = RegExp(r'^[a-z0-9]{1,5}$').hasMatch(originalExtension)
          ? originalExtension
          : 'jpg';
      final path =
          '${attachmentDirectory.path}/${const Uuid().v4()}.$extension';
      await image.saveTo(path);
      saved.add(
        XFile(
          path,
          mimeType: image.mimeType ?? _mimeTypeForExtension(extension),
        ),
      );
    }
    if (!mounted) return;
    setState(() => _images.addAll(saved));
    await _onDraftEdited();
    await _writeDraft();
  }

  void _convertPlainLinesToChecklist() {
    final raw = _body.text;
    if (raw.trim().isEmpty) return;

    final checkboxRe = RegExp(r'^\s*[-*+]\s+\[[ xX]\]\s+');
    final headingRe = RegExp(r'^\s*#{1,6}\s+');
    final hrRe = RegExp(r'^\s*(?:-{3,}|\*{3,}|_{3,}|─{5,})\s*$');
    final bulletRe = RegExp(r'^(\s*)(?:[-*+]|\d+[.)])\s+(.+)$');
    final autoFooterStartRe = RegExp(
      r'^(?:[-*]\s*\[[ xX]\]\s*)?───\s*🤖\s*Auto FOR AI',
    );
    final autoStatusLineRe = RegExp(
      r'^(?:[-*]\s*\[[ xX]\]\s*)?(?:\[Auto FOR AI 상태\]|상태\s*:)',
    );

    final lines = raw.split('\n');
    final out = <String>[];
    var converted = 0;
    var inCodeBlock = false;
    var inAutoFooter = false;

    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.startsWith('```') || trimmed.startsWith('~~~')) {
        inCodeBlock = !inCodeBlock;
        out.add(line);
        continue;
      }
      if (!inCodeBlock) {
        if (autoFooterStartRe.hasMatch(trimmed)) {
          inAutoFooter = true;
          out.add(line);
          continue;
        }
        if (inAutoFooter) {
          if (trimmed.startsWith('─')) {
            inAutoFooter = false;
          }
          out.add(line);
          continue;
        }
      }
      if (inCodeBlock ||
          trimmed.isEmpty ||
          checkboxRe.hasMatch(line) ||
          headingRe.hasMatch(line) ||
          hrRe.hasMatch(line) ||
          autoStatusLineRe.hasMatch(trimmed) ||
          trimmed.startsWith('<!--') ||
          trimmed.startsWith('>')) {
        out.add(line);
        continue;
      }
      final bulletMatch = bulletRe.firstMatch(line);
      if (bulletMatch != null) {
        final indent = bulletMatch.group(1) ?? '';
        final text = bulletMatch.group(2)!.trim();
        out.add('$indent- [ ] $text');
      } else {
        final indentLen = line.length - line.trimLeft().length;
        final indent = line.substring(0, indentLen);
        out.add('$indent- [ ] $trimmed');
      }
      converted++;
    }

    if (converted == 0) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('변환할 평상어 항목이 없어요.')),
        );
      }
      return;
    }

    final trailingNl = raw.endsWith('\n') ? '\n' : '';
    final updated = '${out.join('\n')}$trailingNl';
    _body.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: updated.length),
    );
    unawaited(_onDraftEdited());
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('평상어 $converted줄을 체크리스트로 변환했어요.')),
      );
    }
  }

  Future<void> _saveDraft() async {
    setState(() => _saving = true);
    await _writeDraft();
    if (_cloudUserId != null) await _syncCloudDraft();
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('For AI 요청 초안을 저장했어요.')));
  }

  Future<void> _writeDraft() async {
    _draftLocalSaveTimer?.cancel();
    await _persistDraftSnapshot(_draftSnapshot(), _cloudUserId);
  }

  Map<String, Object> _draftSnapshot() => <String, Object>{
    'title': _title.text,
    'body': _body.text,
    'images': _images
        .map(
          (image) => <String, String>{
            'path': image.path,
            'mimeType': image.mimeType ?? 'image/jpeg',
          },
        )
        .toList(),
  };

  Future<void> _persistDraftSnapshot(
    Map<String, Object> snapshot,
    String? cloudUserId,
  ) {
    _draftLocalSaveTail = _draftLocalSaveTail
        .then((_) async {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(
            forAiAccountStorageKey(_draftKey, cloudUserId),
            jsonEncode(snapshot),
          );
        })
        .catchError((Object _) {});
    return _draftLocalSaveTail;
  }

  Future<void> _writeDraftForUser(
    SharedPreferences prefs,
    String? cloudUserId,
  ) async {
    await prefs.setString(
      forAiAccountStorageKey(_draftKey, cloudUserId),
      jsonEncode(<String, Object>{
        'title': _title.text,
        'body': _body.text,
        'images': _images
            .map(
              (image) => <String, String>{
                'path': image.path,
                'mimeType': image.mimeType ?? 'image/jpeg',
              },
            )
            .toList(),
      }),
    );
  }

  Map<String, dynamic>? _decodeDraft(String? raw) {
    if (raw == null) return null;
    try {
      return Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
  }

  bool _isEmptyDraft(Map<String, dynamic>? draft) {
    if (draft == null) return true;
    final title = (draft['title'] as String? ?? '').trim();
    final body = (draft['body'] as String? ?? '').trim();
    final images = (draft['images'] as List?) ?? const [];
    return (title.isEmpty || title == '새 For AI 작업 요청') &&
        body.isEmpty &&
        images.isEmpty;
  }

  void _scheduleVoiceNotesSync() {
    _voiceNotesSyncTimer?.cancel();
    _voiceNotesSyncTimer = Timer(const Duration(seconds: 2), () async {
      // Voice notes stay on this device. Only text the user deliberately
      // places in the request body can be sent by the explicit draft action.
      await _writeDraft();
    });
  }

  void _useVoiceNote(Map<String, dynamic> note) {
    final transcript = (note['text'] as String? ?? '').trim();
    if (transcript.isEmpty) return;
    final recordedAt = DateTime.tryParse(
      note['createdAt'] as String? ?? '',
    )?.toLocal();
    final stamp = recordedAt == null
        ? ''
        : '${recordedAt.year}-${recordedAt.month.toString().padLeft(2, '0')}-${recordedAt.day.toString().padLeft(2, '0')} ${recordedAt.hour.toString().padLeft(2, '0')}:${recordedAt.minute.toString().padLeft(2, '0')}';
    final prefix = stamp.isEmpty ? '[음성 아이디어]' : '[음성 아이디어 · $stamp]';
    final current = _body.text.trimRight();
    _body.text = current.isEmpty
        ? '$prefix\n$transcript'
        : '$current\n\n$prefix\n$transcript';
    _body.selection = TextSelection.collapsed(offset: _body.text.length);
    unawaited(_writeDraft());
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('음성 노트를 작업 요청 초안에 넣었어요. 문장을 확인한 뒤 전송하세요.')),
    );
  }

  Future<bool> _draftMatchesCloud(
    Map<String, dynamic> local,
    Map<String, dynamic> remote,
  ) async {
    if ((local['title'] as String? ?? '') !=
            (remote['title'] as String? ?? '') ||
        (local['body'] as String? ?? '') != (remote['body'] as String? ?? '')) {
      return false;
    }
    final localImages = (local['images'] as List?) ?? const [];
    final remoteImages = (remote['images'] as List?) ?? const [];
    if (localImages.length != remoteImages.length) return false;
    for (var i = 0; i < localImages.length; i++) {
      if (localImages[i] is! Map || remoteImages[i] is! Map) return false;
      final localImage = Map<String, dynamic>.from(localImages[i] as Map);
      final remoteImage = Map<String, dynamic>.from(remoteImages[i] as Map);
      final path = localImage['path'] as String?;
      final dataUri = remoteImage['dataUri'] as String?;
      if (path == null || dataUri == null || !await File(path).exists()) {
        return false;
      }
      final localDataUri =
          'data:${localImage['mimeType'] ?? 'image/jpeg'};base64,${base64Encode(await File(path).readAsBytes())}';
      if (localDataUri != dataUri) return false;
    }
    return true;
  }

  Future<Map<String, dynamic>?> _cloudPayloadFor(
    SharedPreferences prefs,
    int revision,
    String cloudUserId,
  ) async {
    final images = <Map<String, String>>[];
    var encodedLength = 0;
    for (final image in _images) {
      final bytes = await File(image.path).readAsBytes();
      final encoded = base64Encode(bytes);
      encodedLength += encoded.length;
      if (encodedLength > 3500000) return null;
      final mimeType = image.mimeType ?? 'image/jpeg';
      images.add(<String, String>{
        'mimeType': mimeType,
        'dataUri': 'data:$mimeType;base64,$encoded',
      });
    }
    final deviceId =
        prefs.getString(
          forAiAccountStorageKey(_forAiDraftDeviceKey, cloudUserId),
        ) ??
        const Uuid().v4();
    await prefs.setString(
      forAiAccountStorageKey(_forAiDraftDeviceKey, cloudUserId),
      deviceId,
    );
    return <String, dynamic>{
      '_rev': revision,
      'title': _title.text,
      'body': _body.text,
      'images': images,
      'deviceId': deviceId,
      'updatedAt': DateTime.now().toUtc().toIso8601String(),
    };
  }

  Future<void> _syncRouterPriorityForAccount(String? accountId) async {
    final normalized = accountId?.trim() ?? '';
    if (normalized.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_forAiCloudUserIdKey)?.trim() != normalized) {
        return;
      }
      await _syncService.readRouterPriority();
    } catch (_) {
      // Offline or unauthenticated priority sync must not block draft/session flow.
    }
  }

  Future<void> _syncCloudDraft() async {
    if (_syncingDraft) return;
    final draftEditRevisionAtSyncStart = _draftEditRevision;
    final titleAtSyncStart = _title.text;
    final bodyAtSyncStart = _body.text;
    final imagePathsAtSyncStart = _images.map((image) => image.path).toList();
    final userId = _cloudUserId;
    if (userId == null || userId.isEmpty) {
      if (mounted) {
        setState(() => _draftSyncStatus = 'Blue Cloud 로그인 후 동기화할 수 있어요.');
      }
      return;
    }
    unawaited(_syncRouterPriorityForAccount(userId));
    if (mounted) setState(() => _syncingDraft = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      final token = await readForAiCloudToken(prefs);
      if (token == null || token.isEmpty) {
        throw const HttpException('로그인 상태를 확인할 수 없어요.');
      }
      if (!_isDraftAccountCurrent(prefs, userId)) return;
      final key = forAiAccountStorageKey(_draftKey, userId);
      await _writeDraftForUser(prefs, userId);
      if (!_isDraftAccountCurrent(prefs, userId)) return;
      final local = _decodeDraft(prefs.getString(key));
      final headers = <String, String>{
        'Authorization': 'Bearer $token',
        'X-Cloud-App': 'for-ai',
      };
      final response = await http
          .get(
            Uri.parse('$_forAiCloudApi/api/cloud-state/for_ai_draft_v1'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 20));
      if (!_isDraftAccountCurrent(prefs, userId)) return;
      if (response.statusCode == 503) {
        if (mounted) {
          setState(
            () => _draftSyncStatus = 'Blue Cloud 영속 저장소가 준비될 때까지 기기 초안만 유지돼요.',
          );
        }
        return;
      }
      if (response.statusCode != 200) {
        throw const HttpException('서버 초안을 읽지 못했어요.');
      }
      final result = jsonDecode(response.body) as Map<String, dynamic>;
      final remote = result['state'] is Map
          ? Map<String, dynamic>.from(result['state'] as Map)
          : null;
      if (remote != null) {
        _cloudDraftRevision = (remote['_rev'] as num?)?.toInt() ?? 0;
      }
      final changedWhileSyncing =
          _draftEditRevision != draftEditRevisionAtSyncStart ||
          _title.text != titleAtSyncStart ||
          _body.text != bodyAtSyncStart ||
          _images.length != imagePathsAtSyncStart.length ||
          _images.asMap().entries.any(
            (entry) => entry.value.path != imagePathsAtSyncStart[entry.key],
          );
      if (changedWhileSyncing) {
        await _writeDraftForUser(prefs, userId);
        if (!_isDraftAccountCurrent(prefs, userId)) return;
        if (remote == null) {
          final currentLocal = _decodeDraft(prefs.getString(key));
          if (_isEmptyDraft(currentLocal)) {
            if (mounted) {
              setState(() => _draftSyncStatus = '동기화할 초안이 없어요.');
            }
            return;
          }
          await _putLocalDraft(prefs, token, 0, userId);
          return;
        }
        if (mounted) {
          setState(() {
            _cloudDraftConflict = remote;
            _draftSyncStatus = '동기화 중 기기 초안이 바뀌어 보존했어요. 서버 초안과 비교해 선택해 주세요.';
          });
        }
        return;
      }
      if (remote == null) {
        if (_isEmptyDraft(local)) {
          await prefs.remove(
            forAiAccountStorageKey(_forAiDraftClearedAfterSubmitKey, userId),
          );
          _draftClearMarkerActive = false;
          if (mounted) setState(() => _draftSyncStatus = '동기화할 초안이 없어요.');
          return;
        }
        await _putLocalDraft(prefs, token, 0, userId);
        return;
      }
      final wasClearedAfterSubmit =
          prefs.getBool(
            forAiAccountStorageKey(_forAiDraftClearedAfterSubmitKey, userId),
          ) ==
          true;
      if (wasClearedAfterSubmit) {
        _title.text = '새 For AI 작업 요청';
        _body.clear();
        _images.clear();
        await _putLocalDraft(prefs, token, _cloudDraftRevision, userId);
        return;
      }
      if (_isEmptyDraft(local)) {
        await _restoreCloudDraft(prefs, remote, userId);
        return;
      }
      final matches = await _draftMatchesCloud(local!, remote);
      if (!_isDraftAccountCurrent(prefs, userId)) return;
      if (matches) {
        if (mounted) {
          setState(() {
            _cloudDraftConflict = null;
            _draftSyncStatus = '이 기기와 Blue Cloud 초안이 같아요.';
          });
        }
        return;
      }
      if (mounted) {
        setState(() {
          _cloudDraftConflict = remote;
          _draftSyncStatus = '이 기기와 서버에 서로 다른 초안이 있어요. 하나를 선택해 주세요.';
        });
      }
    } catch (_) {
      if (mounted && _cloudUserId == userId) {
        setState(() => _draftSyncStatus = '초안 동기화에 실패했어요. 기기 초안은 그대로 있어요.');
      }
    } finally {
      if (mounted) setState(() => _syncingDraft = false);
      if (mounted && _cloudUserId != null && _cloudUserId != userId) {
        unawaited(_syncCloudDraft());
      }
    }
  }

  Future<void> _putLocalDraft(
    SharedPreferences prefs,
    String token,
    int revision,
    String cloudUserId,
  ) async {
    final payload = await _cloudPayloadFor(prefs, revision, cloudUserId);
    if (!_isDraftAccountCurrent(prefs, cloudUserId)) return;
    if (payload == null) {
      if (mounted) {
        setState(
          () => _draftSyncStatus = '사진 합계가 동기화 한도보다 커요. 사진을 줄이면 다시 동기화할 수 있어요.',
        );
      }
      return;
    }
    final response = await http
        .put(
          Uri.parse('$_forAiCloudApi/api/cloud-state/for_ai_draft_v1'),
          headers: <String, String>{
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
            'X-Cloud-App': 'for-ai',
          },
          body: jsonEncode(payload),
        )
        .timeout(const Duration(seconds: 20));
    if (response.statusCode == 200) {
      if (!_isDraftAccountCurrent(prefs, cloudUserId)) return;
      final result = jsonDecode(response.body) as Map<String, dynamic>;
      _cloudDraftRevision = (result['rev'] as num?)?.toInt() ?? revision + 1;
      await prefs.remove(
        forAiAccountStorageKey(_forAiDraftClearedAfterSubmitKey, cloudUserId),
      );
      _draftClearMarkerActive = false;
      if (mounted) {
        setState(() {
          _cloudDraftConflict = null;
          _draftSyncStatus = '초안을 Blue Cloud에 저장했어요.';
        });
      }
      return;
    }
    if (response.statusCode == 409) {
      if (!_isDraftAccountCurrent(prefs, cloudUserId)) return;
      final result = jsonDecode(response.body) as Map<String, dynamic>;
      final remote = result['state'];
      if (mounted && remote is Map) {
        setState(() {
          _cloudDraftConflict = Map<String, dynamic>.from(remote);
          _cloudDraftRevision = (remote['_rev'] as num?)?.toInt() ?? revision;
          _draftSyncStatus = '다른 기기에서 먼저 저장했어요. 초안을 비교해 선택해 주세요.';
        });
      }
      return;
    }
    if (_isDraftAccountCurrent(prefs, cloudUserId)) {
      setState(() => _draftSyncStatus = 'Blue Cloud 저장이 거절됐어요. 기기 초안은 유지돼요.');
    }
  }

  bool _isDraftAccountCurrent(SharedPreferences prefs, String userId) =>
      mounted &&
      canApplyForAiDraftResponse(
        requestAccountId: userId,
        activeAccountId: _cloudUserId,
        storedAccountId: prefs.getString(_forAiCloudUserIdKey),
      );

  Future<void> _restoreCloudDraft(
    SharedPreferences prefs,
    Map<String, dynamic> remote,
    String cloudUserId,
  ) async {
    final restoredRows = await restoreForAiCloudDraftImages(
      remote['images'],
      () async {
        final directory = await getApplicationSupportDirectory();
        return Directory('${directory.path}/for_ai_request_attachments');
      },
    );
    final restored = restoredRows
        .map((image) => XFile(image.path, mimeType: image.mimeType))
        .toList();
    // A cloud draft restore never imports or replaces the device-local
    // voice-note collection. It may contain notes from a previous app version;
    // leave the user's local copy untouched.
    if (!_isDraftAccountCurrent(prefs, cloudUserId)) {
      for (final image in restoredRows) {
        final file = File(image.path);
        if (await file.exists()) await file.delete();
      }
      return;
    }
    setState(() {
      _title.text = remote['title'] as String? ?? '새 For AI 작업 요청';
      _body.text = remote['body'] as String? ?? '';
      _images
        ..clear()
        ..addAll(restored);
      _cloudDraftRevision = (remote['_rev'] as num?)?.toInt() ?? 0;
      _cloudDraftConflict = null;
      _draftSyncStatus = 'Blue Cloud 초안을 이 기기로 복원했어요.';
      _voiceNotesRevision++;
    });
    await _writeDraftForUser(prefs, cloudUserId);
  }

  Future<void> _useCloudDraft() async {
    final remote = _cloudDraftConflict;
    final cloudUserId = _cloudUserId;
    if (remote == null || cloudUserId == null) return;
    final prefs = await SharedPreferences.getInstance();
    await _restoreCloudDraft(prefs, remote, cloudUserId);
  }

  Future<void> _keepThisDeviceDraft() async {
    final cloudUserId = _cloudUserId;
    if (cloudUserId == null) return;
    final prefs = await SharedPreferences.getInstance();
    if (!_isDraftAccountCurrent(prefs, cloudUserId)) return;
    await _writeDraftForUser(prefs, cloudUserId);
    final token = await readForAiCloudToken(prefs);
    if (token != null && _isDraftAccountCurrent(prefs, cloudUserId)) {
      await _putLocalDraft(prefs, token, _cloudDraftRevision, cloudUserId);
    }
  }

  Future<void> _submitRequest() async {
    EventLog.instance.log('submit-request', where: 'for_ai_request');
    if (_isSubmittingFeedback) return;
    final title = _title.text.trim();
    final body = _body.text.trim();
    if (title.isEmpty && body.isEmpty && _images.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final token = await readForAiCloudToken(prefs);
    final accountId = _cloudUserId;
    if (token == null || token.isEmpty || accountId == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Blue Cloud에 로그인한 뒤 작업 요청을 보낼 수 있어요.')),
        );
      }
      return;
    }
    final target = await _chooseTargetDevice(prefs, accountId);
    if (target == null) return;
    if (!mounted) return;
    setState(() => _isSubmittingFeedback = true);
    try {
      final outboxKey = forAiAccountStorageKey(
        _forAiFeedbackOutboxKey,
        accountId,
      );
      final rows = await _readForAiFeedbackOutbox(prefs, key: outboxKey);
      if (rows.length >= 20) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('전송 대기 중인 요청이 가득 찼어요. 연결 후 다시 시도해주세요.'),
            ),
          );
        }
        return;
      }
      final cachedRouterPriority =
          await BlueCloudSyncService.readCachedRouterPriority(
            accountId: accountId,
            prefs: prefs,
          );
      final taskRouting = await ForAiModelSettingsService.nextTaskRoutingForRun(
        accountId: accountId,
        accountPriorityOrder: cachedRouterPriority?.accountIds,
        routerPriorityRevision: cachedRouterPriority?.revision,
        prefs: prefs,
      );
      final deviceId =
          prefs.getString(
            forAiAccountStorageKey(_forAiFeedbackDeviceKey, _cloudUserId),
          ) ??
          const Uuid().v4();
      await prefs.setString(
        forAiAccountStorageKey(_forAiFeedbackDeviceKey, _cloudUserId),
        deviceId,
      );
      final submissionId = const Uuid().v4();
      final projectTag = switch (_selectedApp) {
        ForAiTargetApp.autoIdea => '[project:idea]',
        ForAiTargetApp.errandRadar => '[project:errand_radar]',
        ForAiTargetApp.detox => '[project:detox]',
        ForAiTargetApp.forAi => '[project:for_ai]',
      };
      final defaultTitle = switch (_selectedApp) {
        ForAiTargetApp.autoIdea => '새 앱 아이디어',
        ForAiTargetApp.errandRadar => '[챙겨줘] 작업 요청',
        ForAiTargetApp.detox => '[디톡스] 작업 요청',
        ForAiTargetApp.forAi => 'For AI 작업 요청',
      };
      // 애플노트 방식: 사용자가 제목을 지정하지 않았거나 기본 텍스트인 경우, 본문 첫 줄을 자동으로 제목으로 승격
      String submissionTitle;
      final isDefaultOrEmptyTitle =
          title.isEmpty || title == '새 For AI 작업 요청' || title == '새 앱 아이디어';

      if (isDefaultOrEmptyTitle && body.isNotEmpty) {
        final firstLine = body.split('\n').first.trim();
        if (firstLine.isNotEmpty) {
          submissionTitle = firstLine.length > 35
              ? '${firstLine.substring(0, 35)}…'
              : firstLine;
        } else {
          submissionTitle = defaultTitle;
        }
      } else if (title.isNotEmpty) {
        submissionTitle = title;
      } else {
        submissionTitle = defaultTitle;
      }
      final submissionRow = <String, dynamic>{
        'appId': 'for_ai',
        'appName': 'For AI',
        'title': submissionTitle,
        'platform': Platform.operatingSystem,
        'kind': 'feature_request',
        'message':
            '[device:${target['id']}] $projectTag\n${title.isEmpty && submissionTitle == defaultTitle ? body : '[$submissionTitle]\n\n$body'}',
        'deviceId': deviceId,
        'clientSubmissionId': submissionId,
        'requiresAuth': true,
        if (taskRouting.accountRouterModelSelection != null &&
            taskRouting.accountRouterModelSelection!.trim().isNotEmpty)
          'accountRouterModelSelection':
              taskRouting.accountRouterModelSelection,
        'taskRouting': taskRouting.toJson(),
        if (taskRouting.accountPriorityOrder.isNotEmpty)
          'accountPriorityOrder': taskRouting.accountPriorityOrder,
        'attachmentPaths': _images
            .map(
              (image) => <String, String>{
                'path': image.path,
                'mimeType': image.mimeType ?? 'image/jpeg',
              },
            )
            .toList(),
      };
      await applyFreshAccountChainToSubmission(
        submissionRow,
        accountId: accountId,
        prefs: prefs,
        syncService: _syncService,
      );
      rows.add(submissionRow);
      if (!await prefs.setString(outboxKey, jsonEncode(rows))) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('기기에 저장하지 못해 전송하지 않았어요.')),
          );
        }
        return;
      }
      _feedbackOutboxChanged();
      await prefs.setBool(
        forAiAccountStorageKey(_forAiDraftClearedAfterSubmitKey, accountId),
        true,
      );
      _draftClearMarkerActive = true;
      setState(() {
        _images.clear();
        _title.text = '새 For AI 작업 요청';
        _body.clear();
        _cloudDraftConflict = null;
        _pendingFeedbackCount = rows.length;
      });
      await _writeDraftForUser(prefs, accountId);
      if (token.isNotEmpty) {
        unawaited(_putLocalDraft(prefs, token, _cloudDraftRevision, accountId));
      }

      await retryForAiFeedbackOutbox(
        schedulePendingRetry: true,
        skipRefreshSubmissionIds: <String>{submissionId},
      );
      final pendingRows = await _readForAiFeedbackOutbox(prefs, key: outboxKey);
      final stillQueued = pendingRows.any(
        (row) => row['clientSubmissionId'] == submissionId,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            stillQueued
                ? '서버 응답을 기다리는 요청을 기기에 저장했어요. 백그라운드에서 다시 보냅니다.'
                : '요청을 전송했어요.',
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _isSubmittingFeedback = false);
    }
  }

  Future<void> _onDraftEdited() async {
    _draftEditRevision++;
    _draftLocalSaveTimer?.cancel();
    final snapshot = _draftSnapshot();
    final userId = _cloudUserId;
    _draftLocalSaveTimer = Timer(const Duration(milliseconds: 350), () {
      unawaited(_persistDraftSnapshot(snapshot, userId));
    });
    if (!_draftClearMarkerActive) return;
    _draftClearMarkerActive = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(
      forAiAccountStorageKey(
        _forAiDraftClearedAfterSubmitKey,
        _cloudUserId ?? prefs.getString(_forAiCloudUserIdKey),
      ),
    );
  }

  Future<Map<String, String>?> _chooseTargetDevice(
    SharedPreferences prefs,
    String accountId,
  ) async {
    if (Platform.isMacOS) {
      await ensureForAiMacTargetDevice(prefs, accountId);
    }
    while (true) {
      final devices = await readForAiTargetDevices(prefs, accountId);
      final saved = await readForAiSelectedTarget(prefs, accountId);
      if (!mounted) return null;
      final choice = await showDialog<String>(
        context: context,
        builder: (dialogContext) => SimpleDialog(
          title: const Text('요청을 보낼 기기'),
          children: [
            for (final device in devices)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(dialogContext, device['id']),
                child: ListTile(
                  leading: Icon(
                    device['id'] == saved
                        ? Icons.radio_button_checked
                        : Icons.laptop_mac,
                  ),
                  title: Text(device['name']!),
                  subtitle: Text(
                    device['id'] == saved
                        ? (Platform.isMacOS &&
                                  device['id'] == defaultMacDeviceId
                              ? '현재 Mac · 자동 연결됨'
                              : '마지막 선택')
                        : '실행 기기',
                  ),
                  trailing: IconButton(
                    tooltip: '이 기기 연결 안내',
                    icon: const Icon(Icons.info_outline),
                    onPressed: () async {
                      Navigator.pop(dialogContext);
                      await _showTargetSetupPrompt(device);
                    },
                  ),
                ),
              ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, '__add__'),
              child: const ListTile(
                leading: Icon(Icons.add),
                title: Text('기기 추가'),
              ),
            ),
          ],
        ),
      );
      if (choice == null) return null;
      if (choice != '__add__') {
        await saveForAiSelectedTarget(prefs, accountId, choice);
        return (await readForAiTargetDevices(
          prefs,
          accountId,
        )).firstWhere((d) => d['id'] == choice);
      }
      final name = await _newTargetName();
      if (name == null || name.trim().isEmpty) continue;
      final added = await addForAiTargetDevice(prefs, accountId, name);
      await saveForAiSelectedTarget(prefs, accountId, added['id']);
      if (mounted) await _showTargetSetupPrompt(added);
    }
  }

  Future<void> _showTargetSetupPrompt(Map<String, String> device) {
    final isMacLocal = Platform.isMacOS && device['id'] == defaultMacDeviceId;
    final message = isMacLocal
        ? '이 Mac은 블루클라우드 계정과 자동으로 연결되어 있습니다.\n별도의 터미널 명령을 입력할 필요가 없으며, 작업 요청은 Only Chat 큐로 직접 전달됩니다.'
        : forAiDeviceSetupPrompt(device);
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('${device['name']} 연결 안내'),
        content: SingleChildScrollView(child: SelectableText(message)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('닫기'),
          ),
          if (!isMacLocal)
            FilledButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: message));
                Navigator.pop(dialogContext);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('기기별 연결 안내를 복사했어요.')),
                );
              },
              icon: const Icon(Icons.copy),
              label: const Text('연결 안내 복사'),
            ),
        ],
      ),
    );
  }

  Future<String?> _newTargetName() => showDialog<String>(
    context: context,
    builder: (context) {
      final controller = TextEditingController();
      return AlertDialog(
        title: const Text('실행 기기 추가'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: '기기 이름'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('추가'),
          ),
        ],
      );
    },
  );

  Future<void> _removeImage(int index) async {
    final image = _images.removeAt(index);
    try {
      await File(image.path).delete();
    } catch (_) {}
    if (mounted) {
      setState(() {});
      await _onDraftEdited();
      await _writeDraft();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      backgroundColor: const Color(0xFFF5F3ED),
      appBar: AppBar(
        backgroundColor: const Color(0xFFF5F3ED),
        title: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.edit_note_rounded, color: Color(0xFFD49B28), size: 26),
            SizedBox(width: 6),
            Text('1 for AI', style: TextStyle(fontWeight: FontWeight.w800)),
          ],
        ),
        actions: <Widget>[
          IconButton(
            tooltip: 'Google Drive 동기화',
            onPressed: _isDriveSyncing ? null : () => _syncToGoogleDriveNow(),
            icon: Icon(
              _googleDriveEmail != null
                  ? Icons.cloud_done_rounded
                  : Icons.add_to_drive_rounded,
              color: _googleDriveEmail != null ? const Color(0xFF168A76) : null,
            ),
          ),
          IconButton(
            tooltip: '전송 대기함',
            onPressed: _openFeedbackOutbox,
            icon: Badge(
              isLabelVisible: _pendingFeedbackCount > 0,
              label: Text('$_pendingFeedbackCount'),
              child: const Icon(Icons.outbox_outlined),
            ),
          ),
          IconButton(
            onPressed: _saving ? null : _saveDraft,
            tooltip: '초안 저장',
            icon: const Icon(Icons.save_outlined),
          ),
          IconButton(
            key: const ValueKey('for-ai-open-model-settings'),
            tooltip: 'AI 모델 · 우선순위',
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      ForAiModelSettingsScreen(syncService: widget.syncService),
                ),
              );
            },
            icon: const Icon(Icons.tune_rounded),
          ),
          PopupMenuButton<String>(
            tooltip: '노트 메뉴',
            onSelected: (value) {
              EventLog.instance.log('menu:$value', where: 'for_ai_request');
              switch (value) {
                case 'connector':
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const ForAiConnectorScreen(),
                    ),
                  );
                case 'board':
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: widget.memoBoardBuilder!),
                  );
                case 'quick':
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const QuickNoteScreen(),
                    ),
                  );
                case 'drive-sync':
                  unawaited(_syncToGoogleDriveNow());
                case 'drive-pull':
                  unawaited(_restoreFromGoogleDriveNow());
                case 'chatgpt':
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const ForAiChatGptSettingsScreen(),
                    ),
                  );
                case 'models':
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ForAiModelSettingsScreen(
                        syncService: widget.syncService,
                      ),
                    ),
                  );
                case 'sync':
                  unawaited(_syncCloudDraft());
                case 'debug-report':
                  unawaited(_openFeedback(diagnostics: true));
                case 'feedback':
                  unawaited(_openFeedback());
                case 'feedback-history':
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const ForAiFeedbackHistoryScreen(),
                    ),
                  );
                case 'risesync-history':
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const ForAiRiseSyncHistoryScreen(),
                    ),
                  );
              }
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              const PopupMenuItem(
                value: 'drive-sync',
                child: Text('Google Drive 동기화'),
              ),
              const PopupMenuItem(
                value: 'drive-pull',
                child: Text('Google Drive에서 가져오기'),
              ),
              const PopupMenuItem(
                value: 'connector',
                child: Text('Mac · Codex 연결 안내'),
              ),
              const PopupMenuItem(value: 'quick', child: Text('빠른 메모')),
              const PopupMenuItem(
                value: 'models',
                child: Text('AI 모델 · 코딩 난이도'),
              ),
              if (widget.memoBoardBuilder != null)
                const PopupMenuItem(
                  value: 'board',
                  child: Text('아이폰 노트 에디터 보드'),
                ),
              const PopupMenuItem(
                value: 'chatgpt',
                child: Text('GPT 문장 다듬기 설정'),
              ),
              PopupMenuItem(
                value: 'sync',
                enabled: !_syncingDraft && _cloudUserId != null,
                child: const Text('초안 동기화'),
              ),
              PopupMenuItem(
                value: 'debug-report',
                child: const Text('디버그 오류 보내기'),
              ),
              PopupMenuItem(value: 'feedback', child: const Text('피드백 보내기')),
              const PopupMenuItem(
                value: 'feedback-history',
                child: Text('내 피드백 보기'),
              ),
              if (_cloudUsername?.toLowerCase() == 'delight0517')
                const PopupMenuItem(
                  value: 'risesync-history',
                  child: Text('RiseSync 수면 기록'),
                ),
            ],
          ),
        ],
      ),
      body: DropTarget(
        onDragEntered: (_) => setState(() => _isDragActive = true),
        onDragExited: (_) => setState(() => _isDragActive = false),
        onDragDone: (details) async {
          setState(() => _isDragActive = false);
          await _handleDroppedFiles(details.files);
        },
        child: Stack(
          children: [
            ListView(
              padding: const EdgeInsets.fromLTRB(18, 20, 18, 34),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.all(22),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xFF1E332E), Color(0xFF274841)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(24),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x15000000),
                        blurRadius: 10,
                        offset: Offset(0, 4),
                      ),
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(
                                0xFFE5A93C,
                              ).withValues(alpha: 0.22),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.auto_awesome,
                                  size: 13,
                                  color: Color(0xFFF3DCA8),
                                ),
                                SizedBox(width: 5),
                                Text(
                                  '1 FOR AI · 아이디어 노트',
                                  style: TextStyle(
                                    color: Color(0xFFF3DCA8),
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.8,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Spacer(),
                          const Text(
                            'Apple Notes Style',
                            style: TextStyle(
                              color: Color(0xFF90AAA2),
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        '잊기 전에,\n여기에 남겨요.',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 27,
                          height: 1.25,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 10),
                      const Text(
                        '제목을 정하지 않아도 괜찮아요. 본문 첫 줄이 제목이 되며, 추후 Mac For AI와 OnlyChat이 아이디어를 분석해 적합한 앱에 연결해 드립니다.',
                        style: TextStyle(
                          color: Color(0xFFD7E3DD),
                          fontSize: 13,
                          height: 1.5,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  spacing: 12,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    TextButton.icon(
                      onPressed: _openCloudLogin,
                      icon: Icon(
                        _cloudUsername == null
                            ? Icons.cloud_outlined
                            : Icons.cloud_done_outlined,
                      ),
                      label: Text(_cloudUsername ?? 'Blue Cloud'),
                    ),
                    TextButton.icon(
                      onPressed: _saving ? null : _saveDraft,
                      icon: const Icon(Icons.check_circle_outline),
                      label: Text(_saving ? '저장 중' : '저장'),
                    ),
                  ],
                ),
                Text(
                  _draftSyncStatus,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: const Color(0xFF596B64),
                  ),
                ),
                const SizedBox(height: 18),
                if (_cloudDraftConflict != null) ...<Widget>[
                  const SizedBox(height: 10),
                  Card(
                    color: const Color(0xFFFFF7E8),
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          const Text('기기 초안과 서버 초안이 달라요. 유지할 내용을 선택해 주세요.'),
                          const SizedBox(height: 8),
                          Wrap(
                            alignment: WrapAlignment.end,
                            spacing: 8,
                            children: <Widget>[
                              TextButton(
                                onPressed: _syncingDraft
                                    ? null
                                    : _useCloudDraft,
                                child: const Text('서버 초안 불러오기'),
                              ),
                              FilledButton.tonal(
                                onPressed: _syncingDraft
                                    ? null
                                    : _keepThisDeviceDraft,
                                child: const Text('이 기기 초안 저장'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 22),
                Card(
                  elevation: 0,
                  margin: EdgeInsets.zero,
                  color: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(22),
                    side: const BorderSide(color: Color(0xFFE2E9E6)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(18, 20, 18, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Row(
                          children: [
                            const Icon(
                              Icons.lightbulb_outline_rounded,
                              size: 15,
                              color: Color(0xFF168A76),
                            ),
                            const SizedBox(width: 5),
                            const Text(
                              '앱 아이디어 메모',
                              style: TextStyle(
                                color: Color(0xFF168A76),
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1.2,
                              ),
                            ),
                            const Spacer(),
                            if (Platform.isMacOS)
                              const Row(
                                children: [
                                  Icon(
                                    Icons.check_circle,
                                    size: 13,
                                    color: Color(0xFF168A76),
                                  ),
                                  SizedBox(width: 4),
                                  Text(
                                    '내 Mac 자동 동기화됨',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: Color(0xFF168A76),
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            ChoiceChip(
                              label: const Text('✨ 아이디어 (OnlyChat 자동 판별)'),
                              selected: _selectedApp == ForAiTargetApp.autoIdea,
                              onSelected: (selected) {
                                if (selected) {
                                  setState(() {
                                    _selectedApp = ForAiTargetApp.autoIdea;
                                    if (_title.text == '[챙겨줘] 새 작업 요청' ||
                                        _title.text == '[디톡스] 새 작업 요청') {
                                      _title.text = '새 For AI 작업 요청';
                                    }
                                  });
                                }
                              },
                            ),
                            ChoiceChip(
                              label: const Text('챙겨줘 (Errand Radar)'),
                              selected:
                                  _selectedApp == ForAiTargetApp.errandRadar,
                              onSelected: (selected) {
                                if (selected) {
                                  setState(() {
                                    _selectedApp = ForAiTargetApp.errandRadar;
                                    if (_title.text == '새 For AI 작업 요청' ||
                                        _title.text == '[디톡스] 새 작업 요청' ||
                                        _title.text.isEmpty) {
                                      _title.text = '[챙겨줘] 새 작업 요청';
                                    }
                                  });
                                }
                              },
                            ),
                            ChoiceChip(
                              label: const Text('For AI (메모)'),
                              selected: _selectedApp == ForAiTargetApp.forAi,
                              onSelected: (selected) {
                                if (selected) {
                                  setState(() {
                                    _selectedApp = ForAiTargetApp.forAi;
                                    if (_title.text == '[챙겨줘] 새 작업 요청' ||
                                        _title.text == '[디톡스] 새 작업 요청' ||
                                        _title.text.isEmpty) {
                                      _title.text = '새 For AI 작업 요청';
                                    }
                                  });
                                }
                              },
                            ),
                            ChoiceChip(
                              label: const Text('디톡스 (Detox)'),
                              selected: _selectedApp == ForAiTargetApp.detox,
                              onSelected: (selected) {
                                if (selected) {
                                  setState(() {
                                    _selectedApp = ForAiTargetApp.detox;
                                    if (_title.text == '새 For AI 작업 요청' ||
                                        _title.text == '[챙겨줘] 새 작업 요청' ||
                                        _title.text.isEmpty) {
                                      _title.text = '[디톡스] 새 작업 요청';
                                    }
                                  });
                                }
                              },
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          '💡 제목이나 앱을 정하지 않아도 Mac For AI와 OnlyChat이 아이디어를 분석하여 적합한 앱 또는 새 앱 프로젝트로 자동 연결합니다.',
                          style: TextStyle(
                            fontSize: 11,
                            color: Color(0xFF6B7A75),
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: 14),
                        const Divider(height: 1, color: Color(0xFFEAEAEA)),
                        const SizedBox(height: 8),
                        TextField(
                          controller: _title,
                          onChanged: (_) => unawaited(_onDraftEdited()),
                          textInputAction: TextInputAction.next,
                          scrollPadding: const EdgeInsets.only(bottom: 160),
                          decoration: const InputDecoration(
                            hintText: '아이디어 제목 (비워두면 본문 첫 줄로 자동 설정)',
                            hintStyle: TextStyle(
                              color: Color(0xFFAAAAAA),
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                            ),
                            border: InputBorder.none,
                            contentPadding: EdgeInsets.symmetric(vertical: 8),
                          ),
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            color: const Color(0xFF1D1D1F),
                          ),
                        ),
                        const Divider(height: 1, color: Color(0xFFEAEAEA)),
                        const SizedBox(height: 6),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            ActionChip(
                              avatar: const Icon(
                                Icons.checklist_rtl_rounded,
                                size: 16,
                                color: Color(0xFF1D4ED8),
                              ),
                              label: const Text(
                                '평상어 → 체크리스트',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF1D4ED8),
                                ),
                              ),
                              backgroundColor: const Color(0xFFEFF6FF),
                              side: const BorderSide(color: Color(0xFFBFDBFE)),
                              visualDensity: VisualDensity.compact,
                              onPressed: _convertPlainLinesToChecklist,
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        TextField(
                          controller: _body,
                          onChanged: (_) => unawaited(_onDraftEdited()),
                          minLines: 7,
                          maxLines: 16,
                          scrollPadding: const EdgeInsets.only(bottom: 160),
                          decoration: const InputDecoration(
                            hintText:
                                '여기에 생각나는 앱의 아이디어나 기능, 개선점을 자유롭게 적어보세요…\n(애플 메모처럼 작성하면 Mac For AI와 OnlyChat이 연결될 때 분석합니다)',
                            hintStyle: TextStyle(
                              color: Color(0xFF9E9EA7),
                              fontSize: 15,
                              height: 1.6,
                            ),
                            border: InputBorder.none,
                            contentPadding: EdgeInsets.symmetric(vertical: 10),
                          ),
                          style: const TextStyle(
                            fontSize: 16,
                            height: 1.65,
                            color: Color(0xFF2C2C2E),
                          ),
                        ),
                        if (_images.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 8),
                          SizedBox(
                            height: 82,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              itemCount: _images.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(width: 8),
                              itemBuilder: (_, index) => Stack(
                                children: <Widget>[
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(10),
                                    child: Image.file(
                                      File(_images[index].path),
                                      width: 82,
                                      height: 82,
                                      fit: BoxFit.cover,
                                    ),
                                  ),
                                  Positioned(
                                    top: 0,
                                    right: 0,
                                    child: IconButton(
                                      tooltip: '사진 삭제',
                                      onPressed: () => _removeImage(index),
                                      icon: const Icon(
                                        Icons.cancel,
                                        color: Colors.white,
                                      ),
                                      style: IconButton.styleFrom(
                                        backgroundColor: Colors.black54,
                                        minimumSize: const Size(28, 28),
                                        padding: EdgeInsets.zero,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                        const Divider(height: 22),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            FilledButton.tonalIcon(
                              onPressed: _pasteFromClipboard,
                              icon: const Icon(Icons.paste_rounded, size: 16),
                              label: const Text('붙여넣기 (Ctrl+V)'),
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                backgroundColor: const Color(0xFFE8F2EC),
                                foregroundColor: const Color(0xFF168A76),
                              ),
                            ),
                            FilledButton.icon(
                              onPressed: _isAiOrganizing
                                  ? null
                                  : _aiOrganizeNote,
                              icon: _isAiOrganizing
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : const Icon(Icons.auto_awesome, size: 16),
                              label: Text(
                                _isAiOrganizing ? 'AI 정리 중…' : '✨ AI 스마트 정리',
                              ),
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                backgroundColor: const Color(0xFF1E3832),
                              ),
                            ),
                            OutlinedButton.icon(
                              onPressed: _images.length >= 5
                                  ? null
                                  : _pickImages,
                              icon: const Icon(
                                Icons.add_photo_alternate_outlined,
                                size: 16,
                              ),
                              label: Text(
                                _images.isEmpty
                                    ? '사진 첨부'
                                    : '사진 (${_images.length}/5)',
                              ),
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '${_body.text.length}자',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: const Color(0xFF92A19F),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                // Google Drive 유료 API 멀티 디바이스 동기화 카드
                Card(
                  elevation: 0,
                  margin: EdgeInsets.zero,
                  color: const Color(0xFFF2F6FA),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(20),
                    side: const BorderSide(color: Color(0xFFD3E0EE)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            const Icon(
                              Icons.add_to_drive_rounded,
                              color: Color(0xFF1A73E8),
                              size: 20,
                            ),
                            const SizedBox(width: 8),
                            const Text(
                              'Google Drive 멀티 디바이스 동기화',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF1A3B60),
                              ),
                            ),
                            const Spacer(),
                            if (_isDriveSyncing)
                              const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _googleDriveEmail == null
                              ? 'Google Drive API를 통해 Mac, Windows, 다른 스마트폰과 실시간 동기화하세요.'
                              : '동기화 계정: $_googleDriveEmail · $_driveSyncStatus',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF4A6585),
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton.tonalIcon(
                              onPressed: _isDriveSyncing
                                  ? null
                                  : () => _syncToGoogleDriveNow(),
                              icon: const Icon(
                                Icons.cloud_upload_outlined,
                                size: 16,
                              ),
                              label: const Text('Google Drive 동기화'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _isDriveSyncing
                                  ? null
                                  : _restoreFromGoogleDriveNow,
                              icon: const Icon(
                                Icons.cloud_download_outlined,
                                size: 16,
                              ),
                              label: const Text('다른 기기 노트 가져오기'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                if (widget.memoBoardBuilder != null) ...[
                  const SizedBox(height: 12),
                  // 아이폰 오픈소스 노트 에디터 카드
                  Card(
                    elevation: 0,
                    margin: EdgeInsets.zero,
                    color: const Color(0xFFFFFBF0),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                      side: const BorderSide(color: Color(0xFFF3E7C4)),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.note_alt_rounded,
                            color: Color(0xFFD49B28),
                            size: 24,
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '아이폰 오픈소스 노트 에디터',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    color: Color(0xFF5A4418),
                                  ),
                                ),
                                SizedBox(height: 3),
                                Text(
                                  '서식 툴바(Undo/Redo, 체크리스트, 볼드)와 다중 탭을 지원하는 전체화면 에디터',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFF8A6D3B),
                                    height: 1.3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.tonal(
                            onPressed: () {
                              Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: widget.memoBoardBuilder!,
                                ),
                              );
                            },
                            style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFFF7E8BF),
                              foregroundColor: const Color(0xFF5A4418),
                            ),
                            child: const Text('열기'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                FilledButton.icon(
                  onPressed: _isSubmittingFeedback ? null : _submitRequest,
                  icon: _isSubmittingFeedback
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.send_rounded),
                  label: Text(
                    _isSubmittingFeedback ? '전송 중…' : 'Blue Cloud로 작업 요청 보내기',
                  ),
                ),
                const SizedBox(height: 18),
                ForAiVoiceNotes(
                  key: ValueKey('$_cloudUserId-$_voiceNotesRevision'),
                  onUseNote: _useVoiceNote,
                  onNotesChanged: _scheduleVoiceNotesSync,
                ),
                const SizedBox(height: 18),
                _WorkflowCard(),
                TextButton.icon(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const ForAiConnectorScreen(),
                    ),
                  ),
                  icon: const Icon(Icons.link),
                  label: const Text('Mac · Codex 연결 설정과 사용 순서'),
                ),
                const SizedBox(height: 18),
                Text(
                  _cloudUsername == null
                      ? 'Blue Cloud 로그인 후 작업 요청을 보낼 수 있어요.'
                      : '요청 전송 계정: $_cloudUsername · Mac 처리 상태는 연결 화면에서 확인하세요.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: const Color(0xFF7B8988),
                    height: 1.5,
                  ),
                ),
              ],
            ),
            if (_isDragActive)
              Positioned.fill(
                child: Container(
                  color: const Color(0xFF168A76).withValues(alpha: 0.12),
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 16,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        boxShadow: const [
                          BoxShadow(
                            color: Colors.black12,
                            blurRadius: 16,
                            offset: Offset(0, 4),
                          ),
                        ],
                        border: Border.all(
                          color: const Color(0xFF168A76),
                          width: 2,
                        ),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.file_download_outlined,
                            color: Color(0xFF168A76),
                            size: 28,
                          ),
                          SizedBox(width: 12),
                          Text(
                            '사진이나 텍스트/코드 파일을 여기에 놓으세요!',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFF1E3832),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ForAiFeedbackDialog extends StatefulWidget {
  final bool diagnostics;
  final String diagnosticReport;

  const _ForAiFeedbackDialog({
    required this.diagnostics,
    required this.diagnosticReport,
  });

  @override
  State<_ForAiFeedbackDialog> createState() => _ForAiFeedbackDialogState();
}

class _ForAiFeedbackDialogState extends State<_ForAiFeedbackDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('For AI 피드백'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.diagnostics)
              ExpansionTile(
                title: const Text('첨부할 오류·직전 동작 확인'),
                children: [
                  SizedBox(
                    height: 180,
                    child: SingleChildScrollView(
                      child: SelectableText(widget.diagnosticReport),
                    ),
                  ),
                ],
              ),
            TextField(
              maxLength: widget.diagnostics ? 4000 : 20000,
              controller: _controller,
              minLines: 4,
              maxLines: 7,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: '불편한 점이나 원하는 기능을 적어주세요.',
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('취소'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text.trim()),
          child: const Text('보내기'),
        ),
      ],
    );
  }
}

class _WorkflowCard extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: const Color(0xFF0F1E28),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: Color(0xFF1E384D)),
      ),
      child: const Padding(
        padding: EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: [
                Icon(Icons.hub_rounded, color: Color(0xFF5AC8FA), size: 18),
                SizedBox(width: 8),
                Text(
                  'OnlyChat · Antigravity 실시간 연동 중',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                Spacer(),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(0xFF104A3E),
                    borderRadius: BorderRadius.all(Radius.circular(6)),
                  ),
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    child: Text(
                      'ONLINE',
                      style: TextStyle(
                        color: Color(0xFF64D2B7),
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            SizedBox(height: 14),
            Text(
              '01  아이디어 작성   →   02  OnlyChat 명확도 판별   →   03  자동 시작 / GPT 알리미 질문   →   04  Mac 자율 실행',
              style: TextStyle(
                color: Color(0xFF9BCFC3),
                fontSize: 11,
                height: 1.6,
                fontWeight: FontWeight.w600,
              ),
            ),
            SizedBox(height: 10),
            Text(
              '• 명확한 작업: 질문할 사항이 없으면 즉시 자동으로 개발 및 실행을 시작합니다.\n'
              '• 확인 필요한 작업: 디자인이나 세부 선택지는 GPT 알리미(텔레그램 & Mac 알림)로 즉시 질문을 보내드리며, 답변 시 자동으로 이어집니다.',
              style: TextStyle(
                color: Color(0xFF8FA7B2),
                fontSize: 11,
                height: 1.45,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ForAiCloudLoginDialog extends StatefulWidget {
  const _ForAiCloudLoginDialog();

  @override
  State<_ForAiCloudLoginDialog> createState() => _ForAiCloudLoginDialogState();
}

class _ForAiCloudLoginDialogState extends State<_ForAiCloudLoginDialog> {
  final _username = TextEditingController();
  final _password = TextEditingController();

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Blue Cloud 로그인'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        TextField(
          controller: _username,
          decoration: const InputDecoration(labelText: '아이디'),
          autofocus: true,
        ),
        TextField(
          controller: _password,
          obscureText: true,
          decoration: const InputDecoration(labelText: '비밀번호'),
        ),
      ],
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('취소'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, <String, String>{
          'username': _username.text.trim(),
          'password': _password.text,
        }),
        child: const Text('로그인'),
      ),
    ],
  );
}
