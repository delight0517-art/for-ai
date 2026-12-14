import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:app_bug_report/app_bug_report.dart';

import 'data/memo_backup_code.dart';
import 'data/memo_repository.dart';
import 'data/memo_safety_net.dart';
import 'data/memo_trash_store.dart';
import 'data/models.dart';
import 'format/memo_text_format.dart';
import 'ui/platform_copy.dart';
import 'services/app_build_identity.dart';
import 'services/app_update_module_audit.dart';
import 'services/apple_icloud_board_sync.dart';
import 'services/event_log.dart';
import 'services/bug_report.dart';
import 'services/memo_keyboard_guard.dart';
import 'services/google_drive_sync_service.dart';
import 'services/memo_cloud_merge.dart';
import 'services/memo_data_guardian.dart';
import 'services/memo_persist_tracer.dart';
import 'services/memo_survival_backup_service.dart';
import 'ui/build_identity_chip.dart';
import 'ui/collapsible_backup_code.dart';
import 'ui/memo_data_backup_screen.dart';
import 'ui/memo_settings_sheet.dart';
import 'ui/mobile_memo_dismiss_shell.dart';
import 'ui/sticky_board_style.dart';
import 'ui/window_manager_layer.dart';
import 'widgets/keyboard_dismiss_overlay.dart';
import 'ui/for_ai_request_screen.dart';
import 'ui/quick_note_screen.dart';
import 'ui/for_ai_mac_notes_screen.dart';

Future<void> main() async {
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      FlutterError.onError = (FlutterErrorDetails details) {
        FlutterError.presentError(details);
        final str = details.exceptionAsString();
        if (str.contains('Zone mismatch') ||
            str.contains('A RenderFlex overflowed') ||
            str.contains('RenderFlex overflowed') ||
            str.contains('_dependents.isEmpty')) {
          return;
        }
        BugReport.record(details.exception, details.stack);
        unawaited(
          MemoSafetyNet.appendLog(
            'FlutterError: ${details.exceptionAsString()}\n${details.stack}',
          ),
        );
      };
      try {
        final packageInfo = await PackageInfo.fromPlatform();
        AppBuildIdentity.instance.seed(packageInfo);
        try {
          await AppUpdateModuleAudit.recordMacStartup(packageInfo);
        } on Object catch (error) {
          unawaited(
            MemoSafetyNet.appendLog('update module audit failed: $error'),
          );
        }
      } catch (_) {
        // PackageInfo can fail in exotic test harnesses; UI still shows pre-version.
      }
      unawaited(MemoSafetyNet.appendLog('boot: starting'));
      runApp(const MemoSquaresRoot());
    },
    (Object error, StackTrace stackTrace) {
      final str = error.toString();
      if (!str.contains('_dependents.isEmpty') &&
          !str.contains('RenderFlex overflowed') &&
          !str.contains('Zone mismatch')) {
        BugReport.record(error, stackTrace);
      }
      unawaited(MemoSafetyNet.appendLog('uncaught: $error\n$stackTrace'));
    },
  );
}

class MemoSquaresRoot extends StatefulWidget {
  const MemoSquaresRoot({super.key});

  @override
  State<MemoSquaresRoot> createState() => _MemoSquaresRootState();
}

class _MemoSquaresRootState extends State<MemoSquaresRoot>
    with WidgetsBindingObserver {
  Timer? _feedbackRetryTimer;
  final AppBugReport _crashSession = AppBugReport('for_ai');
  static const String _prefsAppLocaleBcp47Key = 'memo_app_locale_bcp47_v1';
  final ValueNotifier<Locale> _writingLocale = ValueNotifier(
    const Locale('en', 'US'),
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppBugReport.current = _crashSession;
    unawaited(_startCrashSession());
    unawaited(retryForAiFeedbackOutbox());
    _feedbackRetryTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(retryForAiFeedbackOutbox()),
    );
    unawaited(_bootstrapLocale());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(
        _crashSession
            .setSessionActive(state == AppLifecycleState.resumed)
            .catchError((Object _) {}),
      );
    }
    if (state == AppLifecycleState.resumed) {
      unawaited(retryForAiFeedbackOutbox());
    }
  }

  Future<void> _startCrashSession() async {
    try {
      await _crashSession.startSession();
      AppBugReport.current = _crashSession;
      await _crashSession.setSessionActive(
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
      );
      final recovered = _crashSession.latest.value;
      if (recovered == null) return;
      await BugReport.recordAndWait(recovered);
      await _crashSession.acknowledgeLocal(recovered);
    } on Object {
      // A diagnostic-storage failure must not block app startup.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_crashSession.closeSession().catchError((Object _) {}));
    _feedbackRetryTimer?.cancel();
    _writingLocale.dispose();
    super.dispose();
  }

  Future<void> _bootstrapLocale() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString(_prefsAppLocaleBcp47Key);
    final Locale parsed = _localeFromStored(raw);
    final Locale resolved = MemoSettingsSheet.resolveSupportedWritingLocale(
      parsed,
    );
    if (_writingLocale.value == resolved) {
      return;
    }
    _writingLocale.value = resolved;
  }

  static Locale _localeFromStored(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return const Locale('en', 'US');
    }
    final String n = raw.trim().replaceAll('-', '_');
    final List<String> parts = n.split('_');
    if (parts.length >= 2) {
      return Locale(parts[0].toLowerCase(), parts[1].toUpperCase());
    }
    return Locale(parts[0].toLowerCase());
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Locale>(
      valueListenable: _writingLocale,
      builder: (BuildContext context, Locale locale, Widget? _) {
        return MaterialApp(
          navigatorKey: AppBugReport.navigatorKey,
          navigatorObservers: <NavigatorObserver>[
            AppBugReport.navigatorObserver,
          ],
          debugShowCheckedModeBanner: false,
          title: 'For AI',
          locale: locale,
          supportedLocales: MemoSettingsSheet.supportedWritingLocales,
          localizationsDelegates: const <LocalizationsDelegate<dynamic>>[
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          themeMode: ThemeMode.light,
          theme: ThemeData(
            useMaterial3: true,
            brightness: Brightness.light,
            colorScheme: ColorScheme.fromSeed(
              brightness: Brightness.light,
              seedColor: const Color(0xFF3B7EFF),
              surface: const Color(0xFFFFFFFF),
              onSurface: const Color(0xFF15243A),
              surfaceContainerHighest: const Color(0xFFEEF2FA),
              onSurfaceVariant: const Color(0xFF3D4F66),
            ),
            scaffoldBackgroundColor: const Color(0xFFF9FBFF),
            textTheme:
                ThemeData(
                  brightness: Brightness.light,
                  useMaterial3: true,
                ).textTheme.apply(
                  bodyColor: const Color(0xFF15243A),
                  displayColor: const Color(0xFF101B2E),
                ),
            appBarTheme: const AppBarTheme(
              elevation: 0,
              scrolledUnderElevation: 0,
              centerTitle: false,
              backgroundColor: Color(0xFFF9FBFF),
              foregroundColor: Color(0xFF15243A),
            ),
          ),
          builder: (BuildContext context, Widget? child) {
            return KeyboardDismissOverlay(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  child ?? const SizedBox.shrink(),
                  ValueListenableBuilder<String?>(
                    valueListenable: BugReport.latest,
                    builder: (context, report, _) => report == null
                        ? const SizedBox.shrink()
                        : Positioned(
                            top: 0,
                            left: 0,
                            right: 0,
                            child: SafeArea(
                              child: MaterialBanner(
                                content: const Text(
                                  '오류가 발생했습니다. 직전 동작과 오류를 확인할 수 있어요.',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: openForAiDiagnosticFeedback,
                                    child: const Text('오류 바로 보내기'),
                                  ),
                                ],
                              ),
                            ),
                          ),
                  ),
                ],
              ),
            );
          },
          home: const ForAiMacNotesScreen(),
        );
      },
    );
  }
}

enum _PersistStatus { idle, pending, saving, saved }

enum _TopAction {
  quickNote,
  forAiRequest,
  driveMissionSync,
  driveSetupGuide,
  driveLogin,
  driveLogout,
  driveSync,
  driveRestore,
  backupDesktop,
  exportFile,
  importFile,
  timedBackups,
  trashBin,
  style,
  performanceLog,
  aboutThisVersion,
  recentHistory,
  syncBackup,
  developerTools,
  deleteAllMemos,
}

class MemoSquaresHomePage extends StatefulWidget {
  const MemoSquaresHomePage({
    super.key,
    required this.appLocale,
    required this.onAppLocaleChanged,
  });

  final Locale appLocale;
  final ValueChanged<Locale> onAppLocaleChanged;

  @override
  State<MemoSquaresHomePage> createState() => _MemoSquaresHomePageState();
}

class _MemoSquaresHomePageState extends State<MemoSquaresHomePage>
    with WidgetsBindingObserver {
  static const String _prefsOnboardingSeenKey = 'memo_onboarding_seen_v2_sync';

  /// Survives app restarts — blocks accidental empty prefs wipe after reinstall/bug.
  static const String _prefsLifetimePeakMemoCountKey =
      'memo_lifetime_peak_memo_count_v1';
  static const String _prefsDriveAutoSyncEnabledKey =
      'drive_auto_sync_enabled_v1';
  static const String _prefsDriveAutoSyncMinutesKey =
      'drive_auto_sync_minutes_v1';
  static const String _prefsDriveLastSyncAtKey = 'drive_last_sync_at_v1';
  static const String _prefsDriveLastPayloadExportIsoKey =
      'drive_last_payload_export_iso_v1';
  static const String _prefsICloudAutoSyncEnabledKey =
      'icloud_board_auto_sync_enabled_v1';
  static const String _prefsICloudLastSyncAtKey =
      'icloud_board_last_sync_at_v1';
  static const String _prefsGoogleClientIdKey = 'google_client_id_v1';
  static const String _prefsGoogleServerClientIdKey =
      'google_server_client_id_v1';
  static const String _prefsGoogleReversedClientIdKey =
      'google_reversed_client_id_v1';
  static const String _prefsLastOpenedMapKey = 'memo_last_opened_v1';
  static const String _prefsLastSafetyNetOkIsoKey =
      'memo_last_safety_net_ok_iso_v1';
  static const String _googleClientId = String.fromEnvironment(
    'GOOGLE_CLIENT_ID',
  );
  static const String _googleServerClientId = String.fromEnvironment(
    'GOOGLE_SERVER_CLIENT_ID',
  );
  final List<MemoSquare> _memos = <MemoSquare>[];
  MemoUiSettings _settings = MemoUiSettings.defaults();

  /// Flashes a "just-created" highlight on the newest card so the user can
  /// visually locate it after pressing the bottom-right "+".
  String? _justCreatedMemoId;
  final ScrollController _boardScrollController = ScrollController();

  final Map<String, String> _lastOpenedAtIso = <String, String>{};
  final Map<String, MemoWindowState> _windowStates =
      <String, MemoWindowState>{};
  final List<String> _windowStackIds = <String>[];

  bool _isLoading = false;
  bool _isDragActive = false;
  bool _showOnboarding = false;
  bool _isDriveSyncBusy = false;
  GoogleDriveSyncService? _driveService;
  String? _driveEmail;
  String? _runtimeGoogleClientId;
  String? _runtimeGoogleServerClientId;
  String? _runtimeGoogleReversedClientId;
  Timer? _persistTimer;
  Timer? _heartbeatPersistTimer;
  Timer? _driveAutoSyncTimer;
  Timer? _driveRetryTimer;
  Timer? _driveAfterSaveTimer;
  Timer? _periodicSafetyNetTimer;
  bool _driveSyncWanted = false;
  static const Duration _drivePullInterval = Duration(seconds: 135);
  Timer? _drivePullTimer;
  bool _isDrivePullBusy = false;
  DateTime? _lastRemoteDriveModified;
  String? _lastPayloadExportedAtIso;
  List<MemoTrashEntry> _trashCache = <MemoTrashEntry>[];
  String _packageVersion = '';
  String _packageBuildNumber = '';
  String _packageName = '';
  _PersistStatus _persistStatus = _PersistStatus.saved;
  bool _hasDirtyChanges = false;

  /// Highest memo count seen this session — blocks accidental empty persist
  /// after the user had notes (e.g. racey autosave while backgrounded).
  int _sessionPeakMemoCount = 0;
  bool _allowEmptyPersistOnce = false;
  bool _persistBlockWarnedThisSession = false;
  String? _lastSavedSnapshotPath;
  bool _driveAutoSyncEnabled = false;
  int _driveAutoSyncMinutes = 1;
  DateTime? _driveLastSyncedAt;
  int _driveFailureStreak = 0;

  /// Debounced upload after local save (coalesces rapid typing).
  static const Duration _driveUploadAfterSaveDebounce = Duration(seconds: 18);
  // ignore: unused_field
  bool _googleDriveConfigured = false;
  bool _icloudContainerAvailable = false;
  bool _icloudAutoSyncEnabled = false;
  Timer? _icloudPullTimer;
  Timer? _icloudAfterSaveTimer;
  Timer? _icloudPeriodicUploadTimer;
  bool _isICloudPullBusy = false;
  bool _isICloudUploadBusy = false;
  DateTime? _lastRemoteICloudModified;
  DateTime? _icloudLastSyncedAt;
  // Diagnostic-only fields persisted to prefs so a future panel can read them
  // back. The UI strip that used to display them was removed for a cleaner
  // Notes-like home.
  // ignore: unused_field
  DateTime? _lastSafetyNetOkAt;
  // ignore: unused_field
  bool _safetyNetWriteFailed = false;
  final Stopwatch _bootWatch = Stopwatch();
  Timer? _performanceLogTimer;
  Size? _lastBoardBounds;

  /// Home grid: false = most recently edited first; true = manual drag order.
  bool _boardSortManual = false;
  bool _boardGridScrollLocked = false;

  static String _formatBytes(int bytes) {
    if (bytes < 1024) {
      return '${bytes}B';
    }
    final kb = bytes / 1024;
    if (kb < 1024) {
      return '${kb.toStringAsFixed(1)}KB';
    }
    final mb = kb / 1024;
    if (mb < 1024) {
      return '${mb.toStringAsFixed(1)}MB';
    }
    return '${(mb / 1024).toStringAsFixed(2)}GB';
  }

  String _runtimeHealthLine() {
    try {
      final rss = ProcessInfo.currentRss;
      return 'rss=${_formatBytes(rss)} memos=${_memos.length} windows=${_windowStackIds.length} dirty=$_hasDirtyChanges';
    } catch (_) {
      return 'rss=unavailable memos=${_memos.length} windows=${_windowStackIds.length} dirty=$_hasDirtyChanges';
    }
  }

  void _logPerformance(String event) {
    unawaited(
      MemoSafetyNet.appendLog(
        'perf: $event elapsed=${_bootWatch.elapsedMilliseconds}ms ${_runtimeHealthLine()}',
      ),
    );
  }

  void _startPerformanceSampler() {
    _performanceLogTimer?.cancel();
    // Volt: no 15s RSS sampling on iPhone — wakes CPU/storage for little UX gain.
    if (kDebugMode && PlatformCopy.isAppleMobile) {
      _performanceLogTimer = Timer.periodic(const Duration(minutes: 5), (_) {
        if (mounted) {
          _logPerformance('sample');
        }
      });
    }
  }

  bool get _voltLowPowerMobile => PlatformCopy.isAppleMobile;

  Color _boardBackdropColor() {
    return Color.lerp(_settings.primaryColor, const Color(0xFFF9FBFF), 0.72) ??
        const Color(0xFFF9FBFF);
  }

  void _startPeriodicSafetyNet() {
    _periodicSafetyNetTimer?.cancel();
    if (_voltLowPowerMobile) {
      return;
    }
    _periodicSafetyNetTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      if (_isLoading || !mounted) {
        return;
      }
      unawaited(_purgeExpiredTrashNow());
      unawaited(_pulseSafetyNetToDisk());
    });
  }

  void _pauseCloudSyncTimers() {
    _icloudPullTimer?.cancel();
    _icloudPeriodicUploadTimer?.cancel();
    _drivePullTimer?.cancel();
    _driveAutoSyncTimer?.cancel();
  }

  Future<void> _waitFirstFrame() {
    final completer = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    return completer.future;
  }

  @override
  void initState() {
    super.initState();
    _bootWatch.start();
    WidgetsBinding.instance.addObserver(this);
    _driveService = _createDriveService();
    _logPerformance('initState');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _logPerformance('first-frame');
      }
    });
    _startPerformanceSampler();
    // Volt: rely on debounced [_schedulePersist] on mobile — no 1–2s heartbeat poll.
    if (!_voltLowPowerMobile) {
      _heartbeatPersistTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (_hasDirtyChanges) {
          unawaited(_flushPersist());
        }
      });
    }
    _startPeriodicSafetyNet();
    _bootstrap();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _persistTimer?.cancel();
    _heartbeatPersistTimer?.cancel();
    _periodicSafetyNetTimer?.cancel();
    _driveAutoSyncTimer?.cancel();
    _driveRetryTimer?.cancel();
    _drivePullTimer?.cancel();
    _driveAfterSaveTimer?.cancel();
    _icloudPullTimer?.cancel();
    _icloudAfterSaveTimer?.cancel();
    _icloudPeriodicUploadTimer?.cancel();
    _performanceLogTimer?.cancel();
    unawaited(_persistToDiskOnly());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    unawaited(MemoSafetyNet.appendLog('lifecycle: ${state.name}'));
    _logPerformance('lifecycle:${state.name}');
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _persistTimer?.cancel();
      _pauseCloudSyncTimers();
      unawaited(
        _flushPersist().whenComplete(() {
          if (_icloudAutoSyncEnabled &&
              _icloudContainerAvailable &&
              _memos.isNotEmpty) {
            unawaited(_syncToICloudBoard(silent: true));
          }
        }),
      );
      unawaited(_pulseSafetyNetToDisk());
    } else if (state == AppLifecycleState.resumed) {
      unawaited(_flushPersist());
      _restartDriveAutoSyncTimer();
      _restartICloudTimers();
      Future<void>.delayed(const Duration(seconds: 2), () {
        if (mounted) {
          unawaited(_tryPullMergeFromDrive());
          unawaited(_tryPullMergeFromICloud());
        }
      });
    }
  }

  void _noteMemoCountForGuard() {
    if (_memos.length > _sessionPeakMemoCount) {
      _sessionPeakMemoCount = _memos.length;
      unawaited(_persistLifetimePeakMemoCount());
    }
  }

  Future<void> _persistLifetimePeakMemoCount() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefsLifetimePeakMemoCountKey, _sessionPeakMemoCount);
    } catch (_) {}
  }

  Future<void> _loadLifetimePeakMemoCount(
    SharedPreferences prefs, {
    required int loadedMemoCount,
  }) async {
    _sessionPeakMemoCount = loadedMemoCount;
    final stored = prefs.getInt(_prefsLifetimePeakMemoCountKey) ?? 0;
    if (stored > _sessionPeakMemoCount) {
      _sessionPeakMemoCount = stored;
    }
    if (loadedMemoCount > 0 && loadedMemoCount >= _sessionPeakMemoCount) {
      await prefs.setInt(_prefsLifetimePeakMemoCountKey, loadedMemoCount);
    }
    if (loadedMemoCount == 0 && stored > 0) {
      unawaited(
        MemoSafetyNet.appendLog(
          'boot: prefs empty but lifetimePeak=$stored — blocking empty saves',
        ),
      );
    }
  }

  /// `true` when memo list was written (or empty save was intentionally allowed).
  Future<bool> _persistToDiskOnly() async {
    _noteMemoCountForGuard();
    final allowEmpty =
        _allowEmptyPersistOnce ||
        (_memos.isNotEmpty) ||
        _sessionPeakMemoCount == 0;
    unawaited(
      MemoPersistTracer.trace(
        'persistToDiskOnly',
        memoCount: _memos.length,
        sessionPeak: _sessionPeakMemoCount,
        allowEmpty: allowEmpty,
      ),
    );
    var memosPersisted = true;
    if (_memos.isEmpty && !allowEmpty && _sessionPeakMemoCount > 0) {
      await MemoDataGuardian.audit(
        'persist_blocked',
        details: <String, Object?>{
          'reason': 'empty_memos_after_peak',
          'sessionPeak': _sessionPeakMemoCount,
        },
      );
      memosPersisted = false;
    } else {
      final saved = await MemoRepository.saveMemos(
        _memos,
        allowEmptyOverwrite: allowEmpty,
      );
      if (!saved && _memos.isEmpty) {
        memosPersisted = false;
        await MemoDataGuardian.audit(
          'persist_blocked',
          details: <String, Object?>{'reason': 'prefs_save_returned_false'},
        );
      }
    }
    _allowEmptyPersistOnce = false;
    await MemoRepository.saveSettings(_settings);
    await MemoRepository.saveWindowStates(_windowStates);
    await MemoRepository.saveWindowOrder(_windowStackIds);
    await _commitSafetyNetSnapshot();
    return memosPersisted;
  }

  /// Writes rotating autosave JSON and records success only if the write completes.
  Future<void> _commitSafetyNetSnapshot() async {
    try {
      final allowEmpty =
          _allowEmptyPersistOnce ||
          _memos.isNotEmpty ||
          _sessionPeakMemoCount == 0;
      final payload = _createBackupPayload();
      final path = await MemoRepository.persistSafetyNetPayload(
        payload,
        allowEmptyOverwrite: allowEmpty,
      );
      final wrote =
          _memos.isNotEmpty || MemoDataGuardian.memoCountInPayload(payload) > 0;
      if (path != null && path.isNotEmpty && wrote) {
        _lastSavedSnapshotPath = path;
        final now = DateTime.now();
        _lastSafetyNetOkAt = now;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          _prefsLastSafetyNetOkIsoKey,
          now.toIso8601String(),
        );
        unawaited(
          MemoSafetyNet.appendLog('checkpoint: autosave ok path=$path'),
        );
        MemoSurvivalBackupService.stagePayload(payload);
        MemoSurvivalBackupService.onDataChanged();
        if (mounted) {
          setState(() => _safetyNetWriteFailed = false);
        }
      } else if (_memos.isEmpty && !allowEmpty) {
        unawaited(
          MemoSafetyNet.appendLog(
            'checkpoint: skipped empty snapshot (guard active memos=0 peak=$_sessionPeakMemoCount)',
          ),
        );
      }
    } catch (e, st) {
      unawaited(MemoSafetyNet.appendLog('checkpoint: failed $e\n$st'));
      await MemoDataGuardian.audit(
        'checkpoint_failed',
        details: <String, Object?>{'error': e.toString()},
      );
      if (mounted) {
        setState(() => _safetyNetWriteFailed = true);
      }
    }
  }

  Future<void> _pulseSafetyNetToDisk() async {
    await _commitSafetyNetSnapshot();
  }

  Future<void> _bootstrap() async {
    try {
      _logPerformance('bootstrap:start');
      await MemoRepository.runStartupMigrations();
      await MemoSurvivalBackupService.ensureBootstrapped();
      final outcome = await MemoRepository.loadMemosWithOutcome();
      var memos = outcome.memos;
      var settings = await MemoRepository.loadSettings();
      var ws = await MemoRepository.loadWindowStates();
      var order = await MemoRepository.loadWindowOrder();
      var trashEntries = await MemoTrashStore.load();

      final survivalPack =
          await MemoSurvivalBackupService.tryAutoRestoreIfLocalEmpty(
            memoV2KeyPresent: outcome.memoV2StorageKeyPresent,
            localMemoCount: memos.length,
          );
      if (survivalPack != null) {
        memos = survivalPack.memos;
        settings = survivalPack.settings;
        ws = Map<String, MemoWindowState>.from(survivalPack.windowStates);
        order = List<String>.from(survivalPack.windowOrder);
        trashEntries = List<MemoTrashEntry>.from(survivalPack.trash);
        await MemoTrashStore.save(trashEntries);
        await MemoRepository.saveMemos(memos);
        await MemoRepository.saveSettings(settings);
        await MemoRepository.saveWindowStates(ws);
        await MemoRepository.saveWindowOrder(order);
      }

      RecoveryOffer? recoveryOffer;
      if (memos.isEmpty || outcome.localDataCorrupted) {
        if (outcome.localDataCorrupted) {
          unawaited(
            MemoSafetyNet.appendLog(
              'boot: local memo prefs corrupted; checking crash snapshot',
            ),
          );
        } else if (outcome.memoV2StorageKeyPresent && memos.isEmpty) {
          unawaited(
            MemoSafetyNet.appendLog(
              'boot: prefs list empty but v2 key present — checking safety net',
            ),
          );
          await MemoDataGuardian.audit(
            'boot_empty_prefs',
            details: <String, Object?>{'v2KeyPresent': true},
          );
        }
        recoveryOffer = await MemoRepository.tryFindRecoveryOffer();
        if (recoveryOffer == null && memos.isEmpty) {
          recoveryOffer = await _tryRecoveryOfferFromICloud();
        }
      }

      final boardSortManual = await MemoRepository.loadBoardSortManual();

      final ids = memos.map((m) => m.id).toSet();
      ws.removeWhere((id, _) => !ids.contains(id));
      order = order.where(ids.contains).toList();
      for (final id in ws.keys) {
        if (!order.contains(id)) {
          order.add(id);
        }
      }

      if (!mounted) {
        return;
      }

      final prefs = await SharedPreferences.getInstance();
      await _loadLifetimePeakMemoCount(prefs, loadedMemoCount: memos.length);
      await _loadLastOpenedMap();
      final rawSafety = prefs.getString(_prefsLastSafetyNetOkIsoKey);
      final seen = prefs.getBool(_prefsOnboardingSeenKey) ?? false;
      final autoSyncEnabled =
          prefs.getBool(_prefsDriveAutoSyncEnabledKey) ?? false;
      final autoSyncMinutes = (prefs.getInt(_prefsDriveAutoSyncMinutesKey) ?? 1)
          .clamp(1, 15);
      final rawLastSync = prefs.getString(_prefsDriveLastSyncAtKey);
      final rawICloudLast = prefs.getString(_prefsICloudLastSyncAtKey);
      _runtimeGoogleClientId = _normalizeGoogleId(
        prefs.getString(_prefsGoogleClientIdKey),
      );
      _runtimeGoogleServerClientId = _normalizeGoogleId(
        prefs.getString(_prefsGoogleServerClientIdKey),
      );
      _runtimeGoogleReversedClientId = _normalizeGoogleId(
        prefs.getString(_prefsGoogleReversedClientIdKey),
      );
      _lastPayloadExportedAtIso = prefs.getString(
        _prefsDriveLastPayloadExportIsoKey,
      );
      _driveService = _createDriveService();

      setState(() {
        _memos
          ..clear()
          ..addAll(memos);
        _sessionPeakMemoCount = memos.length;
        _settings = settings;
        _windowStates
          ..clear()
          ..addAll(ws);
        _windowStackIds
          ..clear()
          ..addAll(order);
        _showOnboarding = !seen;
        _boardSortManual = boardSortManual;
        _driveAutoSyncEnabled = autoSyncEnabled;
        _driveAutoSyncMinutes = autoSyncMinutes;
        _driveLastSyncedAt = rawLastSync == null
            ? null
            : DateTime.tryParse(rawLastSync);
        _icloudLastSyncedAt = rawICloudLast == null
            ? null
            : DateTime.tryParse(rawICloudLast);
        _lastSafetyNetOkAt = rawSafety == null
            ? null
            : DateTime.tryParse(rawSafety);
        _trashCache = trashEntries;
        _isLoading = false;
      });
      _logPerformance('bootstrap:local-ui-ready');
      unawaited(
        _finishDeferredStartup(
          recoveryOffer: recoveryOffer,
          prefs: prefs,
          autoSyncEnabled: autoSyncEnabled,
        ),
      );
    } catch (e, st) {
      unawaited(MemoSafetyNet.appendLog('boot: failed $e\n$st'));
      if (mounted) {
        setState(() => _isLoading = false);
        _showSnack('Startup hit an error. Open Performance log from ⋮.');
      }
    }
  }

  Future<void> _finishDeferredStartup({
    required RecoveryOffer? recoveryOffer,
    required SharedPreferences prefs,
    required bool autoSyncEnabled,
  }) async {
    await _waitFirstFrame();
    _logPerformance('deferred:start-after-first-frame');

    if (recoveryOffer != null && mounted) {
      final ro = recoveryOffer;
      final when = ro.modified == null
          ? 'unknown time'
          : _formatBackupAge(ro.modified!);
      final accept = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) {
          return AlertDialog(
            title: const Text('Local backup found'),
            content: SingleChildScrollView(
              child: Text(
                'A safety-net file exists (${ro.sourceLabel}, saved $when) '
                'with ${ro.memos.length} memo(s).\n\n'
                'Your on-device memo list is empty (common after reinstall or a bad save). '
                'Restore this backup, or start with an empty board?\n\n'
                'Choosing "Start fresh" does not delete the backup file or iCloud copy.',
              ),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Start fresh'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('Restore backup'),
              ),
            ],
          );
        },
      );
      if (accept == true && mounted) {
        final memos = ro.memos;
        _allowEmptyPersistOnce = false;
        await MemoRepository.saveMemos(memos);
        setState(() {
          _memos
            ..clear()
            ..addAll(memos);
          _sessionPeakMemoCount = memos.length;
        });
        _showSnack('Restored ${memos.length} memo(s) from ${ro.sourceLabel}.');
        unawaited(_commitSafetyNetSnapshot());
      } else if (accept == false && mounted) {
        _allowEmptyPersistOnce = true;
        await MemoDataGuardian.audit('recovery_declined_start_fresh');
      }
    }

    final packageInfo = await PackageInfo.fromPlatform();
    final service = _driveService;
    final driveConfigured =
        await service?.isSignInConfigured().timeout(
          const Duration(seconds: 2),
          onTimeout: () => false,
        ) ??
        false;
    final driveUser = await service?.signInSilently().timeout(
      const Duration(seconds: 2),
      onTimeout: () => null,
    );
    final icloudAvail =
        AppleICloudBoardSync.supported &&
        await AppleICloudBoardSync.isAvailable().timeout(
          const Duration(seconds: 2),
          onTimeout: () => false,
        );
    // Apple Notes-style behaviour: if iCloud Drive is available on this
    // device, the app *always* keeps the board synced. There is no opt-out
    // inside the app — the user controls it by toggling iCloud Drive at the
    // OS level (Settings → Apple ID → iCloud → iCloud Drive). We still write
    // the pref so other code paths read the same value.
    final icloudAutoResolved = icloudAvail;
    if (icloudAvail) {
      await prefs.setBool(_prefsICloudAutoSyncEnabledKey, true);
    }
    final purgedExpiredTrashCount = await MemoTrashStore.purgeExpired();
    final trashAfterPurge = await MemoTrashStore.load();

    if (!mounted) {
      return;
    }
    MemoSurvivalBackupService.markReadyForSync();
    if (_memos.isNotEmpty) {
      MemoSurvivalBackupService.stagePayload(_createBackupPayload());
      unawaited(MemoSurvivalBackupService.syncNow());
    } else {
      unawaited(
        MemoSafetyNet.appendLog(
          'survival: skipped boot sync (no memos to mirror)',
        ),
      );
    }
    final icloudDiag = await AppleICloudBoardSync.diagnostics();
    unawaited(MemoSafetyNet.appendLog('icloud diagnostics: $icloudDiag'));
    setState(() {
      AppBuildIdentity.instance.seed(packageInfo);
      _packageName = packageInfo.packageName;
      _packageVersion = packageInfo.version;
      _packageBuildNumber = packageInfo.buildNumber;
      _googleDriveConfigured = driveConfigured;
      _driveEmail = driveUser?.email;
      _icloudContainerAvailable = icloudAvail;
      _icloudAutoSyncEnabled = icloudAutoResolved;
      _trashCache = trashAfterPurge;
    });
    if (await MemoSurvivalBackupService.consumePendingRestoreNotice() &&
        mounted) {
      _showSnack(
        'Restored your notes from the backup folder you chose.',
        critical: true,
      );
    }
    unawaited(
      MemoSafetyNet.appendLog(
        'boot: deferred-ready version=${packageInfo.version} build=${packageInfo.buildNumber}',
      ),
    );
    _logPerformance('deferred:cloud-trash-ready');
    _restartDriveAutoSyncTimer();
    _restartICloudTimers();
    if (purgedExpiredTrashCount > 0) {
      unawaited(_flushPersist());
    }
    if (autoSyncEnabled && driveUser != null) {
      Future<void>.delayed(const Duration(seconds: 6), () {
        if (mounted) {
          unawaited(_tryPullMergeFromDrive());
        }
      });
    }
    if (icloudAutoResolved && icloudAvail) {
      Future<void>.delayed(const Duration(seconds: 6), () {
        if (mounted) {
          unawaited(_tryPullMergeFromICloud());
        }
      });
    }
  }

  String _formatBackupAge(DateTime modified) {
    final diff = DateTime.now().difference(modified);
    if (diff.inMinutes < 2) {
      return 'just now';
    }
    if (diff.inHours < 48) {
      return '${diff.inHours}h ago';
    }
    return '${diff.inDays}d ago';
  }

  void _restartDriveAutoSyncTimer() {
    _driveAutoSyncTimer?.cancel();
    _driveRetryTimer?.cancel();
    _drivePullTimer?.cancel();
    if (!_driveAutoSyncEnabled) {
      return;
    }
    if (_voltLowPowerMobile) {
      return;
    }
    _driveAutoSyncTimer = Timer.periodic(
      Duration(minutes: _driveAutoSyncMinutes),
      (_) {
        unawaited(_syncToGoogleDrive(silent: true));
      },
    );
    _drivePullTimer = Timer.periodic(_drivePullInterval, (_) {
      unawaited(_tryPullMergeFromDrive());
    });
  }

  Future<void> _reloadTrashForPayload() async {
    final list = await MemoTrashStore.load();
    if (!mounted) {
      return;
    }
    setState(() => _trashCache = list);
  }

  Future<void> _purgeExpiredTrashNow({bool showSnack = false}) async {
    final removed = await MemoTrashStore.purgeExpired();
    if (removed == 0 || !mounted) {
      return;
    }
    await _reloadTrashForPayload();
    await _flushPersist();
    if (showSnack && mounted) {
      _showSnack('Removed $removed expired memo(s) from Trash.');
    }
  }

  Future<void> _recordSuccessfulDriveUpload(String exportIsoUtc) async {
    _lastPayloadExportedAtIso = exportIsoUtc;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsDriveLastPayloadExportIsoKey, exportIsoUtc);
  }

  String _fingerprintBoardAndTrash(
    List<MemoSquare> memos,
    List<MemoTrashEntry> trash,
  ) {
    final m = memos.map((e) => '${e.id}:${e.updatedAtIso}').join('\u{1e}');
    final t = trash.map((e) => '${e.memo.id}:${e.deletedAtIso}').join('\u{1e}');
    return '$m|\u{1e}|$t';
  }

  List<MemoTrashEntry> _parseTrashEntries(Map<String, dynamic> decoded) {
    final raw = decoded['trash'];
    if (raw is! List) {
      return <MemoTrashEntry>[];
    }
    return raw
        .whereType<Map>()
        .map(
          (dynamic m) => MemoTrashEntry.fromJson(Map<String, dynamic>.from(m)),
        )
        .toList();
  }

  /// When local storage is empty, read the iCloud Drive board file (survives
  /// reinstall better than app-container autosave).
  Future<RecoveryOffer?> _tryRecoveryOfferFromICloud() async {
    if (!AppleICloudBoardSync.supported) {
      return null;
    }
    try {
      final avail = await AppleICloudBoardSync.isAvailable();
      if (!avail) {
        return null;
      }
      final raw = await AppleICloudBoardSync.readBoardJson();
      if (raw == null || raw.trim().isEmpty) {
        return null;
      }
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final memosRaw = decoded['memos'];
      if (memosRaw is! List || memosRaw.isEmpty) {
        return null;
      }
      final memos = memosRaw
          .whereType<Map>()
          .map((m) => MemoSquare.fromJson(Map<String, dynamic>.from(m)))
          .toList();
      if (memos.isEmpty) {
        return null;
      }
      final ms = await AppleICloudBoardSync.lastModifiedMillis();
      final modified = ms == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
      await MemoDataGuardian.audit(
        'recovery_from_icloud',
        details: <String, Object?>{'memoCount': memos.length},
      );
      return RecoveryOffer(
        memos: memos,
        sourceLabel: 'iCloud Drive board file',
        modified: modified,
      );
    } catch (e) {
      await MemoDataGuardian.audit(
        'recovery_from_icloud_failed',
        details: <String, Object?>{'error': e.toString()},
      );
      return null;
    }
  }

  DateTime? _parseRemoteExportedAt(Map<String, dynamic> decoded) {
    final sm = decoded['syncMeta'];
    if (sm is Map<String, dynamic>) {
      final inner = sm['exportedAt'];
      if (inner is String) {
        final d = DateTime.tryParse(inner);
        if (d != null) {
          return d.toUtc();
        }
      }
    }
    final top = decoded['exportedAt'];
    if (top is String) {
      return DateTime.tryParse(top)?.toUtc();
    }
    return null;
  }

  /// Applies a remote backup JSON payload when it changes local memos/trash/settings.
  /// Calls [onRememberRemote] when the remote timestamp should advance (including no-op merges).
  Future<void> _mergeRemoteBoardPayload(
    String raw, {
    DateTime? remoteMod,
    required void Function(DateTime?) onRememberRemote,
  }) async {
    if (!mounted || _isLoading) {
      return;
    }
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final memosRaw = decoded['memos'];
    if (memosRaw is! List) {
      return;
    }
    final remoteMemos = memosRaw
        .whereType<Map>()
        .map((m) => MemoSquare.fromJson(Map<String, dynamic>.from(m)))
        .toList();

    if (remoteMemos.isEmpty && _memos.isNotEmpty) {
      await MemoDataGuardian.audit(
        'merge_skip',
        details: <String, Object?>{
          'reason': 'remote_empty_local_nonempty',
          'localCount': _memos.length,
        },
      );
      onRememberRemote(remoteMod);
      return;
    }

    final remoteTrash = _parseTrashEntries(decoded);
    final remoteSettings = decoded['settings'] is Map<String, dynamic>
        ? MemoUiSettings.fromJson(decoded['settings'] as Map<String, dynamic>)
        : MemoUiSettings.defaults();
    final remoteWindows = <String, MemoWindowState>{};
    final statesRaw = decoded['windowStates'];
    if (statesRaw is Map<String, dynamic>) {
      statesRaw.forEach((id, value) {
        if (value is Map<String, dynamic>) {
          remoteWindows[id] = MemoWindowState.fromJson(value);
        }
      });
    }
    final remoteIds = remoteMemos.map((m) => m.id).toSet();
    remoteWindows.removeWhere((id, _) => !remoteIds.contains(id));
    final remoteOrder =
        (decoded['windowOrder'] as List<dynamic>?)
            ?.whereType<String>()
            .where(remoteIds.contains)
            .toList() ??
        <String>[];
    for (final id in remoteWindows.keys) {
      if (!remoteOrder.contains(id)) {
        remoteOrder.add(id);
      }
    }

    final localTrash = await MemoTrashStore.load();
    final remoteExportedAt = _parseRemoteExportedAt(decoded);
    final localLastUploadedAt = DateTime.tryParse(
      _lastPayloadExportedAtIso ?? '',
    )?.toUtc();

    final localCountBefore = _memos.length;
    final fpBefore = _fingerprintBoardAndTrash(_memos, localTrash);
    final merged = MemoCloudMerge.merge(
      localMemos: List<MemoSquare>.from(_memos),
      remoteMemos: remoteMemos,
      localTrash: localTrash,
      remoteTrash: remoteTrash,
      localSettings: _settings,
      remoteSettings: remoteSettings,
      localWindows: Map<String, MemoWindowState>.from(_windowStates),
      remoteWindows: remoteWindows,
      localOrder: List<String>.from(_windowStackIds),
      remoteOrder: remoteOrder,
      remoteExportedAt: remoteExportedAt,
      localLastUploadedAt: localLastUploadedAt,
    );
    final fpAfter = _fingerprintBoardAndTrash(merged.memos, merged.trash);
    if (fpBefore == fpAfter) {
      onRememberRemote(remoteMod);
      return;
    }

    setState(() {
      _memos
        ..clear()
        ..addAll(merged.memos);
      _settings = merged.settings;
      _windowStates
        ..clear()
        ..addAll(merged.windowStates);
      _windowStackIds
        ..clear()
        ..addAll(merged.windowOrder);
    });
    await MemoTrashStore.save(merged.trash);
    await MemoTrashStore.purgeExpired();
    await _reloadTrashForPayload();
    await _flushPersist();
    await MemoDataGuardian.audit(
      'merge_applied',
      details: <String, Object?>{
        'memoCount': merged.memos.length,
        'remoteCount': remoteMemos.length,
        'localBefore': localCountBefore,
      },
    );
    onRememberRemote(remoteMod);
  }

  Future<void> _tryPullMergeFromDrive() async {
    if (_isLoading || !mounted) {
      return;
    }
    if (!_driveAutoSyncEnabled || _driveService == null) {
      return;
    }
    if (_hasDirtyChanges) {
      return;
    }
    if (_driveEmail == null && _driveService!.currentUser == null) {
      return;
    }
    if (_isDrivePullBusy || _isDriveSyncBusy) {
      return;
    }
    _isDrivePullBusy = true;
    try {
      final remoteMod = await _driveService!.getLatestBackupModifiedTime();
      if (remoteMod != null &&
          _lastRemoteDriveModified != null &&
          !remoteMod.isAfter(_lastRemoteDriveModified!)) {
        return;
      }
      final raw = await _driveService!.downloadLatestBackup();
      if (!mounted) {
        return;
      }
      await _mergeRemoteBoardPayload(
        raw,
        remoteMod: remoteMod,
        onRememberRemote: (d) {
          if (d != null) {
            _lastRemoteDriveModified = d;
          }
        },
      );
    } catch (_) {
      // Silent: offline / empty Drive / first launch.
    } finally {
      _isDrivePullBusy = false;
    }
  }

  /// After notes are saved locally, upload the latest JSON to Google (debounced).
  void _scheduleGoogleDriveSyncAfterSave() {
    if (!_driveAutoSyncEnabled || _driveService == null) {
      return;
    }
    if (_driveEmail == null && _driveService!.currentUser == null) {
      return;
    }
    _driveAfterSaveTimer?.cancel();
    _driveAfterSaveTimer = Timer(_driveUploadAfterSaveDebounce, () {
      _driveAfterSaveTimer = null;
      if (!mounted) {
        return;
      }
      unawaited(_syncToGoogleDrive(silent: true));
    });
  }

  Future<void> _tryPullMergeFromICloud() async {
    if (_isLoading || !mounted) {
      return;
    }
    if (!_icloudAutoSyncEnabled ||
        !_icloudContainerAvailable ||
        !AppleICloudBoardSync.supported) {
      return;
    }
    if (_hasDirtyChanges) {
      return;
    }
    if (_isICloudPullBusy || _isICloudUploadBusy || _isDriveSyncBusy) {
      return;
    }
    _isICloudPullBusy = true;
    try {
      final ms = await AppleICloudBoardSync.lastModifiedMillis();
      final remoteMod = ms == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
      if (remoteMod != null &&
          _lastRemoteICloudModified != null &&
          !remoteMod.isAfter(_lastRemoteICloudModified!)) {
        return;
      }
      final raw = await AppleICloudBoardSync.readBoardJson();
      if (!mounted || raw == null) {
        return;
      }
      await _mergeRemoteBoardPayload(
        raw,
        remoteMod: remoteMod,
        onRememberRemote: (d) {
          if (d != null) {
            _lastRemoteICloudModified = d;
          }
        },
      );
    } catch (_) {
      // Silent: offline / empty container / first launch.
    } finally {
      _isICloudPullBusy = false;
    }
  }

  void _scheduleICloudSyncAfterSave() {
    if (!_icloudAutoSyncEnabled || !_icloudContainerAvailable) {
      return;
    }
    _icloudAfterSaveTimer?.cancel();
    _icloudAfterSaveTimer = Timer(_driveUploadAfterSaveDebounce, () {
      _icloudAfterSaveTimer = null;
      if (!mounted) {
        return;
      }
      unawaited(_syncToICloudBoard(silent: true));
    });
  }

  void _restartICloudTimers() {
    _icloudPullTimer?.cancel();
    _icloudPeriodicUploadTimer?.cancel();
    if (!_icloudAutoSyncEnabled || !_icloudContainerAvailable) {
      return;
    }
    // Volt: iPhone uploads only after saves (debounced) + on background — no 1 min poll.
    if (!_voltLowPowerMobile) {
      _icloudPeriodicUploadTimer = Timer.periodic(const Duration(minutes: 5), (
        _,
      ) {
        unawaited(_syncToICloudBoard(silent: true));
      });
      _icloudPullTimer = Timer.periodic(_drivePullInterval, (_) {
        unawaited(_tryPullMergeFromICloud());
      });
    }
  }

  Future<void> _saveICloudSyncPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsICloudAutoSyncEnabledKey, _icloudAutoSyncEnabled);
    if (_icloudLastSyncedAt == null) {
      await prefs.remove(_prefsICloudLastSyncAtKey);
    } else {
      await prefs.setString(
        _prefsICloudLastSyncAtKey,
        _icloudLastSyncedAt!.toIso8601String(),
      );
    }
  }

  String _settingsSyncLineApple() {
    if (!AppleICloudBoardSync.supported) {
      return 'Apple iCloud file sync: not on this platform — use Google Drive or export/import in the panel.';
    }
    if (!_icloudContainerAvailable) {
      return 'iCloud Drive: not available yet (Apple ID → iCloud Drive; Mac builds may need iCloud enabled in Xcode).';
    }
    if (_icloudAutoSyncEnabled) {
      return 'iCloud Drive: ON — file memo_squares_board.json syncs with your other Apple devices (Files app).';
    }
    return 'iCloud Drive: ready — open Sync to mirror memo_squares_board.json across devices.';
  }

  String _settingsSyncLineGoogle() {
    if (_driveEmail != null) {
      return 'Google Drive: signed in as $_driveEmail';
    }
    return 'Google Drive: optional — same panel for Windows / Android / web.';
  }

  Future<void> _syncToICloudBoard({bool silent = false}) async {
    if (!AppleICloudBoardSync.supported ||
        !_icloudAutoSyncEnabled ||
        !_icloudContainerAvailable) {
      return;
    }
    if (_isICloudUploadBusy) {
      return;
    }
    if (mounted) {
      setState(() => _isICloudUploadBusy = true);
    } else {
      _isICloudUploadBusy = true;
    }
    try {
      await _purgeExpiredTrashNow();
      if (_memos.isEmpty) {
        unawaited(
          MemoSafetyNet.appendLog('icloud: upload skipped (local board empty)'),
        );
        await MemoDataGuardian.audit(
          'icloud_upload_skip',
          details: <String, Object?>{'reason': 'local_board_empty'},
        );
        return;
      }
      final stamp = DateTime.now().toUtc();
      final payload = _createBackupPayload(exportStamp: stamp);
      final ok = await AppleICloudBoardSync.writeBoardJson(payload);
      if (!mounted) {
        return;
      }
      if (ok) {
        _icloudLastSyncedAt = DateTime.now();
        await _recordSuccessfulDriveUpload(stamp.toIso8601String());
        await _saveICloudSyncPrefs();
        if (!silent) {
          _showSnack('Saved to iCloud Drive.');
        }
        unawaited(
          MemoSafetyNet.appendLog(
            'icloud: wrote board (${_memos.length} memos)',
          ),
        );
      } else {
        final diag = await AppleICloudBoardSync.diagnostics();
        unawaited(MemoSafetyNet.appendLog('icloud: write failed diag=$diag'));
        if (!silent) {
          final hint = diag['entitlementsHint'] as String?;
          _showSnack(
            hint ??
                'Could not write to iCloud Drive. Open Advanced → Performance log.',
            critical: true,
          );
        }
      }
    } finally {
      _isICloudUploadBusy = false;
      if (mounted) {
        setState(() {});
      }
    }
  }

  Future<void> _saveDriveAutoSyncPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsDriveAutoSyncEnabledKey, _driveAutoSyncEnabled);
    await prefs.setInt(_prefsDriveAutoSyncMinutesKey, _driveAutoSyncMinutes);
    if (_driveLastSyncedAt != null) {
      await prefs.setString(
        _prefsDriveLastSyncAtKey,
        _driveLastSyncedAt!.toIso8601String(),
      );
    }
  }

  GoogleDriveSyncService _createDriveService() {
    final clientId =
        _runtimeGoogleClientId ?? _normalizeGoogleId(_googleClientId);
    final serverClientId =
        _runtimeGoogleServerClientId ??
        _normalizeGoogleId(_googleServerClientId);
    return GoogleDriveSyncService(
      clientId: clientId,
      serverClientId: serverClientId,
    );
  }

  String? _normalizeGoogleId(String? value) {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    return trimmed;
  }

  Future<void> _saveRuntimeGoogleConfig() async {
    final prefs = await SharedPreferences.getInstance();
    if (_runtimeGoogleClientId == null) {
      await prefs.remove(_prefsGoogleClientIdKey);
    } else {
      await prefs.setString(_prefsGoogleClientIdKey, _runtimeGoogleClientId!);
    }
    if (_runtimeGoogleServerClientId == null) {
      await prefs.remove(_prefsGoogleServerClientIdKey);
    } else {
      await prefs.setString(
        _prefsGoogleServerClientIdKey,
        _runtimeGoogleServerClientId!,
      );
    }
    if (_runtimeGoogleReversedClientId == null) {
      await prefs.remove(_prefsGoogleReversedClientIdKey);
    } else {
      await prefs.setString(
        _prefsGoogleReversedClientIdKey,
        _runtimeGoogleReversedClientId!,
      );
    }
  }

  Future<void> _openUrlInBrowser(String url) async {
    await Process.run('open', <String>[url]);
  }

  String _googleBuildSettingsSnippet() {
    final clientId =
        _runtimeGoogleClientId ?? _normalizeGoogleId(_googleClientId) ?? '';
    final serverClientId =
        _runtimeGoogleServerClientId ??
        _normalizeGoogleId(_googleServerClientId) ??
        '';
    final reversedClientId = _runtimeGoogleReversedClientId ?? '';
    return 'GOOGLE_CLIENT_ID = $clientId\n'
        'GOOGLE_SERVER_CLIENT_ID = $serverClientId\n'
        'GOOGLE_REVERSED_CLIENT_ID = $reversedClientId';
  }

  Future<void> _copyGoogleBuildSettings() async {
    await Clipboard.setData(ClipboardData(text: _googleBuildSettingsSnippet()));
    if (mounted) {
      _showSnack('Firebase build settings copied.');
    }
  }

  String? _extractPlistValue(String raw, String key) {
    final regex = RegExp(
      '<key>\\s*$key\\s*</key>\\s*<string>\\s*([^<]+)\\s*</string>',
      multiLine: true,
    );
    final match = regex.firstMatch(raw);
    if (match == null) {
      return null;
    }
    return _normalizeGoogleId(match.group(1));
  }

  Future<void> _importGoogleServiceInfoPlist() async {
    final file = await openFile(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(label: 'Google plist', extensions: <String>['plist']),
      ],
    );
    if (file == null) {
      return;
    }
    try {
      final raw = await file.readAsString();
      final clientId = _extractPlistValue(raw, 'CLIENT_ID');
      final serverClientId = _extractPlistValue(raw, 'SERVER_CLIENT_ID');
      final reversedClientId = _extractPlistValue(raw, 'REVERSED_CLIENT_ID');
      if (clientId == null) {
        _showSnack('CLIENT_ID not found in plist.');
        return;
      }
      if (reversedClientId == null) {
        _showSnack('REVERSED_CLIENT_ID not found in plist.');
        return;
      }
      setState(() {
        _runtimeGoogleClientId = clientId;
        _runtimeGoogleServerClientId = serverClientId;
        _runtimeGoogleReversedClientId = reversedClientId;
        _driveService = _createDriveService();
      });
      await _saveRuntimeGoogleConfig();
      final configured = await _driveService!.isSignInConfigured();
      if (mounted) {
        setState(() => _googleDriveConfigured = configured);
      }
      if (configured) {
        _showSnack('Google plist imported. You can now tap Login.');
      } else {
        await _copyGoogleBuildSettings();
        _showSnack(
          'Plist imported. Paste copied settings into FirebaseGoogle.xcconfig and rebuild once.',
        );
      }
    } catch (_) {
      _showSnack('Failed to import Google plist.');
    }
  }

  Future<void> _showGoogleSetupGuide() async {
    final configured = await _driveService?.isSignInConfigured() ?? false;
    if (!mounted) {
      return;
    }
    final theme = Theme.of(context);
    await showDialog<void>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Firebase Setup Tutorial'),
          content: SizedBox(
            width: 760,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    configured
                        ? 'Great! Google is already configured. Use this as a visual reference if you set up another device.'
                        : 'Start here after the Firebase project is created. Follow the cards from top to bottom and compare each mini screen with what you see in Firebase.',
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 14),
                  _FirebaseSetupStep(
                    step: '1',
                    title: 'Open your Firebase project home',
                    color: const Color(0xFFEFF6FF),
                    borderColor: const Color(0xFFBFDBFE),
                    screen: const _FirebaseMiniScreen(
                      title: 'Firebase Console',
                      highlightedLabels: <String>['Project Overview'],
                      labels: <String>['Build', 'Run', 'Project Overview'],
                    ),
                    instructions: const <String>[
                      'Open Firebase Console and choose the project you already created.',
                      'Stay on Project Overview. You should see app platform icons near the center.',
                    ],
                    actions: <Widget>[
                      FilledButton.icon(
                        onPressed: () => _openUrlInBrowser(
                          'https://console.firebase.google.com/',
                        ),
                        icon: const Icon(Icons.open_in_new_rounded),
                        label: const Text('Open Firebase Console'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _FirebaseSetupStep(
                    step: '2',
                    title: 'Add the iOS app in Firebase',
                    color: const Color(0xFFF0FDF4),
                    borderColor: const Color(0xFFBBF7D0),
                    screen: const _FirebaseMiniScreen(
                      title: 'Project Overview',
                      highlightedLabels: <String>['iOS+'],
                      labels: <String>['Web', 'Android', 'iOS+', 'Unity'],
                    ),
                    instructions: <String>[
                      'Click the iOS+ icon in the center of Project Overview.',
                      'Paste this Bundle ID: ${_packageName.isEmpty ? 'check Xcode > Runner > Signing & Capabilities' : _packageName}',
                      'Skip App nickname and App Store ID unless you already know them.',
                      'Click Register app.',
                    ],
                    actions: <Widget>[
                      FilledButton.tonalIcon(
                        onPressed: _packageName.isEmpty
                            ? null
                            : () async {
                                await Clipboard.setData(
                                  ClipboardData(text: _packageName),
                                );
                                if (mounted) {
                                  _showSnack('Bundle ID copied.');
                                }
                              },
                        icon: const Icon(Icons.copy_rounded),
                        label: const Text('Copy Bundle ID'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => _openUrlInBrowser(
                          'https://console.firebase.google.com/u/0/project/_/settings/general/',
                        ),
                        icon: const Icon(Icons.settings_outlined),
                        label: const Text('Open Project Settings'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _FirebaseSetupStep(
                    step: '3',
                    title: 'Download GoogleService-Info.plist',
                    color: const Color(0xFFFFF7ED),
                    borderColor: const Color(0xFFFED7AA),
                    screen: const _FirebaseMiniScreen(
                      title: 'Add Firebase to your Apple app',
                      highlightedLabels: <String>[
                        'Download GoogleService-Info.plist',
                      ],
                      labels: <String>[
                        'Register app',
                        'Download GoogleService-Info.plist',
                        'Next',
                      ],
                    ),
                    instructions: const <String>[
                      'When Firebase shows “Add Firebase to your Apple app”, click Download GoogleService-Info.plist.',
                      'Leave the downloaded file as-is. Do not rename it.',
                    ],
                    actions: <Widget>[
                      OutlinedButton.icon(
                        onPressed: () => _openUrlInBrowser(
                          'https://firebase.google.com/docs/ios/setup',
                        ),
                        icon: const Icon(Icons.menu_book_outlined),
                        label: const Text('Open Firebase Apple guide'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _FirebaseSetupStep(
                    step: '4',
                    title: 'Turn on Google sign-in',
                    color: const Color(0xFFF7F1FF),
                    borderColor: const Color(0xFFD8B4FE),
                    screen: const _FirebaseMiniScreen(
                      title: 'Authentication',
                      highlightedLabels: <String>[
                        'Sign-in method',
                        'Google',
                        'Enable',
                      ],
                      labels: <String>[
                        'Users',
                        'Sign-in method',
                        'Google',
                        'Enable',
                      ],
                    ),
                    instructions: const <String>[
                      'Go to Build > Authentication > Sign-in method.',
                      'Click Google, switch Enable on, then Save.',
                    ],
                    actions: <Widget>[
                      FilledButton.icon(
                        onPressed: () => _openUrlInBrowser(
                          'https://console.firebase.google.com/u/0/project/_/authentication/providers',
                        ),
                        icon: const Icon(Icons.login_rounded),
                        label: const Text('Open Sign-in Providers'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _FirebaseSetupStep(
                    step: '5',
                    title: 'Import the plist into MemoSquare',
                    color: const Color(0xFFEAFBF8),
                    borderColor: const Color(0xFF99F6E4),
                    screen: const _FirebaseMiniScreen(
                      title: 'MemoSquare',
                      highlightedLabels: <String>[
                        'Import GoogleService-Info.plist',
                      ],
                      labels: <String>[
                        'Sync',
                        'Help',
                        'Import GoogleService-Info.plist',
                      ],
                    ),
                    instructions: const <String>[
                      'Come back to this app.',
                      'Click Import GoogleService-Info.plist and pick the file you downloaded.',
                      'If the app says to rebuild, paste the copied settings into ios/Flutter/FirebaseGoogle.xcconfig and macos/Flutter/FirebaseGoogle.xcconfig.',
                      'Rebuild once, then click Login or Try Google sign-in.',
                    ],
                    actions: <Widget>[
                      FilledButton.icon(
                        onPressed: () async {
                          Navigator.of(context).pop();
                          await _importGoogleServiceInfoPlist();
                        },
                        icon: const Icon(Icons.upload_file_rounded),
                        label: const Text('Import GoogleService-Info.plist'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _copyGoogleBuildSettings,
                        icon: const Icon(Icons.copy_rounded),
                        label: const Text('Copy build settings'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  SelectableText(
                    'Current client ID: ${_runtimeGoogleClientId ?? _normalizeGoogleId(_googleClientId) ?? 'Not set'}\n'
                    'Current reversed client ID: ${_runtimeGoogleReversedClientId ?? 'Not set'}',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Done check: Google sign-in is ready when the Client ID is set and the Apple app has the reversed client ID URL scheme after rebuild.',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ],
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: _copyGoogleBuildSettings,
              child: const Text('Copy Build Settings'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _saveDriveLastSyncAt() async {
    final prefs = await SharedPreferences.getInstance();
    if (_driveLastSyncedAt == null) {
      await prefs.remove(_prefsDriveLastSyncAtKey);
      return;
    }
    await prefs.setString(
      _prefsDriveLastSyncAtKey,
      _driveLastSyncedAt!.toIso8601String(),
    );
  }

  void _scheduleDriveRetry() {
    if (!_driveAutoSyncEnabled) {
      return;
    }
    _driveRetryTimer?.cancel();
    final delaySeconds = (10 * (1 << _driveFailureStreak.clamp(0, 5))).clamp(
      10,
      300,
    );
    _driveRetryTimer = Timer(Duration(seconds: delaySeconds), () {
      unawaited(_syncToGoogleDrive(silent: true));
    });
  }

  Future<void> _dismissOnboarding() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsOnboardingSeenKey, true);
    if (!mounted) {
      return;
    }
    setState(() => _showOnboarding = false);
  }

  Map<String, MemoSquare> get _memosById {
    final map = <String, MemoSquare>{};
    for (final m in _memos) {
      map[m.id] = m;
    }
    return map;
  }

  bool get _mobileMemoEditorOpen =>
      PlatformCopy.isAppleMobile && _windowStackIds.isNotEmpty;

  void _schedulePersist() {
    _hasDirtyChanges = true;
    // Rebuilding the whole home scaffold while the iPhone memo editor is open
    // was dropping TextField focus and dismissing the keyboard.
    if (mounted &&
        _persistStatus != _PersistStatus.pending &&
        !_mobileMemoEditorOpen) {
      setState(() => _persistStatus = _PersistStatus.pending);
    }
    _persistTimer?.cancel();
    final debounceMs = Platform.isMacOS ? 160 : 380;
    _persistTimer = Timer(Duration(milliseconds: debounceMs), () {
      unawaited(_flushPersist());
    });
  }

  Future<void> _flushPersist() async {
    _persistTimer?.cancel();
    if (mounted && !_mobileMemoEditorOpen) {
      setState(() => _persistStatus = _PersistStatus.saving);
    }
    try {
      final memosPersisted = await _persistToDiskOnly();
      if (!memosPersisted &&
          mounted &&
          !_persistBlockWarnedThisSession &&
          _memos.isEmpty &&
          _sessionPeakMemoCount > 0) {
        _persistBlockWarnedThisSession = true;
        _showSnack(
          'Protected your notes: an empty save was blocked so backups on this device '
          'were not wiped. If the board looks empty, open Settings → Advanced → '
          'Data guardian audit or restore from backup.',
        );
      }
      _scheduleGoogleDriveSyncAfterSave();
      _scheduleICloudSyncAfterSave();
    } on Object catch (e, st) {
      debugPrint('MemoSquare persist failed: $e\n$st');
      if (mounted) {
        _showSnack(
          'Could not write to device storage. Your notes are still open—tap “Desktop backup” '
          'or try again in a moment.',
        );
      }
    } finally {
      _hasDirtyChanges = false;
      if (mounted && !_mobileMemoEditorOpen) {
        setState(() => _persistStatus = _PersistStatus.saved);
      }
      unawaited(
        MemoSafetyNet.appendLog(
          'save: memos=${_memos.length} trash=${_trashCache.length}',
        ),
      );
    }
  }

  void _upsertMemo(MemoSquare memo) {
    final index = _memos.indexWhere((m) => m.id == memo.id);
    if (index >= 0) {
      _memos[index] = memo;
    }
    _noteMemoCountForGuard();
    _schedulePersist();
  }

  void _addMemo() {
    final memo = MemoSquare.newMemo(index: _memos.length + 1);
    EventLog.instance.log(
      'memo.create',
      details: <String, Object?>{'id': memo.id, 'total': _memos.length + 1},
    );
    setState(() {
      // Append at the end so it lands near the "+" button at the bottom-right.
      _memos.add(memo);
      _justCreatedMemoId = memo.id;
      _noteMemoCountForGuard();
    });
    _logPerformance('new-square');
    _schedulePersist();
    if (!PlatformCopy.isAppleMobile) {
      final bounds = _lastBoardBounds;
      if (bounds != null) {
        _openOrFocusWindow(memo.id, bounds);
      }
    }
    // Scroll the board to the new card on the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_boardScrollController.hasClients) {
        return;
      }
      _boardScrollController.animateTo(
        _boardScrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 360),
        curve: Curves.easeOutCubic,
      );
    });
    Future<void>.delayed(const Duration(milliseconds: 1500), () {
      if (!mounted || _justCreatedMemoId != memo.id) {
        return;
      }
      if (_mobileMemoEditorOpen) {
        return;
      }
      setState(() {
        _justCreatedMemoId = null;
      });
    });
  }

  void _closeAllWindowsForMobile() {
    if (_windowStackIds.isEmpty) {
      return;
    }
    setState(() {
      _windowStackIds.clear();
      _windowStates.clear();
    });
    _schedulePersist();
  }

  void _openMemoById(String targetId) {
    final bounds = _lastBoardBounds;
    if (bounds == null) {
      return;
    }
    _openOrFocusWindow(targetId, bounds);
  }

  void _switchMobileMemo(int delta) {
    if (_memos.isEmpty || _windowStackIds.isEmpty) {
      return;
    }
    final currentId = _windowStackIds.last;
    final currentIndex = _memos.indexWhere((m) => m.id == currentId);
    if (currentIndex < 0) {
      return;
    }
    final targetIndex = currentIndex + delta;
    if (targetIndex < 0 || targetIndex >= _memos.length) {
      _showSnack(
        delta > 0 ? 'Already on the last memo.' : 'Already on the first memo.',
      );
      return;
    }
    final targetId = _memos[targetIndex].id;
    final bounds = _lastBoardBounds;
    if (bounds == null) {
      return;
    }
    _openOrFocusWindow(targetId, bounds);
  }

  void _recordMemoOpened(String memoId) {
    _lastOpenedAtIso[memoId] = DateTime.now().toIso8601String();
    unawaited(_persistLastOpenedMap());
  }

  Future<void> _persistLastOpenedMap() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsLastOpenedMapKey,
        jsonEncode(_lastOpenedAtIso),
      );
    } catch (_) {}
  }

  Future<void> _loadLastOpenedMap() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsLastOpenedMapKey);
      if (raw == null || raw.isEmpty) {
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        _lastOpenedAtIso
          ..clear()
          ..addAll(decoded.map((k, v) => MapEntry(k.toString(), v.toString())));
      }
    } catch (_) {}
  }

  Future<void> _confirmMoveMemoToTrash(String id) async {
    final index = _memos.indexWhere((m) => m.id == id);
    if (index < 0) {
      return;
    }
    final memo = _memos[index];

    // Only show the blocking dialog when the user explicitly opted in via
    // Settings → Advanced → "Ask before moving to Trash". Default is off, so
    // trashing is instant + has a Undo snackbar.
    if (_settings.confirmTrash) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) {
          return AlertDialog(
            title: const Text('Move to Trash?'),
            content: Text(
              '“${memo.name}” will leave the board but stay recoverable in Trash for 30 days. '
              'You can restore it from Tools → Trash anytime before then. '
              '${PlatformCopy.isAppleMobile ? 'Use Backup Code for a copy you can keep in Notes, Files, chat, or a [REDACTED]' : ''}',
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Move to Trash'),
              ),
            ],
          );
        },
      );
      if (ok != true || !mounted) {
        return;
      }
    }

    EventLog.instance.log(
      'memo.trash',
      where: 'memo:$id',
      details: <String, Object?>{
        'name': memo.name,
        'silent': !_settings.confirmTrash,
      },
    );
    await MemoTrashStore.add(memo);
    final removedWindowState = _windowStates[id];
    setState(() {
      _memos.removeAt(index);
      _windowStates.remove(id);
      _windowStackIds.remove(id);
    });
    _rememberRecentTrash(
      _TrashedMemoRecord(
        memo: memo,
        windowState: removedWindowState,
        originalIndex: index,
      ),
    );
    await _reloadTrashForPayload();
    await _flushPersist();
    if (!mounted) {
      return;
    }
    HapticFeedback.selectionClick();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('“${memo.name}” moved to Trash.'),
        duration: const Duration(seconds: 4),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () => unawaited(_undoLastTrash()),
        ),
      ),
    );
  }

  /// Bounded stack of the most recent trash operations (newest last).
  /// Cap matches the user's "history should only be saved for 10 files" rule.
  final List<_TrashedMemoRecord> _recentTrash = <_TrashedMemoRecord>[];
  static const int _recentTrashCap = 10;

  void _rememberRecentTrash(_TrashedMemoRecord record) {
    _recentTrash.add(record);
    if (_recentTrash.length > _recentTrashCap) {
      _recentTrash.removeAt(0);
    }
  }

  Future<void> _undoLastTrash() async {
    if (_recentTrash.isEmpty) {
      return;
    }
    final record = _recentTrash.removeLast();
    EventLog.instance.log(
      'memo.trash.undo',
      where: 'memo:${record.memo.id}',
      details: <String, Object?>{'name': record.memo.name},
    );
    await MemoTrashStore.removeByMemoId(record.memo.id);
    final insertAt = record.originalIndex.clamp(0, _memos.length);
    setState(() {
      _memos.insert(insertAt, record.memo);
      if (record.windowState != null) {
        _windowStates[record.memo.id] = record.windowState!;
      }
    });
    await _reloadTrashForPayload();
    await _flushPersist();
    if (mounted) {
      HapticFeedback.lightImpact();
      _showSnack('Restored “${record.memo.name}”.', pinTop: true);
    }
  }

  void _openOrFocusWindow(String memoId, Size bounds) {
    EventLog.instance.log(
      'memo.openOrFocus',
      where: 'memo:$memoId',
      details: <String, Object?>{
        'topBefore': _windowStackIds.isEmpty ? 'none' : _windowStackIds.last,
        'stack': _windowStackIds.length,
      },
    );
    setState(() {
      // iPhone: only one window at a time. Clear any previously-open windows
      // so a fresh tap always lands on the chosen card.
      if (PlatformCopy.isAppleMobile) {
        _windowStackIds
          ..removeWhere((id) => id != memoId)
          ..remove(memoId)
          ..add(memoId);
        _windowStates.removeWhere((id, _) => id != memoId);
        _windowStates[memoId] =
            MemoWindowState.defaultOpen(
              cascadeIndex: 1,
              maxW: bounds.width,
              maxH: bounds.height,
            ).copyWith(
              offsetX: 0,
              offsetY: 0,
              width: bounds.width.clamp(300.0, double.infinity),
              height: bounds.height.clamp(360.0, double.infinity),
              maximized: true,
              minimized: false,
            );
      } else if (!_windowStackIds.contains(memoId)) {
        _windowStackIds.add(memoId);
        _windowStates[memoId] = MemoWindowState.defaultOpen(
          cascadeIndex: _windowStackIds.length,
          maxW: bounds.width,
          maxH: bounds.height,
        );
      } else {
        _bringToFront(memoId);
        final st = _windowStates[memoId];
        if (st != null && st.minimized) {
          _windowStates[memoId] = st.copyWith(minimized: false);
        }
      }
    });
    _recordMemoOpened(memoId);
    _schedulePersist();
  }

  void _bringToFront(String memoId) {
    EventLog.instance.log('memo.bringToFront', where: 'memo:$memoId');
    setState(() {
      _windowStackIds.remove(memoId);
      _windowStackIds.add(memoId);
    });
    _schedulePersist();
  }

  Future<void> _confirmCloseWindow(String memoId) async {
    if (PlatformCopy.isAppleMobile) {
      _closeWindowImmediate(memoId);
      return;
    }
    String name = 'Memo';
    try {
      name = _memos.firstWhere((m) => m.id == memoId).name;
    } catch (_) {}
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Close window?'),
          content: Text(
            'Close the window for “$name”? The memo square stays on the board; only the floating window closes.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Close'),
            ),
          ],
        );
      },
    );
    if (ok != true || !mounted) {
      return;
    }
    _closeWindowImmediate(memoId);
  }

  void _closeWindowImmediate(String memoId) {
    setState(() {
      _windowStackIds.remove(memoId);
      _windowStates.remove(memoId);
    });
    _schedulePersist();
  }

  void _onWindowStateChanged(String id, MemoWindowState state) {
    setState(() {
      _windowStates[id] = state;
    });
    _schedulePersist();
  }

  MemoBackupPack _createBackupPack({DateTime? exportStamp}) {
    final stamp = (exportStamp ?? DateTime.now()).toUtc().toIso8601String();
    final windowMap = <String, dynamic>{};
    _windowStates.forEach((id, state) {
      windowMap[id] = state.toJson();
    });
    return MemoBackupPack(
      schema: MemoBackupPack.currentSchema,
      updatedAt: stamp,
      appVersion: _packageVersion,
      appBuild: _packageBuildNumber,
      memos: List<MemoSquare>.from(_memos),
      trash: List<MemoTrashEntry>.from(_trashCache),
      settings: _settings,
      windowStates: windowMap.map(
        (key, value) => MapEntry(
          key,
          MemoWindowState.fromJson(Map<String, dynamic>.from(value as Map)),
        ),
      ),
      windowOrder: List<String>.from(_windowStackIds),
    );
  }

  String _createBackupPayload({DateTime? exportStamp}) {
    return const JsonEncoder.withIndent(
      '  ',
    ).convert(_createBackupPack(exportStamp: exportStamp).toJson());
  }

  String _createBackupCode({DateTime? exportStamp}) {
    return MemoBackupCode.encode(_createBackupPack(exportStamp: exportStamp));
  }

  bool _isEditorFocused() {
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null || !focus.hasFocus) {
      return false;
    }
    final ctx = focus.context;
    if (ctx == null) {
      return false;
    }
    return ctx.widget is EditableText;
  }

  void _showSnack(
    String message, {
    bool critical = false,
    bool pinTop = false,
    Duration duration = const Duration(seconds: 2),
    SnackBarAction? action,
  }) {
    if (!mounted) {
      return;
    }
    if (!critical && _isEditorFocused()) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: duration,
        behavior: SnackBarBehavior.floating,
        dismissDirection: DismissDirection.down,
        showCloseIcon: true,
        action: action,
        margin: pinTop
            ? EdgeInsets.only(
                top: MediaQuery.paddingOf(context).top + 8,
                left: 12,
                right: 12,
              )
            : EdgeInsets.only(
                bottom: bottomInset > 0 ? bottomInset + 8 : 16,
                left: 12,
                right: 12,
              ),
      ),
    );
  }

  Future<MemoBackupPack?> _tryParseBackupRaw(String raw) async {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    try {
      return MemoBackupCode.decode(trimmed);
    } catch (_) {}
    try {
      return MemoBackupPack.fromJson(
        jsonDecode(trimmed) as Map<String, dynamic>,
      );
    } catch (_) {}
    return null;
  }

  Future<void> _promptBackupImportMode(
    MemoBackupPack pack, {
    NavigatorState? closeNavigator,
    String sourceLabel = 'backup',
  }) async {
    if (!mounted) {
      return;
    }
    if (pack.memos.isEmpty) {
      _showSnack('Backup has no memos.');
      return;
    }
    final mode = await showDialog<String>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Import backup'),
          content: Text(
            'Found ${pack.memos.length} note${pack.memos.length == 1 ? '' : 's'} '
            'and ${pack.trash.length} in Trash from $sourceLabel.\n\n'
            'Replace overwrites this device. Merge keeps both sides (duplicates by id).',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(null),
              child: const Text('Cancel'),
            ),
            OutlinedButton(
              onPressed: () => Navigator.of(dialogCtx).pop('replaceAll'),
              child: const Text('Replace all'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop('merge'),
              child: const Text('Merge'),
            ),
          ],
        );
      },
    );
    if (mode == null || !mounted) {
      return;
    }
    unawaited(
      MemoSafetyNet.appendLog(
        'restore:$mode attempt memos=${pack.memos.length} source=$sourceLabel',
      ),
    );
    try {
      if (mode == 'replaceAll') {
        await _replaceAllFromBackupPack(pack);
        _showSnack('Backup restored (replaced all).');
      } else {
        await _mergeFromBackupPack(pack);
        _showSnack('Backup merged.');
      }
      unawaited(
        MemoSafetyNet.appendLog(
          'restore:$mode success memos=${pack.memos.length}',
        ),
      );
      if (closeNavigator != null) {
        await _safeCloseNavigator(closeNavigator);
      }
    } catch (e, st) {
      unawaited(MemoSafetyNet.appendLog('restore:$mode failed $e\n$st'));
      _showSnack('Import failed. Check the backup and try again.');
    }
  }

  Future<void> _pasteAndImportBackupFromClipboard({
    NavigatorState? closeNavigator,
  }) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text?.trim() ?? '';
    if (raw.isEmpty) {
      _showSnack('Clipboard is empty — copy a backup code first.');
      return;
    }
    final pack = await _tryParseBackupRaw(raw);
    if (pack == null) {
      _showSnack('Clipboard does not contain a valid backup code.');
      return;
    }
    await _promptBackupImportMode(
      pack,
      closeNavigator: closeNavigator,
      sourceLabel: 'clipboard',
    );
  }

  Future<void> _importFromRaw(String source, String raw) async {
    try {
      final pack = await _tryParseBackupRaw(raw);
      if (pack == null) {
        _showSnack('Import failed: invalid backup file.');
        return;
      }
      await _promptBackupImportMode(pack, sourceLabel: source.split('/').last);
    } catch (e, st) {
      unawaited(
        MemoSafetyNet.appendLog(
          'restore:file failed source=$source error=$e\n$st',
        ),
      );
      _showSnack('Import failed: invalid backup file.');
    }
  }

  Future<void> _replaceAllFromBackupPack(MemoBackupPack pack) async {
    final ids = pack.memos.map((m) => m.id).toSet();
    final states = Map<String, MemoWindowState>.from(pack.windowStates)
      ..removeWhere((id, _) => !ids.contains(id));
    final order = pack.windowOrder.where(ids.contains).toList();
    for (final id in states.keys) {
      if (!order.contains(id)) {
        order.add(id);
      }
    }
    setState(() {
      _memos
        ..clear()
        ..addAll(pack.memos);
      _settings = pack.settings;
      _windowStates
        ..clear()
        ..addAll(states);
      _windowStackIds
        ..clear()
        ..addAll(order);
    });
    await MemoTrashStore.save(pack.trash);
    await MemoTrashStore.purgeExpired();
    await _reloadTrashForPayload();
    _sessionPeakMemoCount = pack.memos.length;
    await _flushPersist();
  }

  Future<void> _mergeFromBackupPack(MemoBackupPack pack) async {
    final localTrash = await MemoTrashStore.load();
    final merged = MemoCloudMerge.merge(
      localMemos: List<MemoSquare>.from(_memos),
      remoteMemos: pack.memos,
      localTrash: localTrash,
      remoteTrash: pack.trash,
      localSettings: _settings,
      remoteSettings: pack.settings,
      localWindows: Map<String, MemoWindowState>.from(_windowStates),
      remoteWindows: pack.windowStates,
      localOrder: List<String>.from(_windowStackIds),
      remoteOrder: pack.windowOrder,
      remoteExportedAt: DateTime.tryParse(pack.updatedAt)?.toUtc(),
      localLastUploadedAt: DateTime.tryParse(
        _lastPayloadExportedAtIso ?? '',
      )?.toUtc(),
    );
    setState(() {
      _memos
        ..clear()
        ..addAll(merged.memos);
      _settings = merged.settings;
      _windowStates
        ..clear()
        ..addAll(merged.windowStates);
      _windowStackIds
        ..clear()
        ..addAll(merged.windowOrder);
    });
    await MemoTrashStore.save(merged.trash);
    await MemoTrashStore.purgeExpired();
    await _reloadTrashForPayload();
    await _flushPersist();
  }

  Future<void> _importDroppedFile(XFile file) async {
    try {
      final raw = await file.readAsString();
      final source = file.path.isEmpty ? 'dropped file' : file.path;
      await _importFromRaw(source, raw);
    } catch (_) {
      _showSnack('Dropped file could not be read.');
    }
  }

  Future<void> _openSettings() async {
    final changed = await showModalBottomSheet<MemoUiSettings>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => MemoSettingsSheet(
        initial: _settings,
        appLocale: widget.appLocale,
        onAppLocaleChanged: widget.onAppLocaleChanged,
        syncLineApple: _settingsSyncLineApple(),
        syncLineGoogle: _settingsSyncLineGoogle(),
        onOpenSyncHub: () {
          unawaited(_openShareSheet());
        },
      ),
    );
    if (changed == null) {
      return;
    }
    setState(() => _settings = changed);
    _schedulePersist();
  }

  Future<void> _openSaveLocation() async {
    final path = _lastSavedSnapshotPath;
    if (path == null || path.isEmpty) {
      _showSnack('No saved location available yet.');
      return;
    }
    final file = File(path);
    if (!file.existsSync()) {
      _showSnack('Saved file not found.');
      return;
    }
    if (Platform.isMacOS || Platform.isLinux) {
      try {
        await Process.run('open', <String>['-R', path]);
      } catch (_) {
        await Clipboard.setData(ClipboardData(text: path));
        _showSnack('Path copied to clipboard.');
      }
      return;
    }
    await Clipboard.setData(ClipboardData(text: path));
    _showSnack(PlatformCopy.autosavePathCopiedHint);
  }

  Future<void> _showTimedBackupsPicker() async {
    final snaps = await MemoSafetyNet.listTimedSnapshots(limit: 5);
    if (!mounted) {
      return;
    }
    if (snaps.isEmpty) {
      _showSnack(
        'No timed snapshots yet—they appear after the app saves a few times.',
      );
      return;
    }
    TimedSnapshotSummary? chosen;
    await showDialog<void>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Timed backups (newest 5)'),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    PlatformCopy.isAppleMobile
                        ? 'Picking a snapshot replaces everything on this device with that checkpoint. '
                              'Copy a Backup Code first if you want to keep today’s state.'
                        : 'Picking a snapshot replaces the current board, windows, and style with that checkpoint. '
                              'Copy a Backup Code first if you want to keep today’s work.',
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(height: 1.35),
                  ),
                  const SizedBox(height: 12),
                  for (final s in snaps)
                    ListTile(
                      dense: true,
                      title: Text(s.displayName),
                      subtitle: Text(_formatSnapshotAge(s.modified)),
                      onTap: () {
                        chosen = s;
                        Navigator.of(context).pop();
                      },
                    ),
                ],
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
          ],
        );
      },
    );
    final pick = chosen;
    if (pick == null || !mounted) {
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Replace everything with this backup?'),
          content: Text(
            'Restore from ${pick.displayName} (${_formatSnapshotAge(pick.modified)})? '
            'Your current memos will be overwritten after you confirm.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Restore'),
            ),
          ],
        );
      },
    );
    if (ok != true || !mounted) {
      return;
    }
    try {
      final raw = await MemoSafetyNet.readSnapshotPayload(pick.absolutePath);
      await _importFromRaw(pick.displayName, raw);
    } catch (_) {
      _showSnack('Could not read that snapshot.');
    }
  }

  String _formatSnapshotAge(DateTime modified) {
    final diff = DateTime.now().difference(modified);
    if (diff.inMinutes < 2) {
      return 'Saved just now';
    }
    if (diff.inHours < 48) {
      return 'Saved ${diff.inHours}h ago';
    }
    return 'Saved ${diff.inDays}d ago';
  }

  Future<void> _openTrashBinSheet() async {
    await _purgeExpiredTrashNow(showSnack: true);
    final bucket = <List<MemoTrashEntry>>[await MemoTrashStore.load()];
    if (!mounted) {
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setModal) {
            Future<void> reload() async {
              bucket[0] = await MemoTrashStore.load();
              setModal(() {});
            }

            Future<void> restoreEntry(MemoTrashEntry e) async {
              await MemoTrashStore.removeByMemoId(e.memo.id);
              final idx = _memos.indexWhere((m) => m.id == e.memo.id);
              setState(() {
                if (idx >= 0) {
                  _memos[idx] = e.memo;
                } else {
                  _memos.insert(0, e.memo);
                }
              });
              await _flushPersist();
              await reload();
              if (mounted) {
                _showSnack('Restored “${e.memo.name}” to the board.');
              }
            }

            Future<void> eraseForever(MemoTrashEntry e) async {
              final ok = await showDialog<bool>(
                context: sheetContext,
                builder: (context) {
                  return AlertDialog(
                    title: const Text('Erase forever?'),
                    content: Text(
                      'Permanently remove “${e.memo.name}” from Trash? '
                      'This cannot be undone (Apple Notes–style emptying).',
                    ),
                    actions: <Widget>[
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(false),
                        child: const Text('Cancel'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.of(context).pop(true),
                        child: const Text('Erase'),
                      ),
                    ],
                  );
                },
              );
              if (ok != true) {
                return;
              }
              await MemoTrashStore.removeByMemoId(e.memo.id);
              await reload();
            }

            Future<void> purgeOld() async {
              final all = bucket[0];
              final old = MemoTrashStore.expiredEntries(all);
              if (old.isEmpty) {
                return;
              }
              final ok = await showDialog<bool>(
                context: sheetContext,
                builder: (context) {
                  return AlertDialog(
                    title: const Text('Remove old trashed memos?'),
                    content: Text(
                      '${old.length} memo(s) have been in Trash for 30 days or more. '
                      'Remove them permanently from Trash?',
                    ),
                    actions: <Widget>[
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(false),
                        child: const Text('Cancel'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.of(context).pop(true),
                        child: const Text('Remove permanently'),
                      ),
                    ],
                  );
                },
              );
              if (ok != true) {
                return;
              }
              final oldIds = old.map((e) => e.memo.id).toSet();
              final next = all
                  .where((e) => !oldIds.contains(e.memo.id))
                  .toList();
              await MemoTrashStore.save(next);
              await reload();
              if (mounted) {
                _showSnack('Removed ${old.length} memo(s) from Trash.');
              }
            }

            final entries = bucket[0];
            final oldEntries = MemoTrashStore.expiredEntries(entries);
            final scheme = Theme.of(context).colorScheme;

            return DraggableScrollableSheet(
              initialChildSize: 0.55,
              minChildSize: 0.32,
              maxChildSize: 0.92,
              expand: false,
              builder: (_, scrollController) {
                return Material(
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(18),
                  ),
                  color: scheme.surface,
                  child: Column(
                    children: <Widget>[
                      const SizedBox(height: 10),
                      Container(
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(
                          color: Colors.black26,
                          borderRadius: BorderRadius.circular(99),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
                        child: Row(
                          children: <Widget>[
                            Text(
                              'Trash',
                              style: Theme.of(context).textTheme.titleLarge,
                            ),
                            const Spacer(),
                            if (oldEntries.isNotEmpty)
                              TextButton(
                                onPressed: purgeOld,
                                child: const Text('Clear 30d+'),
                              ),
                            IconButton(
                              onPressed: () => Navigator.of(sheetContext).pop(),
                              icon: const Icon(Icons.close),
                            ),
                          ],
                        ),
                      ),
                      if (entries.isEmpty)
                        const Expanded(
                          child: Center(
                            child: Padding(
                              padding: EdgeInsets.all(24),
                              child: Text(
                                'Trash is empty. Removing a memo from the board moves it here.',
                              ),
                            ),
                          ),
                        )
                      else
                        Expanded(
                          child: ListView.builder(
                            controller: scrollController,
                            itemCount: entries.length,
                            itemBuilder: (context, i) {
                              final e = entries[i];
                              final inTrashDays = DateTime.now()
                                  .difference(e.deletedAt)
                                  .inDays;
                              final remainingDays = e.remainingDays();
                              final canErase = e.isExpired();
                              return ListTile(
                                leading: const Icon(
                                  Icons.restore_from_trash_outlined,
                                ),
                                title: Text(e.memo.name),
                                subtitle: Text(
                                  'Recoverable for $remainingDays more day(s) · in Trash $inTrashDays d · expires automatically after 30 days',
                                ),
                                trailing: Wrap(
                                  spacing: 4,
                                  children: <Widget>[
                                    TextButton(
                                      onPressed: () => restoreEntry(e),
                                      child: const Text('Restore'),
                                    ),
                                    if (canErase)
                                      TextButton(
                                        onPressed: () => eraseForever(e),
                                        child: Text(
                                          'Erase',
                                          style: TextStyle(color: scheme.error),
                                        ),
                                      ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
    if (mounted) {
      await _reloadTrashForPayload();
    }
  }

  Future<void> _connectGoogleDrive() async {
    if (_driveService == null) {
      return;
    }
    final isConfigured = await _driveService!.isSignInConfigured();
    if (!isConfigured) {
      _showSnack('Google sync needs one-time setup. Open the setup guide.');
      await _showGoogleSetupGuide();
      return;
    }
    setState(() => _isDriveSyncBusy = true);
    try {
      final account = await _driveService!.signInInteractive();
      if (account == null) {
        _showSnack('Google Drive sign-in canceled.');
        return;
      }
      setState(() {
        _driveEmail = account.email;
        _driveAutoSyncEnabled = true;
        _driveAutoSyncMinutes = 1;
      });
      _restartDriveAutoSyncTimer();
      unawaited(_saveDriveAutoSyncPrefs());
      unawaited(_syncToGoogleDrive(silent: true));
      _showSnack(
        'Connected — notes upload to Google automatically after you pause typing.',
      );
    } catch (_) {
      _showSnack('Google Drive sign-in failed.');
    } finally {
      if (mounted) {
        setState(() => _isDriveSyncBusy = false);
      }
    }
  }

  Future<void> _runGoogleMissionSync() async {
    if (_driveService == null || _isDriveSyncBusy) {
      return;
    }
    final configured = await _driveService!.isSignInConfigured();
    if (!configured) {
      _showSnack(
        'First, finish setup guide and rebuild app after plist setup.',
      );
      await _showGoogleSetupGuide();
      return;
    }

    setState(() => _isDriveSyncBusy = true);
    try {
      var account =
          _driveService!.currentUser ?? await _driveService!.signInSilently();
      account ??= await _driveService!.signInInteractive();
      if (account == null) {
        _showSnack('Google sign-in canceled.');
        return;
      }
      setState(() {
        _driveEmail = account!.email;
        _driveAutoSyncEnabled = true;
        _driveAutoSyncMinutes = 1;
      });
      _restartDriveAutoSyncTimer();
      await _saveDriveAutoSyncPrefs();
      await _purgeExpiredTrashNow();
      final stamp = DateTime.now().toUtc();
      final payload = _createBackupPayload(exportStamp: stamp);
      await _driveService!.uploadLatestBackup(payload: payload);
      _driveFailureStreak = 0;
      _driveLastSyncedAt = DateTime.now();
      await _saveDriveLastSyncAt();
      await _recordSuccessfulDriveUpload(stamp.toIso8601String());
      _showSnack(
        'Done — Google is connected; auto back-up runs in the background.',
      );
    } catch (_) {
      _driveFailureStreak += 1;
      _scheduleDriveRetry();
      _showSnack('Google mission failed. Check network and try again.');
    } finally {
      if (mounted) {
        setState(() => _isDriveSyncBusy = false);
      }
    }
  }

  Future<void> _disconnectGoogleDrive() async {
    if (_driveService == null) {
      return;
    }
    setState(() => _isDriveSyncBusy = true);
    try {
      await _driveService!.signOut();
      _driveAfterSaveTimer?.cancel();
      _driveAfterSaveTimer = null;
      _driveSyncWanted = false;
      setState(() {
        _driveEmail = null;
        _driveAutoSyncEnabled = false;
      });
      _restartDriveAutoSyncTimer();
      await _saveDriveAutoSyncPrefs();
      _showSnack('Google Drive disconnected.');
    } catch (_) {
      _showSnack('Failed to disconnect Google Drive.');
    } finally {
      if (mounted) {
        setState(() => _isDriveSyncBusy = false);
      }
    }
  }

  Future<void> _syncToGoogleDrive({bool silent = false}) async {
    if (_driveService == null) {
      return;
    }
    if (_isDriveSyncBusy) {
      if (silent) {
        _driveSyncWanted = true;
      }
      return;
    }
    setState(() => _isDriveSyncBusy = true);
    var didUpload = false;
    try {
      final account =
          _driveService!.currentUser ?? await _driveService!.signInSilently();
      if (account == null) {
        if (!silent) {
          _showSnack('Connect Google Drive first.');
        }
        return;
      }
      setState(() => _driveEmail = account.email);
      await _purgeExpiredTrashNow();
      final stamp = DateTime.now().toUtc();
      final payload = _createBackupPayload(exportStamp: stamp);
      await _driveService!.uploadLatestBackup(payload: payload);
      didUpload = true;
      _driveFailureStreak = 0;
      _driveLastSyncedAt = DateTime.now();
      await _saveDriveLastSyncAt();
      await _recordSuccessfulDriveUpload(stamp.toIso8601String());
      if (!silent) {
        _showSnack('Synced to Google Drive.');
      }
    } catch (_) {
      _driveFailureStreak += 1;
      _scheduleDriveRetry();
      if (!silent) {
        _showSnack('Google Drive sync failed.');
      }
    } finally {
      if (mounted) {
        setState(() => _isDriveSyncBusy = false);
      }
      if (didUpload && _driveSyncWanted) {
        _driveSyncWanted = false;
        unawaited(_syncToGoogleDrive(silent: true));
      }
    }
  }

  Future<void> _restoreFromGoogleDrive() async {
    if (_driveService == null) {
      return;
    }
    setState(() => _isDriveSyncBusy = true);
    try {
      final account =
          _driveService!.currentUser ?? await _driveService!.signInSilently();
      if (account == null) {
        _showSnack('Connect Google Drive first.');
        return;
      }
      setState(() => _driveEmail = account.email);
      final raw = await _driveService!.downloadLatestBackup();
      await _importFromRaw('Google Drive', raw);
    } catch (_) {
      _showSnack('Google Drive restore failed.');
    } finally {
      if (mounted) {
        setState(() => _isDriveSyncBusy = false);
      }
    }
  }

  Widget _buildSyncIntroCard(bool mobile) {
    final theme = Theme.of(context);
    return Container(
      margin: EdgeInsets.only(bottom: mobile ? 10 : 14),
      padding: EdgeInsets.all(mobile ? 12 : 16),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[Color(0xFFEFF6FF), Color(0xFFE0F2FE)],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFBFDBFE)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: 38,
                height: 38,
                decoration: const BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.ios_share_rounded,
                  color: Color(0xFF1A4A9E),
                  size: 20,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      'This is your sync',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'No login. No Firebase. No iCloud setup needed.\n'
                      'Tap the ↑ icon at the top → "Send my notes" on one device,\n'
                      '"Receive notes" on the other. That\'s it.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        height: 1.45,
                        color: const Color(0xFF334155),
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close_rounded, size: 20),
                onPressed: _dismissOnboarding,
                tooltip: 'Got it',
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton.icon(
                  onPressed: () {
                    _dismissOnboarding();
                    unawaited(_openShareSheet());
                  },
                  icon: const Icon(Icons.ios_share_rounded),
                  label: const Text('Try the share now'),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: _dismissOnboarding,
                child: const Text('Got it'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _openShareSheet() async {
    await _purgeExpiredTrashNow();
    await _reloadTrashForPayload();
    if (!mounted) {
      return;
    }
    final theme = Theme.of(context);
    final sky = const Color(0xFFEFF6FF);
    final skyBorder = const Color(0xFFBFDBFE);
    final cloudOK = _icloudAutoSyncEnabled && _icloudContainerAvailable;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setModal) {
            return SafeArea(
              top: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  20,
                  10,
                  20,
                  20 + MediaQuery.of(ctx).viewPadding.bottom,
                ),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Container(
                        width: 44,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 14),
                        decoration: BoxDecoration(
                          color: Colors.grey.shade300,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      Row(
                        children: <Widget>[
                          const Icon(
                            Icons.ios_share_rounded,
                            color: Color(0xFF1A4A9E),
                            size: 28,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Text(
                                  'Share with my other device',
                                  style: theme.textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  'This is how this app syncs. No Firebase, no Google, no login.',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: const Color(0xFF1A4A9E),
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close_rounded),
                            onPressed: () => Navigator.of(sheetCtx).maybePop(),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        cloudOK
                            ? 'Bonus: same Apple ID + iCloud Drive ON means your notes also '
                                  'mirror automatically in the background. Use the buttons below '
                                  'to send to a friend or to a non-Apple device.'
                            : 'On one device tap "Send" → the share text lands in your clipboard. '
                                  'Open this app on the other device and tap "Receive". Done.',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          height: 1.45,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: () {
                          Navigator.of(sheetCtx).pop();
                          unawaited(_openDataBackupScreen());
                        },
                        icon: const Icon(Icons.vpn_key_outlined),
                        label: const Text('Backup code & iCloud folder'),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Highest priority: copy a backup code or pick an iCloud Drive '
                        'folder that survives reinstall (Mac ↔ iPhone).',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 14),
                      _ShareBigButton(
                        background: const Color(0xFFE0F2FE),
                        border: const Color(0xFF7DD3FC),
                        icon: Icons.upload_rounded,
                        iconColor: const Color(0xFF0EA5E9),
                        title: 'Send my notes',
                        subtitle:
                            'Copies a single share text to your clipboard. '
                            'Open this app on the other device and tap Receive.',
                        onTap: () async {
                          final code = _createBackupCode();
                          await Clipboard.setData(ClipboardData(text: code));
                          if (!ctx.mounted) {
                            return;
                          }
                          _showSnack(
                            'Copied. Open the app on your other device and tap Receive.',
                          );
                          Navigator.of(sheetCtx).maybePop();
                        },
                      ),
                      const SizedBox(height: 12),
                      _ShareBigButton(
                        background: sky,
                        border: skyBorder,
                        icon: Icons.download_rounded,
                        iconColor: const Color(0xFF2563EB),
                        title: 'Receive notes from my other device',
                        subtitle:
                            'Pastes the share text from your clipboard and '
                            'merges it in (or replaces this device).',
                        onTap: () async {
                          Navigator.of(sheetCtx).maybePop();
                          await _runShareReceive();
                        },
                      ),
                      const SizedBox(height: 16),
                      if (cloudOK)
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF0FDF4),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: const Color(0xFFBBF7D0)),
                          ),
                          child: Row(
                            children: <Widget>[
                              const Icon(
                                Icons.check_circle_rounded,
                                color: Color(0xFF16A34A),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'This device already mirrors automatically with other devices on the same Apple ID.',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    height: 1.4,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _runShareReceive() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text?.trim() ?? '';
    if (raw.isEmpty) {
      _showSnack(
        'Your clipboard is empty. Tap "Send my notes" on the other device first.',
      );
      return;
    }
    try {
      final pack = await _tryParseBackupRaw(raw);
      if (pack == null || pack.memos.isEmpty) {
        _showSnack('That share text has no notes inside.');
        return;
      }
      await _promptBackupImportMode(pack, sourceLabel: 'share clipboard');
    } catch (_) {
      _showSnack(
        'That clipboard text was not a valid share. Try "Send my notes" again.',
      );
    }
  }

  void _handleTopAction(_TopAction action) {
    switch (action) {
      case _TopAction.quickNote:
        unawaited(
          Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const QuickNoteScreen()),
          ),
        );
        return;
      case _TopAction.driveMissionSync:
        _runGoogleMissionSync();
        return;
      case _TopAction.forAiRequest:
        unawaited(
          Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const ForAiRequestScreen()),
          ),
        );
        return;
      case _TopAction.driveSetupGuide:
        _showGoogleSetupGuide();
        return;
      case _TopAction.driveLogin:
        _connectGoogleDrive();
        return;
      case _TopAction.driveLogout:
        _disconnectGoogleDrive();
        return;
      case _TopAction.driveSync:
        _syncToGoogleDrive();
        return;
      case _TopAction.driveRestore:
        _restoreFromGoogleDrive();
        return;
      case _TopAction.backupDesktop:
        _openBackupCodeSheet();
        return;
      case _TopAction.exportFile:
        _openBackupCodeSheet();
        return;
      case _TopAction.importFile:
        _openBackupCodeSheet();
        return;
      case _TopAction.timedBackups:
        unawaited(_showTimedBackupsPicker());
        return;
      case _TopAction.trashBin:
        unawaited(_openTrashBinSheet());
        return;
      case _TopAction.style:
        _openSettings();
        return;
      case _TopAction.performanceLog:
        unawaited(_showPerformanceLog());
        return;
      case _TopAction.aboutThisVersion:
        unawaited(_showAboutThisVersion());
        return;
      case _TopAction.recentHistory:
        unawaited(_showRecentHistorySheet());
        return;
      case _TopAction.syncBackup:
        unawaited(_openShareSheet());
        return;
      case _TopAction.developerTools:
        unawaited(_showDeveloperToolsSheet());
        return;
      case _TopAction.deleteAllMemos:
        unawaited(_confirmDeleteAllMemos());
        return;
    }
  }

  Future<void> _confirmDeleteAllMemos() async {
    if (_memos.isEmpty) {
      _showSnack('No memos on the board.');
      return;
    }
    final count = _memos.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Delete all memos?'),
          content: Text(
            'Move all $count memo${count == 1 ? '' : 's'} to Trash? '
            'You can undo from the snackbar or restore from Trash within 30 days.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text('Move all to Trash'),
            ),
          ],
        );
      },
    );
    if (ok != true || !mounted) {
      return;
    }
    final snapshot = List<MemoSquare>.from(_memos);
    for (final memo in snapshot) {
      await MemoTrashStore.add(memo);
    }
    _allowEmptyPersistOnce = true;
    _sessionPeakMemoCount = 0;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefsLifetimePeakMemoCountKey, 0);
    setState(() {
      _windowStates.clear();
      _windowStackIds.clear();
      _memos.clear();
    });
    await _reloadTrashForPayload();
    await _flushPersist();
    if (!mounted) {
      return;
    }
    HapticFeedback.mediumImpact();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Moved $count memo${count == 1 ? '' : 's'} to Trash.'),
        duration: const Duration(seconds: 5),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () => unawaited(_undoDeleteAll(snapshot)),
        ),
      ),
    );
  }

  Future<void> _undoDeleteAll(List<MemoSquare> restored) async {
    if (restored.isEmpty) {
      return;
    }
    for (final memo in restored) {
      await MemoTrashStore.removeByMemoId(memo.id);
    }
    setState(() {
      _memos.addAll(restored);
      _noteMemoCountForGuard();
    });
    await _reloadTrashForPayload();
    await _flushPersist();
    if (mounted) {
      _showSnack('Restored ${restored.length} memo(s) from Trash.');
    }
  }

  Future<void> _openDataBackupScreen() async {
    await _purgeExpiredTrashNow();
    await _reloadTrashForPayload();
    if (!mounted) {
      return;
    }
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (ctx) => MemoDataBackupScreen(
          exportCode: _createBackupCode(),
          onRefreshExportCode: () async {
            await _purgeExpiredTrashNow();
            await _reloadTrashForPayload();
            return _createBackupCode();
          },
          onRestoreReplaceAll: (raw) async {
            final pack = await _tryParseBackupRaw(raw);
            if (pack == null) {
              throw const FormatException('Invalid backup code');
            }
            await _replaceAllFromBackupPack(pack);
            _showSnack('Backup restored (replaced all).');
            unawaited(
              MemoSafetyNet.appendLog(
                'restore:replaceAll success memos=${pack.memos.length}',
              ),
            );
          },
          onRestoreMerge: (raw) async {
            final pack = await _tryParseBackupRaw(raw);
            if (pack == null) {
              throw const FormatException('Invalid backup code');
            }
            await _mergeFromBackupPack(pack);
            _showSnack('Backup merged.');
            unawaited(
              MemoSafetyNet.appendLog(
                'restore:merge success memos=${pack.memos.length}',
              ),
            );
          },
        ),
      ),
    );
  }

  List<MemoSquare> _memosForBoardGrid() {
    if (_boardSortManual) {
      return List<MemoSquare>.from(_memos);
    }
    return List<MemoSquare>.from(_memos)
      ..sort((a, b) => b.updatedAtIso.compareTo(a.updatedAtIso));
  }

  void _setBoardSortManual(bool manual) {
    setState(() => _boardSortManual = manual);
    unawaited(MemoRepository.saveBoardSortManual(manual));
  }

  void _reorderMemoOnBoard(String draggedId, String targetId) {
    if (draggedId == targetId) {
      return;
    }
    final from = _memos.indexWhere((m) => m.id == draggedId);
    final to = _memos.indexWhere((m) => m.id == targetId);
    if (from < 0 || to < 0) {
      return;
    }
    if (!_boardSortManual) {
      _setBoardSortManual(true);
    }
    setState(() {
      final item = _memos.removeAt(from);
      var insertAt = to;
      if (from < to) {
        insertAt -= 1;
      }
      _memos.insert(insertAt.clamp(0, _memos.length), item);
    });
    HapticFeedback.mediumImpact();
    _schedulePersist();
  }

  String _timeAgoLabel(DateTime now, String? iso) {
    if (iso == null || iso.isEmpty) {
      return 'no record';
    }
    final dt = DateTime.tryParse(iso);
    if (dt == null) {
      return 'no record';
    }
    final diff = now.difference(dt);
    if (diff.inSeconds < 60) {
      return 'just now';
    }
    if (diff.inMinutes < 60) {
      return '${diff.inMinutes} min ago';
    }
    if (diff.inHours < 24) {
      return '${diff.inHours} h ago';
    }
    if (diff.inDays < 14) {
      return '${diff.inDays} d ago';
    }
    if (diff.inDays < 60) {
      return '${(diff.inDays / 7).floor()} w ago';
    }
    return '${(diff.inDays / 30).floor()} mo ago';
  }

  Future<void> _showRecentHistorySheet() async {
    final theme = Theme.of(context);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetContext) {
        return DefaultTabController(
          length: 2,
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: SizedBox(
                height: MediaQuery.of(sheetContext).size.height * 0.7,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Icon(
                          Icons.history_rounded,
                          color: theme.colorScheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Recent',
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Close',
                          icon: const Icon(Icons.close),
                          onPressed: () => _safeCloseSheet(sheetContext),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    TabBar(
                      labelColor: theme.colorScheme.primary,
                      tabs: const <Tab>[
                        Tab(text: 'Opened'),
                        Tab(text: 'Modified'),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: TabBarView(
                        children: <Widget>[
                          _buildRecentList(
                            isOpenedTab: true,
                            sheetContext: sheetContext,
                          ),
                          _buildRecentList(
                            isOpenedTab: false,
                            sheetContext: sheetContext,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildRecentList({
    required bool isOpenedTab,
    required BuildContext sheetContext,
  }) {
    final now = DateTime.now();
    final entries = <MemoSquare>[..._memos];
    if (entries.isEmpty) {
      return Center(
        child: Text(
          'No memos yet. Tap “New Square”.',
          style: Theme.of(sheetContext).textTheme.bodyMedium,
        ),
      );
    }
    entries.sort((a, b) {
      String stamp(MemoSquare m) =>
          isOpenedTab ? (_lastOpenedAtIso[m.id] ?? '') : m.updatedAtIso;
      return stamp(b).compareTo(stamp(a));
    });
    final shown = entries.where((m) {
      if (!isOpenedTab) {
        return m.updatedAtIso.isNotEmpty;
      }
      return _lastOpenedAtIso.containsKey(m.id);
    }).toList();
    final visible = shown.isEmpty ? entries : shown;
    return ListView.separated(
      itemCount: visible.length,
      separatorBuilder: (_, int _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final memo = visible[index];
        final iso = isOpenedTab ? _lastOpenedAtIso[memo.id] : memo.updatedAtIso;
        final activeTab = memo.activeTab;
        return ListTile(
          dense: true,
          leading: Icon(
            Icons.sticky_note_2_outlined,
            color: _settings.accentColor,
          ),
          title: Text(memo.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            '${_timeAgoLabel(now, iso)} • tab: ${activeTab.title}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          onTap: () {
            _safeCloseSheet(sheetContext);
            final bounds = _lastBoardBounds;
            if (bounds != null) {
              _openOrFocusWindow(memo.id, bounds);
            }
          },
        );
      },
    );
  }

  Future<void> _showDeveloperToolsSheet() async {
    final theme = Theme.of(context);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetContext) {
        Widget row(IconData icon, String label, VoidCallback onTap) {
          return ListTile(
            leading: Icon(icon, color: theme.colorScheme.primary),
            title: Text(label),
            // Await the sheet close so the next sheet/dialog isn't competing
            // for the navigator stack — without this, the second modal can
            // silently fail to appear on iOS.
            onTap: () async {
              await _safeCloseSheet(sheetContext);
              onTap();
            },
          );
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ListTile(
                  leading: Icon(
                    Icons.tune_rounded,
                    color: theme.colorScheme.primary,
                  ),
                  title: const Text(
                    'Advanced tools',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => _safeCloseSheet(sheetContext),
                  ),
                ),
                const Divider(height: 1),
                row(
                  Icons.vpn_key_outlined,
                  'Backup code & iCloud folder (top priority)',
                  () {
                    Navigator.of(sheetContext).pop();
                    unawaited(_openDataBackupScreen());
                  },
                ),
                row(
                  Icons.help_outline_rounded,
                  'How sync works in this app',
                  () async {
                    final prefs = await SharedPreferences.getInstance();
                    await prefs.setBool(_prefsOnboardingSeenKey, false);
                    if (!mounted) {
                      return;
                    }
                    setState(() => _showOnboarding = true);
                  },
                ),
                row(
                  Icons.vpn_key_outlined,
                  'Backup code sheet (quick)',
                  () => unawaited(_openBackupCodeSheet()),
                ),
                row(
                  Icons.cloud_sync_outlined,
                  'Legacy: Google Drive — connect & auto back-up',
                  _runGoogleMissionSync,
                ),
                row(
                  Icons.help_outline_rounded,
                  'Legacy: Google sync setup guide',
                  _showGoogleSetupGuide,
                ),
                row(
                  Icons.history_toggle_off_rounded,
                  'Restore from timed backups (last 5)',
                  () => unawaited(_showTimedBackupsPicker()),
                ),
                row(
                  Icons.bug_report_outlined,
                  'Performance log',
                  () => unawaited(_showPerformanceLog()),
                ),
                row(
                  Icons.shield_outlined,
                  'Data guardian audit (loss prevention)',
                  () => unawaited(_showDataGuardianAuditLog()),
                ),
                row(
                  Icons.touch_app_outlined,
                  'Input event log (taps / swipes / tab opens)',
                  () => unawaited(_showEventLogSheet()),
                ),
                row(
                  Icons.info_outline_rounded,
                  'About this version',
                  () => unawaited(_showAboutThisVersion()),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _showEventLogSheet() async {
    EventLog.instance.log('eventLog.open');
    HapticFeedback.selectionClick();
    final path = await EventLog.instance.filePath();
    if (!mounted) {
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return ValueListenableBuilder<int>(
          valueListenable: EventLog.instance.listenable,
          builder: (ctx, _, _) {
            final entries = EventLog.instance.snapshot();
            return SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Center(
                      child: Container(
                        width: 44,
                        height: 4,
                        margin: const EdgeInsets.symmetric(vertical: 6),
                        decoration: BoxDecoration(
                          color: Colors.grey.shade300,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    Row(
                      children: <Widget>[
                        const Expanded(
                          child: Text(
                            'Input event log',
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 18,
                            ),
                          ),
                        ),
                        TextButton.icon(
                          icon: const Icon(Icons.copy_rounded, size: 18),
                          label: Text('Copy (${entries.length})'),
                          onPressed: entries.isEmpty
                              ? null
                              : () async {
                                  final lines = entries
                                      .map((e) => e.formatted())
                                      .join('\n');
                                  await Clipboard.setData(
                                    ClipboardData(text: lines),
                                  );
                                  HapticFeedback.selectionClick();
                                  if (sheetCtx.mounted) {
                                    ScaffoldMessenger.of(sheetCtx).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          'Copied ${entries.length} events to clipboard.',
                                        ),
                                        duration: const Duration(seconds: 2),
                                      ),
                                    );
                                  }
                                },
                        ),
                        TextButton.icon(
                          icon: const Icon(Icons.delete_outline, size: 18),
                          label: const Text('Clear'),
                          onPressed: () =>
                              unawaited(EventLog.instance.clearAll()),
                        ),
                      ],
                    ),
                    if (path != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          'File: $path',
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.grey.shade600,
                          ),
                        ),
                      ),
                    Container(
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.of(ctx).size.height * 0.6,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: entries.isEmpty
                          ? const Padding(
                              padding: EdgeInsets.all(20),
                              child: Text(
                                'No events captured yet. Interact with a memo to populate this list.',
                                textAlign: TextAlign.center,
                              ),
                            )
                          : ListView.separated(
                              shrinkWrap: true,
                              padding: const EdgeInsets.all(8),
                              itemBuilder: (_, i) {
                                final e = entries[i];
                                final clockTime =
                                    '${e.at.hour.toString().padLeft(2, '0')}:'
                                    '${e.at.minute.toString().padLeft(2, '0')}:'
                                    '${e.at.second.toString().padLeft(2, '0')}.'
                                    '${e.at.millisecond.toString().padLeft(3, '0')}';
                                return Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 2,
                                  ),
                                  child: RichText(
                                    text: TextSpan(
                                      style: const TextStyle(
                                        fontFamily: 'Menlo',
                                        fontSize: 12,
                                        color: Color(0xFF0F172A),
                                      ),
                                      children: <TextSpan>[
                                        TextSpan(
                                          text: '$clockTime  ',
                                          style: TextStyle(
                                            color: Colors.grey.shade600,
                                          ),
                                        ),
                                        TextSpan(
                                          text: e.kind,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w700,
                                            color: Color(0xFF1D4ED8),
                                          ),
                                        ),
                                        if (e.where != null &&
                                            e.where!.isNotEmpty)
                                          TextSpan(
                                            text: '  ${e.where}',
                                            style: TextStyle(
                                              color: Colors.grey.shade700,
                                            ),
                                          ),
                                        if (e.details.isNotEmpty)
                                          TextSpan(
                                            text:
                                                '  ${e.details.entries.map((kv) => '${kv.key}=${kv.value}').join(' ')}',
                                            style: TextStyle(
                                              color: Colors.grey.shade600,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                              separatorBuilder: (_, _) =>
                                  const Divider(height: 8),
                              itemCount: entries.length,
                            ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _showDataGuardianAuditLog() async {
    if (!mounted) {
      return;
    }
    final path = await MemoDataGuardian.auditLogPath();
    final body = await MemoDataGuardian.readAuditTail(maxChars: 16000);
    if (!mounted) {
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    const Expanded(
                      child: Text(
                        'Data guardian audit',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 17,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ],
                ),
                Text(path, style: Theme.of(sheetCtx).textTheme.labelSmall),
                const SizedBox(height: 8),
                Flexible(
                  child: SingleChildScrollView(
                    child: SelectableText(
                      body,
                      style: const TextStyle(
                        fontFamily: 'Menlo',
                        fontSize: 11,
                        height: 1.35,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _showPerformanceLog() async {
    _logPerformance('manual-log-open');
    if (!mounted) {
      return;
    }
    // Open the sheet immediately so the user gets instant visual feedback —
    // even before the log file finishes loading from disk. The sheet itself
    // shows a spinner while the I/O completes, then swaps to the real text.
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return _PerformanceLogSheet(loadHealth: _runtimeHealthLine);
      },
    );
  }

  Future<void> _showAboutThisVersion() async {
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('About this build'),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                SelectableText(AppBuildIdentity.instance.copyableFingerprint),
                const SizedBox(height: 8),
                Text(
                  AppBuildIdentity.instance.compactUiLabel,
                  style: Theme.of(
                    context,
                  ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Persistence protocol\n'
                  '• On launch, schema migrations copy legacy v1 keys into v2 without deleting originals.\n'
                  '• Updates keep the same bundle id and storage keys so the OS treats installs as upgrades.\n',
                  style: TextStyle(height: 1.35),
                ),
                const Text(
                  'Safety net\n'
                  '• Each save writes autosave_latest.json plus rotating snapshots (newest 5 kept).\n'
                  '• Empty saves cannot overwrite a non-empty backup (data guardian).\n'
                  '• iCloud Drive holds a board JSON file like an external copy (same Apple ID).\n'
                  '• If memos vanish after reinstall, use Restore from timed backups or Data guardian audit in ⋮ Advanced.\n',
                  style: TextStyle(height: 1.35),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('OK'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _safeCloseSheet(BuildContext sheetContext) async {
    final navigator = Navigator.of(sheetContext);
    await _safeCloseNavigator(navigator);
  }

  Future<void> _safeCloseNavigator(NavigatorState navigator) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await Future<void>.delayed(const Duration(milliseconds: 16));
    if (navigator.mounted && navigator.canPop()) {
      navigator.pop();
    }
  }

  Future<void> _openBackupCodeSheet() async {
    final theme = Theme.of(context);
    await _purgeExpiredTrashNow();
    await _reloadTrashForPayload();
    if (!mounted) {
      return;
    }
    var exportCode = _createBackupCode();
    final restoreCtrl = TextEditingController();

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetContext) {
        final sheetNavigator = Navigator.of(sheetContext);
        final bottom = MediaQuery.viewInsetsOf(sheetContext).bottom;

        return StatefulBuilder(
          builder: (sheetContext, setModal) {
            return GestureDetector(
              onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
              behavior: HitTestBehavior.opaque,
              child: SafeArea(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(20, 12, 20, 20 + bottom),
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Icon(
                              Icons.vpn_key_outlined,
                              color: theme.colorScheme.primary,
                              size: 28,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Backup code',
                                style: theme.textTheme.titleLarge?.copyWith(
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: () => _safeCloseSheet(sheetContext),
                              child: const Text('Close'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Copy this code to Notes, Files, or a [REDACTED] '
                          'Use Data backup (folder) for reinstall survival on iCloud.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            height: 1.35,
                          ),
                        ),
                        const SizedBox(height: 12),
                        CollapsibleBackupCode(code: exportCode),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          onPressed: () async {
                            await _purgeExpiredTrashNow();
                            await _reloadTrashForPayload();
                            setModal(() => exportCode = _createBackupCode());
                            _showSnack('Backup code refreshed.');
                          },
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('Refresh code'),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          onPressed: () {
                            Navigator.of(sheetContext).pop();
                            unawaited(_openDataBackupScreen());
                          },
                          icon: const Icon(Icons.folder_copy_outlined),
                          label: const Text('iCloud / folder backup…'),
                        ),
                        const SizedBox(height: 18),
                        Text(
                          'Restore from code',
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          controller: restoreCtrl,
                          maxLines: 4,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) =>
                              FocusManager.instance.primaryFocus?.unfocus(),
                          decoration: const InputDecoration(
                            hintText: 'Paste backup code…',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () =>
                              FocusManager.instance.primaryFocus?.unfocus(),
                          icon: const Icon(
                            Icons.keyboard_hide_outlined,
                            size: 18,
                          ),
                          label: const Text('Hide keyboard'),
                        ),
                        const SizedBox(height: 8),
                        FilledButton(
                          onPressed: () async {
                            final raw = restoreCtrl.text.trim();
                            if (raw.isEmpty) {
                              _showSnack('Paste a backup code first.');
                              return;
                            }
                            final pack = await _tryParseBackupRaw(raw);
                            if (pack == null) {
                              _showSnack('Invalid backup code.');
                              return;
                            }
                            await _promptBackupImportMode(
                              pack,
                              closeNavigator: sheetNavigator,
                              sourceLabel: 'backup code',
                            );
                          },
                          child: const Text('Restore (choose mode)'),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          onPressed: () => unawaited(
                            _pasteAndImportBackupFromClipboard(
                              closeNavigator: sheetNavigator,
                            ),
                          ),
                          icon: const Icon(Icons.content_paste_go_rounded),
                          label: const Text('Paste from clipboard'),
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
    restoreCtrl.dispose();
  }

  ({Color dot, String label, String detail, IconData icon}) _syncPillState() {
    if (!AppleICloudBoardSync.supported) {
      return (
        dot: const Color(0xFF9CA3AF),
        label: 'Local only',
        detail: 'Auto-mirroring only runs on Apple devices.',
        icon: Icons.devices_other_rounded,
      );
    }
    if (!_icloudContainerAvailable) {
      return (
        dot: const Color(0xFFEA580C),
        label: 'Not mirroring',
        detail:
            'iCloud container unavailable on this build — reinstall after '
            'enabling iCloud in Xcode (Signing & Capabilities). '
            'Until then use Backup code or timed backups.',
        icon: Icons.cloud_off_outlined,
      );
    }
    if (_icloudLastSyncedAt == null) {
      return (
        dot: const Color(0xFF2563EB),
        label: 'Mirror ready',
        detail: 'iCloud folder linked. First sync runs on your next save.',
        icon: Icons.cloud_outlined,
      );
    }
    final ago = _timeAgoLabel(
      DateTime.now(),
      _icloudLastSyncedAt!.toIso8601String(),
    );
    return (
      dot: const Color(0xFF16A34A),
      label: 'Synced $ago',
      detail: 'Last upload $ago via iCloud Drive.',
      icon: Icons.cloud_done_rounded,
    );
  }

  Widget _buildSyncStatusPill({required bool mobile}) {
    final state = _syncPillState();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Tooltip(
        message: state.detail,
        child: Material(
          color: Colors.white.withValues(alpha: 0.78),
          shape: StadiumBorder(
            side: BorderSide(color: state.dot.withValues(alpha: 0.55)),
          ),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: () => unawaited(_openSyncStatusSheet()),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: mobile ? 8 : 10,
                vertical: mobile ? 4 : 6,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: state.dot,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    state.label,
                    style: TextStyle(
                      fontSize: mobile ? 11 : 12,
                      fontWeight: FontWeight.w700,
                      color: const Color(0xFF0B2541),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _shortDeviceLabel() {
    if (kIsWeb) {
      return 'Browser';
    }
    if (Platform.isMacOS) {
      try {
        final host = Platform.localHostname;
        return host.isEmpty ? 'This Mac' : host;
      } catch (_) {
        return 'This Mac';
      }
    }
    if (Platform.isIOS) {
      return 'This iPhone';
    }
    if (Platform.isAndroid) {
      return 'This Android';
    }
    if (Platform.isWindows) {
      return 'This PC';
    }
    return 'This device';
  }

  Future<String?> _localBoardFilePathHint() async {
    if (kIsWeb) {
      return null;
    }
    try {
      final dir = await getApplicationDocumentsDirectory();
      return '${dir.path}/memo_squares_board.json';
    } catch (_) {
      return null;
    }
  }

  Future<void> _openSyncStatusSheet() async {
    EventLog.instance.log('sync.openSheet');
    final theme = Theme.of(context);
    final isMac = !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
    final state = _syncPillState();
    final available = _icloudContainerAvailable;
    final containerPath = _macICloudContainerPath();
    final deviceLabel = _shortDeviceLabel();
    final localPathHint = await _localBoardFilePathHint();
    final icloudBoardPath = AppleICloudBoardSync.supported
        ? await AppleICloudBoardSync.boardFilePath()
        : null;
    if (!mounted) {
      return;
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setModal) {
            final s = _syncPillState();
            final last = _icloudLastSyncedAt;
            final lastLine = last == null
                ? 'Not synced yet.'
                : 'Last synced ${_timeAgoLabel(DateTime.now(), last.toIso8601String())}.';
            return SafeArea(
              top: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  20,
                  10,
                  20,
                  20 + MediaQuery.of(ctx).viewPadding.bottom,
                ),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Container(
                        width: 44,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 14),
                        decoration: BoxDecoration(
                          color: Colors.grey.shade300,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                      Row(
                        children: <Widget>[
                          Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: state.dot.withValues(alpha: 0.12),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(s.icon, color: s.dot),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Text(
                                  s.label,
                                  style: theme.textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                Text(
                                  s.detail,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    height: 1.35,
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            onPressed: () => Navigator.of(sheetCtx).maybePop(),
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      _syncInfoCard(
                        theme: theme,
                        title: 'You are on $deviceLabel',
                        body:
                            'iCloud auto-mirror: ${available ? "ON — files sync silently when on Wi‑Fi" : "OFF on this device"}.\n'
                            'Share via clipboard (Send/Receive): ALWAYS works, no Apple ID needed.',
                      ),
                      const SizedBox(height: 10),
                      _syncInfoCard(
                        theme: theme,
                        title: 'How auto-mirroring works',
                        body:
                            'Each device saves the board file into its own iCloud Drive '
                            'folder named "MemoSquare". You don\'t pick the folder — '
                            'iCloud reserves it. Other devices signed into the same '
                            'Apple ID with iCloud Drive ON see the same file and merge '
                            'automatically. Identity is preserved by a per-memo UUID, '
                            'so renaming a note never creates a duplicate.',
                      ),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEFF6FF),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: const Color(0xFFBFDBFE)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              'Where the file lives',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                                color: const Color(0xFF0B2541),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              isMac
                                  ? 'iCloud: Finder → sidebar → iCloud Drive → MemoSquare → Documents → memo_squares_board.json'
                                  : 'iCloud: Files → Browse → iCloud Drive → MemoSquare → Documents → memo_squares_board.json',
                              style: theme.textTheme.bodySmall?.copyWith(
                                height: 1.5,
                                color: const Color(0xFF334155),
                              ),
                            ),
                            if (icloudBoardPath != null) ...<Widget>[
                              const SizedBox(height: 6),
                              Text(
                                'On this device (iCloud container):',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: const Color(0xFF64748B),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 4),
                              _syncPathCopyRow(
                                path: icloudBoardPath,
                                copyToast: 'iCloud board path copied.',
                              ),
                            ],
                            if (localPathHint != null) ...<Widget>[
                              const SizedBox(height: 6),
                              Text(
                                'Local export path:',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: const Color(0xFF64748B),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 4),
                              _syncPathCopyRow(
                                path: localPathHint,
                                copyToast: 'Local path copied.',
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      _syncInfoCard(
                        theme: theme,
                        title: 'Status right now',
                        body:
                            '$lastLine\n'
                            'Auto-upload runs ~18s after each edit, again every minute, and '
                            'immediately when you leave the app (after save finishes).\n'
                            'Pull from other devices runs on launch and every few minutes.',
                      ),
                      const SizedBox(height: 14),
                      if (available)
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: FilledButton.icon(
                                onPressed: _isICloudUploadBusy
                                    ? null
                                    : () async {
                                        await _syncToICloudBoard();
                                        setModal(() {});
                                      },
                                icon: const Icon(Icons.cloud_upload_rounded),
                                label: const Text('Sync now'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _isICloudPullBusy
                                    ? null
                                    : () async {
                                        await _tryPullMergeFromICloud();
                                        setModal(() {});
                                      },
                                icon: const Icon(Icons.cloud_download_rounded),
                                label: const Text('Pull now'),
                              ),
                            ),
                          ],
                        )
                      else if (isMac)
                        Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFFF7ED),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: const Color(0xFFFDBA74)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  const Icon(
                                    Icons.lightbulb_rounded,
                                    color: Color(0xFFB45309),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      'iCloud auto-sync is off on Mac',
                                      style: theme.textTheme.titleSmall
                                          ?.copyWith(
                                            fontWeight: FontWeight.w800,
                                          ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              const Text(
                                'Turn it on with a guided 3-step walkthrough — '
                                'every step is one click, no Terminal typing.',
                              ),
                              const SizedBox(height: 10),
                              FilledButton.icon(
                                onPressed: () {
                                  Navigator.of(sheetCtx).maybePop();
                                  unawaited(_openMacICloudSetup());
                                },
                                icon: const Icon(Icons.auto_awesome_rounded),
                                label: const Text(
                                  'Set up iCloud sync (step by step)',
                                ),
                              ),
                            ],
                          ),
                        )
                      else
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFFF7ED),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: const Color(0xFFFDBA74)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                'To turn this on for iPhone',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              const SizedBox(height: 6),
                              const Text(
                                '1) Settings → Apple ID → iCloud → iCloud Drive: ON.\n'
                                '2) Reopen MemoSquare. The pill above will turn green.',
                              ),
                            ],
                          ),
                        ),
                      if (isMac && containerPath != null) ...<Widget>[
                        const SizedBox(height: 10),
                        OutlinedButton.icon(
                          onPressed: () async {
                            try {
                              await Process.run('open', <String>[
                                containerPath,
                              ]);
                            } catch (_) {
                              _showSnack('Could not open Finder folder.');
                            }
                          },
                          icon: const Icon(Icons.folder_open_rounded),
                          label: const Text('Open this folder in Finder'),
                        ),
                      ],
                      const SizedBox(height: 10),
                      Center(
                        child: TextButton.icon(
                          onPressed: () {
                            Navigator.of(sheetCtx).maybePop();
                            unawaited(_openShareSheet());
                          },
                          icon: const Icon(Icons.ios_share_rounded),
                          label: const Text(
                            'Prefer manual? Use copy/paste share instead',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _syncInfoCard({
    required ThemeData theme,
    required String title,
    required String body,
  }) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFEFF6FF),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFBFDBFE)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            title,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w800,
              color: const Color(0xFF0B2541),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            body,
            style: theme.textTheme.bodySmall?.copyWith(
              height: 1.5,
              color: const Color(0xFF334155),
            ),
          ),
        ],
      ),
    );
  }

  Widget _syncPathCopyRow({required String path, required String copyToast}) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFCBD5E1)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: SelectableText(
              path,
              style: const TextStyle(
                fontFamily: 'Menlo',
                fontSize: 11,
                color: Color(0xFF0F172A),
              ),
            ),
          ),
          IconButton(
            tooltip: 'Copy path',
            icon: const Icon(Icons.copy_rounded, size: 18),
            onPressed: () =>
                unawaited(_copyToClipboard(path, toast: copyToast)),
          ),
        ],
      ),
    );
  }

  /// Try to derive the repo root when this Mac binary was built from the
  /// repo's `build/macos/Build/Products/Release` directory. Returns null when
  /// the layout doesn't match (e.g. user copied the .app elsewhere).
  String? _repoRootForMac() {
    if (kIsWeb || !Platform.isMacOS) {
      return null;
    }
    try {
      final exe = Platform.resolvedExecutable;
      const tail =
          '/build/macos/Build/Products/Release/MemoSquare.app/Contents/MacOS/MemoSquare';
      if (exe.endsWith(tail)) {
        return exe.substring(0, exe.length - tail.length);
      }
    } catch (_) {}
    return null;
  }

  Future<void> _copyToClipboard(String value, {String? toast}) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) {
      _showSnack(toast ?? 'Copied.');
    }
  }

  /// Step-by-step visual wizard that walks a non-technical Mac user through
  /// turning on iCloud sync without ever having to touch Terminal. Every
  /// action is a button; every code path / file path comes with a copy
  /// button.
  Future<void> _openMacICloudSetup() async {
    EventLog.instance.log('sync.macWizard.open');
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final repoRoot = _repoRootForMac();
    final scriptRebuild = repoRoot == null
        ? null
        : '$repoRoot/scripts/run_memosquare_mac_latest.sh';

    // step state: 0 = pending, 1 = running, 2 = done, -1 = error
    final stepState = <int>[0, 0, 0];
    final stepMessage = <String>['', '', ''];

    Future<int> runOpen(List<String> args) async {
      try {
        final r = await Process.run('open', args);
        return r.exitCode;
      } catch (_) {
        return -1;
      }
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (sheetCtx) {
        return StatefulBuilder(
          builder: (ctx, setModal) {
            Widget statusIcon(int state) {
              switch (state) {
                case 1:
                  return SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.4,
                      color: accent,
                    ),
                  );
                case 2:
                  return const Icon(
                    Icons.check_circle_rounded,
                    color: Color(0xFF16A34A),
                    size: 26,
                  );
                case -1:
                  return const Icon(
                    Icons.error_outline_rounded,
                    color: Color(0xFFDC2626),
                    size: 24,
                  );
                default:
                  return const Icon(
                    Icons.radio_button_unchecked_rounded,
                    color: Color(0xFF94A3B8),
                    size: 22,
                  );
              }
            }

            Widget commandRow(String label, String value) {
              return Container(
                margin: const EdgeInsets.only(top: 6),
                padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFFCBD5E1)),
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: SelectableText(
                        value,
                        style: const TextStyle(
                          fontFamily: 'Menlo',
                          fontSize: 12,
                          color: Color(0xFF0F172A),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Copy $label',
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      onPressed: () => unawaited(
                        _copyToClipboard(
                          value,
                          toast: '$label copied to clipboard.',
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }

            Widget step({
              required int index,
              required String title,
              required String howIt,
              required Widget action,
              List<Widget> extras = const <Widget>[],
            }) {
              final state = stepState[index];
              return Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: state == 2 ? const Color(0xFFF0FDF4) : Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: state == 2
                        ? const Color(0xFF86EFAC)
                        : const Color(0xFFE2E8F0),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Container(
                          width: 32,
                          height: 32,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.12),
                            shape: BoxShape.circle,
                          ),
                          child: Text(
                            '${index + 1}',
                            style: TextStyle(
                              fontWeight: FontWeight.w900,
                              color: accent,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            title,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        AnimatedSwitcher(
                          duration: const Duration(milliseconds: 220),
                          transitionBuilder: (child, anim) =>
                              ScaleTransition(scale: anim, child: child),
                          child: KeyedSubtree(
                            key: ValueKey<int>(state),
                            child: statusIcon(state),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      howIt,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        height: 1.4,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    if (stepMessage[index].isNotEmpty) ...<Widget>[
                      const SizedBox(height: 6),
                      Text(
                        stepMessage[index],
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: state == -1
                              ? const Color(0xFFDC2626)
                              : const Color(0xFF15803D),
                        ),
                      ),
                    ],
                    ...extras,
                    const SizedBox(height: 10),
                    action,
                  ],
                ),
              );
            }

            Future<void> step1Action() async {
              stepState[0] = 1;
              stepMessage[0] = 'Opening Xcode…';
              setModal(() {});
              final code = await runOpen(<String>['-a', 'Xcode']);
              if (code != 0) {
                stepState[0] = -1;
                stepMessage[0] =
                    'Could not open Xcode automatically. Open it from Spotlight (Cmd+Space → "Xcode").';
              } else {
                stepState[0] = 2;
                stepMessage[0] =
                    'Xcode opening. In Xcode: press Cmd+, → Accounts tab → "+" → Apple ID → sign in. When your Team name shows up, quit Xcode and come back here.';
              }
              setModal(() {});
            }

            Future<void> step2Action() async {
              stepState[1] = 1;
              stepMessage[1] = 'Opening System Settings…';
              setModal(() {});
              final code = await runOpen(<String>[
                'x-apple.systempreferences:com.apple.preferences.AppleIDPrefPane?iCloud',
              ]);
              if (code != 0) {
                await runOpen(<String>[
                  '/System/Library/PreferencePanes/AppleIDPrefPane.prefPane',
                ]);
              }
              stepState[1] = 2;
              stepMessage[1] =
                  'Settings opened. Make sure iCloud Drive is ON, then come back here.';
              setModal(() {});
            }

            Future<void> step3Action() async {
              if (scriptRebuild == null) {
                stepState[2] = -1;
                stepMessage[2] =
                    'Repo location unknown — copy the command and run it.';
                setModal(() {});
                return;
              }
              stepState[2] = 1;
              stepMessage[2] = 'Building MemoSquare with iCloud enabled…';
              setModal(() {});
              final code = await runOpen(<String>[
                '-a',
                'Terminal',
                scriptRebuild,
              ]);
              if (code != 0) {
                stepState[2] = -1;
                stepMessage[2] =
                    'Could not open Terminal automatically. Use "Copy command" below.';
              } else {
                stepState[2] = 2;
                stepMessage[2] =
                    'Rebuild started. When the new MemoSquare opens, sync will be live.';
              }
              setModal(() {});
            }

            final fallbackCmdRebuild = scriptRebuild == null
                ? 'bash scripts/run_memosquare_mac_latest.sh'
                : 'bash "$scriptRebuild"';

            return SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 20),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Center(
                        child: Container(
                          width: 44,
                          height: 4,
                          margin: const EdgeInsets.symmetric(vertical: 8),
                          decoration: BoxDecoration(
                            color: Colors.grey.shade300,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                      Row(
                        children: <Widget>[
                          Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: accent.withValues(alpha: 0.12),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              Icons.cloud_done_rounded,
                              color: accent,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  'Set up iCloud sync on this Mac',
                                  style: theme.textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                Text(
                                  '3 steps, one-time. Tap each blue button in order.',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close_rounded),
                            onPressed: () => Navigator.of(sheetCtx).maybePop(),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      step(
                        index: 0,
                        title: 'Sign in to Xcode with your Apple Developer ID',
                        howIt:
                            'Apple requires this one-time UI step — it cannot '
                            'be scripted. We will open Xcode for you. Inside '
                            'Xcode: press Cmd+, → "Accounts" tab → click "+" '
                            'at bottom-left → "Apple ID" → sign in with the '
                            'Apple ID enrolled in Apple Developer Program. '
                            'Wait until your Team name appears, then quit Xcode.',
                        action: FilledButton.icon(
                          onPressed: stepState[0] == 1
                              ? null
                              : () => unawaited(step1Action()),
                          icon: const Icon(Icons.account_circle_rounded),
                          label: const Text('Open Xcode → Accounts'),
                        ),
                      ),
                      step(
                        index: 1,
                        title: 'Turn on iCloud Drive',
                        howIt:
                            'macOS will open System Settings. Make sure '
                            '"iCloud Drive" is switched ON, then come back here.',
                        action: FilledButton.icon(
                          onPressed: stepState[1] == 1
                              ? null
                              : () => unawaited(step2Action()),
                          icon: const Icon(Icons.settings_rounded),
                          label: const Text('Open iCloud settings'),
                        ),
                      ),
                      step(
                        index: 2,
                        title: 'Rebuild and relaunch MemoSquare',
                        howIt:
                            'Builds the app with iCloud enabled (Xcode will '
                            'auto-create a provisioning profile because you '
                            'signed in in step 1). The new app opens and the '
                            'sync pill turns green.',
                        action: FilledButton.icon(
                          onPressed: stepState[2] == 1
                              ? null
                              : () => unawaited(step3Action()),
                          icon: const Icon(Icons.refresh_rounded),
                          label: const Text('Rebuild + relaunch now'),
                        ),
                        extras: <Widget>[
                          commandRow('Manual command', fallbackCmdRebuild),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFFFBEB),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFFDE68A)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              'Don\'t want to do all this?',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const SizedBox(height: 6),
                            const Text(
                              'You can always use the Share button (Send / Receive '
                              'via clipboard) — no Apple ID, no setup. The Sync pill '
                              'will stay orange but everything still works.',
                            ),
                            const SizedBox(height: 8),
                            OutlinedButton.icon(
                              onPressed: () {
                                Navigator.of(sheetCtx).maybePop();
                                unawaited(_openShareSheet());
                              },
                              icon: const Icon(Icons.ios_share_rounded),
                              label: const Text(
                                'Skip — use Share Send/Receive instead',
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  String? _macICloudContainerPath() {
    if (kIsWeb) {
      return null;
    }
    if (!Platform.isMacOS) {
      return null;
    }
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      return null;
    }
    return '$home/Library/Mobile Documents/iCloud~com~rogan~memosquare/Documents';
  }

  Widget _saveIndicator() {
    late final String label;
    late final IconData icon;
    switch (_persistStatus) {
      case _PersistStatus.idle:
      case _PersistStatus.saved:
        label = 'Saved';
        icon = Icons.cloud_done_outlined;
      case _PersistStatus.pending:
      case _PersistStatus.saving:
        label = 'Saving…';
        icon = Icons.sync_rounded;
    }
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: TextButton.icon(
        onPressed: _openSaveLocation,
        icon: Icon(icon, size: 18, color: const Color(0xFF4A5D73)),
        label: Text(
          label,
          style: const TextStyle(color: Color(0xFF4A5D73), fontSize: 13),
        ),
      ),
    );
  }

  PreferredSizeWidget _buildAppBar(
    BuildContext context, {
    required bool mobile,
  }) {
    final theme = Theme.of(context);

    if (mobile) {
      return AppBar(
        toolbarHeight: 56,
        titleSpacing: 10,
        title: Text(
          'For AI',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w800,
          ),
        ),
        actions: <Widget>[
          IconButton(
            tooltip: '빠른 메모',
            icon: const Icon(Icons.edit_note_rounded),
            onPressed: () => _handleTopAction(_TopAction.quickNote),
          ),
          PopupMenuButton<String>(
            tooltip: 'Sort & recent',
            icon: Icon(
              _boardSortManual
                  ? Icons.swap_vert_rounded
                  : Icons.schedule_rounded,
            ),
            onSelected: (String value) {
              switch (value) {
                case 'recent':
                  _setBoardSortManual(false);
                case 'manual':
                  _setBoardSortManual(true);
                case 'list':
                  unawaited(_showRecentHistorySheet());
              }
            },
            itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
              CheckedPopupMenuItem<String>(
                value: 'recent',
                checked: !_boardSortManual,
                child: const Text('Recent edits'),
              ),
              CheckedPopupMenuItem<String>(
                value: 'manual',
                checked: _boardSortManual,
                child: const Text('My order (hold & drag)'),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem<String>(
                value: 'list',
                child: Text('Full recent list…'),
              ),
            ],
          ),
          IconButton(
            tooltip: 'Build ${AppBuildIdentity.instance.releaseLabel}',
            icon: const Icon(Icons.tag_rounded, size: 20),
            onPressed: () => unawaited(
              _copyToClipboard(
                AppBuildIdentity.instance.copyableFingerprint,
                toast: 'Build ID copied',
              ),
            ),
          ),
          IconButton(
            tooltip: 'Share with my other device',
            icon: const Icon(Icons.ios_share_rounded),
            onPressed: () => unawaited(_openShareSheet()),
          ),
          IconButton(
            tooltip: 'Recent memos',
            icon: const Icon(Icons.history_rounded),
            onPressed: () => unawaited(_showRecentHistorySheet()),
          ),
          PopupMenuButton<_TopAction>(
            tooltip: 'More',
            icon: const Icon(Icons.more_horiz_rounded),
            onSelected: _handleTopAction,
            itemBuilder: (context) => <PopupMenuEntry<_TopAction>>[
              const PopupMenuItem<_TopAction>(
                value: _TopAction.quickNote,
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.edit_note_rounded),
                  title: Text('새 메모'),
                ),
              ),
              const PopupMenuItem<_TopAction>(
                value: _TopAction.forAiRequest,
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.auto_awesome_outlined),
                  title: Text('For AI 요청 노트'),
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem<_TopAction>(
                value: _TopAction.trashBin,
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.delete_outline_rounded),
                  title: Text('Trash'),
                ),
              ),
              const PopupMenuItem<_TopAction>(
                value: _TopAction.deleteAllMemos,
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.delete_sweep_outlined, color: Colors.red),
                  title: Text(
                    'Delete all memos',
                    style: TextStyle(color: Colors.red),
                  ),
                ),
              ),
              const PopupMenuItem<_TopAction>(
                value: _TopAction.style,
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.palette_outlined),
                  title: Text('Style'),
                ),
              ),
              const PopupMenuDivider(),
              const PopupMenuItem<_TopAction>(
                value: _TopAction.developerTools,
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.tune_rounded),
                  title: Text('Advanced…'),
                ),
              ),
            ],
          ),
          const SizedBox(width: 4),
        ],
      );
    }

    return AppBar(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Text('For AI'),
          const BuildIdentityChip(dense: true),
        ],
      ),
      actions: <Widget>[
        IconButton(
          tooltip: '빠른 메모',
          icon: const Icon(Icons.edit_note_rounded),
          onPressed: () => _handleTopAction(_TopAction.quickNote),
        ),
        PopupMenuButton<String>(
          tooltip: 'Sort board',
          icon: Icon(
            _boardSortManual ? Icons.swap_vert_rounded : Icons.schedule_rounded,
          ),
          onSelected: (String value) {
            switch (value) {
              case 'recent':
                _setBoardSortManual(false);
              case 'manual':
                _setBoardSortManual(true);
              case 'list':
                unawaited(_showRecentHistorySheet());
            }
          },
          itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
            CheckedPopupMenuItem<String>(
              value: 'recent',
              checked: !_boardSortManual,
              child: const Text('Recent edits'),
            ),
            CheckedPopupMenuItem<String>(
              value: 'manual',
              checked: _boardSortManual,
              child: const Text('My order'),
            ),
            const PopupMenuItem<String>(
              value: 'list',
              child: Text('Recent list…'),
            ),
          ],
        ),
        _buildSyncStatusPill(mobile: false),
        const SizedBox(width: 6),
        TextButton.icon(
          onPressed: () => unawaited(_openShareSheet()),
          icon: const Icon(
            Icons.ios_share_rounded,
            size: 20,
            color: Color(0xFF1A4A9E),
          ),
          label: const Text(
            'Share',
            style: TextStyle(
              fontWeight: FontWeight.w600,
              fontSize: 14,
              color: Color(0xFF1A4A9E),
            ),
          ),
        ),
        IconButton(
          tooltip: 'Recent memos',
          icon: const Icon(Icons.history_rounded),
          onPressed: () => unawaited(_showRecentHistorySheet()),
        ),
        _saveIndicator(),
        PopupMenuButton<_TopAction>(
          tooltip: 'More',
          icon: const Icon(Icons.more_horiz_rounded),
          onSelected: _handleTopAction,
          itemBuilder: (context) => <PopupMenuEntry<_TopAction>>[
            const PopupMenuItem<_TopAction>(
              value: _TopAction.quickNote,
              child: Text('New memo'),
            ),
            const PopupMenuItem<_TopAction>(
              value: _TopAction.trashBin,
              child: Text('Trash…'),
            ),
            const PopupMenuItem<_TopAction>(
              value: _TopAction.deleteAllMemos,
              child: Text('Delete all memos…'),
            ),
            const PopupMenuItem<_TopAction>(
              value: _TopAction.style,
              child: Text('Style'),
            ),
            const PopupMenuDivider(),
            const PopupMenuItem<_TopAction>(
              value: _TopAction.developerTools,
              child: Text('Advanced…'),
            ),
          ],
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final mobile = PlatformCopy.isAppleMobile;
    final mobileEditing = mobile && _windowStackIds.isNotEmpty;
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final backdrop = _boardBackdropColor();
    return Scaffold(
      backgroundColor: backdrop,
      extendBody: !mobile,
      appBar: mobileEditing ? null : _buildAppBar(context, mobile: mobile),
      floatingActionButton: mobileEditing
          ? null
          : (mobile
                ? FloatingActionButton(
                    onPressed: _addMemo,
                    tooltip: 'New Square',
                    child: const Icon(Icons.add),
                  )
                : FloatingActionButton.extended(
                    onPressed: _addMemo,
                    icon: const Icon(Icons.add),
                    label: const Text('New Square'),
                  )),
      floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : DropTarget(
              onDragEntered: (_) => setState(() => _isDragActive = true),
              onDragExited: (_) => setState(() => _isDragActive = false),
              onDragDone: (details) async {
                setState(() => _isDragActive = false);
                if (details.files.isEmpty) {
                  return;
                }
                await _importDroppedFile(details.files.first);
              },
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final bounds = constraints.biggest;
                  _lastBoardBounds = bounds;
                  final mobile = PlatformCopy.isAppleMobile;
                  final compactHeight = bounds.height < 560;
                  return Stack(
                    clipBehavior: Clip.none,
                    children: <Widget>[
                      Positioned.fill(
                        child: Container(
                          decoration: mobile
                              ? stickyBoardBackgroundDecoration()
                              : BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                    colors: <Color>[
                                      _settings.primaryColor.withValues(
                                        alpha: 0.14,
                                      ),
                                      Colors.white.withValues(alpha: 0.2),
                                      _settings.secondaryColor.withValues(
                                        alpha: 0.12,
                                      ),
                                    ],
                                  ),
                                ),
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              mobile ? 10 : 16,
                              mobile ? 4 : 8,
                              mobile ? 10 : 16,
                              bottomInset + (mobile ? 88 : 24),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                if (_showOnboarding && !compactHeight)
                                  _buildSyncIntroCard(mobile),
                                Expanded(
                                  child: _memos.isEmpty
                                      ? const _EmptyState()
                                      : LayoutBuilder(
                                          builder: (context, c2) {
                                            final boardMemos =
                                                _memosForBoardGrid();
                                            final now = DateTime.now();
                                            final columns =
                                                (c2.maxWidth /
                                                        (mobile ? 148 : 170))
                                                    .floor()
                                                    .clamp(
                                                      mobile ? 2 : 2,
                                                      mobile ? 4 : 8,
                                                    );
                                            return GridView.builder(
                                              controller:
                                                  _boardScrollController,
                                              physics: _boardGridScrollLocked
                                                  ? const NeverScrollableScrollPhysics()
                                                  : null,
                                              itemCount: boardMemos.length,
                                              gridDelegate:
                                                  SliverGridDelegateWithFixedCrossAxisCount(
                                                    crossAxisCount: columns,
                                                    crossAxisSpacing: 14,
                                                    mainAxisSpacing: 14,
                                                    childAspectRatio: mobile
                                                        ? 0.88
                                                        : _settings.tileScale
                                                              .clamp(0.8, 1.25),
                                                  ),
                                              itemBuilder: (context, index) {
                                                final memo = boardMemos[index];
                                                final card = MemoSquareCard(
                                                  memo: memo,
                                                  settings: _settings,
                                                  useStickyNoteStyle: mobile,
                                                  modifiedAgo: _timeAgoLabel(
                                                    now,
                                                    memo.updatedAtIso,
                                                  ),
                                                  isJustCreated:
                                                      _justCreatedMemoId ==
                                                      memo.id,
                                                  onOpen: () =>
                                                      _openOrFocusWindow(
                                                        memo.id,
                                                        bounds,
                                                      ),
                                                  onDelete: () =>
                                                      _confirmMoveMemoToTrash(
                                                        memo.id,
                                                      ),
                                                );
                                                return _BoardMemoDragTile(
                                                  key: ValueKey<String>(
                                                    memo.id,
                                                  ),
                                                  memoId: memo.id,
                                                  onDropOn: _reorderMemoOnBoard,
                                                  onDragLockChanged: (bool locked) {
                                                    if (_boardGridScrollLocked !=
                                                        locked) {
                                                      setState(
                                                        () =>
                                                            _boardGridScrollLocked =
                                                                locked,
                                                      );
                                                    }
                                                  },
                                                  child: card,
                                                );
                                              },
                                            );
                                          },
                                        ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      if (mobile && bottomInset > 0)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          height: bottomInset,
                          child: ColoredBox(color: backdrop),
                        ),
                      Positioned.fill(
                        child: WindowManagerLayer(
                          bounds: bounds,
                          memosById: _memosById,
                          windowStackIds: _windowStackIds,
                          windowStates: _windowStates,
                          settings: _settings,
                          onMemoChanged: _upsertMemo,
                          onWindowStateChanged: _onWindowStateChanged,
                          onBringToFront: _bringToFront,
                          onCloseWindow: (String id) =>
                              unawaited(_confirmCloseWindow(id)),
                          onMobileBackToBoard: _closeAllWindowsForMobile,
                          onMobileSwitchMemo: _switchMobileMemo,
                          onMobilePickMemo: _openMemoById,
                          boardMemos: _memos,
                          onSafetyPulse: () =>
                              unawaited(_pulseSafetyNetToDisk()),
                        ),
                      ),
                      if (_isDragActive)
                        Positioned.fill(
                          child: IgnorePointer(
                            child: Container(
                              color: Colors.white.withValues(alpha: 0.65),
                              alignment: Alignment.center,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 24,
                                  vertical: 14,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(
                                    color: Colors.blueAccent.withValues(
                                      alpha: 0.5,
                                    ),
                                  ),
                                ),
                                child: const Text(
                                  'Drop backup file to import',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
    );
  }
}

/// Long-press and drag onto another tile to reorder (My order mode).
class _BoardMemoDragTile extends StatelessWidget {
  const _BoardMemoDragTile({
    required this.memoId,
    required this.child,
    required this.onDropOn,
    required this.onDragLockChanged,
    super.key,
  });

  final String memoId;
  final Widget child;
  final void Function(String draggedId, String targetId) onDropOn;
  final ValueChanged<bool> onDragLockChanged;

  @override
  Widget build(BuildContext context) {
    return DragTarget<String>(
      onWillAcceptWithDetails: (DragTargetDetails<String> details) =>
          details.data != memoId,
      onAcceptWithDetails: (DragTargetDetails<String> details) {
        onDragLockChanged(false);
        onDropOn(details.data, memoId);
      },
      builder: (context, candidate, rejected) {
        final highlight = candidate.isNotEmpty;
        return LongPressDraggable<String>(
          data: memoId,
          hapticFeedbackOnStart: true,
          delay: const Duration(milliseconds: 220),
          rootOverlay: true,
          onDragStarted: () => onDragLockChanged(true),
          onDragEnd: (_) => onDragLockChanged(false),
          onDraggableCanceled: (_, _) => onDragLockChanged(false),
          feedback: Material(
            elevation: 10,
            borderRadius: BorderRadius.circular(18),
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              width: 132,
              height: 148,
              child: Opacity(opacity: 0.92, child: child),
            ),
          ),
          childWhenDragging: Opacity(opacity: 0.35, child: child),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            decoration: highlight
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: Theme.of(context).colorScheme.primary,
                      width: 2.5,
                    ),
                  )
                : null,
            child: child,
          ),
        );
      },
    );
  }
}

class MemoSquareCard extends StatelessWidget {
  const MemoSquareCard({
    required this.memo,
    required this.settings,
    required this.onOpen,
    required this.onDelete,
    this.useStickyNoteStyle = false,
    this.modifiedAgo,
    this.isJustCreated = false,
    super.key,
  });

  final MemoSquare memo;
  final MemoUiSettings settings;
  final VoidCallback onOpen;
  final VoidCallback onDelete;
  final bool useStickyNoteStyle;
  final String? modifiedAgo;
  final bool isJustCreated;

  String _previewBody(String content) {
    if (content.isEmpty) {
      return 'Double-click to open the memo window.';
    }
    return memoStripMarkupForPreview(content);
  }

  @override
  Widget build(BuildContext context) {
    final family = settings.fontFamily == 'System' ? null : settings.fontFamily;
    final titleStyle = Theme.of(context).textTheme.titleSmall?.copyWith(
      fontFamily: family,
      fontWeight: FontWeight.w700,
      color: settings.textColor,
      fontSize:
          (Theme.of(context).textTheme.titleSmall?.fontSize ?? 14) *
          settings.fontScale,
    );
    final bodyStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
      fontFamily: family,
      color: settings.textColor.withValues(alpha: 0.88),
      height: 1.35,
      fontSize:
          (Theme.of(context).textTheme.bodySmall?.fontSize ?? 12) *
          settings.fontScale,
    );
    final activeTab = memo.activeTab;
    final preview = _previewBody(activeTab.content);

    if (useStickyNoteStyle) {
      final noteColor = stickyColorForMemoId(memo.id);
      final stickyTitle = titleStyle?.copyWith(
        fontWeight: FontWeight.w800,
        color: Colors.black.withValues(alpha: 0.82),
      );
      final stickyBody = bodyStyle?.copyWith(
        color: Colors.black.withValues(alpha: 0.58),
        height: 1.3,
      );
      final stickyCard = GestureDetector(
        onTap: onOpen,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.15),
                blurRadius: 5,
                offset: const Offset(2, 4),
              ),
              if (isJustCreated)
                BoxShadow(
                  color: settings.accentColor.withValues(alpha: 0.45),
                  blurRadius: 14,
                  spreadRadius: 1,
                ),
            ],
          ),
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              color: noteColor.withValues(alpha: 0.88),
              border: isJustCreated
                  ? Border.all(color: settings.accentColor, width: 2)
                  : null,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        memo.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: stickyTitle,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Move memo to Trash',
                      onPressed: onDelete,
                      icon: Icon(
                        Icons.delete_outline_rounded,
                        size: 20,
                        color: Colors.black.withValues(alpha: 0.45),
                      ),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: Text(
                    preview,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: stickyBody,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      return Hero(
        tag: memoHeroTag(memo.id),
        child: Material(type: MaterialType.transparency, child: stickyCard),
      );
    }

    return GestureDetector(
      onDoubleTap: onOpen,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutBack,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          boxShadow: isJustCreated
              ? <BoxShadow>[
                  BoxShadow(
                    color: settings.accentColor.withValues(alpha: 0.55),
                    blurRadius: 18,
                    spreadRadius: 2,
                  ),
                ]
              : const <BoxShadow>[],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(18),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                color: settings.primaryColor.withValues(
                  alpha: settings.transparency,
                ),
                border: Border.all(
                  color: isJustCreated
                      ? settings.accentColor
                      : settings.secondaryColor.withValues(alpha: 0.75),
                  width: isJustCreated ? 2 : 1,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: settings.accentColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        tooltip: 'Move memo to Trash',
                        onPressed: onDelete,
                        icon: const Icon(
                          Icons.delete_outline_rounded,
                          size: 20,
                        ),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    memo.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: titleStyle,
                  ),
                  if (modifiedAgo != null &&
                      modifiedAgo!.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(
                      'Edited $modifiedAgo',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: (bodyStyle ?? const TextStyle()).copyWith(
                        fontSize: ((bodyStyle?.fontSize ?? 12) * 0.92)
                            .toDouble(),
                        fontWeight: FontWeight.w600,
                        color: settings.accentColor.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Expanded(
                    child: Text(
                      preview,
                      maxLines: 8,
                      overflow: TextOverflow.ellipsis,
                      style: bodyStyle,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FirebaseSetupStep extends StatelessWidget {
  const _FirebaseSetupStep({
    required this.step,
    required this.title,
    required this.color,
    required this.borderColor,
    required this.screen,
    required this.instructions,
    required this.actions,
  });

  final String step;
  final String title;
  final Color color;
  final Color borderColor;
  final Widget screen;
  final List<String> instructions;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final narrow = constraints.maxWidth < 620;
          final textColumn = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  CircleAvatar(
                    radius: 14,
                    backgroundColor: const Color(0xFF15243A),
                    child: Text(
                      step,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              for (final instruction in instructions)
                _ChecklistBullet(text: instruction),
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: actions),
            ],
          );
          if (narrow) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                textColumn,
                const SizedBox(height: 12),
                screen,
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(flex: 5, child: textColumn),
              const SizedBox(width: 14),
              Expanded(flex: 4, child: screen),
            ],
          );
        },
      ),
    );
  }
}

class _FirebaseMiniScreen extends StatelessWidget {
  const _FirebaseMiniScreen({
    required this.title,
    required this.labels,
    required this.highlightedLabels,
  });

  final String title;
  final List<String> labels;
  final List<String> highlightedLabels;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label:
          'Visual reference: $title. Look for ${highlightedLabels.join(', ')}.',
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: const Color(0xFFE2E8F0)),
          boxShadow: <BoxShadow>[
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.06),
              blurRadius: 10,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                const _WindowDot(color: Color(0xFFFF5F57)),
                const SizedBox(width: 5),
                const _WindowDot(color: Color(0xFFFFBD2E)),
                const SizedBox(width: 5),
                const _WindowDot(color: Color(0xFF28C840)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: const Color(0xFF334155),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: labels
                  .map((label) {
                    final highlighted = highlightedLabels.contains(label);
                    return Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: highlighted
                            ? const Color(0xFFFFF2CC)
                            : const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: highlighted
                              ? const Color(0xFFF59E0B)
                              : const Color(0xFFE2E8F0),
                          width: highlighted ? 1.5 : 1,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          if (highlighted) ...<Widget>[
                            const Icon(
                              Icons.ads_click_rounded,
                              size: 15,
                              color: Color(0xFFB45309),
                            ),
                            const SizedBox(width: 5),
                          ],
                          Text(
                            label,
                            style: TextStyle(
                              color: highlighted
                                  ? const Color(0xFF713F12)
                                  : const Color(0xFF475569),
                              fontWeight: highlighted
                                  ? FontWeight.w800
                                  : FontWeight.w600,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    );
                  })
                  .toList(growable: false),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChecklistBullet extends StatelessWidget {
  const _ChecklistBullet({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Padding(
            padding: EdgeInsets.only(top: 2),
            child: Icon(
              Icons.check_circle_outline_rounded,
              size: 17,
              color: Color(0xFF2563EB),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(height: 1.35),
            ),
          ),
        ],
      ),
    );
  }
}

class _WindowDot extends StatelessWidget {
  const _WindowDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Text(
          'No memo squares yet.\nTap “New Square” to start.',
          textAlign: TextAlign.center,
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(height: 1.35),
        ),
      ),
    );
  }
}

class _ShareBigButton extends StatelessWidget {
  const _ShareBigButton({
    required this.background,
    required this.border,
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });
  final Color background;
  final Color border;
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final Future<void> Function() onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: background,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => onTap(),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
          decoration: BoxDecoration(
            border: Border.all(color: border, width: 1.2),
            borderRadius: BorderRadius.circular(18),
          ),
          child: Row(
            children: <Widget>[
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                  border: Border.all(color: border),
                ),
                child: Icon(icon, color: iconColor, size: 26),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      title,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                        color: const Color(0xFF0B2541),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        height: 1.4,
                        color: const Color(0xFF334155),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.arrow_forward_rounded, color: iconColor),
            ],
          ),
        ),
      ),
    );
  }
}

/// Mobile-friendly Performance log sheet. Shows up *immediately* on tap with
/// a spinner, then swaps in the actual log content once disk I/O finishes —
/// so the user always sees "yes, something happened".
class _PerformanceLogSheet extends StatefulWidget {
  const _PerformanceLogSheet({required this.loadHealth});

  final String Function() loadHealth;

  @override
  State<_PerformanceLogSheet> createState() => _PerformanceLogSheetState();
}

class _PerformanceLogSheetState extends State<_PerformanceLogSheet> {
  String? _path;
  String? _tail;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final p = await MemoSafetyNet.logFilePath();
      final t = await MemoSafetyNet.readLogTail(maxChars: 12000);
      final lines = t.split('\n');
      final inputFromDisk = lines
          .where((line) => line.contains('input:'))
          .toList();
      final anomalies = lines
          .where((line) => line.contains('keyboard:ANOMALY'))
          .toList();
      final recentInput = inputFromDisk.length > 40
          ? inputFromDisk.sublist(inputFromDisk.length - 40)
          : inputFromDisk;
      final recentAnomalies = anomalies.length > 12
          ? anomalies.sublist(anomalies.length - 12)
          : anomalies;
      final guard = MemoKeyboardGuard.instance;
      final combined = StringBuffer()
        ..writeln(t)
        ..writeln()
        ..writeln(
          'Keyboard guard (this session): '
          'anomalies=${guard.sessionAnomalyCount}'
          '${guard.lastAnomalySummary == null ? "" : " — ${guard.lastAnomalySummary}"}',
        )
        ..writeln()
        ..writeln('Auto-detected keyboard problems (keyboard:ANOMALY)')
        ..writeln(
          recentAnomalies.isEmpty
              ? '(none — good)'
              : recentAnomalies.join('\n'),
        )
        ..writeln()
        ..writeln('Recent input (title/body/keyboard)')
        ..write(
          recentInput.isEmpty
              ? '(no input: lines yet — tap title or body, type, reopen log)'
              : recentInput.join('\n'),
        );
      if (!mounted) {
        return;
      }
      setState(() {
        _path = p;
        _tail = combined.toString();
        _loading = false;
      });
    } catch (err) {
      if (!mounted) {
        return;
      }
      setState(() {
        _path = null;
        _tail = 'Could not read log: $err';
        _loading = false;
      });
    }
  }

  String _composedText() {
    return 'Current health\n${widget.loadHealth()}\n\n'
        'Log file\n${_path ?? '(loading…)'}\n\n'
        'Recent log\n${_tail ?? '(loading…)'}';
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Center(
              child: Container(
                width: 44,
                height: 4,
                margin: const EdgeInsets.symmetric(vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Row(
              children: <Widget>[
                const Expanded(
                  child: Text(
                    'Performance log',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18),
                  ),
                ),
                TextButton.icon(
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  label: const Text('Copy'),
                  onPressed: _loading
                      ? null
                      : () async {
                          final text = _composedText();
                          await Clipboard.setData(ClipboardData(text: text));
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Performance log copied.'),
                              duration: Duration(seconds: 2),
                            ),
                          );
                        },
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              constraints: BoxConstraints(maxHeight: media.size.height * 0.6),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              padding: const EdgeInsets.all(12),
              child: _loading
                  ? const SizedBox(
                      height: 120,
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : SingleChildScrollView(
                      child: SelectableText(
                        _composedText(),
                        style: const TextStyle(
                          fontFamily: 'Menlo',
                          fontSize: 12,
                          height: 1.4,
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

/// Snapshot of a memo at the moment it was moved to Trash, kept so we can
/// restore it instantly when the user taps the Undo snackbar or two-finger
/// swipes right on the board.
class _TrashedMemoRecord {
  _TrashedMemoRecord({
    required this.memo,
    required this.windowState,
    required this.originalIndex,
  });

  final MemoSquare memo;
  final MemoWindowState? windowState;
  final int originalIndex;
}
