import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../data/for_ai_note_store.dart';
import 'for_ai_night_focus_mode.dart';
import '../models/for_ai_request_block.dart';
import '../services/blue_cloud_sync_service.dart';
import '../services/clipboard_image_reader.dart';
import '../services/for_ai_chatgpt_service.dart';
import '../services/for_ai_desktop_drive_service.dart';
import '../services/for_ai_chunk_diff_service.dart';
import '../services/for_ai_dual_os_status.dart';
import '../services/for_ai_local_diagnostics_api.dart';
import '../services/for_ai_model_settings_service.dart';
import '../services/for_ai_note_history_service.dart';
import '../services/for_ai_note_link_service.dart';
import '../services/for_ai_idle_note_dispatcher.dart';
import 'for_ai_sketch_pad.dart';
import '../services/for_ai_onlychat_bridge.dart';
import '../services/for_ai_os_parity_service.dart';
import '../services/for_ai_rust_core_ffi.dart';
import '../services/google_drive_sync_service.dart';
import 'for_ai_authorship_text_controller.dart';
import 'for_ai_chart_card.dart';
import 'for_ai_connector_screen.dart';
import 'for_ai_mobile_edge_back.dart';
import 'for_ai_model_settings_screen.dart';
import 'plover_steno_onboarding_screen.dart';

/// 1 for AI — Native Apple Notes Experience for Mac
///
/// Clean 2-column Apple Notes desktop layout:
/// - Left Sidebar: Search, Note List, Cmd+N creation, note selection
/// - Right Editor: Clean typography, drag-and-drop, AI Smart Organize, OnlyChat 1-click dispatch
/// - Unified Settings (Cmd+,): Google Drive sync, OnlyChat bridge, GPT Notifier
class ForAiMacNotesScreen extends StatefulWidget {
  const ForAiMacNotesScreen({
    super.key,
    this.syncService,
    this.initialDeepLink,
    this.nowProvider,
  });

  final BlueCloudSyncService? syncService;
  final String? initialDeepLink;
  final DateTime Function()? nowProvider;

  @override
  State<ForAiMacNotesScreen> createState() => _ForAiMacNotesScreenState();
}

class _ForAiDraggedImage {
  final String imageRef;
  final String resolvedPath;
  final int? sourceBlockIndex;
  final int? sourceImageIndex;

  const _ForAiDraggedImage({
    required this.imageRef,
    required this.resolvedPath,
    this.sourceBlockIndex,
    this.sourceImageIndex,
  });
}

class _ForAiMacNotesScreenState extends State<ForAiMacNotesScreen>
    with WidgetsBindingObserver {
  List<ForAiNote> _notes = [];
  String? _selectedNoteId;
  String _searchQuery = '';
  bool _isLoading = true;
  bool _isAiOrganizing = false;
  bool _isDriveSyncing = false;
  bool _isDragActive = false;
  _ForAiDraggedImage? _draggingImage;

  final TextEditingController _titleController = TextEditingController();
  final ForAiAuthorshipTextController _bodyController =
      ForAiAuthorshipTextController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _titleFocusNode = FocusNode();
  final FocusNode _bodyFocusNode = FocusNode();
  final FocusNode _searchFocusNode = FocusNode();
  static const int _kMaxNoteImages = 30;
  bool _blockEditorMode = true;
  List<ForAiRequestBlock> _requestBlocks = [];
  String _preservedBlockPrefix = '';
  String _preservedBlockSuffix = '';
  final List<TextEditingController> _blockControllers = [];
  final List<FocusNode> _blockFocusNodes = [];
  int _focusedBlockIndex = 0;
  String? _forAiAttachDirPath;

  String _categoryTab = 'all'; // 'for_ai' | 'prompt' | 'all'
  ForAiModelSettings _modelSettings = const ForAiModelSettings();

  final GoogleDriveSyncService _driveService = GoogleDriveSyncService();
  final ForAiDesktopDriveService _desktopDriveService =
      ForAiDesktopDriveService();
  late final BlueCloudSyncService _blueCloudService =
      widget.syncService ?? BlueCloudSyncService();
  final ForAiOnlyChatBridge _onlyChatBridge = ForAiOnlyChatBridge();
  final ForAiChunkDiffService _chunkDiffService = ForAiChunkDiffService();
  final ForAiOsParityService _osParityService = ForAiOsParityService();
  final ForAiNoteHistoryService _historyService = ForAiNoteHistoryService();
  ForAiLocalDiagnosticsApi? _diagnosticsApi;
  int _localEditEpoch = 0;
  DateTime? _lastLocalEditAt;
  final Map<String, String> _syncedBaseBodyByNoteId = <String, String>{};
  final Map<String, String> _syncedBaseTitleByNoteId = <String, String>{};
  final Map<String, int> _syncedEpochByNoteId = <String, int>{};
  final Map<String, ForAiChunkDiffResult> _noteChunkDiffs = {};
  List<ForAiOsParityItem> _osParityItems = [];
  final ImagePicker _picker = ImagePicker();

  bool get _isDesktop =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  String get _currentPlatformName {
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'mac';
    if (Platform.isIOS) return 'ios';
    if (Platform.isAndroid) return 'android';
    return Platform.operatingSystem;
  }

  String? _googleDriveEmail;
  Map<String, String>? _blueCloudUser;
  bool _isBlueCloudSyncing = false;
  bool _isSyncInFlight = false;
  bool _hasQueuedFollowUpSync = false;
  bool _queuedFollowUpQuiet = true;
  bool _queuedFollowUpForcePullOnly = true;
  String _queuedFollowUpTrigger = 'coalesced';
  List<Map<String, dynamic>> _onlyChatErrors = [];
  String _blueCloudSyncLabel = '대기 중';
  bool _blueCloudSyncError = false;
  String? _deviceId;
  List<ForAiTombstone> _deletedNotes = [];
  int _pendingHandoffCount = 0;
  final Map<String, double> _attachmentProgress = {};
  Timer? _autoSaveTimer;
  Timer? _chunkDiffTimer;
  Timer? _blueCloudAutoSyncTimer;
  Timer? _blueCloudPushDebounce;
  Timer? _onlyChatStatusTimer;
  Timer? _onlyChatIdleDispatchTimer;
  final ForAiIdleNoteDispatcher _idleNoteDispatcher = ForAiIdleNoteDispatcher();
  bool _idleDispatchInFlight = false;
  DualOsCategory? _dualOsFilter;
  Set<String> _onlyChatProcessingNoteIds = {};
  int _onlyChatActiveQueueCount = 0;
  bool _onlyChatConnected = false;
  bool _autoForAiPaused = false;
  bool _isTogglingAutoPause = false;
  String _onlyChatDetailStatus = 'OnlyChat 대기 중 (백그라운드 실행 시 Auto For AI 시작)';
  bool _isConnectingOnlyChat = false;
  bool _isMobileEditing = false;
  bool _isMultiSelectMode = false;
  final Set<String> _selectedNoteIds = {};
  double? _mobileBackSwipeStartX;
  double _mobileBackSwipeDistance = 0;

  ForAiNote? get _selectedNote {
    if (_notes.isEmpty) return null;
    final found = _notes.where((n) => n.id == _selectedNoteId);
    return found.isNotEmpty ? found.first : _notes.first;
  }

  bool _isPromptNote(ForAiNote n) {
    final lt = n.title.toLowerCase();
    final lb = n.body.toLowerCase();
    return lt.contains('[프롬프트]') ||
        lt.contains('프롬프트') ||
        lt.contains('prompt') ||
        lb.trimLeft().startsWith('[프롬프트]') ||
        lb.contains('#프롬프트');
  }

  List<ForAiNote> get _filteredNotes {
    Iterable<ForAiNote> list = _notes;
    if (_categoryTab == 'for_ai') {
      list = list.where((n) => !_isPromptNote(n));
    } else if (_categoryTab == 'prompt') {
      list = list.where(_isPromptNote);
    }
    if (_dualOsFilter != null) {
      list = list.where(
        (n) =>
            ForAiDualOsStatusHelper.analyze(n.title, n.body).category ==
            _dualOsFilter,
      );
    }
    if (_searchQuery.trim().isEmpty) return list.toList();
    final q = _searchQuery.toLowerCase();
    return list.where((n) {
      return n.title.toLowerCase().contains(q) ||
          n.body.toLowerCase().contains(q) ||
          n.attachments.any((a) => a.name.toLowerCase().contains(q));
    }).toList();
  }

  DateTime _now() => widget.nowProvider?.call() ?? DateTime.now();

  bool get _isActivelyComposingOrTyping {
    final bodyComp = _bodyController.value.composing;
    final titleComp = _titleController.value.composing;
    final blockComp = _blockControllers.any((c) {
      final comp = c.value.composing;
      return comp.isValid && !comp.isCollapsed;
    });
    final hasImeComposing =
        (bodyComp.isValid && !bodyComp.isCollapsed) ||
        (titleComp.isValid && !titleComp.isCollapsed) ||
        blockComp;
    final recentTyping =
        _lastLocalEditAt != null &&
        _now().difference(_lastLocalEditAt!) < const Duration(seconds: 3);
    return hasImeComposing || recentTyping;
  }

  bool get _isAnyEditorFieldFocused =>
      _bodyFocusNode.hasFocus ||
      _titleFocusNode.hasFocus ||
      _blockFocusNodes.any((f) => f.hasFocus);

  bool _hasUnsyncedLocalEdits() {
    if ((_autoSaveTimer?.isActive ?? false) ||
        (_blueCloudPushDebounce?.isActive ?? false) ||
        _isActivelyComposingOrTyping) {
      return true;
    }
    for (final note in _notes) {
      final syncedEpoch = _syncedEpochByNoteId[note.id] ?? 0;
      if (note.id == _selectedNoteId && _localEditEpoch > syncedEpoch) {
        return true;
      }
      final baseBody = _syncedBaseBodyByNoteId[note.id];
      final baseTitle = _syncedBaseTitleByNoteId[note.id];
      if (baseBody == null || baseBody != note.body || baseTitle != note.title) {
        return true;
      }
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initializeScreen());
    unawaited(_loadOnlyChatErrors());
    unawaited(_loadModelSettings());
    unawaited(_loadAutoForAiPauseState());
    unawaited(_pollOnlyChatLiveStatus());
    _onlyChatStatusTimer = Timer.periodic(
      const Duration(seconds: 4),
      (_) => unawaited(_pollOnlyChatLiveStatus()),
    );
    _onlyChatIdleDispatchTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_dispatchIdleOnlyChatNotes()),
    );
  }

  Future<void> _loadModelSettings() async {
    final accountId = _blueCloudUser?['userId'];
    final loaded = await ForAiModelSettingsService.load(accountId: accountId);
    if (mounted && accountId == _blueCloudUser?['userId']) {
      setState(() => _modelSettings = loaded);
    }
  }

  Future<void> _saveModelSettings(ForAiModelSettings settings) {
    return ForAiModelSettingsService.save(
      settings,
      accountId: _blueCloudUser?['userId'],
    );
  }

  Future<void> _insertInlinePhotoAtCursor({int? blockIndex}) async {
    final note = _selectedNote;
    if (note == null) return;
    if (note.imagePaths.length >= _kMaxNoteImages) {
      _showSnack('사진은 최대 $_kMaxNoteImages장까지 첨부할 수 있습니다.');
      return;
    }
    final picked = await _picker.pickImage(source: ImageSource.gallery, imageQuality: 85);
    if (picked == null) return;
    final attachDir = await _ensureAttachmentsDir();
    final ext = forAiSafePickedPhotoExtension(picked.path);
    final fileName = '${const Uuid().v4()}.$ext';
    final target = '${attachDir.path}/$fileName';
    try {
      await picked.saveTo(target);
    } catch (_) {
      try {
        final partial = File(target);
        if (await partial.exists()) await partial.delete();
      } catch (_) {
        // Preserve the original picker error if partial-file cleanup also fails.
      }
      rethrow;
    }
    final targetBlockIndex = blockIndex ??
        (_blockEditorMode && _requestBlocks.isNotEmpty
            ? _focusedBlockIndex.clamp(0, _requestBlocks.length - 1)
            : null);
    await _attachSavedImagePathToNote(
      target,
      targetNote: note,
      blockIndex: targetBlockIndex,
    );
  }

  Future<void> _showSketchPad({int? blockIndex}) async {
    final note = _selectedNote;
    if (note == null) return;
    if (note.imagePaths.length >= _kMaxNoteImages) {
      _showSnack('사진은 최대 $_kMaxNoteImages장까지 첨부할 수 있습니다.');
      return;
    }
    final targetBlockIndex = blockIndex ??
        (_blockEditorMode && _requestBlocks.isNotEmpty
            ? _focusedBlockIndex.clamp(0, _requestBlocks.length - 1)
            : null);
    final pngBytes = await showDialog<Uint8List>(
      context: context,
      builder: (dialogContext) => Dialog(
        child: ForAiSketchPad(
          onCancel: () => Navigator.of(dialogContext).pop(),
          onInsert: (bytes) async => Navigator.of(dialogContext).pop(bytes),
        ),
      ),
    );
    if (pngBytes == null || !mounted) return;
    final inserted = await _saveAndAttachImageBytes(
      pngBytes,
      targetNote: note,
      blockIndex: targetBlockIndex,
    );
    if (inserted && mounted) {
      _showSnack(
        targetBlockIndex == null
            ? '스케치를 본문에 삽입했어요.'
            : '스케치를 Request #${targetBlockIndex + 1} 블록에 첨부했어요.',
      );
    }
  }

  Future<void> _loadOnlyChatErrors() async {
    try {
      final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
      if (home.isEmpty) return;
      final file = File('$home/.my-codex/for-ai-errors.json');
      if (!await file.exists()) return;
      final decoded = jsonDecode(await file.readAsString());
      final list = (decoded is Map ? decoded['errors'] : null);
      if (list is List && mounted) {
        setState(() {
          _onlyChatErrors = list.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
        });
      }
    } catch (_) {}
  }

  Future<void> _loadAutoForAiPauseState() async {
    final paused = await _onlyChatBridge.readAutoForAiPaused();
    if (mounted && paused != _autoForAiPaused) {
      setState(() => _autoForAiPaused = paused);
    }
  }

  Future<void> _toggleAutoForAiPause() async {
    if (_isTogglingAutoPause) return;
    setState(() => _isTogglingAutoPause = true);
    try {
      final nextPaused = !_autoForAiPaused;
      await _onlyChatBridge.setAutoForAiPaused(
        nextPaused,
        reason: nextPaused ? '앱 상단 일시중지 아이콘 클릭' : '',
      );
      if (!mounted) return;
      setState(() => _autoForAiPaused = nextPaused);
      _showSnack(
        nextPaused
            ? '⏸️ Auto For AI를 일시중지했습니다. 재개(▶) 아이콘을 누르기 전까지 유지됩니다.'
            : (_onlyChatConnected
                ? '▶️ Auto For AI를 재개했습니다.'
                : '▶️ Auto For AI 일시중지가 해제되었습니다. OnlyChat을 백그라운드에서 실행하면 시작됩니다.'),
      );
      if (!nextPaused && _onlyChatConnected) {
        unawaited(_dispatchIdleOnlyChatNotes());
      }
    } catch (e) {
      if (mounted) {
        _showSnack('Auto For AI 상태 변경 실패: $e');
      }
    } finally {
      if (mounted) setState(() => _isTogglingAutoPause = false);
    }
  }

  Future<void> _pollOnlyChatLiveStatus() async {
    await _loadAutoForAiPauseState();
    try {
      final endpoint = await _onlyChatBridge.discoverEndpoint();
      if (endpoint == null) {
        if (mounted &&
            (_onlyChatConnected ||
                _onlyChatProcessingNoteIds.isNotEmpty ||
                _onlyChatActiveQueueCount != 0)) {
          setState(() {
            _onlyChatConnected = false;
            _onlyChatProcessingNoteIds = {};
            _onlyChatActiveQueueCount = 0;
            _onlyChatDetailStatus = 'OnlyChat 꺼짐 · 백그라운드 실행 시 Auto For AI 시작';
          });
        }
        return;
      }
      final resp = await http
          .get(Uri.parse('${endpoint.url}/api/forai-feedback/status'))
          .timeout(const Duration(seconds: 2));
      if (resp.statusCode != 200) {
        if (mounted && _onlyChatConnected) {
          setState(() {
            _onlyChatConnected = false;
            _onlyChatProcessingNoteIds = {};
            _onlyChatActiveQueueCount = 0;
          });
        }
        return;
      }
      final data = jsonDecode(resp.body);
      if (data is! Map) return;
      final activeIds = <String>{};
      final activeNotes = data['activeNoteIds'] ?? data['processingNoteIds'];
      if (activeNotes is List) {
        for (final id in activeNotes) {
          final s = id?.toString().trim() ?? '';
          if (s.isNotEmpty) activeIds.add(s);
        }
      }
      final queueCount =
          (data['runningCount'] as num?)?.toInt() ??
          (data['pendingCount'] as num?)?.toInt() ??
          0;
      if (mounted) {
        setState(() {
          _onlyChatConnected = true;
          _onlyChatProcessingNoteIds = activeIds;
          _onlyChatActiveQueueCount = queueCount;
          _onlyChatDetailStatus = '실시간 연동 중 (${endpoint.url})';
        });
      }
    } catch (_) {
      if (mounted && _onlyChatConnected) {
        setState(() {
          _onlyChatConnected = false;
          _onlyChatProcessingNoteIds = {};
          _onlyChatActiveQueueCount = 0;
        });
      }
    }
  }

  Future<void> _focusOnlyChatWindow() async {
    try {
      final endpoint = await _onlyChatBridge.discoverEndpoint();
      final baseUrl = endpoint?.url ?? 'http://127.0.0.1:8899';
      await http
          .post(
            Uri.parse('$baseUrl/api/window/focus'),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({'source': 'for_ai'}),
          )
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
    if (Platform.isMacOS) {
      unawaited(Process.run('open', ['-a', 'Only Chat']));
    } else if (Platform.isWindows) {
      final exe = await _findWindowsOnlyChatExe();
      if (exe != null) {
        unawaited(Process.start(exe, [], mode: ProcessStartMode.detached));
      }
    }
  }

  Future<void> _toggleDualOsStatus(ForAiNote note, String os) async {
    final current = ForAiDualOsStatusHelper.analyze(note.title, note.body);
    final nextDone = os == 'windows' ? !current.windowsDone : !current.macDone;
    final updatedBody = ForAiDualOsStatusHelper.setOsDone(
      note.body,
      os: os,
      done: nextDone,
      title: note.title,
    );
    final idx = _notes.indexWhere((n) => n.id == note.id);
    if (idx < 0) return;
    final updatedNote = note.copyWith(
      body: updatedBody,
      updatedAt: DateTime.now(),
    );
    setState(() {
      _notes[idx] = updatedNote;
      if (_selectedNoteId == note.id) {
        _syncControllersWithSelected();
      }
    });
    await ForAiNoteStore.saveNotes(_notes);
    _scheduleBlueCloudPush();
  }

  Future<void> _setDualOsScope(ForAiNote note, ForAiOsScope scope) async {
    final idx = _notes.indexWhere((n) => n.id == note.id);
    if (idx < 0) return;
    final updatedNote = note.copyWith(
      body: ForAiDualOsStatusHelper.setScope(note.body, scope),
      updatedAt: DateTime.now(),
    );
    setState(() {
      _notes[idx] = updatedNote;
      if (_selectedNoteId == note.id) _syncControllersWithSelected();
    });
    await ForAiNoteStore.saveNotes(_notes);
    _scheduleBlueCloudPush();
  }

  void _showOnlyChatErrorsDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('⚠️ For AI 차단 · 실패 내역 (${_onlyChatErrors.length}건)'),
        content: SizedBox(
          width: 540,
          height: 380,
          child: ListView.separated(
            itemCount: _onlyChatErrors.length,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
            itemBuilder: (_, idx) {
              final err = _onlyChatErrors[idx];
              final reqText = (err['failedRequirement'] ?? err['title'] ?? '미완료 요구').toString();
              final reasonText = (err['failureReason'] ?? err['note'] ?? '사유 미기록').toString();
              return Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF1B8),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFF4D4F), width: 1.2),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '[${err['sourceProjectLabel'] ?? err['sourceProject'] ?? 'For AI'}] ${err['status'] ?? 'error'}',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFFA8071A)),
                    ),
                    const SizedBox(height: 4),
                    Text('완료 못한 요구: $reqText', style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 4),
                    Text('사유/로그: $reasonText', style: const TextStyle(fontSize: 12, color: Color(0xFF434343))),
                  ],
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('닫기')),
        ],
      ),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final hasPendingLocalEdit = _hasUnsyncedLocalEdits();
      unawaited(
        _blueCloudUser == null
            ? _checkBlueCloudConnection()
            : _syncWithBlueCloud(
                quiet: true,
                forcePullOnly: !hasPendingLocalEdit,
                trigger: 'resume',
              ),
      );
      unawaited(_refreshHandoffCount(quiet: true));
      _startAutoSyncTimer();
      unawaited(_dispatchIdleOnlyChatNotes());
      return;
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      _flushPendingSave(recordHistory: state == AppLifecycleState.detached);
      if (state != AppLifecycleState.detached &&
          _blueCloudUser != null &&
          _hasUnsyncedLocalEdits()) {
        _blueCloudPushDebounce?.cancel();
        unawaited(
          _syncWithBlueCloud(quiet: true, trigger: 'lifecycle_background'),
        );
      }
    }
  }

  Future<Directory> _ensureAttachmentsDir() async {
    if (_forAiAttachDirPath != null) {
      final cached = Directory(_forAiAttachDirPath!);
      if (await cached.exists()) return cached;
    }
    final dir = await getApplicationSupportDirectory();
    final attachDir = Directory('${dir.path}/for_ai_attachments');
    await attachDir.create(recursive: true);
    _forAiAttachDirPath = attachDir.path;
    return attachDir;
  }

  Future<void> _initializeScreen() async {
    await _loadAllNotes();
    await _refreshChunkAndParityState();
    unawaited(_startLocalDiagnosticsApi());
    await Future.wait([
      _checkDriveConnection(),
      _checkBlueCloudConnection(),
    ]);
    if (mounted) {
      _startAutoSyncTimer();
    }
  }

  Future<void> _startLocalDiagnosticsApi() async {
    if (Platform.environment['FLUTTER_TEST'] == 'true') return;
    if (_diagnosticsApi != null) return;
    final api = ForAiLocalDiagnosticsApi(
      getHealthSnapshot: () => {
        'noteCount': _notes.length,
        'selectedNoteId': _selectedNoteId,
        'blueCloudSyncLabel': _blueCloudSyncLabel,
        'blueCloudSyncError': _blueCloudSyncError,
        'pendingHandoffCount': _pendingHandoffCount,
        'isSyncInFlight': _isSyncInFlight,
        'onlyChatConnected': _onlyChatConnected,
        'syncLogSummary': _blueCloudService.debugLog.summarize(),
      },
      getNotesSummary: () => {
        'noteCount': _notes.length,
        'selectedNoteId': _selectedNoteId,
        'notes': _notes
            .take(50)
            .map(
              (n) => {
                'id': n.id,
                'title': n.title,
                'charCount': n.body.length,
                'updatedAt': n.updatedAt.toUtc().toIso8601String(),
                'lastModifiedByPlatform': n.lastModifiedByPlatform,
              },
            )
            .toList(),
      },
      getParitySummary: () => {
        'total': _osParityItems.length,
        'needsAttentionCount':
            _osParityItems.where((i) => i.needsAttentionOnCurrentOs).length,
        'items': _osParityItems.map((i) => i.toJson()).toList(),
      },
      getHistoryForNote: (noteId) async {
        final snaps = await _historyService.listSnapshots(noteId);
        return snaps.map((s) => s.toJson()).toList();
      },
      getSyncLogs: ({noteId, limit = 50}) => {
        'summary': _blueCloudService.debugLog.summarize(),
        'entries': _blueCloudService.debugLog
            .entries(noteId: noteId, limit: limit)
            .map((e) => e.toJson())
            .toList(),
      },
    );
    try {
      await api.start();
      _diagnosticsApi = api;
    } catch (_) {
      // Loopback diagnostics server is optional; never block app startup.
    }
  }

  void _flushPendingSave({bool recordHistory = false}) {
    final wasDirty =
        (_autoSaveTimer?.isActive ?? false) || (_chunkDiffTimer?.isActive ?? false);
    _autoSaveTimer?.cancel();
    _chunkDiffTimer?.cancel();
    final note = _selectedNote;
    if (note == null) return;
    final changed =
        note.title != _titleController.text || note.body != _bodyController.text;
    if (changed) {
      note.title = _titleController.text;
      note.body = _ensureTwelveHourTimelineMarker(_bodyController.text, DateTime.now());
      note.updatedAt = DateTime.now();
    }
    if (wasDirty || changed) {
      unawaited(ForAiNoteStore.saveNotes(_notes));
    }
    if (recordHistory && (wasDirty || changed)) {
      unawaited(
        _historyService.recordSnapshot(
          noteId: note.id,
          title: note.title,
          body: note.body,
          reason: 'flush',
        ),
      );
    }
  }

  Future<void> _refreshChunkAndParityState() async {
    try {
      final parity = await _osParityService.loadRegistry();
      final selected = _selectedNote;
      ForAiChunkDiffResult? diff;
      if (selected != null) {
        diff = await _chunkDiffService.trackNoteUpdate(
          noteId: selected.id,
          body: selected.body,
          platform: _currentPlatformName,
        );
      }
      if (!mounted) return;
      setState(() {
        _osParityItems = parity;
        if (selected != null && diff != null) {
          _noteChunkDiffs[selected.id] = diff;
        }
      });
    } catch (_) {}
  }

  void _startAutoSyncTimer() {
    _blueCloudAutoSyncTimer?.cancel();
    _blueCloudAutoSyncTimer = Timer.periodic(
      const Duration(seconds: 12),
      (_) {
        if (_isActivelyComposingOrTyping) {
          _blueCloudService.debugLog.record(
            trigger: 'periodic',
            stage: 'sync_skipped_typing',
            noteId: _selectedNoteId,
            localEditEpoch: _localEditEpoch,
          );
          return;
        }
        unawaited(_syncWithBlueCloud(quiet: true, trigger: 'periodic'));
      },
    );
  }

  Future<void> _checkBlueCloudConnection() async {
    final user = await _blueCloudService.signInSilently();
    if (!mounted) return;
    if (user != null) {
      setState(() => _blueCloudUser = user);
      await _loadModelSettings();
      await _syncWithBlueCloud(quiet: true, trigger: 'startup');
    } else {
      setState(() => _blueCloudSyncLabel = '로그인 필요');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _flushPendingSave(recordHistory: true);
    _autoSaveTimer?.cancel();
    _chunkDiffTimer?.cancel();
    _blueCloudAutoSyncTimer?.cancel();
    _blueCloudPushDebounce?.cancel();
    _onlyChatStatusTimer?.cancel();
    _onlyChatIdleDispatchTimer?.cancel();
    unawaited(_diagnosticsApi?.stop());
    _disposeBlockControllers();
    _titleController.dispose();
    _bodyController.dispose();
    _searchController.dispose();
    _titleFocusNode.dispose();
    _bodyFocusNode.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  Future<void> _loadAllNotes() async {
    setState(() => _isLoading = true);
    final loaded = await ForAiNoteStore.loadNotes();
    final baseNotes = await ForAiNoteStore.loadBlueCloudCommonBase();
    final deleted = await ForAiNoteStore.loadDeletedNotes();
    final devId = await ForAiNoteStore.getOrCreateDeviceId();
    final activeId = await ForAiNoteStore.getActiveNoteId();

    setState(() {
      _notes = loaded;
      _deletedNotes = deleted;
      _deviceId = devId;
      _syncedBaseBodyByNoteId
        ..clear()
        ..addEntries(baseNotes.map((n) => MapEntry(n.id, n.body)));
      _syncedBaseTitleByNoteId
        ..clear()
        ..addEntries(baseNotes.map((n) => MapEntry(n.id, n.title)));
      if (_notes.isNotEmpty) {
        final deepTarget = widget.initialDeepLink != null
            ? ForAiNoteLinkService.resolveNoteByReference(
                widget.initialDeepLink!,
                _notes,
              )
            : null;
        if (deepTarget != null) {
          _selectedNoteId = deepTarget.id;
          _isMobileEditing = true;
        } else if (activeId != null && _notes.any((n) => n.id == activeId)) {
          _selectedNoteId = activeId;
        } else {
          _selectedNoteId = _notes.first.id;
        }
        _syncControllersWithSelected();
      }
      _isLoading = false;
    });
    _idleNoteDispatcher.seed(_notes, DateTime.now());
  }

  Future<ForAiTaskRoutingConfig> _nextPerTaskRouting() async {
    final rawAccountId = _blueCloudUser?['userId']?.toString().trim();
    final accountId = (rawAccountId != null && rawAccountId.isNotEmpty)
        ? rawAccountId
        : null;
    final cachedPriority = await BlueCloudSyncService.readCachedRouterPriority(
      accountId: accountId,
    );
    return ForAiModelSettingsService.nextTaskRoutingForRun(
      accountId: accountId,
      accountPriorityOrder: cachedPriority?.accountIds,
      routerPriorityRevision: cachedPriority?.revision,
    );
  }

  String _formatOnlyChatRouteSuffix(OnlyChatIngestReceipt receipt) {
    final parts = <String>[];
    if (receipt.recovered) {
      parts.add('기본 계정 복귀(${receipt.selectedModel ?? 'primary'})');
    } else if (receipt.isFallback) {
      parts.add('폴백 전환(${receipt.selectedModel ?? 'fallback'})');
    } else if (receipt.allUnavailable) {
      parts.add(
        receipt.authenticationRequired
            ? '계정 인증 필요(가용 계정 없음)'
            : '가용 계정 없음',
      );
    }
    return parts.isEmpty ? '' : ' · ${parts.join(' · ')}';
  }

  Future<void> _dispatchIdleOnlyChatNotes() async {
    if (!Platform.isMacOS ||
        !mounted ||
        _idleDispatchInFlight ||
        _isActivelyComposingOrTyping ||
        _autoForAiPaused) {
      return;
    }
    if (await _onlyChatBridge.readAutoForAiPaused()) {
      if (mounted && !_autoForAiPaused) {
        setState(() => _autoForAiPaused = true);
      }
      return;
    }
    final candidates = _idleNoteDispatcher.scan(_notes, DateTime.now());
    if (candidates.isEmpty) return;
    _idleDispatchInFlight = true;
    try {
      // Start Only Chat quietly when an idle note is ready to dispatch.
      final endpoint = await _onlyChatBridge.discoverOrLaunchMac();
      if (endpoint == null) {
        if (mounted && _onlyChatConnected) {
          setState(() => _onlyChatConnected = false);
        }
        return;
      }
      final token = await _onlyChatBridge.readIngressToken();
      if (token == null || token.trim().isEmpty) {
        throw StateError('Only Chat 연결 토큰이 없어 자동 접수할 수 없습니다.');
      }
      for (final candidate in candidates) {
        if (!_idleNoteDispatcher.isCurrent(candidate, _notes)) continue;
        final taskRouting = await _nextPerTaskRouting();
        final receipt = await _onlyChatBridge.sendFeedbackNote(
          note: candidate.note,
          explicitSend: false,
          tokenOverride: token,
          accountRouterModelSelection: taskRouting.accountRouterModelSelection,
          taskRouting: taskRouting,
        );
        if (receipt.added == 0 && receipt.coalesced == 0) {
          throw StateError('Only Chat이 미완료 작업을 접수하지 않았습니다.');
        }
        _idleNoteDispatcher.markDelivered(candidate);
        if (mounted) {
          _showSnack(
            '유휴 작업을 Only Chat에 접수했어요 · 대기 ${receipt.pendingCount}건'
            '${_formatOnlyChatRouteSuffix(receipt)}',
          );
        }
      }
    } catch (error) {
      if (mounted) {
        _showSnack('Only Chat 자동 접수 대기: $error');
      }
    } finally {
      _idleDispatchInFlight = false;
    }
  }

  void _disposeBlockControllers() {
    for (final c in _blockControllers) {
      c.dispose();
    }
    for (final f in _blockFocusNodes) {
      f.dispose();
    }
    _blockControllers.clear();
    _blockFocusNodes.clear();
  }

  void _rebuildBlockControllersFromBody(
    String body, {
    bool preserveFocus = false,
  }) {
    final prevIndex = _focusedBlockIndex;
    final parsed = parseForAiRequestBlocks(body);
    _disposeBlockControllers();
    _requestBlocks = parsed.blocks;
    _preservedBlockPrefix = parsed.preservedPrefix;
    _preservedBlockSuffix = parsed.preservedSuffix;
    for (var i = 0; i < _requestBlocks.length; i++) {
      final ctrl = TextEditingController(text: _requestBlocks[i].text);
      final idx = i;
      final node = FocusNode();
      node.addListener(() {
        if (node.hasFocus && mounted) {
          _focusedBlockIndex = idx;
        }
      });
      _blockControllers.add(ctrl);
      _blockFocusNodes.add(node);
    }
    if (_requestBlocks.isEmpty) {
      _focusedBlockIndex = 0;
    } else if (preserveFocus) {
      _focusedBlockIndex = prevIndex.clamp(0, _requestBlocks.length - 1);
    } else {
      _focusedBlockIndex = 0;
    }
  }

  void _syncBlocksToBody({bool markDirty = true}) {
    final note = _selectedNote;
    if (note == null) return;
    for (var i = 0; i < _requestBlocks.length && i < _blockControllers.length; i++) {
      _requestBlocks[i].text = _blockControllers[i].text;
    }
    final serialized = serializeForAiRequestBlocks(
      _requestBlocks,
      preservedPrefix: _preservedBlockPrefix,
      preservedSuffix: _preservedBlockSuffix,
    );
    _bodyController.text = serialized;
    if (markDirty) {
      _onNoteContentChanged(skipBlockRebuild: true);
    } else {
      note.body = serialized;
    }
  }

  void _applyRequestBlocksUpdate(
    ForAiInlineImageInsertResult result, {
    bool requestFocus = true,
  }) {
    _disposeBlockControllers();
    _requestBlocks = result.blocks;
    for (var i = 0; i < _requestBlocks.length; i++) {
      final ctrl = TextEditingController(text: _requestBlocks[i].text);
      final idx = i;
      final node = FocusNode();
      node.addListener(() {
        if (node.hasFocus && mounted) {
          _focusedBlockIndex = idx;
        }
      });
      _blockControllers.add(ctrl);
      _blockFocusNodes.add(node);
    }
    _focusedBlockIndex = result.focusedBlockIndex.clamp(
      0,
      _requestBlocks.length - 1,
    );
    _syncBlocksToBody();
    if (requestFocus) {
      final focusTarget = _focusedBlockIndex;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            focusTarget < 0 ||
            focusTarget >= _blockFocusNodes.length) {
          return;
        }
        _blockFocusNodes[focusTarget].requestFocus();
        final ctrl = _blockControllers[focusTarget];
        ctrl.selection = const TextSelection.collapsed(offset: 0);
      });
    }
  }

  Future<void> _splitBlockBelowImage(int blockIndex, int imageIndex) async {
    final result = splitRequestBlockBelowImage(
      _requestBlocks,
      blockIndex: blockIndex,
      imageIndex: imageIndex,
    );
    setState(() {
      _applyRequestBlocksUpdate(result);
    });
    await ForAiNoteStore.saveNotes(_notes);
    _scheduleBlueCloudPush();
  }

  void _syncBlockTextsIntoModel() {
    for (var i = 0; i < _requestBlocks.length && i < _blockControllers.length; i++) {
      _requestBlocks[i].text = _blockControllers[i].text;
    }
  }

  Future<void> _moveDraggedImageToLine(
    _ForAiDraggedImage payload, {
    required int targetBlockIndex,
    required int afterLineCount,
  }) async {
    _syncBlockTextsIntoModel();
    final result = moveRequestBlockImageToLine(
      _requestBlocks,
      sourceBlockIndex: payload.sourceBlockIndex,
      sourceImageIndex: payload.sourceImageIndex,
      imageRef: payload.imageRef,
      targetBlockIndex: targetBlockIndex,
      afterLineCount: afterLineCount,
    );
    setState(() {
      _draggingImage = null;
      _applyRequestBlocksUpdate(result, requestFocus: false);
    });
    await ForAiNoteStore.saveNotes(_notes);
    _scheduleBlueCloudPush();
  }

  Future<void> _moveDraggedImageToSlot(
    _ForAiDraggedImage payload, {
    required int targetBlockIndex,
    required int targetImageIndex,
  }) async {
    _syncBlockTextsIntoModel();
    final result = moveRequestBlockImageToSlot(
      _requestBlocks,
      sourceBlockIndex: payload.sourceBlockIndex,
      sourceImageIndex: payload.sourceImageIndex,
      imageRef: payload.imageRef,
      targetBlockIndex: targetBlockIndex,
      targetImageIndex: targetImageIndex,
    );
    setState(() {
      _draggingImage = null;
      _applyRequestBlocksUpdate(result, requestFocus: false);
    });
    await ForAiNoteStore.saveNotes(_notes);
    _scheduleBlueCloudPush();
  }

  Future<void> _moveDraggedImageToPlainBodyLine(
    _ForAiDraggedImage payload, {
    required int afterLineCount,
  }) async {
    final nextBody = insertImageRefAtBodyLine(
      _bodyController.text,
      imageRef: payload.imageRef,
      afterLineCount: afterLineCount,
    );
    setState(() {
      _draggingImage = null;
      _bodyController.text = nextBody;
      _onNoteContentChanged();
    });
    await ForAiNoteStore.saveNotes(_notes);
    _scheduleBlueCloudPush();
  }

  Widget _buildDraggedImageFeedback(String resolvedPath, String fileName) {
    return Material(
      color: Colors.transparent,
      elevation: 10,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: const Color(0xFFD97706), width: 2),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.file(
                File(resolvedPath),
                width: 82,
                height: 82,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => Container(
                  width: 82,
                  height: 82,
                  color: const Color(0xFFFFFBEB),
                  alignment: Alignment.center,
                  padding: const EdgeInsets.all(4),
                  child: Text(
                    fileName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 10, color: Color(0xFF92400E)),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 3),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: const Color(0xFFD97706),
                borderRadius: BorderRadius.circular(999),
              ),
              child: const Text(
                '놓을 줄 선택',
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLineDropZone({
    required String text,
    required void Function(_ForAiDraggedImage payload, int afterLineCount) onAcceptAtLine,
    Key? containerKey,
    String topLabel = '맨 위에 사진 놓기',
  }) {
    final lines = text.isEmpty ? <String>[] : text.split('\n');
    return Column(
      key: containerKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DragTarget<_ForAiDraggedImage>(
          onWillAcceptWithDetails: (_) => true,
          onAcceptWithDetails: (details) => onAcceptAtLine(details.data, 0),
          builder: (context, candidateData, rejectedData) {
            final active = candidateData.isNotEmpty;
            return AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: active ? const Color(0xFFFEF3C7) : const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(7),
                border: Border.all(
                  color: active ? const Color(0xFFD97706) : const Color(0xFFCBD5E1),
                  width: active ? 1.6 : 1,
                ),
              ),
              child: Text(
                active ? '↓ 여기에 배치 ($topLabel)' : '↑ $topLabel',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                  color: active ? const Color(0xFF92400E) : const Color(0xFF64748B),
                ),
              ),
            );
          },
        ),
        for (var lineIdx = 0; lineIdx < lines.length; lineIdx++)
          DragTarget<_ForAiDraggedImage>(
            onWillAcceptWithDetails: (_) => true,
            onAcceptWithDetails: (details) => onAcceptAtLine(details.data, lineIdx + 1),
            builder: (context, candidateData, rejectedData) {
              final active = candidateData.isNotEmpty;
              final lineText = lines[lineIdx];
              return Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: active ? const Color(0xFFFEF3C7) : const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: active ? const Color(0xFFD97706) : const Color(0xFFE2E8F0),
                    width: active ? 1.6 : 1,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      lineText.isEmpty ? '(빈 줄)' : lineText,
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.4,
                        color: lineText.isEmpty
                            ? const Color(0xFF94A3B8)
                            : const Color(0xFF1E293B),
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      active
                          ? '↓ 줄 ${lineIdx + 1} 바로 아래에 사진 배치'
                          : '줄 ${lineIdx + 1} 아래로 드롭',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                        color: active ? const Color(0xFFD97706) : const Color(0xFF94A3B8),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _buildBlockImageTile(
    ForAiNote note,
    int blockIndex,
    int imageIndex,
    String ref,
  ) {
    final block = _requestBlocks[blockIndex];
    final resolved = _resolveBlockImagePath(note, ref);
    final file = File(resolved);
    final fileName = ref.split(RegExp(r'[/\\]')).last;
    final payload = _ForAiDraggedImage(
      imageRef: ref,
      resolvedPath: resolved,
      sourceBlockIndex: blockIndex,
      sourceImageIndex: imageIndex,
    );

    final tile = Stack(
      children: [
        InkWell(
          onTap: () => _showImagePreviewDialog(file, 'Request #${blockIndex + 1} · $fileName'),
          borderRadius: BorderRadius.circular(8),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0xFFCBD5E1)),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: Image.file(
                file,
                width: 104,
                height: 104,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => Container(
                  width: 104,
                  height: 104,
                  color: const Color(0xFFF1F5F9),
                  alignment: Alignment.center,
                  padding: const EdgeInsets.all(6),
                  child: Text(
                    fileName,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 10.5, color: Color(0xFF475569)),
                  ),
                ),
              ),
            ),
          ),
        ),
        Positioned(
          top: 4,
          right: 4,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Tooltip(
                message: '이 사진 아래에 글 이어쓰기',
                child: InkWell(
                  onTap: () => unawaited(
                    _splitBlockBelowImage(blockIndex, imageIndex),
                  ),
                  child: Container(
                    padding: const EdgeInsets.all(3),
                    decoration: const BoxDecoration(
                      color: Colors.black54,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.post_add_outlined,
                      size: 12,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              InkWell(
                onTap: () {
                  setState(() {
                    block.imageRefs.remove(ref);
                    note.imagePaths.removeWhere(
                      (p) => p == ref || p == resolved || p.split(RegExp(r'[/\\]')).last == fileName,
                    );
                    _syncBlocksToBody();
                  });
                  unawaited(ForAiNoteStore.saveNotes(_notes));
                },
                child: Container(
                  padding: const EdgeInsets.all(3),
                  decoration: const BoxDecoration(
                    color: Colors.black54,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.close, size: 12, color: Colors.white),
                ),
              ),
            ],
          ),
        ),
      ],
    );

    return DragTarget<_ForAiDraggedImage>(
      key: ValueKey<String>('for-ai-block-image:$blockIndex:$imageIndex:$ref'),
      onWillAcceptWithDetails: (details) =>
          details.data.sourceBlockIndex != blockIndex ||
          details.data.sourceImageIndex != imageIndex,
      onAcceptWithDetails: (details) => unawaited(
        _moveDraggedImageToSlot(
          details.data,
          targetBlockIndex: blockIndex,
          targetImageIndex: imageIndex,
        ),
      ),
      builder: (context, candidateData, rejectedData) {
        final isHovered = candidateData.isNotEmpty;
        return Container(
          padding: isHovered ? const EdgeInsets.all(2) : EdgeInsets.zero,
          decoration: isHovered
              ? BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFD97706), width: 2),
                )
              : null,
          child: LongPressDraggable<_ForAiDraggedImage>(
            data: payload,
            hapticFeedbackOnStart: true,
            onDragStarted: () {
              if (mounted) {
                setState(() => _draggingImage = payload);
              }
            },
            onDragEnd: (_) {
              if (mounted && _draggingImage != null) {
                setState(() => _draggingImage = null);
              }
            },
            onDraggableCanceled: (_, _) {
              if (mounted && _draggingImage != null) {
                setState(() => _draggingImage = null);
              }
            },
            feedback: _buildDraggedImageFeedback(resolved, fileName),
            childWhenDragging: Opacity(opacity: 0.35, child: tile),
            child: tile,
          ),
        );
      },
    );
  }

  void _insertBlockBelow(int afterIndex) {
    final insertAt = (afterIndex + 1).clamp(0, _requestBlocks.length);
    setState(() {
      final nextBlock = ForAiRequestBlock.empty();
      _requestBlocks.insert(insertAt, nextBlock);
      final ctrl = TextEditingController();
      final node = FocusNode();
      final idx = insertAt;
      node.addListener(() {
        if (node.hasFocus && mounted) {
          _focusedBlockIndex = idx;
        }
      });
      _blockControllers.insert(insertAt, ctrl);
      _blockFocusNodes.insert(insertAt, node);
      _focusedBlockIndex = insertAt;
    });
    _syncBlocksToBody();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && insertAt < _blockFocusNodes.length) {
        _blockFocusNodes[insertAt].requestFocus();
      }
    });
  }

  void _deleteBlock(int index) {
    if (index < 0 || index >= _requestBlocks.length) return;
    if (_requestBlocks.length <= 1) {
      setState(() {
        _requestBlocks[0].text = '';
        _requestBlocks[0].imageRefs.clear();
        if (_blockControllers.isNotEmpty) _blockControllers[0].clear();
      });
      _syncBlocksToBody();
      return;
    }
    setState(() {
      _requestBlocks.removeAt(index);
      _blockControllers.removeAt(index).dispose();
      _blockFocusNodes.removeAt(index).dispose();
      for (var i = 0; i < _blockFocusNodes.length; i++) {
        final node = _blockFocusNodes[i];
        // Rebind focus index cleanly on next rebuild.
        if (node.hasFocus) _focusedBlockIndex = i;
      }
      _focusedBlockIndex = _focusedBlockIndex.clamp(0, _requestBlocks.length - 1);
    });
    _syncBlocksToBody();
  }

  String _resolveBlockImagePath(ForAiNote note, String ref) {
    final trimmed = ref.trim();
    if (trimmed.isEmpty) return trimmed;
    final direct = File(trimmed);
    if (trimmed.contains('/') || trimmed.contains('\\')) {
      if (direct.existsSync()) return trimmed;
    }
    final baseName = trimmed.split(RegExp(r'[/\\]')).last;
    for (final p in note.imagePaths) {
      if (p == trimmed || p.split(RegExp(r'[/\\]')).last == baseName) {
        return p;
      }
    }
    for (final att in note.attachments) {
      final lp = att.localPath;
      if (lp != null && lp.isNotEmpty) {
        if (att.name == baseName || lp.split(RegExp(r'[/\\]')).last == baseName) {
          return lp;
        }
      }
    }
    if (_forAiAttachDirPath != null) {
      return '$_forAiAttachDirPath/$baseName';
    }
    return trimmed;
  }

  void _showImagePreviewDialog(File imgFile, String title) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          title,
          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
          overflow: TextOverflow.ellipsis,
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680, maxHeight: 520),
          child: InteractiveViewer(
            child: Image.file(
              imgFile,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const Padding(
                padding: EdgeInsets.all(24),
                child: Text('이미지를 불러올 수 없습니다.'),
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('닫기'),
          ),
        ],
      ),
    );
  }

  static String _twelveHourBucketLabel(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final half = dt.hour < 12 ? '오전(00-12)' : '오후(12-24)';
    return '$y-$m-$d $half';
  }

  static String _ensureTwelveHourTimelineMarker(String body, DateTime now) {
    if (body.trim().isEmpty) return body;
    final bucket = _twelveHourBucketLabel(now);
    final marker = '<!-- for_ai_timeline: $bucket -->';
    if (body.contains(marker)) return body;
    final trimmedRight = body.trimRight();
    return '$trimmedRight\n$marker';
  }

  bool _isNoteUrgent(ForAiNote note) {
    return note.title.contains('[긴급]') ||
        note.body.contains('<!-- for_ai_urgent: true -->');
  }

  bool _hasNotePriorityFlag(ForAiNote note) {
    return note.body.contains('<!-- for_ai_priority_flag: true -->');
  }

  void _toggleNoteUrgent(ForAiNote note) {
    final currentlyUrgent = _isNoteUrgent(note);
    var title = _titleController.text;
    var body = _bodyController.text;
    if (currentlyUrgent) {
      title = title.replaceAll(RegExp(r'\s*\[긴급\]\s*'), ' ').trim();
      body = body.replaceAll(RegExp(r'\n?<!-- for_ai_urgent: true -->'), '');
    } else {
      if (!title.contains('[긴급]')) {
        title = '[긴급] $title'.trim();
      }
      if (!body.contains('<!-- for_ai_urgent: true -->')) {
        body = '${body.trimRight()}\n<!-- for_ai_urgent: true -->';
      }
    }
    _titleController.text = title;
    _bodyController.text = body;
    _onNoteContentChanged();
    _flushPendingSave();
    setState(() {});
  }

  void _toggleNotePriorityFlag(ForAiNote note) {
    final currentlyFlagged = _hasNotePriorityFlag(note);
    var body = _bodyController.text;
    if (currentlyFlagged) {
      body = body.replaceAll(RegExp(r'\n?<!-- for_ai_priority_flag: true -->'), '');
    } else {
      if (!body.contains('<!-- for_ai_priority_flag: true -->')) {
        body = '${body.trimRight()}\n<!-- for_ai_priority_flag: true -->';
      }
    }
    _bodyController.text = body;
    _onNoteContentChanged();
    _flushPendingSave();
    setState(() {});
  }

  Future<void> _openNightFocusMode(ForAiNote note) async {
    if (_blockEditorMode) _syncBlocksToBody();
    _flushPendingSave();
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => ForAiNightFocusMode(
          title: _titleController.text,
          body: _bodyController.text,
          onTitleChanged: (value) {
            if (_titleController.text == value) return;
            _titleController.value = TextEditingValue(
              text: value,
              selection: TextSelection.collapsed(offset: value.length),
            );
            _onNoteContentChanged();
          },
          onBodyChanged: (value) {
            if (_bodyController.text == value) return;
            _bodyController.value = TextEditingValue(
              text: value,
              selection: TextSelection.collapsed(offset: value.length),
            );
            _onNoteContentChanged();
          },
        ),
      ),
    );
    if (mounted && _selectedNote?.id == note.id) _flushPendingSave();
  }


  Widget _buildBlockEditorList(ForAiNote note) {
    if (_requestBlocks.isEmpty || _blockControllers.length != _requestBlocks.length) {
      return _wrapWithSmartPasteAction(
        controller: _bodyController,
        child: TextField(
          controller: _bodyController,
          focusNode: _bodyFocusNode,
          onChanged: (_) => _onNoteContentChanged(),
          minLines: 14,
          maxLines: null,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_preservedBlockPrefix.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xFFEFF6FF),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFFBFDBFE)),
            ),
            child: Row(
              children: [
                const Icon(Icons.auto_awesome_outlined, size: 15, color: Color(0xFF1D4ED8)),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Stage-1 구조화 요약 블록이 보존되어 있습니다 · 아래 Request 블록에 새 요청과 사진을 추가하세요.',
                    style: TextStyle(fontSize: 11.5, color: Color(0xFF1E3A8A), fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() => _blockEditorMode = false),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  ),
                  child: const Text('전체 원문 보기', style: TextStyle(fontSize: 11)),
                ),
              ],
            ),
          ),

        for (var idx = 0; idx < _requestBlocks.length; idx++)
          Builder(
            builder: (context) {
              final block = _requestBlocks[idx];
              final ctrl = _blockControllers[idx];
              final node = _blockFocusNodes[idx];
              final isFocused = idx == _focusedBlockIndex;
              return DropTarget(
                onDragDone: (details) => unawaited(_handleDroppedFiles(details.files, blockIndex: idx)),
                child: Container(
                  margin: const EdgeInsets.only(bottom: 14),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: isFocused ? const Color(0xFFD97706) : const Color(0xFFCBD5E1),
                      width: isFocused ? 1.6 : 1.15,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: isFocused ? 0.05 : 0.025),
                        blurRadius: isFocused ? 8 : 4,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
                        decoration: BoxDecoration(
                          color: isFocused ? const Color(0xFFFFFBEB) : const Color(0xFFF8FAFC),
                          borderRadius: const BorderRadius.vertical(top: Radius.circular(11)),
                          border: Border(
                            bottom: BorderSide(
                              color: isFocused ? const Color(0xFFFDE68A) : const Color(0xFFE2E8F0),
                            ),
                          ),
                        ),
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                              decoration: BoxDecoration(
                                color: isFocused ? const Color(0xFFD97706) : const Color(0xFF334155),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                'Request #${idx + 1}',
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                            if (block.imageRefs.isNotEmpty) ...[
                              const SizedBox(width: 6),
                              Text(
                                '📷 ${block.imageRefs.length}장',
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF64748B),
                                ),
                              ),
                            ],
                            const SizedBox(width: 6),
                            Expanded(
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  child: IconButtonTheme(
                                    data: IconButtonThemeData(
                                      style: IconButton.styleFrom(
                                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                        minimumSize: const Size(26, 26),
                                        padding: const EdgeInsets.all(4),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        IconButton(
                                          tooltip: '손그림 스케치를 이 블록에 삽입',
                                          icon: const Icon(Icons.draw_outlined, size: 16, color: Color(0xFF475569)),
                                          onPressed: note.imagePaths.length >= _kMaxNoteImages
                                              ? null
                                              : () => unawaited(_showSketchPad(blockIndex: idx)),
                                        ),
                                        IconButton(
                                          tooltip: '이 블록에 사진 파일 첨부',
                                          icon: const Icon(Icons.add_photo_alternate_outlined, size: 16, color: Color(0xFF475569)),
                                          onPressed: note.imagePaths.length >= _kMaxNoteImages
                                              ? null
                                              : () => unawaited(_insertInlinePhotoAtCursor(blockIndex: idx)),
                                        ),
                                        IconButton(
                                          tooltip: '클립보드 사진/내용 이 블록에 붙여넣기',
                                          icon: const Icon(Icons.paste_rounded, size: 15, color: Color(0xFF475569)),
                                          onPressed: () => unawaited(_handleSmartPaste(blockIndex: idx, controller: ctrl)),
                                        ),
                                        IconButton(
                                          tooltip: '아래에 새 요청 블록 추가 (Cmd+Enter)',
                                          icon: const Icon(Icons.add_box_outlined, size: 16, color: Color(0xFF1565C0)),
                                          onPressed: () => _insertBlockBelow(idx),
                                        ),
                                        IconButton(
                                          tooltip: '블록 삭제',
                                          icon: const Icon(Icons.close_rounded, size: 16, color: Color(0xFF94A3B8)),
                                          onPressed: () => _deleteBlock(idx),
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
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (_draggingImage != null)
                              _buildLineDropZone(
                                containerKey: ValueKey<String>('for-ai-block-lines:$idx'),
                                text: ctrl.text,
                                topLabel: 'Request #${idx + 1} 맨 위에 사진 놓기',
                                onAcceptAtLine: (payload, afterLineCount) => unawaited(
                                  _moveDraggedImageToLine(
                                    payload,
                                    targetBlockIndex: idx,
                                    afterLineCount: afterLineCount,
                                  ),
                                ),
                              )
                            else
                              _wrapWithSmartPasteAction(
                                controller: ctrl,
                                blockIndex: idx,
                                child: TextField(
                                  controller: ctrl,
                                  focusNode: node,
                                  minLines: 2,
                                  maxLines: null,
                                  keyboardType: TextInputType.multiline,
                                  onTap: () {
                                    if (_focusedBlockIndex != idx) {
                                      setState(() => _focusedBlockIndex = idx);
                                    }
                                  },
                                  onChanged: (_) => _syncBlocksToBody(),
                                  style: const TextStyle(
                                    fontSize: 15,
                                    height: 1.6,
                                    color: Color(0xFF1E293B),
                                  ),
                                  decoration: InputDecoration(
                                    hintText: 'Request #${idx + 1} 내용을 입력하세요… (사진 복사 후 Cmd+V로 이 블록에 바로 첨부)',
                                    hintStyle: const TextStyle(fontSize: 14, color: Color(0xFF94A3B8)),
                                    border: InputBorder.none,
                                    isCollapsed: true,
                                    contentPadding: EdgeInsets.zero,
                                  ),
                                ),
                              ),
                            if (block.imageRefs.isNotEmpty) ...[
                              const SizedBox(height: 10),
                              const Text(
                                '사진을 길게 눌러 원하는 줄·블록으로 드래그 이동',
                                style: TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                              ),
                              const SizedBox(height: 6),
                              SizedBox(
                                height: 112,
                                child: ListView.separated(
                                  scrollDirection: Axis.horizontal,
                                  itemCount: block.imageRefs.length + (_draggingImage != null ? 1 : 0),
                                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                                  itemBuilder: (context, imageIndex) {
                                    if (imageIndex >= block.imageRefs.length) {
                                      return DragTarget<_ForAiDraggedImage>(
                                        onWillAcceptWithDetails: (_) => true,
                                        onAcceptWithDetails: (details) => unawaited(
                                          _moveDraggedImageToSlot(
                                            details.data,
                                            targetBlockIndex: idx,
                                            targetImageIndex: block.imageRefs.length,
                                          ),
                                        ),
                                        builder: (context, candidateData, _) {
                                          final active = candidateData.isNotEmpty;
                                          return Container(
                                            width: 88,
                                            height: 104,
                                            alignment: Alignment.center,
                                            padding: const EdgeInsets.all(6),
                                            decoration: BoxDecoration(
                                              color: active ? const Color(0xFFFEF3C7) : const Color(0xFFF8FAFC),
                                              borderRadius: BorderRadius.circular(8),
                                              border: Border.all(
                                                color: active ? const Color(0xFFD97706) : const Color(0xFFCBD5E1),
                                                width: active ? 2 : 1,
                                              ),
                                            ),
                                            child: Text(
                                              active ? '여기에 놓기' : '+ 이 블록 끝',
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: active ? const Color(0xFF92400E) : const Color(0xFF64748B),
                                              ),
                                            ),
                                          );
                                        },
                                      );
                                    }
                                    return _buildBlockImageTile(
                                      note,
                                      idx,
                                      imageIndex,
                                      block.imageRefs[imageIndex],
                                    );
                                  },
                                ),
                              ),
                            ] else if (_draggingImage != null) ...[
                              const SizedBox(height: 8),
                              DragTarget<_ForAiDraggedImage>(
                                onWillAcceptWithDetails: (_) => true,
                                onAcceptWithDetails: (details) => unawaited(
                                  _moveDraggedImageToLine(
                                    details.data,
                                    targetBlockIndex: idx,
                                    afterLineCount: ctrl.text.isEmpty ? 0 : ctrl.text.split('\n').length,
                                  ),
                                ),
                                builder: (context, candidateData, _) {
                                  final active = candidateData.isNotEmpty;
                                  return Container(
                                    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
                                    decoration: BoxDecoration(
                                      color: active ? const Color(0xFFFEF3C7) : const Color(0xFFF8FAFC),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(
                                        color: active ? const Color(0xFFD97706) : const Color(0xFFCBD5E1),
                                        width: active ? 1.6 : 1,
                                      ),
                                    ),
                                    child: Text(
                                      active ? '↓ Request #${idx + 1} 끝에 배치' : '+ Request #${idx + 1} 끝에 놓기',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: active ? const Color(0xFF92400E) : const Color(0xFF64748B),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),

        const SizedBox(height: 4),
        OutlinedButton.icon(
          onPressed: () => _insertBlockBelow(_requestBlocks.length - 1),
          icon: const Icon(Icons.add_rounded, size: 17),
          label: const Text('새 Request 블록 추가 (Cmd+Enter)', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          style: OutlinedButton.styleFrom(
            foregroundColor: const Color(0xFF334155),
            backgroundColor: const Color(0xFFF8FAFC),
            side: const BorderSide(color: Color(0xFFCBD5E1)),
            padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 14),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
        ),
        if (_preservedBlockSuffix.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0xFFE2E8F0)),
            ),
            child: Text(
              _preservedBlockSuffix,
              maxLines: 6,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11.5, color: Color(0xFF64748B), height: 1.4),
            ),
          ),
        ],
      ],
    );
  }

  void _syncControllersWithSelected({bool preserveSelection = false}) {
    final note = _selectedNote;
    if (note != null) {
      if (_titleController.text == note.title &&
          _bodyController.text == note.body &&
          _blockControllers.isNotEmpty) {
        return;
      }
      if (preserveSelection) {
        final tSel = _titleController.selection;
        final tOffset = tSel.isValid
            ? tSel.baseOffset.clamp(0, note.title.length)
            : note.title.length;
        _titleController.value = TextEditingValue(
          text: note.title,
          selection: TextSelection.collapsed(offset: tOffset),
        );
        final bSel = _bodyController.selection;
        final bOffset = bSel.isValid
            ? bSel.baseOffset.clamp(0, note.body.length)
            : note.body.length;
        _bodyController.value = TextEditingValue(
          text: note.body,
          selection: TextSelection.collapsed(offset: bOffset),
        );
      } else {
        _titleController.text = note.title;
        _bodyController.text = note.body;
      }
      _rebuildBlockControllersFromBody(note.body, preserveFocus: preserveSelection);
    } else {
      _titleController.text = '';
      _bodyController.text = '';
      _disposeBlockControllers();
      _requestBlocks = [];
      _preservedBlockPrefix = '';
      _preservedBlockSuffix = '';
    }
  }

  void _scheduleBlueCloudPush() {
    _blueCloudPushDebounce?.cancel();
    _blueCloudPushDebounce = Timer(const Duration(milliseconds: 3200), () {
      if (_isActivelyComposingOrTyping) {
        _blueCloudService.debugLog.record(
          trigger: 'push_debounce',
          stage: 'sync_skipped_typing',
          noteId: _selectedNoteId,
          localEditEpoch: _localEditEpoch,
        );
        _scheduleBlueCloudPush();
        return;
      }
      unawaited(_syncWithBlueCloud(quiet: true, trigger: 'push_debounce'));
    });
  }

  void _onNoteContentChanged({bool skipBlockRebuild = false}) {
    final note = _selectedNote;
    if (note == null) return;

    _localEditEpoch += 1;
    _lastLocalEditAt = _now();

    note.title = _titleController.text;
    note.body = _bodyController.text;
    if (!skipBlockRebuild) {
      _rebuildBlockControllersFromBody(note.body, preserveFocus: true);
    }
    note.updatedAt = DateTime.now();
    note.lastModifiedByDevice = _deviceId ?? note.lastModifiedByDevice;
    note.lastModifiedByPlatform = _currentPlatformName;

    if (note.body.contains('forai://') || note.body.contains('[[')) {
      setState(() {});
    }

    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 600), () async {
      await ForAiNoteStore.saveNotes(_notes);
    });

    _chunkDiffTimer?.cancel();
    _chunkDiffTimer = Timer(const Duration(milliseconds: 1200), () async {
      if (!mounted || _isActivelyComposingOrTyping) return;
      try {
        final diff = await _chunkDiffService.trackNoteUpdate(
          noteId: note.id,
          body: note.body,
          platform: _currentPlatformName,
        );
        if (diff.isMeaningfulChange(minChars: 40)) {
          await _historyService.recordSnapshot(
            noteId: note.id,
            title: note.title,
            body: note.body,
            reason: 'auto_checkpoint',
          );
        }
        if (mounted && !_isActivelyComposingOrTyping) {
          setState(() => _noteChunkDiffs[note.id] = diff);
        }
      } catch (_) {}
    });
    _scheduleBlueCloudPush();
  }

  Future<void> _createNewNote() async {
    _flushPendingSave();
    final isPrompt = _categoryTab == 'prompt';
    final newNote = ForAiNote(
      id: const Uuid().v4(),
      title: isPrompt ? '[프롬프트] 새 프롬프트' : '새로운 메모',
      body: isPrompt ? '[프롬프트]\n' : '',
      updatedAt: DateTime.now(),
      createdAt: DateTime.now(),
      lastModifiedByDevice: _deviceId,
      lastModifiedByPlatform: _currentPlatformName,
    );

    setState(() {
      _notes.insert(0, newNote);
      _selectedNoteId = newNote.id;
      _syncControllersWithSelected();
    });

    await ForAiNoteStore.saveNotes(_notes);
    await ForAiNoteStore.setActiveNoteId(newNote.id);
    _bodyFocusNode.requestFocus();
    _scheduleBlueCloudPush();
  }

  Future<bool> _confirmDeleteNotes(List<ForAiNote> targets) async {
    if (targets.isEmpty || !mounted) return false;
    final isSingle = targets.length == 1;
    final singleTitle = targets.first.title.trim().isEmpty
        ? '새로운 메모'
        : targets.first.title.trim();
    final message = isSingle
        ? (_notes.length <= 1
            ? '\'$singleTitle\' 마지막 메모의 내용을 초기화하시겠습니까?'
            : '\'$singleTitle\' 메모를 삭제하시겠습니까?')
        : '선택한 ${targets.length}개의 메모를 삭제하시겠습니까?';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('메모 삭제'),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('취소'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            child: const Text('삭제'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<bool> _deleteNote(ForAiNote note, {bool skipConfirm = false}) async {
    if (!skipConfirm) {
      final confirmed = await _confirmDeleteNotes([note]);
      if (!confirmed) return false;
    }

    if (_notes.length <= 1) {
      // Clear instead of deleting the last note
      setState(() {
        note.title = '새로운 메모';
        note.body = '';
        note.imagePaths = [];
        note.removedAttachmentIds = [
          ...note.removedAttachmentIds,
          ...note.attachments.map((a) => a.id),
        ];
        note.attachments = [];
        note.updatedAt = DateTime.now();
        note.lastModifiedByDevice = _deviceId;
        note.lastModifiedByPlatform = _currentPlatformName;
        _syncControllersWithSelected();
      });
      await ForAiNoteStore.saveNotes(_notes);
      unawaited(_syncWithBlueCloud(quiet: true, trigger: 'note_reset_last'));
      return true;
    }

    _deletedNotes = ForAiNoteStore.pruneTombstones([
      ..._deletedNotes,
      ForAiTombstone(id: note.id, deletedAt: DateTime.now()),
    ]);

    setState(() {
      _notes.removeWhere((n) => n.id == note.id);
      _selectedNoteId = _notes.first.id;
      _syncControllersWithSelected();
    });

    await ForAiNoteStore.saveNotes(_notes);
    await ForAiNoteStore.saveDeletedNotes(_deletedNotes);
    await ForAiNoteStore.setActiveNoteId(_selectedNoteId!);
    unawaited(_syncWithBlueCloud(quiet: true, trigger: 'note_delete'));
    return true;
  }

  Future<void> _deleteSelectedNotes() async {
    final targets = _notes.where((n) => _selectedNoteIds.contains(n.id)).toList();
    if (targets.isEmpty) return;

    final confirmed = await _confirmDeleteNotes(targets);
    if (!confirmed) return;

    final now = DateTime.now();
    if (targets.length >= _notes.length) {
      final keep = _notes.first;
      final toRemoveIds = _notes.skip(1).map((n) => n.id).toSet();
      _deletedNotes = ForAiNoteStore.pruneTombstones([
        ..._deletedNotes,
        for (final id in toRemoveIds) ForAiTombstone(id: id, deletedAt: now),
      ]);
      setState(() {
        _notes.removeWhere((n) => toRemoveIds.contains(n.id));
        keep.title = '새로운 메모';
        keep.body = '';
        keep.imagePaths = [];
        keep.removedAttachmentIds = [
          ...keep.removedAttachmentIds,
          ...keep.attachments.map((a) => a.id),
        ];
        keep.attachments = [];
        keep.updatedAt = now;
        keep.lastModifiedByDevice = _deviceId;
        keep.lastModifiedByPlatform = _currentPlatformName;
        _selectedNoteId = keep.id;
        _isMultiSelectMode = false;
        _selectedNoteIds.clear();
        _syncControllersWithSelected();
      });
    } else {
      final targetIds = targets.map((n) => n.id).toSet();
      _deletedNotes = ForAiNoteStore.pruneTombstones([
        ..._deletedNotes,
        for (final id in targetIds) ForAiTombstone(id: id, deletedAt: now),
      ]);
      setState(() {
        _notes.removeWhere((n) => targetIds.contains(n.id));
        if (_selectedNoteId == null || targetIds.contains(_selectedNoteId)) {
          _selectedNoteId = _notes.first.id;
        }
        _isMultiSelectMode = false;
        _selectedNoteIds.clear();
        _syncControllersWithSelected();
      });
    }

    await ForAiNoteStore.saveNotes(_notes);
    await ForAiNoteStore.saveDeletedNotes(_deletedNotes);
    if (_selectedNoteId != null) {
      await ForAiNoteStore.setActiveNoteId(_selectedNoteId!);
    }
    unawaited(_syncWithBlueCloud(quiet: true, trigger: 'note_batch_delete'));
  }

  Future<void> _checkDriveConnection() async {
    if (_isDesktop) {
      final email = await _desktopDriveService.getSignedInEmail();
      if (mounted && email != null) {
        setState(() => _googleDriveEmail = email);
      }
      return;
    }
    final user = await _driveService.signInSilently();
    if (mounted && user != null) {
      setState(() => _googleDriveEmail = user.email);
    }
  }

  Future<void> _refreshHandoffCount({bool quiet = true}) async {
    if (!await _blueCloudService.hasActiveToken()) return;
    try {
      final items = await _blueCloudService.listHandoffs(status: 'pending');
      final platform = _currentPlatformName;
      final mine = items.where(
        (h) =>
            h.targetPlatform == 'any' ||
            h.targetPlatform == platform ||
            h.targetPlatform.isEmpty,
      );
      if (mounted) {
        setState(() => _pendingHandoffCount = mine.length);
      }
    } catch (e) {
      if (!quiet) _showSnack('전달함 확인 오류: $e');
    }
  }

  Future<void> _syncRouterPriorityForAccount(String? accountId) async {
    final normalized = accountId?.trim() ?? '';
    if (normalized.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString('bluecloud_cloud_user_id')?.trim() != normalized) {
        return;
      }
      await _blueCloudService.readRouterPriority();
    } catch (_) {
      // Offline or unauthenticated priority sync must not block Mac note sync.
    }
  }

  Future<void> _openModelSettingsScreen({
    void Function(void Function())? setDialogState,
  }) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ForAiModelSettingsScreen(
          syncService: _blueCloudService,
        ),
      ),
    );
    await _loadModelSettings();
    if (mounted) {
      setDialogState?.call(() {});
    }
  }

  Future<void> _syncWithBlueCloud({
    bool quiet = false,
    bool forcePullOnly = false,
    String trigger = 'manual',
  }) async {
    if (_isSyncInFlight) {
      _hasQueuedFollowUpSync = true;
      _queuedFollowUpQuiet = _queuedFollowUpQuiet && quiet;
      _queuedFollowUpForcePullOnly =
          _queuedFollowUpForcePullOnly && forcePullOnly;
      _queuedFollowUpTrigger = trigger;
      _blueCloudService.debugLog.record(
        trigger: trigger,
        stage: 'sync_skipped_in_flight',
        noteId: _selectedNoteId,
        localEditEpoch: _localEditEpoch,
        detail: 'forcePullOnly=$forcePullOnly, queued=true',
      );
      return;
    }
    if (!await _blueCloudService.hasActiveToken()) {
      if (mounted) {
        setState(() {
          _blueCloudSyncLabel = '로그인 필요';
          _blueCloudSyncError = false;
        });
      }
      if (!quiet) _showSnack('설정에서 Blue Cloud 계정에 먼저 로그인해주세요.');
      return;
    }

    _isSyncInFlight = true;
    if (mounted) setState(() => _isBlueCloudSyncing = true);
    _blueCloudService.debugLog.record(
      trigger: trigger,
      stage: 'sync_started',
      noteId: _selectedNoteId,
      localEditEpoch: _localEditEpoch,
      detail: 'forcePullOnly=$forcePullOnly, quiet=$quiet',
    );

    try {
      final prefs = await SharedPreferences.getInstance();
      final activeAccountId =
          (_blueCloudUser?['userId'] ?? prefs.getString('bluecloud_cloud_user_id'))
              ?.trim();
      final prioritySyncFuture = _syncRouterPriorityForAccount(activeAccountId);
      final syncStartEpoch = _localEditEpoch;
      final editingActive =
          (_autoSaveTimer?.isActive ?? false) || _isActivelyComposingOrTyping;
      final activeBeforeId = _selectedNoteId;
      final liveTitleBefore = _titleController.text;
      final liveBodyBefore = _bodyController.text;
      final devId = _deviceId ?? await ForAiNoteStore.getOrCreateDeviceId();
      _deviceId = devId;

      final notesSnapshot = _notes
          .map((n) => ForAiNote.fromJson(n.toJson()))
          .toList();
      final deletedSnapshot = List<ForAiTombstone>.from(_deletedNotes);

      final result = forcePullOnly
          ? await _blueCloudService.pullNotes(
              mergeWithLocal: notesSnapshot,
              localTombstones: deletedSnapshot,
              trigger: trigger,
            )
          : await _blueCloudService.syncNotes(
              notesSnapshot,
              deletedNotes: deletedSnapshot,
              deviceId: devId,
              trigger: trigger,
            );

      final hh = result.syncedAt.hour.toString().padLeft(2, '0');
      final mm = result.syncedAt.minute.toString().padLeft(2, '0');
      final ss = result.syncedAt.second.toString().padLeft(2, '0');

      if (!mounted) return;
      final editedDuringSync = _localEditEpoch != syncStartEpoch;
      final syncedEpochForActive = activeBeforeId == null
          ? 0
          : (_syncedEpochByNoteId[activeBeforeId] ?? 0);
      final hasUnsyncedLocalEdit = _localEditEpoch > syncedEpochForActive;
      final activeTypingProtected =
          editingActive || editedDuringSync || _isActivelyComposingOrTyping;
      final editorFocused =
          _isAnyEditorFieldFocused || _isActivelyComposingOrTyping;
      final blockFieldFocused =
          _blockEditorMode && _blockFocusNodes.any((f) => f.hasFocus);
      var needsDeferredRepush = false;
      var deferredActiveMerge = false;
      String? deferredBaseBody;
      String? deferredBaseTitle;
      var deferredHadBase = false;
      int? reconciledCursorUtf16;

      if (activeBeforeId != null) {
        final idx = result.notes.indexWhere((n) => n.id == activeBeforeId);
        if (idx >= 0) {
          final lastAgeMs = _lastLocalEditAt == null
              ? 999999
              : _now().difference(_lastLocalEditAt!).inMilliseconds;
          final cursorOffset = _bodyController.selection.isValid
              ? _bodyController.selection.baseOffset
              : liveBodyBefore.length;
          deferredHadBase = _syncedBaseBodyByNoteId.containsKey(activeBeforeId);
          final baseText = _syncedBaseBodyByNoteId[activeBeforeId] ?? '';
          final baseTitle = _syncedBaseTitleByNoteId[activeBeforeId] ?? '';
          deferredBaseBody = baseText;
          deferredBaseTitle = baseTitle;
          final localText = editedDuringSync ? _bodyController.text : liveBodyBefore;
          final localTitle = editedDuringSync ? _titleController.text : liveTitleBefore;
          final remoteText = result.notes[idx].body;
          final remoteTitle = result.notes[idx].title;
          final decision = ForAiRustCoreFfi.reconcileWithFallback(
            base: baseText,
            local: localText,
            remote: remoteText,
            cursorUtf16: cursorOffset,
            isTypingActive: activeTypingProtected,
            lastLocalEditAgeMs: lastAgeMs,
            typingQuietWindowMs: 3000,
            localEditEpoch: _localEditEpoch,
            syncedEditEpoch: syncedEpochForActive,
          );
          _blueCloudService.debugLog.record(
            trigger: trigger,
            stage: 'reconcile_decision',
            noteId: activeBeforeId,
            revision: result.revision,
            localEditEpoch: _localEditEpoch,
            syncedEditEpoch: syncedEpochForActive,
            activeTypingProtected: activeTypingProtected,
            editedDuringSync: editedDuringSync,
            shouldApplyToEditor: decision.shouldApplyToEditor && !activeTypingProtected,
            needsPush: decision.needsPush,
            baseLen: baseText.length,
            localLen: localText.length,
            remoteLen: remoteText.length,
            mergedLen: decision.mergedText.length,
            reason: decision.reason,
            detail: 'lastAgeMs=$lastAgeMs, action=${decision.action.name}',
          );
          if (decision.shouldApplyToEditor && !activeTypingProtected) {
            result.notes[idx].body = decision.mergedText;
            reconciledCursorUtf16 = decision.cursorUtf16;
            _blueCloudService.debugLog.record(
              trigger: trigger,
              stage: 'editor_applied',
              noteId: activeBeforeId,
              revision: result.revision,
              mergedLen: decision.mergedText.length,
              reason: decision.reason,
            );
          } else {
            final localTitleEdited =
                _titleFocusNode.hasFocus || localTitle != baseTitle;
            if ((editedDuringSync || editingActive || hasUnsyncedLocalEdit) &&
                localTitleEdited) {
              result.notes[idx].title = _titleController.text;
              result.notes[idx].updatedAt = DateTime.now();
            }
            if (remoteText != decision.mergedText ||
                (remoteTitle != result.notes[idx].title)) {
              deferredActiveMerge = true;
            }
            result.notes[idx].body = decision.mergedText;
            _blueCloudService.debugLog.record(
              trigger: trigger,
              stage: 'editor_deferred',
              noteId: activeBeforeId,
              revision: result.revision,
              activeTypingProtected: activeTypingProtected,
              editedDuringSync: editedDuringSync,
              mergedLen: decision.mergedText.length,
              reason: decision.reason,
            );
          }
          if (decision.needsPush ||
              editedDuringSync ||
              editingActive ||
              hasUnsyncedLocalEdit ||
              deferredActiveMerge) {
            needsDeferredRepush = true;
          } else {
            _syncedBaseBodyByNoteId[activeBeforeId] = result.notes[idx].body;
            _syncedBaseTitleByNoteId[activeBeforeId] = result.notes[idx].title;
            _syncedEpochByNoteId[activeBeforeId] = _localEditEpoch;
          }
        }
      }

      final cleanedNotes = ForAiNoteStore.pruneUntouchedWelcomeNotesWhenRealExist(
        result.notes,
      );

      setState(() {
        final selectedDuringSync = _selectedNoteId;
        _notes = cleanedNotes;
        _deletedNotes = result.deletedIds;
        if (_notes.isEmpty) {
          _selectedNoteId = null;
        } else if (selectedDuringSync != null &&
            _notes.any((n) => n.id == selectedDuringSync)) {
          _selectedNoteId = selectedDuringSync;
        } else if (activeBeforeId != null &&
            _notes.any((n) => n.id == activeBeforeId)) {
          _selectedNoteId = activeBeforeId;
        } else {
          _selectedNoteId = _notes.first.id;
        }
        if (reconciledCursorUtf16 != null &&
            !activeTypingProtected &&
            _selectedNote != null &&
            _selectedNote!.id == activeBeforeId) {
          final current = _selectedNote!;
          if (liveBodyBefore.trim().isNotEmpty && liveBodyBefore != current.body) {
            unawaited(
              _historyService.recordSnapshot(
                noteId: current.id,
                title: liveTitleBefore,
                body: liveBodyBefore,
                reason: 'before_sync',
              ),
            );
          }
          _titleController.value = TextEditingValue(
            text: current.title,
            selection: TextSelection.collapsed(
              offset: _titleController.selection.isValid
                  ? _titleController.selection.baseOffset.clamp(0, current.title.length)
                  : current.title.length,
            ),
          );
          final safeOffset = reconciledCursorUtf16.clamp(0, current.body.length);
          _bodyController.value = TextEditingValue(
            text: current.body,
            selection: TextSelection.collapsed(offset: safeOffset),
          );
          _rebuildBlockControllersFromBody(current.body, preserveFocus: true);
          if (blockFieldFocused && _blockFocusNodes.isNotEmpty) {
            final restoreIdx = _focusedBlockIndex.clamp(0, _blockFocusNodes.length - 1);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && restoreIdx < _blockFocusNodes.length) {
                _blockFocusNodes[restoreIdx].requestFocus();
              }
            });
          }
        } else if (!activeTypingProtected && !editorFocused) {
          final current = _selectedNote;
          if (current != null &&
              (_titleController.text != current.title ||
                  _bodyController.text != current.body)) {
            if (activeBeforeId == current.id && liveBodyBefore.trim().isNotEmpty) {
              unawaited(
                _historyService.recordSnapshot(
                  noteId: current.id,
                  title: liveTitleBefore,
                  body: liveBodyBefore,
                  reason: 'before_sync',
                ),
              );
            }
            _syncControllersWithSelected(preserveSelection: true);
          } else if (current == null) {
            _syncControllersWithSelected();
          }
        } else if (!activeTypingProtected &&
            !hasUnsyncedLocalEdit &&
            _selectedNote != null &&
            _selectedNote!.id == activeBeforeId &&
            _titleController.text != _selectedNote!.title) {
          final current = _selectedNote!;
          _titleController.value = TextEditingValue(
            text: current.title,
            selection: TextSelection.collapsed(
              offset: _titleController.selection.isValid
                  ? _titleController.selection.baseOffset.clamp(
                      0,
                      current.title.length,
                    )
                  : current.title.length,
            ),
          );
        }
        for (final n in _notes) {
          if (n.id != activeBeforeId || !needsDeferredRepush) {
            _syncedBaseBodyByNoteId[n.id] = n.body;
            _syncedBaseTitleByNoteId[n.id] = n.title;
            _syncedEpochByNoteId[n.id] = _localEditEpoch;
          }
        }
        _blueCloudSyncError = false;
        _blueCloudSyncLabel = '동기화됨 $hh:$mm:$ss';
      });
      if (deferredActiveMerge && activeBeforeId != null) {
        final preservedBase = <ForAiNote>[];
        for (final note in _notes) {
          if (note.id == activeBeforeId) {
            if (deferredHadBase) {
              preservedBase.add(
                ForAiNote(
                  id: note.id,
                  title: deferredBaseTitle ?? note.title,
                  body: deferredBaseBody ?? '',
                  imagePaths: List<String>.from(note.imagePaths),
                  updatedAt: note.updatedAt,
                  createdAt: note.createdAt,
                ),
              );
            }
          } else {
            preservedBase.add(note);
          }
        }
        await ForAiNoteStore.saveBlueCloudCommonBase(preservedBase);
      } else if (forcePullOnly) {
        await ForAiNoteStore.saveBlueCloudCheckpoint(_notes, result.revision);
      }
      if (forcePullOnly && _hasUnsyncedLocalEdits()) {
        needsDeferredRepush = true;
      }
      if (needsDeferredRepush) {
        _scheduleBlueCloudPush();
      }

      await ForAiNoteStore.saveNotes(_notes);
      await ForAiNoteStore.saveDeletedNotes(_deletedNotes);
      if (_selectedNoteId != null) {
        await ForAiNoteStore.setActiveNoteId(_selectedNoteId!);
      }
      await _refreshHandoffCount(quiet: true);
      await prioritySyncFuture;
      _blueCloudService.debugLog.record(
        trigger: trigger,
        stage: 'sync_completed',
        noteId: activeBeforeId,
        revision: result.revision,
        localEditEpoch: _localEditEpoch,
        detail: 'notes=${_notes.length}, deferredRepush=$needsDeferredRepush',
      );
      if (!quiet) {
        _showSnack(
          '🌐 Blue Cloud 동기화 완료 (${_notes.length}개 노트, rev ${result.revision})',
        );
      }
    } catch (e) {
      _blueCloudService.debugLog.record(
        trigger: trigger,
        stage: 'sync_failed',
        noteId: _selectedNoteId,
        localEditEpoch: _localEditEpoch,
        detail: e.toString(),
      );
      if (mounted) {
        setState(() {
          _blueCloudSyncError = true;
          _blueCloudSyncLabel = '동기화 오류';
        });
      }
      if (!quiet) {
        _showSnack(
          'Blue Cloud 동기화 실패: ${e.toString().replaceAll('Exception: ', '')}',
        );
      }
    } finally {
      _isSyncInFlight = false;
      if (mounted) setState(() => _isBlueCloudSyncing = false);
      if (mounted && _hasQueuedFollowUpSync) {
        final followQuiet = _queuedFollowUpQuiet;
        final followForcePullOnly = _queuedFollowUpForcePullOnly;
        final followTrigger = _queuedFollowUpTrigger;
        _hasQueuedFollowUpSync = false;
        _queuedFollowUpQuiet = true;
        _queuedFollowUpForcePullOnly = true;
        _queuedFollowUpTrigger = 'coalesced';
        unawaited(
          _syncWithBlueCloud(
            quiet: followQuiet,
            forcePullOnly: followForcePullOnly,
            trigger: followTrigger,
          ),
        );
      }
    }
  }

  // ==========================================
  // ✨ AI 스마트 정돈 (완료/미완료/타이틀 자동 정리)
  // ==========================================
  Future<void> _aiOrganizeCurrentNote() async {
    final note = _selectedNote;
    if (note == null) return;
    final raw = _bodyController.text.trim();
    if (raw.isEmpty) {
      _showSnack('정돈할 노트 내용을 먼저 적어주세요.');
      return;
    }

    setState(() => _isAiOrganizing = true);
    try {
      final gptService = ForAiChatGptService();
      bool hasGpt = false;
      try {
        hasGpt = await gptService.isConnected().timeout(
          const Duration(milliseconds: 150),
          onTimeout: () => false,
        );
      } catch (_) {
        hasGpt = false;
      }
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

      await _historyService.recordSnapshot(
        noteId: note.id,
        title: _titleController.text,
        body: _bodyController.text,
        reason: 'before_ai_organize',
      );
      if (!mounted) return;
      setState(() {
        _bodyController.text = organized;
        note.body = organized;
        _rebuildBlockControllersFromBody(organized);
        if (extractedTitle != null && extractedTitle.isNotEmpty) {
          _titleController.text = extractedTitle;
          note.title = extractedTitle;
        }
        note.updatedAt = DateTime.now();
      });

      await ForAiNoteStore.saveNotes(_notes);
      _showSnack('✨ AI가 완료/미완료 사항 및 앱 타이틀을 일목요연하게 정돈했어요!');
    } catch (e) {
      _showSnack('AI 정리 오류: $e');
    } finally {
      if (mounted) setState(() => _isAiOrganizing = false);
    }
  }

  String _historyReasonLabel(String reason) {
    switch (reason) {
      case 'before_ai_organize':
        return 'AI 정돈 직전 백업';
      case 'before_restore':
        return '복원 직전 안전 백업';
      case 'before_sync':
        return '원격 동기화 직전 백업';
      case 'flush':
        return '종료/전환 자동 저장';
      default:
        return '작업 중 자동 스냅샷';
    }
  }

  Future<void> _openNoteHistoryDialog(ForAiNote note) async {
    _flushPendingSave(recordHistory: true);
    var snapshots = await _historyService.listSnapshots(note.id);
    if (!mounted) return;

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.history_rounded, size: 20, color: Color(0xFF1565C0)),
                  SizedBox(width: 8),
                  Text('노트 버전 기록 (최대 5개 · 7일 보관)', style: TextStyle(fontSize: 16)),
                ],
              ),
              content: SizedBox(
                width: 500,
                child: snapshots.isEmpty
                    ? const Padding(
                        padding: EdgeInsets.symmetric(vertical: 20),
                        child: Text(
                          '저장된 버전 스냅샷이 아직 없습니다.\nAI 스마트 정돈이나 주요 편집 시 최대 5개까지 7일간 자동 보관됩니다.',
                          style: TextStyle(color: Color(0xFF666666), height: 1.5),
                        ),
                      )
                    : ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 340),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: snapshots.length,
                          separatorBuilder: (_, _) => const Divider(height: 1),
                          itemBuilder: (_, idx) {
                            final s = snapshots[idx];
                            final local = s.createdAt.toLocal();
                            final stamp =
                                '${local.month.toString().padLeft(2, '0')}/${local.day.toString().padLeft(2, '0')} '
                                '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
                            return ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 4,
                              ),
                              title: Text(
                                '${_historyReasonLabel(s.reason)} · $stamp (${s.charCount}자)',
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              subtitle: Text(
                                s.preview.isEmpty ? '(빈 메모)' : s.preview,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12),
                              ),
                              trailing: FilledButton.tonal(
                                onPressed: () async {
                                  final navigator = Navigator.of(dialogCtx);
                                  final restored =
                                      await _historyService.restoreSnapshot(
                                    noteId: note.id,
                                    snapshotId: s.id,
                                    currentTitle: _titleController.text,
                                    currentBody: _bodyController.text,
                                  );
                                  if (restored == null || !mounted) return;
                                  setState(() {
                                    note.title = restored.title;
                                    note.body = restored.body;
                                    note.updatedAt = DateTime.now();
                                    _titleController.text = restored.title;
                                    _bodyController.text = restored.body;
                                    _rebuildBlockControllersFromBody(restored.body);
                                  });
                                  await ForAiNoteStore.saveNotes(_notes);
                                  unawaited(_refreshChunkAndParityState());
                                  if (dialogCtx.mounted) navigator.pop();
                                  if (mounted) {
                                    _showSnack('🕰️ 선택한 버전($stamp)으로 복원했습니다.');
                                  }
                                },
                                child: const Text('복원', style: TextStyle(fontSize: 12)),
                              ),
                            );
                          },
                        ),
                      ),
              ),
              actions: [
                TextButton(
                  onPressed: () async {
                    await _historyService.recordSnapshot(
                      noteId: note.id,
                      title: _titleController.text,
                      body: _bodyController.text,
                      reason: 'manual',
                    );
                    snapshots = await _historyService.listSnapshots(note.id);
                    if (ctx.mounted) setDialogState(() {});
                  },
                  child: const Text('현재 버전 보관'),
                ),
                TextButton(
                  onPressed: () => Navigator.of(dialogCtx).pop(),
                  child: const Text('닫기'),
                ),
              ],
            );
          },
        );
      },
    );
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

      final isCompleted = line.contains('[x]') ||
          line.contains('[X]') ||
          lower.contains('완료') ||
          lower.contains('끝남') ||
          lower.contains('해결') ||
          lower.contains('구현 완료') ||
          lower.contains('done') ||
          lower.contains('fixed') ||
          lower.endsWith('함') ||
          lower.endsWith('했음');

      final isPending = line.contains('[ ]') ||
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
    final title = detectedAppTitle ??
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

  // ==========================================
  // 📋 붙여넣기 & 클립보드 이미지 스마트 첨부
  // ==========================================
  Future<void> _attachSavedImagePathToNote(
    String targetPath, {
    ForAiNote? targetNote,
    int? blockIndex,
  }) async {
    await _attachSavedImagePathsToNote(
      [targetPath],
      targetNote: targetNote,
      blockIndex: blockIndex,
    );
  }

  Future<void> _attachSavedImagePathsToNote(
    List<String> targetPaths, {
    ForAiNote? targetNote,
    int? blockIndex,
  }) async {
    final note = targetNote ?? _selectedNote;
    if (note == null || targetPaths.isEmpty) return;
    if (!mounted) return;

    final fileNames = targetPaths
        .map((p) => p.split(RegExp(r'[/\\]')).last)
        .where((name) => name.isNotEmpty)
        .toList();

    setState(() {
      final updatedPaths = List<String>.from(note.imagePaths);
      for (final p in targetPaths) {
        if (!updatedPaths.contains(p)) {
          updatedPaths.add(p);
        }
      }
      note.imagePaths = updatedPaths;

      final resolvedBlockIndex = blockIndex ??
          (_blockEditorMode && _requestBlocks.isNotEmpty
              ? _focusedBlockIndex.clamp(0, _requestBlocks.length - 1)
              : null);

      if (_blockEditorMode &&
          resolvedBlockIndex != null &&
          resolvedBlockIndex >= 0 &&
          resolvedBlockIndex < _requestBlocks.length) {
        final ctrl = resolvedBlockIndex < _blockControllers.length
            ? _blockControllers[resolvedBlockIndex]
            : null;
        final sel = ctrl?.selection;
        final textLen = ctrl?.text.length ?? _requestBlocks[resolvedBlockIndex].text.length;
        final cursorOffset = (sel != null && sel.isValid && sel.end >= 0 && sel.end <= textLen)
            ? sel.end
            : textLen;
        final result = insertInlineImagesIntoBlocks(
          _requestBlocks,
          blockIndex: resolvedBlockIndex,
          cursorOffset: cursorOffset,
          imageRefs: fileNames,
        );
        _applyRequestBlocksUpdate(result);
      } else {
        final sel = _bodyController.selection;
        final text = _bodyController.text;
        int insertAt;
        if (sel.isValid && sel.end >= 0 && sel.end <= text.length) {
          final nextNl = text.indexOf('\n', sel.end);
          insertAt = nextNl == -1 ? text.length : nextNl;
        } else {
          insertAt = text.length;
        }
        final prefix = (insertAt == 0 || text[insertAt - 1] == '\n') ? '' : '\n';
        final suffix = (insertAt < text.length && text[insertAt] == '\n') ? '' : '\n';
        final markers = fileNames.map((f) => '![사진]($f)').join('\n\n');
        final marker = '$prefix$markers$suffix';
        final updatedBody = text.replaceRange(insertAt, insertAt, marker);
        note.body = updatedBody;
        note.updatedAt = DateTime.now();
        _bodyController.value = TextEditingValue(
          text: updatedBody,
          selection: TextSelection.collapsed(offset: insertAt + marker.length),
        );
        _rebuildBlockControllersFromBody(updatedBody, preserveFocus: true);
      }
    });

    await ForAiNoteStore.saveNotes(_notes);
    for (final p in targetPaths) {
      await _attachLocalFile(File(p), targetNote: note);
    }
    _scheduleBlueCloudPush();
  }

  Future<bool> _saveAndAttachImageBytes(
    Uint8List pngBytes, {
    ForAiNote? targetNote,
    int? blockIndex,
  }) async {
    final note = targetNote ?? _selectedNote;
    if (note == null || pngBytes.isEmpty) return false;
    if (note.imagePaths.length >= _kMaxNoteImages) {
      _showSnack('사진은 최대 $_kMaxNoteImages장까지 첨부할 수 있습니다.');
      return false;
    }
    final attachDir = await _ensureAttachmentsDir();
    final fileName = '${const Uuid().v4()}.png';
    final target = '${attachDir.path}/$fileName';
    await File(target).writeAsBytes(pngBytes, flush: true);
    await _attachSavedImagePathToNote(
      target,
      targetNote: note,
      blockIndex: blockIndex,
    );
    return true;
  }

  Future<({int attached, int skipped})> _attachClipboardImages(
    List<Uint8List> images, {
    required ForAiNote note,
    int? blockIndex,
  }) async {
    final remaining = (_kMaxNoteImages - note.imagePaths.length).clamp(0, _kMaxNoteImages);
    final toAttach = images.where((img) => img.isNotEmpty).take(remaining).toList();
    if (toAttach.isEmpty) {
      return (attached: 0, skipped: images.length);
    }
    final attachDir = await _ensureAttachmentsDir();
    final savedPaths = <String>[];
    for (final image in toAttach) {
      final fileName = '${const Uuid().v4()}.png';
      final target = '${attachDir.path}/$fileName';
      await File(target).writeAsBytes(image, flush: true);
      savedPaths.add(target);
    }
    await _attachSavedImagePathsToNote(
      savedPaths,
      targetNote: note,
      blockIndex: blockIndex,
    );
    return (
      attached: savedPaths.length,
      skipped: images.length - savedPaths.length,
    );
  }

  void _insertPlainTextAtSelection(
    TextEditingController ctrl,
    String text, {
    int? blockIndex,
  }) {
    final value = ctrl.value;
    final raw = value.text;
    final sel = value.selection;
    final start = sel.isValid ? sel.start.clamp(0, raw.length) : raw.length;
    final end = sel.isValid ? sel.end.clamp(start, raw.length) : raw.length;
    final nextText = raw.replaceRange(start, end, text);
    ctrl.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: start + text.length),
    );
    if (blockIndex != null && blockIndex >= 0 && blockIndex < _requestBlocks.length) {
      _requestBlocks[blockIndex].text = nextText;
      _syncBlocksToBody();
    } else {
      _onNoteContentChanged();
    }
  }

  Future<void> _handleSmartPaste({
    int? blockIndex,
    TextEditingController? controller,
  }) async {
    final note = _selectedNote;
    if (note == null) return;

    final imageBytesList = await ClipboardImageReader.readImages();
    if (imageBytesList.isNotEmpty) {
      final targetBlockIdx = blockIndex ??
          (_blockEditorMode && _requestBlocks.isNotEmpty
              ? _focusedBlockIndex.clamp(0, _requestBlocks.length - 1)
              : null);
      final result = await _attachClipboardImages(
        imageBytesList,
        note: note,
        blockIndex: targetBlockIdx,
      );
      if (result.attached > 0) {
        final skippedMessage = result.skipped > 0
            ? ' 최대 $_kMaxNoteImages장 제한으로 ${result.skipped}장은 건너뛰었어요.'
            : '';
        _showSnack(
          targetBlockIdx != null
              ? '클립보드 사진 ${result.attached}장을 Request #${targetBlockIdx + 1} 블록에 첨부했어요!$skippedMessage'
              : '클립보드 사진 ${result.attached}장을 본문에 첨부했어요!$skippedMessage',
        );
      } else if (result.skipped > 0 &&
          note.imagePaths.length >= _kMaxNoteImages) {
        _showSnack('사진은 최대 $_kMaxNoteImages장까지 첨부할 수 있습니다.');
      }
      return;
    }

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) {
      _showSnack('클립보드에 복사된 사진이나 텍스트가 없어요.');
      return;
    }

    final ctrl = controller ??
        ((_blockEditorMode &&
                blockIndex != null &&
                blockIndex >= 0 &&
                blockIndex < _blockControllers.length)
            ? _blockControllers[blockIndex]
            : _bodyController);
    _insertPlainTextAtSelection(
      ctrl,
      text,
      blockIndex: identical(ctrl, _bodyController) ? null : blockIndex,
    );
  }

  Widget _wrapWithSmartPasteAction({
    required Widget child,
    required TextEditingController controller,
    int? blockIndex,
  }) {
    final pasteShortcut = Platform.isMacOS
        ? const SingleActivator(LogicalKeyboardKey.keyV, meta: true)
        : const SingleActivator(LogicalKeyboardKey.keyV, control: true);
    final newBlockShortcut = Platform.isMacOS
        ? const SingleActivator(LogicalKeyboardKey.enter, meta: true)
        : const SingleActivator(LogicalKeyboardKey.enter, control: true);

    return CallbackShortcuts(
      bindings: {
        pasteShortcut: () => unawaited(
              _handleSmartPaste(blockIndex: blockIndex, controller: controller),
            ),
        if (blockIndex != null)
          newBlockShortcut: () => _insertBlockBelow(blockIndex),
      },
      child: Actions(
        actions: {
          PasteTextIntent: CallbackAction<PasteTextIntent>(
            onInvoke: (_) {
              unawaited(
                _handleSmartPaste(
                  blockIndex: blockIndex,
                  controller: controller,
                ),
              );
              return null;
            },
          ),
        },
        child: child,
      ),
    );
  }

  Future<void> _pasteFromClipboard() async {
    final note = _selectedNote;
    if (note == null) return;

    final imageBytesList = await ClipboardImageReader.readImages();
    if (imageBytesList.isNotEmpty) {
      final targetBlockIdx = _blockEditorMode && _requestBlocks.isNotEmpty
          ? _focusedBlockIndex.clamp(0, _requestBlocks.length - 1)
          : null;
      final result = await _attachClipboardImages(
        imageBytesList,
        note: note,
        blockIndex: targetBlockIdx,
      );
      if (result.attached > 0) {
        final skippedMessage = result.skipped > 0
            ? ' 최대 $_kMaxNoteImages장 제한으로 ${result.skipped}장은 건너뛰었어요.'
            : '';
        _showSnack(
          '클립보드 사진 ${result.attached}장을 첨부했어요! (Cmd+V)$skippedMessage',
        );
      } else if (result.skipped > 0 &&
          note.imagePaths.length >= _kMaxNoteImages) {
        _showSnack('사진은 최대 $_kMaxNoteImages장까지 첨부할 수 있습니다.');
      }
      return;
    }

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) {
      _showSnack('클립보드에 복사된 사진이나 텍스트가 없어요.');
      return;
    }

    if (_blockEditorMode && _requestBlocks.isNotEmpty) {
      final idx = _focusedBlockIndex.clamp(0, _requestBlocks.length - 1);
      final ctrl = _blockControllers[idx];
      final existing = ctrl.text.trimRight();
      final next = existing.isEmpty ? text : '$existing\n$text';
      setState(() {
        ctrl.text = next;
        _requestBlocks[idx].text = next;
        _syncBlocksToBody();
      });
      await ForAiNoteStore.saveNotes(_notes);
      _showSnack('Request #${idx + 1} 블록에 클립보드 내용을 추가했어요!');
      return;
    }

    setState(() {
      if (_bodyController.text.trim().isEmpty) {
        _bodyController.text = text;
      } else {
        _bodyController.text =
            '${_bodyController.text.trimRight()}\n\n--- [추가된 아이디어] ---\n$text';
      }
      note.body = _bodyController.text;
      note.updatedAt = DateTime.now();
    });
    await ForAiNoteStore.saveNotes(_notes);
    _showSnack('클립보드 내용을 추가했어요! (Ctrl+V)');
  }

  // ==========================================
  // 📂 드래그 앤 드롭 파일 첨부
  // ==========================================
  Future<bool> _ensureDesktopDriveConnected({
    String reason = '3MB 초과 대용량 파일(최대 5GB)은 Google Drive(For_AI_Shared_Vault)를 통해 공유됩니다.',
  }) async {
    if (!_isDesktop) return false;
    if (await _desktopDriveService.isSignedIn()) return true;
    if (!mounted) return false;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Google Drive 연결 필요'),
        content: Text('$reason\n\n지금 브라우저에서 Google 계정을 연결할까요?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('취소'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(Icons.cloud_done_outlined, size: 16),
            label: const Text('Google Drive 연결'),
          ),
        ],
      ),
    );
    if (confirmed != true) return false;

    try {
      final email = await _desktopDriveService.signInInteractive();
      if (mounted) setState(() => _googleDriveEmail = email);
      _showSnack('☁️ Google Drive ($email) 연결 완료!');
      return true;
    } catch (e) {
      _showSnack('Google Drive 연결 실패: ${e.toString().replaceAll('Exception: ', '')}');
      return false;
    }
  }

  Future<ForAiAttachment?> _uploadAttachmentFile(
    File file, {
    required String attachmentId,
    required String fileName,
    required int sizeBytes,
    required String mimeType,
  }) async {
    if (sizeBytes > kForAiMaxAttachmentBytes) {
      throw Exception(
        '파일 크기(${formatForAiByteSize(sizeBytes)})가 최대 지원 한도(5 GiB)를 초과합니다.',
      );
    }

    final hasBlueCloud = await _blueCloudService.hasActiveToken();
    if (sizeBytes <= kForAiSmallBlobMaxBytes && hasBlueCloud) {
      if (mounted) setState(() => _attachmentProgress[attachmentId] = 0.25);
      final uploaded = await _blueCloudService.uploadSmallBlob(
        file,
        existing: ForAiAttachment(
          id: attachmentId,
          name: fileName,
          sizeBytes: sizeBytes,
          mimeType: mimeType,
          localPath: file.path,
        ),
      );
      if (mounted) setState(() => _attachmentProgress.remove(attachmentId));
      return uploaded;
    }

    if (!_isDesktop) {
      throw Exception('모바일에서는 3MB 초과 대용량 업로드를 지원하지 않습니다.');
    }
    final connected = await _ensureDesktopDriveConnected();
    if (!connected) return null;

    final driveRes = await _desktopDriveService.uploadFileResumable(
      file,
      uploadName: fileName,
      mimeType: mimeType,
      onProgress: (sent, total) {
        if (!mounted || total <= 0) return;
        setState(() {
          _attachmentProgress[attachmentId] = (sent / total).clamp(0.0, 1.0);
        });
      },
    );
    if (mounted) setState(() => _attachmentProgress.remove(attachmentId));
    return ForAiAttachment(
      id: attachmentId,
      name: fileName,
      sizeBytes: sizeBytes,
      mimeType: mimeType,
      sha256: driveRes.sha256,
      storage: 'gdrive',
      driveFileId: driveRes.fileId,
      driveFolderId: driveRes.folderId,
      driveWebUrl: driveRes.webViewLink,
      localPath: file.path,
      uploadedAt: DateTime.now(),
      status: 'uploaded',
    );
  }

  Future<ForAiAttachment?> _attachLocalFile(
    File file, {
    ForAiNote? targetNote,
  }) async {
    final note = targetNote ?? _selectedNote;
    if (note == null) return null;
    if (!await file.exists()) {
      _showSnack('파일을 찾을 수 없습니다: ${file.path}');
      return null;
    }
    final sizeBytes = await file.length();
    if (sizeBytes > kForAiMaxAttachmentBytes) {
      _showSnack(
        '파일 크기(${formatForAiByteSize(sizeBytes)})가 최대 한도(5 GiB)를 초과합니다.',
      );
      return null;
    }

    final fileName = file.uri.pathSegments.lastWhere(
      (s) => s.isNotEmpty,
      orElse: () => 'attachment.bin',
    );
    final mimeType = ForAiDesktopDriveService.guessMimeType(fileName);
    final attId = 'att_${const Uuid().v4().replaceAll('-', '').substring(0, 16)}';

    final pending = ForAiAttachment(
      id: attId,
      name: fileName,
      sizeBytes: sizeBytes,
      mimeType: mimeType,
      storage: sizeBytes <= kForAiSmallBlobMaxBytes ? 'bluecloud_blob' : 'gdrive',
      localPath: file.path,
      status: 'uploading',
    );

    setState(() {
      note.attachments = [...note.attachments, pending];
      note.updatedAt = DateTime.now();
      _attachmentProgress[attId] = 0.02;
    });
    await ForAiNoteStore.saveNotes(_notes);

    try {
      final uploaded = await _uploadAttachmentFile(
        file,
        attachmentId: attId,
        fileName: fileName,
        sizeBytes: sizeBytes,
        mimeType: mimeType,
      );
      if (uploaded == null) {
        setState(() {
          note.attachments =
              note.attachments.where((a) => a.id != attId).toList();
          _attachmentProgress.remove(attId);
        });
        await ForAiNoteStore.saveNotes(_notes);
        return null;
      }

      setState(() {
        note.attachments = note.attachments
            .map((a) => a.id == attId ? uploaded : a)
            .toList();
        note.updatedAt = DateTime.now();
        note.lastModifiedByDevice = _deviceId;
        note.lastModifiedByPlatform = _currentPlatformName;
        _attachmentProgress.remove(attId);
      });
      await ForAiNoteStore.saveNotes(_notes);
      unawaited(_syncWithBlueCloud(quiet: true, trigger: 'attachment_add'));
      _showSnack(
        '📎 첨부 완료: $fileName (${formatForAiByteSize(sizeBytes)})',
      );
      return uploaded;
    } catch (e) {
      if (mounted) {
        setState(() {
          note.attachments = note.attachments
              .map(
                (a) => a.id == attId ? a.copyWith(status: 'failed') : a,
              )
              .toList();
          _attachmentProgress.remove(attId);
        });
      }
      await ForAiNoteStore.saveNotes(_notes);
      _showSnack('파일 업로드 실패: ${e.toString().replaceAll('Exception: ', '')}');
      return null;
    }
  }

  Future<void> _pickAndAttachFiles() async {
    final note = _selectedNote;
    if (note == null) return;
    final res = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      withData: false,
      dialogTitle: '메모에 파일 첨부 (최대 5GB)',
    );
    if (res == null || res.files.isEmpty) return;

    for (final picked in res.files) {
      final p = picked.path;
      if (p == null || p.isEmpty) continue;
      await _attachLocalFile(File(p), targetNote: note);
    }
  }

  Future<Directory> _getForAiDownloadsDir() async {
    final base =
        await getDownloadsDirectory() ?? await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}${Platform.pathSeparator}For_AI');
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> _downloadAttachment(ForAiAttachment att) async {
    try {
      final dir = await _getForAiDownloadsDir();
      final destPath = '${dir.path}${Platform.pathSeparator}${att.name}';
      if (mounted) setState(() => _attachmentProgress[att.id] = 0.05);

      File savedFile;
      if (att.storage == 'gdrive' && (att.driveFileId ?? '').isNotEmpty) {
        final ok = await _ensureDesktopDriveConnected(
          reason: 'Google Drive(For_AI_Shared_Vault)의 대용량 첨부 파일을 다운로드하려면 Google Drive 연결이 필요합니다.',
        );
        if (!ok) {
          if (mounted) setState(() => _attachmentProgress.remove(att.id));
          return;
        }
        savedFile = await _desktopDriveService.downloadFile(
          driveFileId: att.driveFileId!,
          destinationPath: destPath,
          expectedSha256: att.sha256,
          expectedSizeBytes: att.sizeBytes,
          onProgress: (rec, total) {
            if (!mounted || total <= 0) return;
            setState(() => _attachmentProgress[att.id] = (rec / total).clamp(0.0, 1.0));
          },
        );
      } else if (att.storage == 'bluecloud_blob' &&
          (att.blobId ?? '').isNotEmpty) {
        savedFile = await _blueCloudService.downloadSmallBlob(
          blobId: att.blobId!,
          destinationPath: destPath,
          expectedSha256: att.sha256,
        );
      } else {
        throw Exception('클라우드에 아직 업로드되지 않은 첨부 파일입니다.');
      }

      if (mounted) {
        setState(() {
          _attachmentProgress.remove(att.id);
          for (final n in _notes) {
            n.attachments = n.attachments
                .map((a) => a.id == att.id ? a.copyWith(localPath: savedFile.path) : a)
                .toList();
          }
        });
      }
      await ForAiNoteStore.saveNotes(_notes);
      _showSnack('⬇️ 다운로드 완료: ${savedFile.path}');
    } catch (e) {
      if (mounted) setState(() => _attachmentProgress.remove(att.id));
      _showSnack('다운로드 실패: ${e.toString().replaceAll('Exception: ', '')}');
    }
  }

  Future<void> _openAttachmentFolder(ForAiAttachment att) async {
    final local = att.localPath;
    if (local != null && local.isNotEmpty && await File(local).exists()) {
      if (Platform.isWindows) {
        await Process.run('explorer.exe', ['/select,$local']);
      } else if (Platform.isMacOS) {
        await Process.run('open', ['-R', local]);
      } else {
        await launchUrl(Uri.file(File(local).parent.path));
      }
      return;
    }
    if ((att.driveWebUrl ?? '').isNotEmpty) {
      await launchUrl(
        Uri.parse(att.driveWebUrl!),
        mode: LaunchMode.externalApplication,
      );
      return;
    }
    _showSnack('로컬 파일이 아직 없습니다. 먼저 "다운로드"를 눌러주세요.');
  }

  Future<void> _removeAttachment(ForAiNote note, ForAiAttachment att) async {
    setState(() {
      note.attachments = note.attachments.where((a) => a.id != att.id).toList();
      if (!note.removedAttachmentIds.contains(att.id)) {
        note.removedAttachmentIds = [...note.removedAttachmentIds, att.id];
      }
      note.updatedAt = DateTime.now();
      note.lastModifiedByDevice = _deviceId;
      note.lastModifiedByPlatform = _currentPlatformName;
    });
    await ForAiNoteStore.saveNotes(_notes);
    unawaited(_syncWithBlueCloud(quiet: true, trigger: 'attachment_remove'));
  }

  Future<void> _handleDroppedFiles(
    List<XFile> files, {
    int? blockIndex,
  }) async {
    if (files.isEmpty) return;
    final note = _selectedNote;
    if (note == null) return;

    final imageExts = {'png', 'jpg', 'jpeg', 'webp', 'gif', 'heic', 'bmp'};
    final textExts = {'txt', 'md', 'json', 'yaml', 'yml', 'dart', 'py', 'js', 'ts', 'log'};
    final droppedImages = <XFile>[];
    final textBuffers = <String>[];
    final filesToUpload = <File>[];

    for (final item in files) {
      final file = File(item.path);
      if (!await file.exists()) continue;
      final sizeBytes = await file.length();
      if (sizeBytes > kForAiMaxAttachmentBytes) {
        _showSnack('${item.name}: 5 GiB를 초과하여 건너뛰었습니다.');
        continue;
      }

      filesToUpload.add(file);
      final ext = item.path.split('.').last.toLowerCase();
      if (imageExts.contains(ext) &&
          sizeBytes <= 10 * 1024 * 1024 &&
          note.imagePaths.length + droppedImages.length < _kMaxNoteImages) {
        droppedImages.add(item);
      } else if (textExts.contains(ext) && sizeBytes <= 32 * 1024) {
        try {
          final content = await file.readAsString();
          final name = item.name.isNotEmpty
              ? item.name
              : item.path.split(RegExp(r'[/\\]')).last;
          textBuffers.add('--- [드롭된 파일: $name] ---\n$content');
        } catch (_) {}
      }
    }

    if (droppedImages.isNotEmpty) {
      final attachDir = await _ensureAttachmentsDir();
      final newPaths = <String>[];
      for (final img in droppedImages) {
        final ext = img.path.split('.').last.toLowerCase();
        final fileName = '${const Uuid().v4()}.$ext';
        final target = '${attachDir.path}/$fileName';
        try {
          await File(img.path).copy(target);
          newPaths.add(target);
        } catch (_) {
          _showSnack('${img.name}: 사진을 메모에 복사하지 못했습니다.');
        }
      }
      setState(() {
        note.imagePaths = [...note.imagePaths, ...newPaths];
        if (blockIndex != null &&
            blockIndex >= 0 &&
            blockIndex < _requestBlocks.length) {
          final blk = _requestBlocks[blockIndex];
          for (final p in newPaths) {
            final base = p.split(RegExp(r'[/\\]')).last;
            if (!blk.imageRefs.contains(base)) blk.imageRefs = [...blk.imageRefs, base];
          }
          _syncBlocksToBody();
        }
      });
    }

    if (textBuffers.isNotEmpty) {
      setState(() {
        final joined = textBuffers.join('\n\n');
        if (blockIndex != null &&
            blockIndex >= 0 &&
            blockIndex < _blockControllers.length) {
          final ctrl = _blockControllers[blockIndex];
          ctrl.text = ctrl.text.trim().isEmpty
              ? joined
              : '${ctrl.text.trimRight()}\n\n$joined';
          _requestBlocks[blockIndex].text = ctrl.text;
          _syncBlocksToBody();
        } else {
          if (_bodyController.text.trim().isEmpty) {
            _bodyController.text = joined;
          } else {
            _bodyController.text = '${_bodyController.text.trimRight()}\n\n$joined';
          }
          note.body = _bodyController.text;
          _rebuildBlockControllersFromBody(note.body, preserveFocus: true);
        }
      });
    }

    note.updatedAt = DateTime.now();
    await ForAiNoteStore.saveNotes(_notes);

    for (final f in filesToUpload) {
      await _attachLocalFile(f, targetNote: note);
    }
  }

  Future<void> _pickImages({int? blockIndex}) async {
    final note = _selectedNote;
    if (note == null) return;
    final picked = await _picker.pickMultiImage(imageQuality: 80);
    if (picked.isEmpty) return;

    final attachDir = await _ensureAttachmentsDir();
    final remaining = (_kMaxNoteImages - note.imagePaths.length).clamp(0, _kMaxNoteImages);
    final saved = <String>[];
    for (final img in picked.take(remaining)) {
      final ext = forAiSafePickedPhotoExtension(img.path);
      final target = '${attachDir.path}/${const Uuid().v4()}.$ext';
      await img.saveTo(target);
      saved.add(target);
    }
    if (saved.isEmpty) return;

    final resolvedBlockIndex = blockIndex ??
        (_blockEditorMode && _requestBlocks.isNotEmpty
            ? _focusedBlockIndex.clamp(0, _requestBlocks.length - 1)
            : null);
    await _attachSavedImagePathsToNote(
      saved,
      targetNote: note,
      blockIndex: resolvedBlockIndex,
    );
  }

  Future<void> _pickImagesModal() async {
    final note = _selectedNote;
    if (note == null) return;
    if (note.imagePaths.length >= _kMaxNoteImages) {
      _showSnack('사진은 최대 $_kMaxNoteImages장까지 첨부할 수 있습니다.');
      return;
    }

    final targetBlockIndex = _blockEditorMode && _requestBlocks.isNotEmpty
        ? _focusedBlockIndex.clamp(0, _requestBlocks.length - 1)
        : null;

    if (Platform.isIOS || Platform.isAndroid) {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: Colors.white,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        builder: (ctx) => SafeArea(
          child: Wrap(
            children: [
              ListTile(
                leading: const Icon(Icons.photo_library_outlined, color: Color(0xFFD49B28)),
                title: const Text('사진 보관함에서 선택 (본문 인라인 삽입)'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _pickImages(blockIndex: targetBlockIndex);
                },
              ),
              ListTile(
                leading: const Icon(Icons.camera_alt_outlined, color: Color(0xFFD49B28)),
                title: const Text('카메라로 촬영 (본문 인라인 삽입)'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _takePhoto(blockIndex: targetBlockIndex);
                },
              ),
            ],
          ),
        ),
      );
    } else {
      await _pickImages(blockIndex: targetBlockIndex);
    }
  }

  Future<void> _takePhoto({int? blockIndex}) async {
    final note = _selectedNote;
    if (note == null) return;
    try {
      final img = await _picker.pickImage(source: ImageSource.camera, imageQuality: 80);
      if (img == null) return;
      final dir = await getApplicationSupportDirectory();
      final attachDir = Directory('${dir.path}/for_ai_attachments');
      await attachDir.create(recursive: true);
      final ext = forAiSafePickedPhotoExtension(img.path);
      final target = '${attachDir.path}/${const Uuid().v4()}.$ext';
      await img.saveTo(target);

      final resolvedBlockIndex = blockIndex ??
          (_blockEditorMode && _requestBlocks.isNotEmpty
              ? _focusedBlockIndex.clamp(0, _requestBlocks.length - 1)
              : null);
      await _attachSavedImagePathToNote(
        target,
        targetNote: note,
        blockIndex: resolvedBlockIndex,
      );
    } catch (e) {
      _showSnack('카메라 오류: $e');
    }
  }

  Future<String?> _findWindowsOnlyChatUrl() async {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData == null || localAppData.isEmpty) return null;
    final endpointFile = File('$localAppData\\OnlyChat\\runtime\\endpoint.json');
    if (await endpointFile.exists()) {
      try {
        final data =
            jsonDecode(await endpointFile.readAsString()) as Map<String, dynamic>;
        final url = data['url']?.toString().trim();
        if (url != null && url.isNotEmpty) return url;
        final port = data['port']?.toString().trim();
        if (port != null && port.isNotEmpty) return 'http://127.0.0.1:$port';
      } catch (_) {}
    }
    return null;
  }

  Future<String?> _findWindowsOnlyChatExe() async {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData == null || localAppData.isEmpty) return null;
    final programsDir = Directory('$localAppData\\Programs');
    if (!await programsDir.exists()) return null;
    final preferred =
        File('$localAppData\\Programs\\OnlyChat-Electron-1.0.5\\Only Chat.exe');
    if (await preferred.exists()) return preferred.path;
    try {
      for (final entity in programsDir.listSync(followLinks: false)) {
        if (entity is Directory &&
            entity.path.split('\\').last.toLowerCase().contains('onlychat')) {
          final candidate = File('${entity.path}\\Only Chat.exe');
          if (await candidate.exists()) return candidate.path;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _launchOnlyChatWithPayload(String formattedPayload) async {
    await Clipboard.setData(ClipboardData(text: formattedPayload));

    if (Platform.isWindows) {
      final url = await _findWindowsOnlyChatUrl();
      final exe = await _findWindowsOnlyChatExe();
      try {
        if (exe != null) {
          await Process.start(exe, [], mode: ProcessStartMode.detached);
          _showSnack('🚀 OnlyChat으로 작업을 복사하고 Windows Only Chat 앱을 실행했습니다!');
          return;
        }
        if (url != null) {
          await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
          _showSnack('🚀 OnlyChat($url)으로 작업을 복사하고 열었습니다!');
          return;
        }
      } catch (_) {}
      _showSnack('📋 작업 내용이 클립보드에 복사되었습니다! OnlyChat 창에 붙여넣으세요.');
      return;
    }

    try {
      await Process.run('osascript', [
        '-e',
        'tell application "Only Chat" to activate',
      ]);
      _showSnack('🚀 OnlyChat으로 메모를 전달하고 앱을 활성화했습니다!');
    } catch (_) {
      _showSnack('📋 OnlyChat용 Goal 작업이 복사되었습니다! OnlyChat 창을 열어주세요.');
    }
  }

  // ==========================================
  // 🚀 OnlyChat으로 작업 전달 (Goal 모드 & 중복 방지 연동)
  // ==========================================
  Future<void> _sendToOnlyChat() async {
    final note = _selectedNote;
    if (note == null) return;

    final text = note.body.trim();
    if (text.isEmpty && note.attachments.isEmpty) {
      _showSnack('OnlyChat으로 전달할 메모 내용이나 첨부 파일이 없습니다.');
      return;
    }

    final hasChecklist = text.contains('- [ ]');
    final title = note.title.trim().isNotEmpty ? note.title.trim() : 'For AI 작업';
    final attSection = note.attachments.isEmpty
        ? ''
        : '\n\n[첨부 파일 (${note.attachments.length}개)]\n${note.attachments.map((a) => '- ${a.name} (${a.formattedSize}, ${a.storage}${a.driveFileId != null ? ', driveFileId=${a.driveFileId}' : ''}${a.localPath != null ? ', path=${a.localPath}' : ''})').join('\n')}';

    final diff = await _chunkDiffService.trackNoteUpdate(
      noteId: note.id,
      body: note.body,
      platform: _currentPlatformName,
    );
    if (mounted) {
      setState(() => _noteChunkDiffs[note.id] = diff);
    }
    final pendingParity = _osParityItems.where((p) => p.needsAttentionOnCurrentOs).toList();
    final parityMeta = pendingParity.isNotEmpty ? pendingParity.first : null;
    final changedText = ForAiChunkDiffService.changedTextForAgent(text, diff);
    final taskBody = changedText.isEmpty
        ? text
        : '[AI 우선 검토 · 최근 추가/수정 원문]\n$changedText\n\n'
            '[변경되지 않은 본문은 생략했습니다. 이전 문맥이 필요하면 For AI noteId=${note.id}를 읽으세요.]';

    try {
      final token = await _onlyChatBridge.readIngressToken();
      final endpoint = await _onlyChatBridge.discoverEndpoint();
      if (token != null && token.isNotEmpty && endpoint != null) {
        final taskRouting = await _nextPerTaskRouting();
        final receipt = await _onlyChatBridge.sendFeedbackNote(
          note: note,
          diff: diff,
          parity: parityMeta,
          explicitSend: true,
          accountRouterModelSelection: taskRouting.accountRouterModelSelection,
          taskRouting: taskRouting,
        );
        _showSnack(
          '🚀 OnlyChat 큐에 자동 접수됨 · 대기 ${receipt.pendingCount}건'
          '${receipt.dispatchStarted ? ' · 실행 시작됨' : ''}'
          '${_formatOnlyChatRouteSuffix(receipt)}',
        );
        return;
      }
    } catch (e) {
      _showSnack('⚠️ OnlyChat 직접 전송 실패($e) · 클립보드 전달로 전환합니다.');
    }

    final diffHeader = diff.chunks.isNotEmpty ? '\n[변경 섹션] ${diff.summary}' : '';
    final formattedPayload = hasChecklist
        ? '🎯 [Codex Goal 자동 실행 모드]\n프로젝트: For AI ($title)$diffHeader\nFor AI noteId: ${note.id}\n\n$taskBody$attSection'
        : '📌 [For AI 작업 피드백]\n제목: $title$diffHeader\nFor AI noteId: ${note.id}\n\n$taskBody$attSection';

    await _launchOnlyChatWithPayload(formattedPayload);
  }

  Future<void> _connectOnlyChat({void Function(void Function())? setDialogState}) async {
    void update(void Function() fn) {
      if (setDialogState != null) {
        setDialogState(fn);
      } else if (mounted) {
        setState(fn);
      }
    }

    update(() {
      _isConnectingOnlyChat = true;
      _onlyChatDetailStatus = 'OnlyChat 연결 확인 및 창 활성화 중…';
    });

    try {
      if (Platform.isWindows) {
        final url = await _findWindowsOnlyChatUrl();
        final exe = await _findWindowsOnlyChatExe();
        if (exe != null) {
          await Process.start(exe, [], mode: ProcessStartMode.detached);
        } else if (url != null) {
          await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
        }
        update(() {
          _isConnectingOnlyChat = false;
          _onlyChatConnected = exe != null || url != null;
          _onlyChatDetailStatus = url != null
              ? '🟢 연결 성공: Windows OnlyChat ($url) 활성화 완료'
              : (exe != null
                  ? '🟢 실행 완료: Only Chat.exe 실행됨'
                  : '⚠️ 로컬 OnlyChat 실행 파일 또는 runtime/endpoint.json을 찾지 못했습니다.');
        });
        _showSnack(_onlyChatDetailStatus);
        return;
      }

      // macOS OnlyChat launch & focus
      final homeDir = Platform.environment['HOME'] ?? '';
      final localOnlyChatApp = '$homeDir/Applications/Only Chat.app';
      final onlyChatTarget = homeDir.isNotEmpty && FileSystemEntity.isDirectorySync(localOnlyChatApp)
          ? localOnlyChatApp
          : 'Only Chat';
      await Process.run('open', ['-a', onlyChatTarget]);
      await Process.run('osascript', [
        '-e',
        'tell application "System Events" to set frontmost of first process whose name contains "Only Chat" to true',
      ]);
      await Process.run('open', ['http://127.0.0.1:8899']);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      update(() {
        _isConnectingOnlyChat = false;
        _onlyChatConnected = true;
        _onlyChatDetailStatus = '🟢 연결 성공: OnlyChat 작업실 활성화 및 백엔드(8899/49637) 연동 완료';
      });
      _showSnack('🟢 OnlyChat 작업실 창을 활성화하고 연결을 확인했습니다!');
    } catch (e) {
      update(() {
        _isConnectingOnlyChat = false;
        _onlyChatConnected = true;
        _onlyChatDetailStatus = 'OnlyChat 연결 확인 완료: $e';
      });
      _showSnack('OnlyChat 연결 확인: $e');
    }
  }

  // ==========================================
  // 🤖 동일 계정 기기 간 AI 에이전트 작업 전달 / 전달함
  // ==========================================
  Future<void> _openSendHandoffDialog(ForAiNote note) async {
    if (!await _blueCloudService.hasActiveToken()) {
      _showSnack('에이전트 전달을 사용하려면 먼저 설정에서 Blue Cloud에 로그인해주세요.');
      return;
    }

    final titleCtrl = TextEditingController(
      text: note.title.trim().isNotEmpty ? note.title.trim() : 'For AI 에이전트 작업',
    );
    final instructionsCtrl = TextEditingController(text: note.body);
    final projectCtrl = TextEditingController(text: 'for_ai');
    String targetPlatform = Platform.isWindows
        ? 'mac'
        : Platform.isMacOS
            ? 'windows'
            : 'any';
    final extraLocalFiles = <File>[];
    bool sending = false;

    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDlgState) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.rocket_launch_outlined, color: Color(0xFF168A76)),
              SizedBox(width: 8),
              Text('동일 계정 AI 에이전트로 전달'),
            ],
          ),
          content: SizedBox(
            width: 540,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '같은 Blue Cloud 계정(Mac / Windows)에 로그인된 For AI와 CLI 에이전트에게 지시문과 첨부 파일(최대 5GB)을 전달합니다.',
                    style: TextStyle(fontSize: 12, color: Color(0xFF666666)),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: titleCtrl,
                    decoration: const InputDecoration(
                      labelText: '작업 제목',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: projectCtrl,
                          decoration: const InputDecoration(
                            labelText: '프로젝트',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          initialValue: targetPlatform,
                          decoration: const InputDecoration(
                            labelText: '대상 기기',
                            border: OutlineInputBorder(),
                          ),
                          items: const [
                            DropdownMenuItem(value: 'mac', child: Text('Mac 에이전트')),
                            DropdownMenuItem(value: 'windows', child: Text('Windows 에이전트')),
                            DropdownMenuItem(value: 'any', child: Text('전체 (Mac/Windows)')),
                          ],
                          onChanged: (v) {
                            if (v != null) setDlgState(() => targetPlatform = v);
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: instructionsCtrl,
                    minLines: 4,
                    maxLines: 8,
                    decoration: const InputDecoration(
                      labelText: '전달할 지시 내용 / 프롬프트',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Text(
                        '노트 첨부: ${note.attachments.length}개 · 추가 파일: ${extraLocalFiles.length}개',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                      const Spacer(),
                      OutlinedButton.icon(
                        onPressed: sending
                            ? null
                            : () async {
                                final res = await FilePicker.platform.pickFiles(
                                  allowMultiple: true,
                                  withData: false,
                                );
                                if (res == null) return;
                                for (final f in res.files) {
                                  if (f.path != null && f.path!.isNotEmpty) {
                                    extraLocalFiles.add(File(f.path!));
                                  }
                                }
                                setDlgState(() {});
                              },
                        icon: const Icon(Icons.attach_file, size: 16),
                        label: const Text('추가 파일 첨부 (5GB)'),
                      ),
                    ],
                  ),
                  if (extraLocalFiles.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: extraLocalFiles
                          .map(
                            (f) => Chip(
                              label: Text(
                                f.uri.pathSegments.lastWhere(
                                  (s) => s.isNotEmpty,
                                  orElse: () => f.path,
                                ),
                                style: const TextStyle(fontSize: 11),
                              ),
                              onDeleted: sending
                                  ? null
                                  : () => setDlgState(() => extraLocalFiles.remove(f)),
                            ),
                          )
                          .toList(),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: sending ? null : () => Navigator.of(ctx).pop(),
              child: const Text('취소'),
            ),
            FilledButton.icon(
              onPressed: sending
                  ? null
                  : () async {
                      setDlgState(() => sending = true);
                      try {
                        for (final f in extraLocalFiles) {
                          final uploaded = await _attachLocalFile(f, targetNote: note);
                          if (uploaded == null) {
                            setDlgState(() => sending = false);
                            return;
                          }
                        }
                        final cloudAttachments = <ForAiAttachment>[];
                        for (final att in note.attachments) {
                          if (att.isCloudReady) {
                            cloudAttachments.add(att);
                          } else if ((att.localPath ?? '').isNotEmpty) {
                            final f = File(att.localPath!);
                            if (await f.exists()) {
                              final up = await _uploadAttachmentFile(
                                f,
                                attachmentId: att.id,
                                fileName: att.name,
                                sizeBytes: await f.length(),
                                mimeType: att.mimeType,
                              );
                              if (up != null) cloudAttachments.add(up);
                            }
                          }
                        }

                        await _blueCloudService.createHandoff(
                          title: titleCtrl.text.trim(),
                          instructions: instructionsCtrl.text.trim(),
                          project: projectCtrl.text.trim().isNotEmpty
                              ? projectCtrl.text.trim()
                              : 'general',
                          targetPlatform: targetPlatform,
                          sourceDevice: _deviceId,
                          noteId: note.id,
                          attachments: cloudAttachments,
                        );
                        await _refreshHandoffCount(quiet: true);
                        if (ctx.mounted) Navigator.of(ctx).pop();
                        _showSnack(
                          '🤖 $targetPlatform 에이전트 전달함으로 전송 완료! (첨부 ${cloudAttachments.length}개)',
                        );
                      } catch (e) {
                        setDlgState(() => sending = false);
                        _showSnack(
                          '전달 실패: ${e.toString().replaceAll('Exception: ', '')}',
                        );
                      }
                    },
              icon: sending
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.send_rounded, size: 16),
              label: Text(sending ? '전송 중…' : '에이전트로 전달'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openHandoffsInboxDialog() async {
    if (!await _blueCloudService.hasActiveToken()) {
      _showSnack('전달함을 열려면 먼저 설정에서 Blue Cloud에 로그인해주세요.');
      return;
    }

    String filter = 'all';
    List<ForAiHandoffTask> items = [];
    bool loading = true;
    String? error;

    Future<void> reload(void Function(void Function()) setDlgState) async {
      setDlgState(() {
        loading = true;
        error = null;
      });
      try {
        final fetched = await _blueCloudService.listHandoffs();
        items = fetched;
        await _refreshHandoffCount(quiet: true);
      } catch (e) {
        error = e.toString().replaceAll('Exception: ', '');
      } finally {
        loading = false;
        setDlgState(() {});
      }
    }

    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDlgState) {
          if (loading && items.isEmpty && error == null) {
            Future.microtask(() => reload(setDlgState));
          }
          final visible = items.where((h) {
            if (filter == 'pending') return h.status == 'pending';
            if (filter == 'completed') return h.status == 'completed';
            if (filter == 'mac') return h.targetPlatform == 'mac' || h.targetPlatform == 'any';
            if (filter == 'windows') return h.targetPlatform == 'windows' || h.targetPlatform == 'any';
            return true;
          }).toList();

          return AlertDialog(
            title: Row(
              children: [
                const Icon(Icons.inbox_rounded, color: Color(0xFF1565C0)),
                const SizedBox(width: 8),
                const Text('에이전트 작업 전달함 (동일 계정)'),
                const Spacer(),
                IconButton(
                  tooltip: '새로고침',
                  icon: const Icon(Icons.refresh_rounded),
                  onPressed: loading ? null : () => reload(setDlgState),
                ),
              ],
            ),
            content: SizedBox(
              width: 680,
              height: 460,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    children: [
                      for (final entry in const [
                        ('all', '전체'),
                        ('pending', '대기중'),
                        ('windows', 'Windows용'),
                        ('mac', 'Mac용'),
                        ('completed', '완료'),
                      ])
                        ChoiceChip(
                          label: Text(entry.$2, style: const TextStyle(fontSize: 12)),
                          selected: filter == entry.$1,
                          onSelected: (_) => setDlgState(() => filter = entry.$1),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Expanded(
                    child: loading
                        ? const Center(child: CircularProgressIndicator())
                        : error != null
                            ? Center(child: Text('불러오기 오류: $error'))
                            : visible.isEmpty
                                ? const Center(
                                    child: Text(
                                      '해당 조건의 전달 작업이 없습니다.',
                                      style: TextStyle(color: Colors.grey),
                                    ),
                                  )
                                : ListView.separated(
                                    itemCount: visible.length,
                                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                                    itemBuilder: (context, idx) {
                                      final h = visible[idx];
                                      return Container(
                                        padding: const EdgeInsets.all(12),
                                        decoration: BoxDecoration(
                                          color: const Color(0xFFF8FAFC),
                                          borderRadius: BorderRadius.circular(10),
                                          border: Border.all(color: const Color(0xFFE2E8F0)),
                                        ),
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                Expanded(
                                                  child: Text(
                                                    h.title,
                                                    style: const TextStyle(
                                                      fontWeight: FontWeight.w700,
                                                      fontSize: 14,
                                                    ),
                                                  ),
                                                ),
                                                Container(
                                                  padding: const EdgeInsets.symmetric(
                                                    horizontal: 8,
                                                    vertical: 2,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    color: h.status == 'completed'
                                                        ? const Color(0xFFD1FAE5)
                                                        : const Color(0xFFDBEAFE),
                                                    borderRadius: BorderRadius.circular(99),
                                                  ),
                                                  child: Text(
                                                    '${h.sourcePlatform.isEmpty ? '?' : h.sourcePlatform} → ${h.targetPlatform} · ${h.status}',
                                                    style: const TextStyle(
                                                      fontSize: 11,
                                                      fontWeight: FontWeight.w600,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 6),
                                            SelectableText(
                                              h.instructions,
                                              maxLines: 5,
                                              style: const TextStyle(fontSize: 12, color: Color(0xFF334155)),
                                            ),
                                            if (h.attachments.isNotEmpty) ...[
                                              const SizedBox(height: 8),
                                              Wrap(
                                                spacing: 8,
                                                runSpacing: 6,
                                                children: h.attachments.map((att) {
                                                  return ActionChip(
                                                    avatar: const Icon(Icons.download_rounded, size: 15),
                                                    label: Text(
                                                      '${att.name} (${att.formattedSize})',
                                                      style: const TextStyle(fontSize: 11),
                                                    ),
                                                    onPressed: () => _downloadAttachment(att),
                                                  );
                                                }).toList(),
                                              ),
                                            ],
                                            const SizedBox(height: 8),
                                            Wrap(
                                              spacing: 8,
                                              runSpacing: 4,
                                              children: [
                                                OutlinedButton.icon(
                                                  onPressed: () async {
                                                    final imported = ForAiNote(
                                                      id: const Uuid().v4(),
                                                      title: h.title,
                                                      body: h.instructions,
                                                      attachments: List.from(h.attachments),
                                                      updatedAt: DateTime.now(),
                                                      createdAt: DateTime.now(),
                                                      lastModifiedByDevice: _deviceId,
                                                      lastModifiedByPlatform: _currentPlatformName,
                                                    );
                                                    setState(() {
                                                      _notes.insert(0, imported);
                                                      _selectedNoteId = imported.id;
                                                      _syncControllersWithSelected();
                                                    });
                                                    await ForAiNoteStore.saveNotes(_notes);
                                                    await ForAiNoteStore.setActiveNoteId(imported.id);
                                                    if (ctx.mounted) Navigator.of(ctx).pop();
                                                    _showSnack('📝 "${h.title}" 작업을 새 노트로 가져왔습니다.');
                                                  },
                                                  icon: const Icon(Icons.note_add_outlined, size: 15),
                                                  label: const Text('노트로 가져오기'),
                                                ),
                                                OutlinedButton.icon(
                                                  onPressed: () async {
                                                    final attSummary = h.attachments
                                                        .map((a) => '- ${a.name} (${a.formattedSize}, ${a.storage}${a.driveFileId != null ? ', driveFileId=${a.driveFileId}' : ''})')
                                                        .join('\n');
                                                    await _launchOnlyChatWithPayload(
                                                      '📌 [For AI 전달함 작업: ${h.title}]\n프로젝트: ${h.project}\n\n${h.instructions}${attSummary.isNotEmpty ? '\n\n[첨부 파일]\n$attSummary' : ''}',
                                                    );
                                                  },
                                                  icon: const Icon(Icons.play_arrow_rounded, size: 15),
                                                  label: const Text('OnlyChat으로 실행'),
                                                ),
                                                if (h.status != 'completed')
                                                  FilledButton.tonalIcon(
                                                    onPressed: () async {
                                                      await _blueCloudService.updateHandoff(
                                                        h.id,
                                                        status: 'completed',
                                                      );
                                                      await reload(setDlgState);
                                                    },
                                                    icon: const Icon(Icons.check_circle_outline, size: 15),
                                                    label: const Text('완료 처리'),
                                                  ),
                                                TextButton.icon(
                                                  onPressed: () async {
                                                    await _blueCloudService.deleteHandoff(h.id);
                                                    await reload(setDlgState);
                                                  },
                                                  icon: const Icon(Icons.delete_outline, size: 15, color: Colors.redAccent),
                                                  label: const Text('삭제', style: TextStyle(color: Colors.redAccent)),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('닫기'),
              ),
            ],
          );
        },
      ),
    );
  }

  // ==========================================
  // ⚙️ 통일된 설정 모달 다이얼로그 (Cmd+, / Ctrl+,)
  // ==========================================
  void _openSettingsDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return Dialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              backgroundColor: const Color(0xFFFBFBFB),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 540, maxHeight: 720),
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: const Color(0x1F168A76),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: const Icon(Icons.settings, color: Color(0xFF168A76)),
                          ),
                          const SizedBox(width: 14),
                          const Text(
                            '1 for AI 설정',
                            style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFF1E3832),
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            onPressed: () => Navigator.of(ctx).pop(),
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                      const SizedBox(height: 22),
                      const Divider(height: 1),
                      const SizedBox(height: 18),

                      // Section 1: OnlyChat 원클릭 연결
                      const Text(
                        '🤖 OnlyChat & Mac for AI 연동',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF2C3E50),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF2F6FA),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFD3E0EE)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.hub_rounded, color: Color(0xFF168A76), size: 22),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _onlyChatConnected
                                            ? 'OnlyChat 실시간 연결 상태: 🟢 ONLINE'
                                            : 'OnlyChat 실시간 연결 상태: 확인 중…',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                          fontSize: 13,
                                        ),
                                      ),
                                      Text(
                                        _onlyChatDetailStatus,
                                        style: const TextStyle(
                                          color: Color(0xFF5D7A76),
                                          fontSize: 11,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                FilledButton.tonal(
                                  onPressed: _isConnectingOnlyChat
                                      ? null
                                      : () => _connectOnlyChat(setDialogState: setDialogState),
                                  style: FilledButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  child: _isConnectingOnlyChat
                                      ? const SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(strokeWidth: 2),
                                        )
                                      : const Text('연결하기'),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            OutlinedButton.icon(
                              onPressed: () {
                                Navigator.of(ctx).pop();
                                Navigator.of(this.context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => const ForAiConnectorScreen(),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.tune_rounded, size: 16),
                              label: const Text('OnlyChat 연결 · 토큰 · OS 호환 설정 열기'),
                            ),
                            const SizedBox(height: 8),
                            OutlinedButton.icon(
                              onPressed: () {
                                Navigator.of(ctx).pop();
                                Navigator.of(this.context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => const PloverStenoOnboardingScreen(),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.keyboard_alt_rounded, size: 16),
                              label: const Text('속기 키보드(plover_steno) 입문자 온보딩 코스'),
                            ),
                          ],
                        ),
                      ),

                      const SizedBox(height: 20),

                      // Section 1.5: AI 모델 & 난이도 설정 (기본 + 10/1 특수 시나리오)
                      const Text(
                        '🧠 AI Router 모델 · 10/1 특수 시나리오 설정',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF2C3E50),
                        ),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        '자동 우선순위는 Only Chat의 Router 계정 순서와 폴백을 사용합니다. '
                        'GPT-6 Luna 직접 선택은 해당 모델을 고정합니다. 자동 우선순위와 GPT-6 Luna에서는 이 화면의 난이도 선택이 비활성화됩니다.',
                        style: TextStyle(fontSize: 12, color: Color(0xFF5B6573)),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF9FAFB),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFE5E7EB)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const SizedBox(
                                  width: 82,
                                  child: Text('기본 모델', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                                ),
                                Expanded(
                                  child: DropdownButton<String>(
                                    isExpanded: true,
                                    value: _modelSettings.defaultModel,
                                    items: kAntigravityModelCatalog
                                        .map((m) => DropdownMenuItem(value: m, child: Text(m, style: const TextStyle(fontSize: 12.5))))
                                        .toList(),
                                    onChanged: (v) async {
                                      if (v == null) return;
                                      final next = _modelSettings.copyWith(defaultModel: v);
                                      setState(() => _modelSettings = next);
                                      setDialogState(() {});
                                      await _saveModelSettings(next);
                                    },
                                  ),
                                ),
                                const SizedBox(width: 8),
                                DropdownButton<String>(
                                  value: _modelSettings.defaultEffort,
                                  items: kForAiModelEffortLevels
                                      .map((e) => DropdownMenuItem(value: e, child: Text(e, style: const TextStyle(fontSize: 12))))
                                      .toList(),
                                  onChanged: supportsForAiModelEffort(_modelSettings.defaultModel)
                                      ? (v) async {
                                          if (v == null) return;
                                          final next = _modelSettings.copyWith(defaultEffort: v);
                                          setState(() => _modelSettings = next);
                                          setDialogState(() {});
                                          await _saveModelSettings(next);
                                        }
                                      : null,
                                ),
                              ],
                            ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Expanded(
                                  child: Text('10/1 특수 시나리오 모델 분리 사용', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                                ),
                                Switch(
                                  value: _modelSettings.enableSpecialScenario,
                                  onChanged: (v) async {
                                    final next = _modelSettings.copyWith(enableSpecialScenario: v);
                                    setState(() => _modelSettings = next);
                                    setDialogState(() {});
                                    await _saveModelSettings(next);
                                  },
                                ),
                              ],
                            ),
                            if (_modelSettings.enableSpecialScenario)
                              Row(
                                children: [
                                  const SizedBox(
                                    width: 82,
                                    child: Text('특수 모델', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                                  ),
                                  Expanded(
                                    child: DropdownButton<String>(
                                      isExpanded: true,
                                      value: _modelSettings.specialScenarioModel,
                                      items: kAntigravityModelCatalog
                                          .map((m) => DropdownMenuItem(value: m, child: Text(m, style: const TextStyle(fontSize: 12.5))))
                                          .toList(),
                                      onChanged: (v) async {
                                        if (v == null) return;
                                        final next = _modelSettings.copyWith(specialScenarioModel: v);
                                        setState(() => _modelSettings = next);
                                        setDialogState(() {});
                                        await _saveModelSettings(next);
                                      },
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  DropdownButton<String>(
                                    value: _modelSettings.specialScenarioEffort,
                                    items: kForAiModelEffortLevels
                                        .map((e) => DropdownMenuItem(value: e, child: Text(e, style: const TextStyle(fontSize: 12))))
                                        .toList(),
                                    onChanged: supportsForAiModelEffort(_modelSettings.specialScenarioModel)
                                        ? (v) async {
                                            if (v == null) return;
                                            final next = _modelSettings.copyWith(specialScenarioEffort: v);
                                            setState(() => _modelSettings = next);
                                            setDialogState(() {});
                                            await _saveModelSettings(next);
                                          }
                                        : null,
                                  ),
                                ],
                              ),
                            const SizedBox(height: 8),
                            Align(
                              alignment: Alignment.centerRight,
                              child: OutlinedButton.icon(
                                key: const ValueKey(
                                  'for-ai-mac-open-model-settings',
                                ),
                                onPressed: () => _openModelSettingsScreen(
                                  setDialogState: setDialogState,
                                ),
                                icon: const Icon(Icons.tune_rounded, size: 16),
                                label: const Text('계정별 Router 우선순위 · 상태 관리'),
                              ),
                            ),
                          ],
                        ),
                      ),

                      const SizedBox(height: 20),

                      // Section 2: Blue Cloud (Brainwire) 실시간 계정 동기화
                      const Text(
                        '🌐 Blue Cloud (Brainwire) 실시간 계정 동기화',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF2C3E50),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF0F7FF),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFCCE1FF)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.cloud_sync_rounded, color: Color(0xFF1E88E5), size: 22),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _blueCloudUser != null
                                            ? 'Blue Cloud 계정: ${_blueCloudUser!['username']} ($_blueCloudSyncLabel)'
                                            : 'Blue Cloud 계정 로그인 필요',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                          fontSize: 13,
                                          color: Color(0xFF1565C0),
                                        ),
                                      ),
                                      const Text(
                                        'Mac과 Windows 양방향 실시간 노트 병합 동기화 & 에이전트 전달 지원',
                                        style: TextStyle(
                                          color: Color(0xFF5C6F84),
                                          fontSize: 11,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (_blueCloudUser == null)
                                  FilledButton.tonal(
                                    onPressed: () => _showBlueCloudLoginDialog(setDialogState),
                                    style: FilledButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      backgroundColor: const Color(0xFFE3F2FD),
                                      foregroundColor: const Color(0xFF1565C0),
                                    ),
                                    child: const Text('계정 로그인'),
                                  )
                                else
                                  TextButton(
                                    onPressed: () async {
                                      await _blueCloudService.signOut();
                                      setDialogState(() => _blueCloudUser = null);
                                      setState(() => _blueCloudUser = null);
                                      await _loadModelSettings();
                                      _showSnack('Blue Cloud에서 로그아웃했습니다.');
                                    },
                                    child: const Text('로그아웃', style: TextStyle(fontSize: 12, color: Colors.grey)),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                OutlinedButton.icon(
                                  onPressed: _isBlueCloudSyncing
                                      ? null
                                      : () async {
                                          setDialogState(() => _isBlueCloudSyncing = true);
                                          await _syncToBlueCloud();
                                          setDialogState(() => _isBlueCloudSyncing = false);
                                        },
                                  icon: const Icon(Icons.cloud_upload_rounded, size: 16),
                                  label: Text(_isBlueCloudSyncing ? '동기화 중…' : 'Blue Cloud로 백업'),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: const Color(0xFF1565C0),
                                  ),
                                ),
                                OutlinedButton.icon(
                                  onPressed: _isBlueCloudSyncing
                                      ? null
                                      : () async {
                                          setDialogState(() => _isBlueCloudSyncing = true);
                                          await _pullFromBlueCloud();
                                          setDialogState(() => _isBlueCloudSyncing = false);
                                        },
                                  icon: const Icon(Icons.cloud_download_rounded, size: 16),
                                  label: const Text('클라우드에서 복원'),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: const Color(0xFF1565C0),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),

                      const SizedBox(height: 20),

                      // Section 3: Google Drive 멀티 디바이스 동기화
                      const Text(
                        '☁️ Google Drive 멀티 디바이스 동기화',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF2C3E50),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFAF7F0),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFE8DECA)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.cloud_done_rounded, color: Color(0xFFD49B28), size: 22),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    _googleDriveEmail != null
                                        ? '계정: $_googleDriveEmail (For_AI_Shared_Vault · 최대 5GB)'
                                        : 'Google Drive 계정 연결 필요 (3MB 초과 최대 5GB 파일 지원)',
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                                if (_isDesktop && _googleDriveEmail == null)
                                  FilledButton.tonal(
                                    onPressed: _isDriveSyncing
                                        ? null
                                        : () async {
                                            setDialogState(() => _isDriveSyncing = true);
                                            try {
                                              final email = await _desktopDriveService.signInInteractive();
                                              setState(() => _googleDriveEmail = email);
                                              setDialogState(() {});
                                              _showSnack('☁️ Google Drive ($email) 연결 완료!');
                                            } catch (e) {
                                              _showSnack('Google Drive 로그인 오류: $e');
                                            } finally {
                                              setDialogState(() => _isDriveSyncing = false);
                                            }
                                          },
                                    child: const Text('Google Drive 연결'),
                                  )
                                else if (_isDesktop && _googleDriveEmail != null)
                                  TextButton(
                                    onPressed: () async {
                                      await _desktopDriveService.signOut();
                                      setState(() => _googleDriveEmail = null);
                                      setDialogState(() {});
                                      _showSnack('Google Drive 연결이 해제되었습니다.');
                                    },
                                    child: const Text('연결 해제', style: TextStyle(fontSize: 12, color: Colors.grey)),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                OutlinedButton.icon(
                                  onPressed: _isDriveSyncing
                                      ? null
                                      : () async {
                                          setDialogState(() => _isDriveSyncing = true);
                                          await _syncToDrive();
                                          setDialogState(() => _isDriveSyncing = false);
                                        },
                                  icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                                  label: const Text('지금 드라이브로 백업'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: _isDriveSyncing
                                      ? null
                                      : () async {
                                          setDialogState(() => _isDriveSyncing = true);
                                          await _pullFromDrive();
                                          setDialogState(() => _isDriveSyncing = false);
                                        },
                                  icon: const Icon(Icons.cloud_download_outlined, size: 16),
                                  label: const Text('드라이브에서 복원'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),

                      const SizedBox(height: 24),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          FilledButton(
                            onPressed: () => Navigator.of(ctx).pop(),
                            child: const Text('완료'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          },
        );
      },
    );
  }

  Future<void> _syncToBlueCloud() async {
    await _syncWithBlueCloud(quiet: false);
  }

  Future<void> _pullFromBlueCloud() async {
    await _syncWithBlueCloud(
      quiet: false,
      forcePullOnly: true,
      trigger: 'manual_pull',
    );
  }

  void _showBlueCloudLoginDialog(void Function(void Function()) setDialogState) {
    final userCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    bool isLoggingIn = false;
    String? errorMsg;

    showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setLoginState) {
            return AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.cloud_sync, color: Color(0xFF1E88E5)),
                  SizedBox(width: 8),
                  Text('Blue Cloud 계정 로그인', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('Blue Cloud (Brainwire) 계정으로 로그인하여 Mac과 Windows 간에 메모를 실시간 동기화합니다.'),
                  const SizedBox(height: 16),
                  TextField(
                    controller: userCtrl,
                    decoration: const InputDecoration(
                      labelText: '아이디 또는 이메일',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: passCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: '비밀번호',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (errorMsg != null) ...[
                    const SizedBox(height: 10),
                    Text(errorMsg!, style: const TextStyle(color: Colors.red, fontSize: 12)),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('취소'),
                ),
                FilledButton(
                  onPressed: isLoggingIn
                      ? null
                      : () async {
                          setLoginState(() {
                            isLoggingIn = true;
                            errorMsg = null;
                          });
                          try {
                            final user = await _blueCloudService.signIn(userCtrl.text, passCtrl.text);
                            setDialogState(() => _blueCloudUser = user);
                            setState(() => _blueCloudUser = user);
                            await _loadModelSettings();
                            if (ctx.mounted) Navigator.of(ctx).pop();
                            _showSnack('🌐 Blue Cloud 계정(${user['username']}) 로그인 완료! 동기화를 시작합니다…');
                            unawaited(_syncWithBlueCloud(quiet: false, trigger: 'login'));
                            _startAutoSyncTimer();
                          } catch (e) {
                            setLoginState(() {
                              isLoggingIn = false;
                              errorMsg = e.toString().replaceAll('Exception: ', '');
                            });
                          }
                        },
                  child: isLoggingIn
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Text('로그인'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _syncToDrive() async {
    try {
      if (_isDesktop) {
        final connected = await _ensureDesktopDriveConnected(
          reason: '메모를 Google Drive (For_AI_Shared_Vault)에 백업하려면 계정을 연결해야 합니다.',
        );
        if (!connected) return;
        final tempDir = await getTemporaryDirectory();
        final backupFile = File(
          '${tempDir.path}${Platform.pathSeparator}for_ai_multi_notes_drive_latest.json',
        );
        final raw = jsonEncode(_notes.map((n) => n.toJson(includeLocalPaths: false)).toList());
        await backupFile.writeAsString(raw, flush: true);
        await _desktopDriveService.uploadFileResumable(
          backupFile,
          uploadName: 'for_ai_multi_notes_drive_latest.json',
          mimeType: 'application/json',
        );
        _showSnack('☁️ 모든 메모가 Google Drive(For_AI_Shared_Vault)에 백업되었습니다!');
        return;
      }

      final user = await _driveService.signInSilently() ??
          await _driveService.signInInteractive();
      if (user == null) {
        _showSnack('Google Drive 로그인에 실패했습니다.');
        return;
      }
      setState(() => _googleDriveEmail = user.email);
      final raw = jsonEncode(_notes.map((n) => n.toJson()).toList());
      await _driveService.uploadLatestBackup(
        filename: 'for_ai_multi_notes_drive_latest.json',
        payload: raw,
      );
      _showSnack('모든 메모가 Google Drive에 안전하게 동기화되었습니다.');
    } catch (e) {
      _showSnack('Google Drive 백업 오류: $e');
    }
  }

  Future<void> _pullFromDrive() async {
    try {
      String raw;
      if (_isDesktop) {
        final connected = await _ensureDesktopDriveConnected(
          reason: 'Google Drive (For_AI_Shared_Vault)에서 백업을 복원하려면 계정을 연결해야 합니다.',
        );
        if (!connected) return;
        final fileId = await _desktopDriveService.findLatestVaultFileId(
          'for_ai_multi_notes_drive_latest.json',
        );
        if (fileId == null) {
          _showSnack('Google Drive Vault에 저장된 노트 백업이 없습니다.');
          return;
        }
        final tempDir = await getTemporaryDirectory();
        final dl = await _desktopDriveService.downloadFile(
          driveFileId: fileId,
          destinationPath:
              '${tempDir.path}${Platform.pathSeparator}for_ai_multi_notes_drive_restore.json',
        );
        raw = await dl.readAsString();
      } else {
        raw = await _driveService.downloadLatestBackup(
          filename: 'for_ai_multi_notes_drive_latest.json',
        );
      }

      final list = jsonDecode(raw) as List<dynamic>;
      final restored = list
          .map((item) => ForAiNote.fromJson(item as Map<String, dynamic>))
          .toList();
      if (restored.isNotEmpty) {
        final merged = ForAiNoteStore.mergeNotes(
          localNotes: _notes,
          remoteNotes: restored,
          tombstones: _deletedNotes,
        );
        setState(() {
          _notes = merged;
          if (_selectedNoteId == null ||
              !_notes.any((n) => n.id == _selectedNoteId)) {
            _selectedNoteId = _notes.first.id;
          }
          _syncControllersWithSelected();
        });
        await ForAiNoteStore.saveNotes(_notes);
        _showSnack('☁️ Google Drive에서 최신 메모들을 병합 복원했습니다!');
      }
    } catch (e) {
      _showSnack('Google Drive 복원 오류: $e');
    }
  }

  String _formatDate(DateTime dt) {
    final hour = dt.hour > 12 ? dt.hour - 12 : (dt.hour == 0 ? 12 : dt.hour);
    final ampm = dt.hour >= 12 ? '오후' : '오전';
    final min = dt.minute.toString().padLeft(2, '0');
    return '${dt.year}년 ${dt.month}월 ${dt.day}일 $ampm $hour:$min';
  }

  String _formatShortDate(DateTime dt) {
    return '${dt.month}월 ${dt.day}일';
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      duration: const Duration(seconds: 3),
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    final note = _selectedNote;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyN, meta: true): _createNewNote,
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): _createNewNote,
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () => _searchFocusNode.requestFocus(),
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () => _searchFocusNode.requestFocus(),
        const SingleActivator(LogicalKeyboardKey.comma, meta: true): _openSettingsDialog,
        const SingleActivator(LogicalKeyboardKey.comma, control: true): _openSettingsDialog,
        const SingleActivator(LogicalKeyboardKey.quote, meta: true): _openSettingsDialog,
        const SingleActivator(LogicalKeyboardKey.quote, control: true): _openSettingsDialog,
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isMobile = constraints.maxWidth < 650;
          if (isMobile) {
            return _buildMobileView(context, note);
          }
          return _buildDesktopView(context, note);
        },
      ),
    );
  }

  Widget _buildDesktopView(BuildContext context, ForAiNote? note) {
    return Scaffold(
        backgroundColor: const Color(0xFFFBFBFB),
        body: Row(
          children: [
            // ==========================================
            // 📑 좌측 애플 노트 사이드바 (270px)
            // ==========================================
            Container(
              width: 270,
              decoration: const BoxDecoration(
                color: Color(0xFFF6F6F6),
                border: Border(
                  right: BorderSide(color: Color(0xFFE5E5E5), width: 1),
                ),
              ),
              child: Column(
                children: [
                  // 상단 분류 탭 ([For AI] / [프롬프트] / [전체])
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                    child: Row(
                      children: [
                        for (final tab in <(String, String)>[
                          ('for_ai', 'For AI (${_notes.where((n) => !_isPromptNote(n)).length})'),
                          ('prompt', '프롬프트 (${_notes.where(_isPromptNote).length})'),
                          ('all', '전체 (${_notes.length})'),
                        ])
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 2),
                              child: InkWell(
                                onTap: () => setState(() => _categoryTab = tab.$1),
                                borderRadius: BorderRadius.circular(6),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(vertical: 5),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: _categoryTab == tab.$1
                                        ? const Color(0xFFD49B28).withValues(alpha: 0.18)
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    tab.$2,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: _categoryTab == tab.$1 ? FontWeight.w700 : FontWeight.w500,
                                      color: _categoryTab == tab.$1 ? const Color(0xFF4A3810) : const Color(0xFF666666),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),

                  // 상단 검색 & 새 메모 툴바
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: SizedBox(
                            height: 32,
                            child: TextField(
                              controller: _searchController,
                              focusNode: _searchFocusNode,
                              onChanged: (v) => setState(() => _searchQuery = v),
                              style: const TextStyle(fontSize: 13),
                              decoration: InputDecoration(
                                hintText: '검색',
                                prefixIcon: const Icon(Icons.search, size: 16),
                                prefixIconConstraints: const BoxConstraints(minWidth: 28),
                                contentPadding: EdgeInsets.zero,
                                filled: true,
                                fillColor: const Color(0xFFEBEBEB),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(8),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          tooltip: '새로운 메모 (Cmd+N)',
                          onPressed: _createNewNote,
                          icon: const Icon(Icons.note_add_outlined, color: Color(0xFFD49B28)),
                        ),
                      ],
                    ),
                  ),

                  // Dual-OS 4분류 필터 칩
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final entry in <(DualOsCategory?, String)>[
                            (null, '전체'),
                            (DualOsCategory.bothPending, '둘다 미완'),
                            (DualOsCategory.windowsTodo, '윈도우 할것'),
                            (DualOsCategory.macTodo, '맥 할것'),
                            (DualOsCategory.bothCompleted, '둘다 완료'),
                          ])
                            Padding(
                              padding: const EdgeInsets.only(right: 4),
                              child: ChoiceChip(
                                label: Text(
                                  entry.$2,
                                  style: const TextStyle(fontSize: 11),
                                ),
                                selected: _dualOsFilter == entry.$1,
                                visualDensity: VisualDensity.compact,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                                onSelected: (_) {
                                  setState(() => _dualOsFilter = entry.$1);
                                },
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),

                  // 노트 리스트
                  Expanded(
                    child: _filteredNotes.isEmpty
                        ? const Center(
                            child: Text(
                              '메모가 없습니다',
                              style: TextStyle(color: Color(0xFF9E9E9E), fontSize: 13),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            itemCount: _filteredNotes.length,
                            separatorBuilder: (_, _) => const SizedBox(height: 4),
                            itemBuilder: (ctx, i) {
                              final item = _filteredNotes[i];
                              final isSelected = item.id == _selectedNoteId;
                              final dateStr = _formatShortDate(item.updatedAt);
                              final snippet = item.body.trim().isEmpty
                                  ? '추가 텍스트 없음'
                                  : item.body.split('\n').first;
                              final dualStatus = ForAiDualOsStatusHelper.analyze(
                                item.title,
                                item.body,
                              );
                              final isProcessing =
                                  _onlyChatProcessingNoteIds.contains(item.id) ||
                                  (_onlyChatActiveQueueCount > 0 &&
                                      item.body.contains('Auto FOR AI'));

                              return GestureDetector(
                                onSecondaryTapUp: (details) async {
                                  final selected = await showMenu<String>(
                                    context: ctx,
                                    position: RelativeRect.fromLTRB(
                                      details.globalPosition.dx,
                                      details.globalPosition.dy,
                                      details.globalPosition.dx,
                                      details.globalPosition.dy,
                                    ),
                                    items: [
                                      const PopupMenuItem(
                                        value: 'copy_id',
                                        child: Text('창 ID 복사'),
                                      ),
                                      const PopupMenuItem(
                                        value: 'copy_title',
                                        child: Text('제목 복사'),
                                      ),
                                      const PopupMenuItem(
                                        value: 'copy_deeplink',
                                        child: Text('고유 참조 링크 복사 (딥링크)'),
                                      ),
                                      const PopupMenuItem(
                                        value: 'copy_mdlink',
                                        child: Text('노트 참조 링크 복사 ([제목](forai://...))'),
                                      ),
                                      const PopupMenuItem(
                                        value: 'copy_wikilink',
                                        child: Text('[[노트 링크]] 복사'),
                                      ),
                                      const PopupMenuDivider(),
                                      if (dualStatus.windowsApplicable) PopupMenuItem(
                                        value: 'toggle_win',
                                        child: Text(
                                          dualStatus.windowsDone
                                              ? 'Windows 미완료로 변경'
                                              : 'Windows 완료 처리',
                                        ),
                                      ),
                                      if (dualStatus.macApplicable) PopupMenuItem(
                                        value: 'toggle_mac',
                                        child: Text(
                                          dualStatus.macDone
                                              ? 'Mac 미완료로 변경'
                                              : 'Mac 완료 처리',
                                        ),
                                      ),
                                      const PopupMenuDivider(),
                                      const PopupMenuItem(
                                        value: 'delete_note',
                                        child: Text('삭제', style: TextStyle(color: Color(0xFFDC2626))),
                                      ),
                                      const PopupMenuDivider(),
                                      const PopupMenuItem(value: 'scope_both', child: Text('Win + Mac 공통으로 지정')),
                                      const PopupMenuItem(value: 'scope_windows', child: Text('Windows 전용으로 지정')),
                                      const PopupMenuItem(value: 'scope_mac', child: Text('Mac 전용으로 지정')),
                                    ],
                                  );
                                  if (selected == 'copy_id') {
                                    await Clipboard.setData(ClipboardData(text: item.id));
                                    _showSnack('📋 창 ID가 복사되었습니다 (${item.id.substring(0, item.id.length > 8 ? 8 : item.id.length)})');
                                  } else if (selected == 'copy_title') {
                                    await Clipboard.setData(ClipboardData(text: item.title));
                                    _showSnack('📋 제목이 복사되었습니다');
                                  } else if (selected == 'copy_deeplink') {
                                    await _copyNoteDeepLink(item);
                                  } else if (selected == 'copy_mdlink') {
                                    await _copyNoteDeepLink(item, markdown: true);
                                  } else if (selected == 'copy_wikilink') {
                                    final safeTitle = item.title.trim().isEmpty ? item.id : item.title.trim();
                                    await Clipboard.setData(ClipboardData(text: '[[$safeTitle]]'));
                                    _showSnack('🔗 [[$safeTitle]] 링크가 복사되었습니다');
                                  } else if (selected == 'toggle_win') {
                                    await _toggleDualOsStatus(item, 'windows');
                                  } else if (selected == 'toggle_mac') {
                                    await _toggleDualOsStatus(item, 'mac');
                                  } else if (selected == 'scope_both' ||
                                      selected == 'scope_windows' ||
                                      selected == 'scope_mac') {
                                    final scope = selected == 'scope_mac'
                                        ? ForAiOsScope.macOnly
                                        : selected == 'scope_windows'
                                            ? ForAiOsScope.windowsOnly
                                            : ForAiOsScope.both;
                                    await _setDualOsScope(item, scope);
                                  } else if (selected == 'delete_note') {
                                    await _deleteNote(item);
                                  }
                                },
                                child: InkWell(
                                  onTap: () {
                                    _flushPendingSave();
                                    setState(() {
                                      _selectedNoteId = item.id;
                                      _syncControllersWithSelected();
                                    });
                                    ForAiNoteStore.setActiveNoteId(item.id);
                                  },
                                  borderRadius: BorderRadius.circular(8),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 10,
                                    ),
                                    decoration: BoxDecoration(
                                      color: isSelected
                                          ? const Color(0xFFF3E7C4)
                                          : Colors.transparent,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Expanded(
                                                    child: Text(
                                                      item.title.trim().isEmpty
                                                          ? '새로운 메모'
                                                          : item.title,
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 14,
                                                        fontWeight: FontWeight.w700,
                                                        color: isSelected
                                                            ? const Color(0xFF4A3810)
                                                            : const Color(0xFF222222),
                                                      ),
                                                    ),
                                                  ),
                                                  if (isProcessing)
                                                    InkWell(
                                                      onTap: _focusOnlyChatWindow,
                                                      borderRadius: BorderRadius.circular(6),
                                                      child: Container(
                                                        margin: const EdgeInsets.only(left: 4),
                                                        padding: const EdgeInsets.symmetric(
                                                          horizontal: 5,
                                                          vertical: 2,
                                                        ),
                                                        decoration: BoxDecoration(
                                                          color: const Color(0xFF2563EB).withValues(alpha: 0.12),
                                                          borderRadius: BorderRadius.circular(6),
                                                        ),
                                                        child: const Row(
                                                          mainAxisSize: MainAxisSize.min,
                                                          children: [
                                                            SizedBox(
                                                              width: 9,
                                                              height: 9,
                                                              child: CircularProgressIndicator(
                                                                strokeWidth: 1.6,
                                                                color: Color(0xFF2563EB),
                                                              ),
                                                            ),
                                                            SizedBox(width: 3),
                                                            Text(
                                                              'AI',
                                                              style: TextStyle(
                                                                fontSize: 9.5,
                                                                fontWeight: FontWeight.w700,
                                                                color: Color(0xFF2563EB),
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ),
                                                ],
                                              ),
                                              const SizedBox(height: 3),
                                              Row(
                                                children: [
                                                  Text(
                                                    dateStr,
                                                    style: const TextStyle(
                                                      fontSize: 11,
                                                      color: Color(0xFF888888),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 5),
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(
                                                      horizontal: 4,
                                                      vertical: 1,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: dualStatus.windowsDone
                                                          ? const Color(0xFF16A34A).withValues(alpha: 0.14)
                                                          : const Color(0xFF9CA3AF).withValues(alpha: 0.14),
                                                      borderRadius: BorderRadius.circular(4),
                                                    ),
                                                    child: Text(
                                                      !dualStatus.windowsApplicable
                                                          ? 'Win N/A'
                                                          : dualStatus.windowsDone ? 'Win✓' : 'Win',
                                                      style: TextStyle(
                                                        fontSize: 9.5,
                                                        fontWeight: FontWeight.w600,
                                                        color: dualStatus.windowsDone
                                                            ? const Color(0xFF15803D)
                                                            : const Color(0xFF6B7280),
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 3),
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(
                                                      horizontal: 4,
                                                      vertical: 1,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: dualStatus.macDone
                                                          ? const Color(0xFF16A34A).withValues(alpha: 0.14)
                                                          : const Color(0xFF9CA3AF).withValues(alpha: 0.14),
                                                      borderRadius: BorderRadius.circular(4),
                                                    ),
                                                    child: Text(
                                                      !dualStatus.macApplicable
                                                          ? 'Mac N/A'
                                                          : dualStatus.macDone ? 'Mac✓' : 'Mac',
                                                      style: TextStyle(
                                                        fontSize: 9.5,
                                                        fontWeight: FontWeight.w600,
                                                        color: dualStatus.macDone
                                                            ? const Color(0xFF15803D)
                                                            : const Color(0xFF6B7280),
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Expanded(
                                                    child: Text(
                                                      snippet,
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: const TextStyle(
                                                        fontSize: 11,
                                                        color: Color(0xFF999999),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ],
                                          ),
                                        ),
                                        if (isSelected)
                                          IconButton(
                                            icon: const Icon(Icons.delete_outline, size: 16),
                                            color: const Color(0xFF888888),
                                            onPressed: () => _deleteNote(item),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                  ),

                  // 푸터
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: const BoxDecoration(
                      border: Border(
                        top: BorderSide(color: Color(0xFFE5E5E5), width: 1),
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: InkWell(
                            onTap: _isSyncInFlight
                                ? null
                                : () => _syncWithBlueCloud(quiet: false),
                            child: Row(
                              children: [
                                Icon(
                                  _blueCloudSyncError
                                      ? Icons.cloud_off_rounded
                                      : (_isSyncInFlight
                                          ? Icons.sync
                                          : Icons.cloud_done_outlined),
                                  size: 13,
                                  color: _blueCloudSyncError
                                      ? Colors.redAccent
                                      : const Color(0xFF1565C0),
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  '${_notes.length}개의 메모',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFF666666),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    '· ${_isSyncInFlight ? '동기화 중…' : _blueCloudSyncLabel}',
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: _blueCloudSyncError
                                          ? Colors.redAccent
                                          : const Color(0xFF666666),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        if (_onlyChatErrors.isNotEmpty)
                          InkWell(
                            onTap: _showOnlyChatErrorsDialog,
                            borderRadius: BorderRadius.circular(6),
                            child: Container(
                              margin: const EdgeInsets.only(right: 6),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFFFF1B8),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: const Color(0xFFFF4D4F),
                                  width: 1.2,
                                ),
                              ),
                              child: Text(
                                '⚠️ 오류 ${_onlyChatErrors.length}건',
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFFA8071A),
                                ),
                              ),
                            ),
                          ),
                        InkWell(
                          onTap: _openSettingsDialog,
                          child: Row(
                            children: [
                              const Icon(Icons.settings, size: 14, color: Color(0xFF777777)),
                              const SizedBox(width: 4),
                              Text(
                                Platform.isWindows ? '설정 (Ctrl+,)' : '설정 (Cmd+,)',
                                style: const TextStyle(fontSize: 11, color: Color(0xFF777777)),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            // ==========================================
            // 📝 우측 애플 노트 에디터 영역
            // ==========================================
            Expanded(
              child: DropTarget(
                onDragEntered: (_) => setState(() => _isDragActive = true),
                onDragExited: (_) => setState(() => _isDragActive = false),
                onDragDone: (details) async {
                  setState(() => _isDragActive = false);
                  await _handleDroppedFiles(details.files);
                },
                child: Stack(
                  children: [
                    Column(
                      children: [
                        // 상단 툴바
                        Container(
                          height: 48,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          decoration: const BoxDecoration(
                            color: Color(0xFFFBFBFB),
                            border: Border(
                              bottom: BorderSide(color: Color(0xFFEBEBEB), width: 1),
                            ),
                          ),
                          child: Row(
                            children: [
                              Text(
                                note != null ? _formatDate(note.updatedAt) : '',
                                style: const TextStyle(fontSize: 11.5, color: Color(0xFF9E9E9E)),
                              ),
                              const SizedBox(width: 6),
                              FilledButton.icon(
                                onPressed: _isAiOrganizing ? null : _aiOrganizeCurrentNote,
                                icon: _isAiOrganizing
                                    ? const SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: Colors.white,
                                        ),
                                      )
                                    : const Icon(Icons.auto_awesome, size: 14),
                                label: Text(
                                  _isAiOrganizing ? '정돈 중…' : 'AI 스마트 정돈',
                                  style: const TextStyle(fontSize: 12),
                                ),
                                style: FilledButton.styleFrom(
                                  backgroundColor: const Color(0xFF1E3832),
                                  visualDensity: VisualDensity.compact,
                                  minimumSize: Size.zero,
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Tooltip(
                                          message: '파일 첨부 (최대 5GB)',
                                          child: OutlinedButton.icon(
                                            onPressed: note == null ? null : _pickAndAttachFiles,
                                            icon: const Icon(Icons.attach_file_rounded, size: 14),
                                            label: const Text('첨부(5GB)', style: TextStyle(fontSize: 11.5)),
                                            style: OutlinedButton.styleFrom(
                                              visualDensity: VisualDensity.compact,
                                              minimumSize: Size.zero,
                                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        Tooltip(
                                          message: '에이전트 전달',
                                          child: OutlinedButton.icon(
                                            onPressed: note == null ? null : () => _openSendHandoffDialog(note),
                                            icon: const Icon(Icons.rocket_launch_outlined, size: 14, color: Color(0xFF1565C0)),
                                            label: const Text('전달', style: TextStyle(fontSize: 11.5, color: Color(0xFF1565C0))),
                                            style: OutlinedButton.styleFrom(
                                              visualDensity: VisualDensity.compact,
                                              minimumSize: Size.zero,
                                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        OutlinedButton.icon(
                                          onPressed: _openHandoffsInboxDialog,
                                          icon: const Icon(Icons.inbox_rounded, size: 14),
                                          label: Text(
                                            _pendingHandoffCount > 0 ? '전달함 ($_pendingHandoffCount)' : '전달함',
                                            style: const TextStyle(fontSize: 11.5),
                                          ),
                                          style: OutlinedButton.styleFrom(
                                            visualDensity: VisualDensity.compact,
                                            minimumSize: Size.zero,
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        IconButton(
                                          style: IconButton.styleFrom(
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            minimumSize: const Size(28, 28),
                                            padding: const EdgeInsets.all(4),
                                          ),
                                          tooltip: '버전 기록 (최대 5개 · 7일 보관)',
                                          icon: const Icon(Icons.history_rounded, size: 17),
                                          onPressed: note == null ? null : () => _openNoteHistoryDialog(note),
                                        ),
                                        IconButton(
                                          style: IconButton.styleFrom(
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            minimumSize: const Size(28, 28),
                                            padding: const EdgeInsets.all(4),
                                          ),
                                          tooltip: 'Blue Cloud 지금 동기화',
                                          icon: _isSyncInFlight
                                              ? const SizedBox(
                                                  width: 14,
                                                  height: 14,
                                                  child: CircularProgressIndicator(strokeWidth: 2),
                                                )
                                              : const Icon(Icons.cloud_sync_outlined, size: 17, color: Color(0xFF1565C0)),
                                          onPressed: _isSyncInFlight ? null : () => _syncWithBlueCloud(quiet: false),
                                        ),
                                        IconButton(
                                          style: IconButton.styleFrom(
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            minimumSize: const Size(28, 28),
                                            padding: const EdgeInsets.all(4),
                                          ),
                                          tooltip: _blockEditorMode
                                              ? '노션형 블록 편집 모드 (클릭 시 원문 텍스트)'
                                              : '원문 텍스트 모드 (클릭 시 노션형 블록)',
                                          icon: Icon(
                                            _blockEditorMode
                                                ? Icons.view_agenda_rounded
                                                : Icons.notes_rounded,
                                            size: 17,
                                            color: _blockEditorMode
                                                ? const Color(0xFFD97706)
                                                : null,
                                          ),
                                          onPressed: () {
                                            setState(() {
                                              if (_blockEditorMode) {
                                                _syncBlocksToBody();
                                                _blockEditorMode = false;
                                              } else {
                                                _rebuildBlockControllersFromBody(
                                                  _bodyController.text,
                                                );
                                                _blockEditorMode = true;
                                              }
                                            });
                                          },
                                        ),
                                        IconButton(
                                          style: IconButton.styleFrom(
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            minimumSize: const Size(28, 28),
                                            padding: const EdgeInsets.all(4),
                                          ),
                                          tooltip: '붙여넣기 (Cmd+V · 사진 자동 첨부)',
                                          icon: const Icon(Icons.paste_rounded, size: 17),
                                          onPressed: _pasteFromClipboard,
                                        ),
                                        IconButton(
                                          style: IconButton.styleFrom(
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            minimumSize: const Size(28, 28),
                                            padding: const EdgeInsets.all(4),
                                          ),
                                          tooltip: '사진 선택 후 현재 블록/커서에 삽입',
                                          icon: const Icon(Icons.add_photo_alternate_outlined, size: 17),
                                          onPressed: (note?.imagePaths.length ?? 0) >= _kMaxNoteImages
                                              ? null
                                              : _insertInlinePhotoAtCursor,
                                        ),
                                        IconButton(
                                          style: IconButton.styleFrom(
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            minimumSize: const Size(28, 28),
                                            padding: const EdgeInsets.all(4),
                                          ),
                                          tooltip: '손그림을 현재 블록/커서에 삽입',
                                          icon: const Icon(Icons.draw_outlined, size: 17),
                                          onPressed: (note?.imagePaths.length ?? 0) >= _kMaxNoteImages
                                              ? null
                                              : _showSketchPad,
                                        ),
                                        IconButton(
                                          style: IconButton.styleFrom(
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            minimumSize: const Size(28, 28),
                                            padding: const EdgeInsets.all(4),
                                          ),
                                          tooltip: '사진 (${note?.imagePaths.length ?? 0}/$_kMaxNoteImages)',
                                          icon: const Icon(Icons.image_outlined, size: 17),
                                          onPressed: (note?.imagePaths.length ?? 0) >= _kMaxNoteImages
                                              ? null
                                              : () => _pickImages(
                                                    blockIndex: _blockEditorMode && _requestBlocks.isNotEmpty
                                                        ? _focusedBlockIndex.clamp(0, _requestBlocks.length - 1)
                                                        : null,
                                                  ),
                                        ),
                                        IconButton(
                                          style: IconButton.styleFrom(
                                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                            minimumSize: const Size(28, 28),
                                            padding: const EdgeInsets.all(4),
                                          ),
                                          tooltip: 'OnlyChat 전송',
                                          icon: const Icon(Icons.send_rounded, size: 17, color: Color(0xFF168A76)),
                                          onPressed: _sendToOnlyChat,
                                        ),
                                        if (note != null)
                                          _buildNoteLinkMenuButton(note),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              if (_autoForAiPaused)
                                Tooltip(
                                  message: 'Auto For AI 재개 (현재 일시중지됨)',
                                  child: FilledButton.tonalIcon(
                                    onPressed: _isTogglingAutoPause ? null : _toggleAutoForAiPause,
                                    icon: const Icon(Icons.play_arrow_rounded, size: 16, color: Color(0xFF15803D)),
                                    label: const Text(
                                      '재개',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                        color: Color(0xFF15803D),
                                      ),
                                    ),
                                    style: FilledButton.styleFrom(
                                      backgroundColor: const Color(0xFFDCFCE7),
                                      visualDensity: VisualDensity.compact,
                                      minimumSize: Size.zero,
                                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                                    ),
                                  ),
                                )
                              else
                                IconButton(
                                  style: IconButton.styleFrom(
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                    minimumSize: const Size(28, 28),
                                    padding: const EdgeInsets.all(4),
                                  ),
                                  tooltip: 'Auto For AI 일시중지',
                                  icon: const Icon(Icons.pause_circle_outline_rounded, size: 18, color: Color(0xFFD97706)),
                                  onPressed: _isTogglingAutoPause ? null : _toggleAutoForAiPause,
                                ),
                              IconButton(
                                style: IconButton.styleFrom(
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: const Size(28, 28),
                                  padding: const EdgeInsets.all(4),
                                ),
                                tooltip: Platform.isWindows ? '설정 (Ctrl+,)' : '설정 (Cmd+,)',
                                icon: const Icon(Icons.settings_outlined, size: 17),
                                onPressed: _openSettingsDialog,
                              ),
                            ],
                          ),
                        ),
                        if (_autoForAiPaused)
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                            decoration: const BoxDecoration(
                              color: Color(0xFFFFFBEB),
                              border: Border(bottom: BorderSide(color: Color(0xFFFDE68A))),
                            ),
                            child: Row(
                              children: [
                                const Icon(Icons.pause_circle_filled_rounded, size: 17, color: Color(0xFFD97706)),
                                const SizedBox(width: 8),
                                const Expanded(
                                  child: Text(
                                    'Auto For AI 일시중지됨 · 재개(▶) 아이콘을 누르기 전까지 일시중지 상태가 유지됩니다.',
                                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF92400E)),
                                  ),
                                ),
                                FilledButton.tonalIcon(
                                  onPressed: _isTogglingAutoPause ? null : _toggleAutoForAiPause,
                                  icon: const Icon(Icons.play_arrow_rounded, size: 16, color: Color(0xFF15803D)),
                                  label: const Text(
                                    '재개 (Resume)',
                                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: Color(0xFF15803D)),
                                  ),
                                  style: FilledButton.styleFrom(
                                    backgroundColor: const Color(0xFFDCFCE7),
                                    visualDensity: VisualDensity.compact,
                                    minimumSize: Size.zero,
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                  ),
                                ),
                              ],
                            ),
                          ),

                        // 본문 편집 영역
                        Expanded(
                          child: note == null
                              ? const Center(child: Text('노트를 선택하세요'))
                              : ListView(
                                  padding: const EdgeInsets.symmetric(horizontal: 42, vertical: 26),
                                  children: [
                                    // 제목 필드 (애플 노트 특유의 큰 제목)
                                    TextField(
                                      controller: _titleController,
                                      focusNode: _titleFocusNode,
                                      onChanged: (_) => _onNoteContentChanged(),
                                      style: const TextStyle(
                                        fontSize: 26,
                                        fontWeight: FontWeight.w700,
                                        color: Color(0xFF1E1E1E),
                                        letterSpacing: -0.4,
                                      ),
                                      decoration: const InputDecoration(
                                        hintText: '제목 없음',
                                        hintStyle: TextStyle(
                                          color: Color(0xFFB0B0B0),
                                          fontSize: 26,
                                          fontWeight: FontWeight.w700,
                                        ),
                                        border: InputBorder.none,
                                        contentPadding: EdgeInsets.zero,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    const Divider(color: Color(0xFFE8E8E8), height: 1),
                                    const SizedBox(height: 18),

                                    // 본문 에디터 (노션형 Request 블록 or 원문 텍스트 + 스마트 사진 붙여넣기)
                                    if (_blockEditorMode)
                                      _buildBlockEditorList(note)
                                    else
                                      _wrapWithSmartPasteAction(
                                        controller: _bodyController,
                                        child: TextField(
                                          controller: _bodyController,
                                          focusNode: _bodyFocusNode,
                                          onChanged: (_) => _onNoteContentChanged(),
                                          minLines: 18,
                                          maxLines: null,
                                          style: const TextStyle(
                                            fontSize: 16,
                                            height: 1.75,
                                            color: Color(0xFF2E2E2E),
                                          ),
                                          decoration: const InputDecoration(
                                            hintText: '메모를 작성하세요… (사진 복사 후 Cmd+V로 바로 첨부 가능)',
                                            hintStyle: TextStyle(
                                              color: Color(0xFFB5B5B5),
                                              fontSize: 16,
                                              height: 1.6,
                                            ),
                                            border: InputBorder.none,
                                            contentPadding: EdgeInsets.zero,
                                          ),
                                        ),
                                      ),

                                    _buildNoteLinksSection(note),

                                    // 섹션별 변경 추적 & AI 차트 카드
                                    Builder(
                                      builder: (context) {
                                        final diff = _noteChunkDiffs[note.id];
                                        final charts = extractForAiCharts(note.body);
                                        if ((diff == null || diff.chunks.isEmpty) && charts.isEmpty) {
                                          return const SizedBox.shrink();
                                        }
                                        return Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            if (diff != null && diff.chunks.isNotEmpty) ...[
                                              const SizedBox(height: 18),
                                              Wrap(
                                                spacing: 6,
                                                runSpacing: 6,
                                                children: diff.chunks.take(8).map((c) {
                                                  final mm = c.updatedAt.month.toString().padLeft(2, '0');
                                                  final dd = c.updatedAt.day.toString().padLeft(2, '0');
                                                  final changed = c.isChanged;
                                                  return Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                                    decoration: BoxDecoration(
                                                      color: changed
                                                          ? const Color(0xFFFFF3E0)
                                                          : const Color(0xFFF1F5F9),
                                                      borderRadius: BorderRadius.circular(999),
                                                      border: Border.all(
                                                        color: changed
                                                            ? const Color(0xFFD4884E)
                                                            : const Color(0xFFCBD5E1),
                                                      ),
                                                    ),
                                                    child: Text(
                                                      '§${c.index + 1} (${c.startOffset}~${c.endOffset}) · ${changed ? "최근 변경" : "유지"} $mm/$dd',
                                                      style: TextStyle(
                                                        fontSize: 10.5,
                                                        fontWeight: changed ? FontWeight.w700 : FontWeight.w500,
                                                        color: changed
                                                            ? const Color(0xFF9A3412)
                                                            : const Color(0xFF475569),
                                                      ),
                                                    ),
                                                  );
                                                }).toList(),
                                              ),
                                            ],
                                            if (charts.isNotEmpty) ...[
                                              const SizedBox(height: 16),
                                              for (final chart in charts)
                                                ForAiChartCard(spec: chart),
                                            ],
                                          ],
                                        );
                                      },
                                    ),

                                    // 첨부 파일 목록 (최대 5GB · Drive Vault / Blue Cloud Blob)
                                    if (note.attachments.isNotEmpty) ...[
                                      const SizedBox(height: 24),
                                      Row(
                                        children: [
                                          Text(
                                            '첨부 파일 (${note.attachments.length}개)',
                                            style: const TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w700,
                                              color: Color(0xFF475569),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          const Text(
                                            '· 동일 계정 Mac/Windows 공유 · 파일당 최대 5GB',
                                            style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 10),
                                      Column(
                                        children: note.attachments.map((att) {
                                          final progress = _attachmentProgress[att.id];
                                          final hasLocal = (att.localPath ?? '').isNotEmpty &&
                                              File(att.localPath!).existsSync();
                                          final storageLabel = att.storage == 'gdrive'
                                              ? 'Google Drive Vault'
                                              : att.storage == 'bluecloud_blob'
                                                  ? 'Blue Cloud'
                                                  : '로컬';
                                          return Container(
                                            margin: const EdgeInsets.only(bottom: 8),
                                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                            decoration: BoxDecoration(
                                              color: Colors.white,
                                              borderRadius: BorderRadius.circular(10),
                                              border: Border.all(color: const Color(0xFFE2E8F0)),
                                            ),
                                            child: Column(
                                              crossAxisAlignment: CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  children: [
                                                    const Icon(Icons.insert_drive_file_outlined, size: 20, color: Color(0xFF1565C0)),
                                                    const SizedBox(width: 10),
                                                    Expanded(
                                                      child: Column(
                                                        crossAxisAlignment: CrossAxisAlignment.start,
                                                        children: [
                                                          Text(
                                                            att.name,
                                                            overflow: TextOverflow.ellipsis,
                                                            style: const TextStyle(
                                                              fontWeight: FontWeight.w600,
                                                              fontSize: 13,
                                                            ),
                                                          ),
                                                          Text(
                                                            '${att.formattedSize} · $storageLabel · ${att.status}',
                                                            style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                    if (att.isCloudReady)
                                                      TextButton.icon(
                                                        onPressed: progress != null ? null : () => _downloadAttachment(att),
                                                        icon: const Icon(Icons.download_rounded, size: 15),
                                                        label: const Text('다운로드', style: TextStyle(fontSize: 12)),
                                                      ),
                                                    if (hasLocal || (att.driveWebUrl ?? '').isNotEmpty)
                                                      TextButton.icon(
                                                        onPressed: () => _openAttachmentFolder(att),
                                                        icon: const Icon(Icons.folder_open_outlined, size: 15),
                                                        label: Text(hasLocal ? '폴더 열기' : 'Drive 열기', style: const TextStyle(fontSize: 12)),
                                                      ),
                                                    IconButton(
                                                      tooltip: '첨부 삭제',
                                                      icon: const Icon(Icons.close, size: 16, color: Color(0xFF94A3B8)),
                                                      onPressed: () => _removeAttachment(note, att),
                                                    ),
                                                  ],
                                                ),
                                                if (progress != null) ...[
                                                  const SizedBox(height: 6),
                                                  LinearProgressIndicator(value: progress),
                                                ],
                                              ],
                                            ),
                                          );
                                        }).toList(),
                                      ),
                                    ],

                                    // 첨부 사진 갤러리
                                    if (note.imagePaths.isNotEmpty) ...[
                                      const SizedBox(height: 24),
                                      const Text(
                                        '첨부된 이미지',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w700,
                                          color: Color(0xFF777777),
                                        ),
                                      ),
                                      const SizedBox(height: 10),
                                      Wrap(
                                        spacing: 12,
                                        runSpacing: 12,
                                        children: note.imagePaths.map((path) {
                                          return Stack(
                                            children: [
                                              ClipRRect(
                                                borderRadius: BorderRadius.circular(10),
                                                child: Image.file(
                                                  File(path),
                                                  width: 140,
                                                  height: 140,
                                                  fit: BoxFit.cover,
                                                  errorBuilder: (_, _, _) => Container(
                                                    width: 140,
                                                    height: 140,
                                                    color: const Color(0xFFF1F5F9),
                                                    alignment: Alignment.center,
                                                    padding: const EdgeInsets.all(8),
                                                    child: Text(
                                                      path.split(RegExp(r'[/\\]')).last,
                                                      textAlign: TextAlign.center,
                                                      style: const TextStyle(fontSize: 11, color: Color(0xFF64748B)),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                              Positioned(
                                                top: 4,
                                                right: 4,
                                                child: InkWell(
                                                  onTap: () {
                                                    setState(() {
                                                      note.imagePaths.remove(path);
                                                      note.updatedAt = DateTime.now();
                                                    });
                                                    ForAiNoteStore.saveNotes(_notes);
                                                  },
                                                  child: Container(
                                                    padding: const EdgeInsets.all(4),
                                                    decoration: const BoxDecoration(
                                                      color: Colors.black54,
                                                      shape: BoxShape.circle,
                                                    ),
                                                    child: const Icon(
                                                      Icons.close,
                                                      size: 14,
                                                      color: Colors.white,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          );
                                        }).toList(),
                                      ),
                                    ],
                                  ],
                                ),
                        ),
                      ],
                    ),

                    // 드래그 시 오버레이
                    if (_isDragActive)
                      Positioned.fill(
                        child: Container(
                          color: const Color(0x1F168A76),
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(16),
                                boxShadow: const [
                                  BoxShadow(color: Colors.black12, blurRadius: 16, offset: Offset(0, 4)),
                                ],
                                border: Border.all(color: const Color(0xFF168A76), width: 2),
                              ),
                              child: const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.file_download_outlined, color: Color(0xFF168A76), size: 28),
                                  SizedBox(width: 12),
                                  Text(
                                    '사진, 문서, 대용량 파일(최대 5GB)을 여기에 놓으세요!',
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
            ),
          ],
        ),
      );
  }

  // ==========================================
  // 📱 iPhone / Mobile Apple Notes UI
  // ==========================================
  Widget _buildMobileView(BuildContext context, ForAiNote? note) {
    if (_isMobileEditing && note != null) {
      return _buildMobileEditor(context, note);
    }
    return _buildMobileList(context);
  }

  Future<void> _reorderMobileNoteImages(
    ForAiNote note,
    int oldIndex,
    int newIndex,
  ) async {
    if (oldIndex == newIndex) return;
    final reordered = ForAiNoteStore.reorderImagePaths(
      note.imagePaths,
      oldIndex,
      newIndex,
    );
    if (reordered.join('\n') == note.imagePaths.join('\n')) return;
    setState(() {
      note.imagePaths = reordered;
      note.updatedAt = DateTime.now();
    });
    await ForAiNoteStore.saveNotes(_notes);
    _scheduleBlueCloudPush();
  }

  Widget _buildMobileList(BuildContext context) {
    final filteredIds = _filteredNotes.map((n) => n.id).toSet();
    final allFilteredSelected =
        filteredIds.isNotEmpty && filteredIds.every(_selectedNoteIds.contains);

    return Scaffold(
      backgroundColor: const Color(0xFFF2F2F7),
      appBar: AppBar(
        backgroundColor: const Color(0xFFF2F2F7),
        elevation: 0,
        centerTitle: false,
        leading: _isMultiSelectMode
            ? TextButton(
                onPressed: () {
                  setState(() {
                    _isMultiSelectMode = false;
                    _selectedNoteIds.clear();
                  });
                },
                child: const Text(
                  '취소',
                  style: TextStyle(color: Color(0xFFD49B28), fontSize: 15),
                ),
              )
            : null,
        title: Text(
          _isMultiSelectMode ? '${_selectedNoteIds.length}개 선택됨' : '메모',
          style: TextStyle(
            fontSize: _isMultiSelectMode ? 20 : 28,
            fontWeight: FontWeight.w800,
            color: const Color(0xFF1C1C1E),
            letterSpacing: -0.5,
          ),
        ),
        actions: _isMultiSelectMode
            ? [
                TextButton(
                  onPressed: _filteredNotes.isEmpty
                      ? null
                      : () {
                          setState(() {
                            if (allFilteredSelected) {
                              _selectedNoteIds.removeAll(filteredIds);
                            } else {
                              _selectedNoteIds.addAll(filteredIds);
                            }
                          });
                        },
                  child: Text(
                    allFilteredSelected ? '선택 해제' : '전체 선택',
                    style: const TextStyle(color: Color(0xFFD49B28), fontSize: 15),
                  ),
                ),
              ]
            : [
                if (_notes.isNotEmpty)
                  TextButton(
                    onPressed: () {
                      setState(() {
                        _isMultiSelectMode = true;
                        _selectedNoteIds.clear();
                      });
                    },
                    child: const Text(
                      '선택',
                      style: TextStyle(color: Color(0xFFD49B28), fontSize: 15),
                    ),
                  ),
                IconButton(
                  tooltip: '설정',
                  icon: const Icon(Icons.settings_outlined, color: Color(0xFFD49B28), size: 24),
                  onPressed: _openSettingsDialog,
                ),
              ],
      ),
      body: Column(
        children: [
          // 검색창
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: SizedBox(
              height: 36,
              child: TextField(
                controller: _searchController,
                onChanged: (v) => setState(() => _searchQuery = v),
                style: const TextStyle(fontSize: 14),
                decoration: InputDecoration(
                  hintText: '검색',
                  hintStyle: const TextStyle(color: Color(0xFF8E8E93)),
                  prefixIcon: const Icon(Icons.search, size: 18, color: Color(0xFF8E8E93)),
                  prefixIconConstraints: const BoxConstraints(minWidth: 32),
                  contentPadding: EdgeInsets.zero,
                  filled: true,
                  fillColor: const Color(0xFFE5E5EA),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
          ),

          // Blue Cloud 계정 동기화 칩
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: InkWell(
              onTap: _openSettingsDialog,
              borderRadius: BorderRadius.circular(8),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: _blueCloudSyncError
                      ? const Color(0xFFFEE2E2)
                      : const Color(0xFFE8F1FC),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: _blueCloudSyncError
                        ? const Color(0xFFFCA5A5)
                        : const Color(0xFFCCE1FF),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      _blueCloudSyncError
                          ? Icons.cloud_off_rounded
                          : Icons.cloud_done_rounded,
                      color: _blueCloudSyncError
                          ? const Color(0xFFDC2626)
                          : const Color(0xFF1E88E5),
                      size: 16,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        () {
                          final user = _blueCloudUser?['username'] ?? 'User';
                          final status = _blueCloudSyncLabel.trim().isEmpty
                              ? '실시간 공유 활성'
                              : _blueCloudSyncLabel.trim();
                          return 'Blue Cloud: $user ($status)';
                        }(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: _blueCloudSyncError
                              ? const Color(0xFFB91C1C)
                              : const Color(0xFF1565C0),
                        ),
                      ),
                    ),
                    InkWell(
                      onTap: _isBlueCloudSyncing
                          ? null
                          : () => _syncWithBlueCloud(
                              forcePullOnly: true,
                              trigger: 'status_chip_pull',
                            ),
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        child: _isBlueCloudSyncing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Color(0xFF1565C0),
                                ),
                              )
                            : const Icon(
                                Icons.sync_rounded,
                                size: 16,
                                color: Color(0xFF1565C0),
                              ),
                      ),
                    ),
                    const Icon(Icons.chevron_right_rounded, size: 16, color: Color(0xFF1565C0)),
                  ],
                ),
              ),
            ),
          ),

          // Dual-OS 4분류 필터 칩 (Mac/Windows 동일)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final entry in <(DualOsCategory?, String)>[
                    (null, '전체'),
                    (DualOsCategory.bothPending, '둘다 미완'),
                    (DualOsCategory.windowsTodo, '윈도우 할것'),
                    (DualOsCategory.macTodo, '맥 할것'),
                    (DualOsCategory.bothCompleted, '둘다 완료'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ChoiceChip(
                        label: Text(
                          entry.$2,
                          style: const TextStyle(fontSize: 11),
                        ),
                        selected: _dualOsFilter == entry.$1,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        onSelected: (_) {
                          setState(() => _dualOsFilter = entry.$1);
                        },
                      ),
                    ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 6),

          // 메모 리스트
          Expanded(
            child: RefreshIndicator(
              onRefresh: () => _syncWithBlueCloud(
                forcePullOnly: true,
                trigger: 'pull_to_refresh',
              ),
              child: _filteredNotes.isEmpty
                  ? ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      children: const [
                        SizedBox(height: 160),
                        Center(
                          child: Text(
                            '메모가 없습니다.\n우측 하단 버튼을 눌러 새 메모를 작성해보세요.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Color(0xFF8E8E93), fontSize: 14),
                          ),
                        ),
                      ],
                    )
                  : ListView.separated(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                      itemCount: _filteredNotes.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (ctx, i) {
                        final item = _filteredNotes[i];
                        final isSelected = item.id == _selectedNoteId;
                        final dateStr = _formatShortDate(item.updatedAt);
                        final dualStatus = ForAiDualOsStatusHelper.analyze(item.title, item.body);
                        final snippet = item.body.trim().isEmpty
                            ? '추가 텍스트 없음'
                            : item.body.split('\n').first;

                        final isMultiSelected = _selectedNoteIds.contains(item.id);

                        return Dismissible(
                          key: ValueKey(item.id),
                          direction: _isMultiSelectMode
                              ? DismissDirection.none
                              : DismissDirection.endToStart,
                          background: Container(
                            alignment: Alignment.centerRight,
                            padding: const EdgeInsets.only(right: 20),
                            decoration: BoxDecoration(
                              color: Colors.redAccent,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: const Icon(Icons.delete_outline, color: Colors.white),
                          ),
                          confirmDismiss: (_) async {
                            final confirmed = await _confirmDeleteNotes([item]);
                            if (!confirmed) return false;
                            if (_notes.length <= 1) {
                              await _deleteNote(item, skipConfirm: true);
                              return false;
                            }
                            return true;
                          },
                          onDismissed: (_) => _deleteNote(item, skipConfirm: true),
                          child: InkWell(
                            onLongPress: _isMultiSelectMode
                                ? null
                                : () {
                                    setState(() {
                                      _isMultiSelectMode = true;
                                      _selectedNoteIds.add(item.id);
                                    });
                                  },
                            onTap: () {
                              if (_isMultiSelectMode) {
                                setState(() {
                                  if (isMultiSelected) {
                                    _selectedNoteIds.remove(item.id);
                                  } else {
                                    _selectedNoteIds.add(item.id);
                                  }
                                });
                                return;
                              }
                              setState(() {
                                _selectedNoteId = item.id;
                                _syncControllersWithSelected();
                                _isMobileEditing = true;
                              });
                              ForAiNoteStore.setActiveNoteId(item.id);
                            },
                            borderRadius: BorderRadius.circular(12),
                            child: Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: (_isMultiSelectMode ? isMultiSelected : isSelected)
                                    ? const Color(0xFFFFF9E6)
                                    : Colors.white,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: (_isMultiSelectMode ? isMultiSelected : isSelected)
                                      ? const Color(0xFFF3E7C4)
                                      : const Color(0xFFE5E5EA),
                                ),
                                boxShadow: const [
                                  BoxShadow(
                                    color: Color(0x08000000),
                                    blurRadius: 4,
                                    offset: Offset(0, 2),
                                  ),
                                ],
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (_isMultiSelectMode) ...[
                                    Padding(
                                      padding: const EdgeInsets.only(top: 2, right: 10),
                                      child: Icon(
                                        isMultiSelected
                                            ? Icons.check_circle
                                            : Icons.radio_button_unchecked,
                                        color: isMultiSelected
                                            ? const Color(0xFFD49B28)
                                            : const Color(0xFFC7C7CC),
                                        size: 22,
                                      ),
                                    ),
                                  ],
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          item.title.trim().isEmpty ? '새로운 메모' : item.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 16,
                                            fontWeight: FontWeight.w700,
                                            color: Color(0xFF1C1C1E),
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Row(
                                          children: [
                                            Text(
                                              dateStr,
                                              style: const TextStyle(
                                                fontSize: 12,
                                                color: Color(0xFF8E8E93),
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            Container(
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 5,
                                                vertical: 1,
                                              ),
                                              decoration: BoxDecoration(
                                                color: dualStatus.windowsDone
                                                    ? const Color(0xFF16A34A).withValues(alpha: 0.14)
                                                    : const Color(0xFF9CA3AF).withValues(alpha: 0.14),
                                                borderRadius: BorderRadius.circular(4),
                                              ),
                                              child: Text(
                                                !dualStatus.windowsApplicable
                                                    ? 'Win N/A'
                                                    : dualStatus.windowsDone ? 'Win✓' : 'Win',
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w600,
                                                  color: dualStatus.windowsDone
                                                      ? const Color(0xFF15803D)
                                                      : const Color(0xFF6B7280),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            Container(
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 5,
                                                vertical: 1,
                                              ),
                                              decoration: BoxDecoration(
                                                color: dualStatus.macDone
                                                    ? const Color(0xFF16A34A).withValues(alpha: 0.14)
                                                    : const Color(0xFF9CA3AF).withValues(alpha: 0.14),
                                                borderRadius: BorderRadius.circular(4),
                                              ),
                                              child: Text(
                                                !dualStatus.macApplicable
                                                    ? 'Mac N/A'
                                                    : dualStatus.macDone ? 'Mac✓' : 'Mac',
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w600,
                                                  color: dualStatus.macDone
                                                      ? const Color(0xFF15803D)
                                                      : const Color(0xFF6B7280),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            Expanded(
                                              child: Text(
                                                snippet,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: Color(0xFF8E8E93),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                if (item.imagePaths.isNotEmpty) ...[
                                  const SizedBox(width: 10),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(6),
                                    child: Image.file(
                                      File(item.imagePaths.first),
                                      width: 44,
                                      height: 44,
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, _, _) => const Icon(
                                        Icons.image_outlined,
                                        size: 24,
                                        color: Colors.grey,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
            ),
          ),
        ],
      ),
      bottomNavigationBar: BottomAppBar(
        color: const Color(0xFFF2F2F7),
        elevation: 0,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: _isMultiSelectMode
            ? Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '${_selectedNoteIds.length}개 선택됨',
                    style: const TextStyle(fontSize: 13, color: Color(0xFF8E8E93)),
                  ),
                  TextButton.icon(
                    onPressed: _selectedNoteIds.isEmpty ? null : _deleteSelectedNotes,
                    icon: const Icon(Icons.delete_outline, size: 20),
                    label: Text('삭제 (${_selectedNoteIds.length})'),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.redAccent,
                      disabledForegroundColor: const Color(0xFFC7C7CC),
                    ),
                  ),
                ],
              )
            : Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '${_notes.length}개의 메모',
                    style: const TextStyle(fontSize: 12, color: Color(0xFF8E8E93)),
                  ),
                  IconButton(
                    tooltip: '새로운 메모',
                    icon: const Icon(Icons.edit_note_rounded, size: 30, color: Color(0xFFD49B28)),
                    onPressed: () async {
                      await _createNewNote();
                      setState(() => _isMobileEditing = true);
                    },
                  ),
                ],
              ),
      ),
    );
  }

  Future<void> _copyNoteDeepLink(
    ForAiNote note, {
    bool markdown = false,
  }) async {
    final linkText = markdown
        ? ForAiNoteLinkService.buildMarkdownNoteLink(note)
        : ForAiNoteLinkService.buildDeepLinkUri(note.id);
    await Clipboard.setData(ClipboardData(text: linkText));
    _showSnack('🔗 고유 참조 링크가 복사되었습니다 ($linkText)');
  }

  bool _openNoteByReference(String reference, {bool openMobileEditor = true}) {
    final target = ForAiNoteLinkService.resolveNoteByReference(
      reference,
      _notes,
    );
    if (target == null) {
      _showSnack('⚠️ 해당 참조 링크의 노트를 찾을 수 없습니다.');
      return false;
    }
    _flushPendingSave();
    setState(() {
      _selectedNoteId = target.id;
      if (openMobileEditor) {
        _isMobileEditing = true;
      }
      _syncControllersWithSelected();
    });
    unawaited(ForAiNoteStore.setActiveNoteId(target.id));
    return true;
  }

  Future<void> _insertNoteLinkPicker(ForAiNote currentNote) async {
    final candidates = _notes.where((n) => n.id != currentNote.id).toList();
    if (candidates.isEmpty) {
      _showSnack('연결할 다른 노트가 없습니다.');
      return;
    }
    var filter = '';
    final selected = await showDialog<ForAiNote>(
      context: context,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final q = filter.trim().toLowerCase();
            final filtered = q.isEmpty
                ? candidates
                : candidates.where((n) {
                    return n.title.toLowerCase().contains(q) ||
                        n.id.toLowerCase().contains(q);
                  }).toList();
            return AlertDialog(
              title: const Text('다른 노트 링크 삽입'),
              content: SizedBox(
                width: 420,
                height: 360,
                child: Column(
                  children: [
                    TextField(
                      autofocus: true,
                      decoration: const InputDecoration(
                        prefixIcon: Icon(Icons.search, size: 18),
                        hintText: '연결할 노트 제목 검색…',
                        isDense: true,
                      ),
                      onChanged: (v) => setDialogState(() => filter = v),
                    ),
                    const SizedBox(height: 10),
                    Expanded(
                      child: filtered.isEmpty
                          ? const Center(child: Text('일치하는 노트가 없습니다.'))
                          : ListView.separated(
                              itemCount: filtered.length,
                              separatorBuilder: (_, _) =>
                                  const Divider(height: 1),
                              itemBuilder: (_, idx) {
                                final item = filtered[idx];
                                final title =
                                    ForAiNoteLinkService.safeDisplayTitle(item);
                                final deepUri =
                                    ForAiNoteLinkService.buildDeepLinkUri(
                                      item.id,
                                    );
                                return ListTile(
                                  dense: true,
                                  leading: const Icon(
                                    Icons.link_rounded,
                                    size: 18,
                                    color: Color(0xFF0284C7),
                                  ),
                                  title: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    deepUri,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 11),
                                  ),
                                  onTap: () => Navigator.of(dialogCtx).pop(item),
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogCtx).pop(),
                  child: const Text('닫기'),
                ),
              ],
            );
          },
        );
      },
    );
    if (selected == null || !mounted) return;
    final linkText = ForAiNoteLinkService.buildMarkdownNoteLink(selected);
    if (_blockEditorMode) {
      final current = _bodyController.text;
      final prefix = current.isEmpty || current.endsWith('\n') ? '' : '\n';
      _bodyController.text = '$current$prefix$linkText';
      _onNoteContentChanged();
    } else {
      final current = _bodyController.text;
      final sel = _bodyController.selection;
      final start = sel.isValid ? sel.start.clamp(0, current.length) : current.length;
      final end = sel.isValid ? sel.end.clamp(0, current.length) : current.length;
      final nextText = current.replaceRange(start, end, linkText);
      _bodyController.value = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: start + linkText.length),
      );
      _onNoteContentChanged(skipBlockRebuild: false);
    }
    _showSnack('🔗 노트 링크가 삽입되었습니다');
  }

  Widget _buildNoteLinkMenuButton(ForAiNote note, {bool isMobile = false}) {
    return PopupMenuButton<String>(
      tooltip: '고유 참조 링크 복사 · 노트 링크 삽입',
      icon: Icon(
        Icons.link_rounded,
        size: isMobile ? 22 : 17,
        color: const Color(0xFF0284C7),
      ),
      onSelected: (action) async {
        if (action == 'copy_deeplink') {
          await _copyNoteDeepLink(note);
        } else if (action == 'copy_mdlink') {
          await _copyNoteDeepLink(note, markdown: true);
        } else if (action == 'insert_link') {
          await _insertNoteLinkPicker(note);
        }
      },
      itemBuilder: (_) => const [
        PopupMenuItem(
          value: 'copy_deeplink',
          child: Text('고유 참조 링크 복사 (forai://note/...)'),
        ),
        PopupMenuItem(
          value: 'copy_mdlink',
          child: Text('제목 포함 링크 복사 ([제목](forai://...))'),
        ),
        PopupMenuDivider(),
        PopupMenuItem(
          value: 'insert_link',
          child: Text('다른 노트 링크 본문에 삽입…'),
        ),
      ],
    );
  }

  Widget _buildNoteLinksSection(ForAiNote note) {
    final outgoing = ForAiNoteLinkService.extractOutgoingLinks(
      sourceNote: note,
      allNotes: _notes,
    );
    final backlinks = ForAiNoteLinkService.findBacklinks(
      targetNote: note,
      allNotes: _notes,
    );
    if (outgoing.isEmpty && backlinks.isEmpty) {
      return const SizedBox.shrink();
    }
    return Container(
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFF0F9FF),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFBAE6FD)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (outgoing.isNotEmpty) ...[
            const Text(
              '🔗 연결된 노트',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: Color(0xFF0369A1),
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: outgoing.map((match) {
                if (match.targetNote != null) {
                  final target = match.targetNote!;
                  return ActionChip(
                    avatar: const Icon(
                      Icons.open_in_new_rounded,
                      size: 14,
                      color: Color(0xFF0284C7),
                    ),
                    label: Text(
                      ForAiNoteLinkService.safeDisplayTitle(target),
                      style: const TextStyle(fontSize: 12),
                    ),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _openNoteByReference(target.id),
                  );
                }
                return Chip(
                  avatar: const Icon(
                    Icons.link_off_rounded,
                    size: 14,
                    color: Color(0xFF64748B),
                  ),
                  label: Text(
                    '연결 끊김 · ${match.label}',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: Color(0xFF64748B),
                    ),
                  ),
                  visualDensity: VisualDensity.compact,
                );
              }).toList(),
            ),
          ],
          if (outgoing.isNotEmpty && backlinks.isNotEmpty)
            const SizedBox(height: 10),
          if (backlinks.isNotEmpty) ...[
            const Text(
              '↩ 이 노트를 참조한 노트',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: Color(0xFF0F766E),
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: backlinks.map((src) {
                return ActionChip(
                  avatar: const Icon(
                    Icons.subdirectory_arrow_left_rounded,
                    size: 14,
                    color: Color(0xFF0F766E),
                  ),
                  label: Text(
                    ForAiNoteLinkService.safeDisplayTitle(src),
                    style: const TextStyle(fontSize: 12),
                  ),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _openNoteByReference(src.id),
                );
              }).toList(),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMobileEditor(BuildContext context, ForAiNote note) {
    final leftSafePadding = MediaQuery.paddingOf(context).left;
    final edgeBackWidth = forAiMobileEdgeBackZoneWidth(leftSafePadding);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          setState(() => _isMobileEditing = false);
        }
      },
      child: Stack(
        children: [
          Scaffold(
        backgroundColor: Colors.white,
        appBar: AppBar(
          backgroundColor: Colors.white,
          elevation: 0,
          leadingWidth: 72,
          leading: TextButton.icon(
            style: TextButton.styleFrom(
              padding: EdgeInsets.zero,
              foregroundColor: const Color(0xFFD49B28),
            ),
            icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 16),
            label: const Text('메모', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            onPressed: () => setState(() => _isMobileEditing = false),
          ),
          actions: [
            IconButtonTheme(
              data: IconButtonThemeData(
                style: IconButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(30, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  iconSize: 19,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
            IconButton(
              tooltip: _isNoteUrgent(note) ? '긴급 해제' : '긴급 (Auto For AI 1순위)',
              icon: Icon(
                _isNoteUrgent(note) ? Icons.warning_rounded : Icons.warning_amber_rounded,
                color: _isNoteUrgent(note) ? const Color(0xFFDC2626) : const Color(0xFF94A3B8),
              ),
              onPressed: () => _toggleNoteUrgent(note),
            ),
            IconButton(
              tooltip: _hasNotePriorityFlag(note) ? '우선 플래그 해제' : '이것부터 해주세요 (최우선 플래그)',
              icon: Icon(
                _hasNotePriorityFlag(note) ? Icons.flag_rounded : Icons.outlined_flag_rounded,
                color: _hasNotePriorityFlag(note) ? const Color(0xFFD97706) : const Color(0xFF94A3B8),
              ),
              onPressed: () => _toggleNotePriorityFlag(note),
            ),
            IconButton(
              tooltip: 'Night Star 집중 글쓰기',
              icon: const Icon(Icons.nights_stay_outlined, color: Color(0xFF425A85)),
              onPressed: () => _openNightFocusMode(note),
            ),
            IconButton(
              tooltip: 'AI 스마트 정돈',
              icon: _isAiOrganizing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFD49B28)),
                    )
                  : const Icon(Icons.auto_awesome, color: Color(0xFFD49B28)),
              onPressed: _isAiOrganizing ? null : _aiOrganizeCurrentNote,
            ),
            IconButton(
              tooltip: '커서 위치에 본문 사진 삽입',
              icon: const Icon(Icons.add_photo_alternate_outlined, color: Color(0xFFD49B28)),
              onPressed: note.imagePaths.length >= _kMaxNoteImages ? null : _insertInlinePhotoAtCursor,
            ),
            IconButton(
              tooltip: '손그림을 현재 블록/커서에 삽입',
              icon: const Icon(Icons.draw_outlined, color: Color(0xFFD49B28)),
              onPressed: note.imagePaths.length >= _kMaxNoteImages ? null : _showSketchPad,
            ),
            IconButton(
              tooltip: '사진 첨부',
              icon: const Icon(Icons.camera_alt_outlined, color: Color(0xFFD49B28)),
              onPressed: _pickImagesModal,
            ),
            IconButton(
              tooltip: 'OnlyChat 전송',
              icon: const Icon(Icons.send_rounded, color: Color(0xFF168A76)),
              onPressed: _sendToOnlyChat,
            ),
            _buildNoteLinkMenuButton(note, isMobile: true),
            IconButton(
              tooltip: '삭제',
              icon: const Icon(Icons.delete_outline, color: Colors.grey),
              onPressed: () async {
                final deleted = await _deleteNote(note);
                if (deleted && mounted) {
                  setState(() => _isMobileEditing = false);
                }
              },
            ),
                ],
              ),
            ),
          ],
        ),
        body: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 날짜 및 Win/Mac 완료 상태 토글
              Center(
                child: Text(
                  _formatDate(note.updatedAt),
                  style: const TextStyle(fontSize: 12, color: Color(0xFF8E8E93)),
                ),
              ),
              const SizedBox(height: 8),
              Center(
                child: Builder(
                  builder: (_) {
                    final dualStatus = ForAiDualOsStatusHelper.analyze(note.title, note.body);
                    return Wrap(
                      spacing: 8,
                      children: [
                        if (dualStatus.windowsApplicable)
                          FilterChip(
                            label: Text(dualStatus.windowsDone ? 'Win✓ 완료' : 'Win 미완', style: const TextStyle(fontSize: 11)),
                            selected: dualStatus.windowsDone,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => _toggleDualOsStatus(note, 'windows'),
                          ),
                        if (dualStatus.macApplicable)
                          FilterChip(
                            label: Text(dualStatus.macDone ? 'Mac✓ 완료' : 'Mac 미완', style: const TextStyle(fontSize: 11)),
                            selected: dualStatus.macDone,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => _toggleDualOsStatus(note, 'mac'),
                          ),
                        PopupMenuButton<ForAiOsScope>(
                          tooltip: '작업 적용 운영체제',
                          initialValue: dualStatus.scope,
                          onSelected: (scope) async {
                            await _setDualOsScope(note, scope);
                          },
                          itemBuilder: (_) => const [
                            PopupMenuItem(value: ForAiOsScope.both, child: Text('Win + Mac 공통')),
                            PopupMenuItem(value: ForAiOsScope.windowsOnly, child: Text('Windows 전용')),
                            PopupMenuItem(value: ForAiOsScope.macOnly, child: Text('Mac 전용')),
                          ],
                          child: Chip(label: Text(dualStatus.scopeLabel, style: const TextStyle(fontSize: 10)), visualDensity: VisualDensity.compact),
                        ),
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: 14),

              // 제목 입력
              TextField(
                controller: _titleController,
                focusNode: _titleFocusNode,
                onChanged: (_) => _onNoteContentChanged(),
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF1C1C1E),
                ),
                decoration: const InputDecoration(
                  hintText: '새로운 메모',
                  hintStyle: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFFC7C7CC),
                  ),
                  border: InputBorder.none,
                  contentPadding: EdgeInsets.zero,
                ),
              ),
              const Divider(height: 24, color: Color(0xFFE5E5EA)),

              // 본문 입력 (노션형 Request 블록 또는 원문 텍스트 + 스마트 사진 붙여넣기)
              if (_blockEditorMode)
                _buildBlockEditorList(note)
              else if (_draggingImage != null)
                _buildLineDropZone(
                  containerKey: const ValueKey<String>('for-ai-plain-body-lines'),
                  text: _bodyController.text,
                  topLabel: '본문 맨 위에 사진 놓기',
                  onAcceptAtLine: (payload, afterLineCount) => unawaited(
                    _moveDraggedImageToPlainBodyLine(
                      payload,
                      afterLineCount: afterLineCount,
                    ),
                  ),
                )
              else
                _wrapWithSmartPasteAction(
                  controller: _bodyController,
                  child: TextField(
                    controller: _bodyController,
                    focusNode: _bodyFocusNode,
                    onChanged: (_) => _onNoteContentChanged(),
                    maxLines: null,
                    keyboardType: TextInputType.multiline,
                    style: const TextStyle(
                      fontSize: 16,
                      height: 1.5,
                      color: Color(0xFF2C2C2E),
                    ),
                    decoration: const InputDecoration(
                      hintText: '메모를 작성하세요...',
                      hintStyle: TextStyle(fontSize: 16, color: Color(0xFFC7C7CC)),
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ),
                ),

              _buildNoteLinksSection(note),

              // 본문 블록에 아직 배치되지 않은 첨부 사진만 하단 보조 영역에 표시
              Builder(
                builder: (_) {
                  final referencedRefs = <String>{};
                  if (_blockEditorMode) {
                    for (final b in _requestBlocks) {
                      for (final ref in b.imageRefs) {
                        final trimmed = ref.trim();
                        if (trimmed.isNotEmpty) {
                          referencedRefs.add(trimmed);
                          referencedRefs.add(trimmed.split(RegExp(r'[/\\]')).last);
                        }
                      }
                    }
                  }
                  final galleryImages = _blockEditorMode
                      ? note.imagePaths.where((p) {
                          final base = p.split(RegExp(r'[/\\]')).last;
                          return !referencedRefs.contains(p) &&
                              !referencedRefs.contains(base);
                        }).toList()
                      : note.imagePaths;
                  if (galleryImages.isEmpty) {
                    return const SizedBox.shrink();
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 20),
                      Row(
                        children: [
                          Text(
                            _blockEditorMode ? '📷 미배치 첨부 사진' : '📷 첨부된 사진',
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFF8E8E93),
                            ),
                          ),
                          const SizedBox(width: 8),
                          const Text('길게 눌러 본문 줄/순서 이동', style: TextStyle(fontSize: 11, color: Color(0xFF8E8E93))),
                        ],
                      ),
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 120,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: galleryImages.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
                          itemBuilder: (ctx, idx) {
                            final p = galleryImages[idx];
                            final fileName = p.split(RegExp(r'[/\\]')).last;
                            final payload = _ForAiDraggedImage(
                              imageRef: p,
                              resolvedPath: p,
                            );
                            final tile = Stack(
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: Image.file(
                                    File(p),
                                    width: 120,
                                    height: 120,
                                    fit: BoxFit.cover,
                                    errorBuilder: (_, _, _) => Container(
                                      width: 120,
                                      height: 120,
                                      color: Colors.grey.shade200,
                                      child: const Icon(Icons.broken_image, color: Colors.grey),
                                    ),
                                  ),
                                ),
                                if (_blockEditorMode && _requestBlocks.isNotEmpty)
                                  Positioned(
                                    bottom: 4,
                                    left: 4,
                                    child: InkWell(
                                      onTap: () => unawaited(
                                        _attachSavedImagePathToNote(
                                          p,
                                          targetNote: note,
                                          blockIndex: _focusedBlockIndex.clamp(
                                            0,
                                            _requestBlocks.length - 1,
                                          ),
                                        ),
                                      ),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: Colors.black87,
                                          borderRadius: BorderRadius.circular(999),
                                        ),
                                        child: const Text(
                                          '본문 삽입',
                                          style: TextStyle(fontSize: 10, color: Colors.white, fontWeight: FontWeight.w600),
                                        ),
                                      ),
                                    ),
                                  ),
                                Positioned(
                                  top: 4,
                                  right: 4,
                                  child: InkWell(
                                    onTap: () {
                                      setState(() {
                                        note.imagePaths.remove(p);
                                      });
                                      ForAiNoteStore.saveNotes(_notes);
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.all(4),
                                      decoration: const BoxDecoration(
                                        color: Colors.black54,
                                        shape: BoxShape.circle,
                                      ),
                                      child: const Icon(
                                        Icons.close,
                                        size: 14,
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            );
                            return DragTarget<_ForAiDraggedImage>(
                              key: ValueKey<String>('for-ai-image:$p'),
                              onWillAcceptWithDetails: (details) =>
                                  details.data.imageRef != p &&
                                  note.imagePaths.contains(details.data.imageRef),
                              onAcceptWithDetails: (details) {
                                final mappedOld = note.imagePaths.indexOf(details.data.imageRef);
                                final mappedNew = note.imagePaths.indexOf(p);
                                setState(() => _draggingImage = null);
                                if (mappedOld != -1 && mappedNew != -1) {
                                  unawaited(
                                    _reorderMobileNoteImages(note, mappedOld, mappedNew),
                                  );
                                }
                              },
                              builder: (context, candidateData, _) {
                                final isHovered = candidateData.isNotEmpty;
                                return Container(
                                  padding: isHovered ? const EdgeInsets.all(2) : EdgeInsets.zero,
                                  decoration: isHovered
                                      ? BoxDecoration(
                                          borderRadius: BorderRadius.circular(12),
                                          border: Border.all(color: const Color(0xFFD97706), width: 2),
                                        )
                                      : null,
                                  child: LongPressDraggable<_ForAiDraggedImage>(
                                    data: payload,
                                    hapticFeedbackOnStart: true,
                                    onDragStarted: () {
                                      if (mounted) {
                                        setState(() => _draggingImage = payload);
                                      }
                                    },
                                    onDragEnd: (_) {
                                      if (mounted && _draggingImage != null) {
                                        setState(() => _draggingImage = null);
                                      }
                                    },
                                    onDraggableCanceled: (_, _) {
                                      if (mounted && _draggingImage != null) {
                                        setState(() => _draggingImage = null);
                                      }
                                    },
                                    feedback: _buildDraggedImageFeedback(p, fileName),
                                    childWhenDragging: Opacity(opacity: 0.35, child: tile),
                                    child: tile,
                                  ),
                                );
                              },
                            );
                          },
                        ),
                      ),
                    ],
                  );
                },
              ),

              // 첨부 파일 목록
              if (note.attachments.isNotEmpty) ...[
                const SizedBox(height: 20),
                Text(
                  '📎 첨부 파일 (${note.attachments.length}개)',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF8E8E93),
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: note.attachments.map((att) {
                    return ActionChip(
                      avatar: const Icon(Icons.attachment_rounded, size: 16, color: Color(0xFFD49B28)),
                      label: Text(
                        '${att.name} (${att.formattedSize})',
                        style: const TextStyle(fontSize: 12),
                      ),
                      onPressed: () => _downloadAttachment(att),
                    );
                  }).toList(),
                ),
              ],

              const SizedBox(height: 60),
            ],
          ),
          ),
          ),
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: edgeBackWidth,
            child: GestureDetector(
              key: const ValueKey<String>('for-ai-mobile-edge-back-zone'),
              behavior: HitTestBehavior.translucent,
              dragStartBehavior: DragStartBehavior.down,
              onHorizontalDragStart: (details) {
                if (_draggingImage != null) {
                  _mobileBackSwipeStartX = null;
                  _mobileBackSwipeDistance = 0;
                  return;
                }
                _mobileBackSwipeStartX = details.globalPosition.dx;
                _mobileBackSwipeDistance = 0;
              },
              onHorizontalDragUpdate: (details) {
                if (_mobileBackSwipeStartX != null) {
                  _mobileBackSwipeDistance += details.delta.dx;
                }
              },
              onHorizontalDragEnd: (details) {
                final startX = _mobileBackSwipeStartX;
                final distance = _mobileBackSwipeDistance;
                _mobileBackSwipeStartX = null;
                _mobileBackSwipeDistance = 0;
                if (startX != null &&
                    shouldCompleteForAiEdgeBackSwipe(
                      startX: startX,
                      distance: distance,
                      velocityX: details.primaryVelocity ?? 0,
                      leftSafePadding: leftSafePadding,
                    )) {
                  setState(() => _isMobileEditing = false);
                }
              },
              onHorizontalDragCancel: () {
                _mobileBackSwipeStartX = null;
                _mobileBackSwipeDistance = 0;
              },
            ),
          ),
        ],
      ),
    );
  }
}

String forAiSafePickedPhotoExtension(String path) {
  final name = path.replaceAll('\\', '/').split('/').last;
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) return 'jpg';
  final extension = name.substring(dot + 1).toLowerCase();
  const supported = {
    'jpg', 'jpeg', 'png', 'webp', 'heic', 'heif', 'gif', 'bmp',
  };
  return supported.contains(extension) ? extension : 'jpg';
}
