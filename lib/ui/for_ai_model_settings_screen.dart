import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/blue_cloud_sync_service.dart';
import '../services/for_ai_model_settings_service.dart';
import '../services/for_ai_onlychat_bridge.dart';

const _cloudUserIdKey = 'bluecloud_cloud_user_id';

class ForAiModelSettingsScreen extends StatefulWidget {
  const ForAiModelSettingsScreen({
    super.key,
    this.syncService,
    this.accountChainLoader,
    this.routerBridge,
  });

  final BlueCloudSyncService? syncService;
  final Future<Map<String, dynamic>?> Function()? accountChainLoader;
  final ForAiOnlyChatBridge? routerBridge;

  @override
  State<ForAiModelSettingsScreen> createState() =>
      _ForAiModelSettingsScreenState();
}

class _ForAiModelSettingsScreenState extends State<ForAiModelSettingsScreen> {
  ForAiModelSettings _settings = const ForAiModelSettings();
  String? _accountId;
  ForAiRouterPrioritySnapshot? _routerPriority;
  ForAiRouterPrioritySnapshot? _conflictServerPriority;
  List<ForAiRouterAccountStatus> _localChainAccounts =
      const <ForAiRouterAccountStatus>[];
  List<ForAiRouterModelOption> _routerModelOptions =
      const <ForAiRouterModelOption>[];
  double? _localThresholdPercent;
  int? _localChainRevision;
  bool _priorityEdited = false;
  bool _loading = true;
  bool _saving = false;
  bool _routerBusy = false;
  bool _showAiebEndpointEditor = false;
  final TextEditingController _aiebEndpointController = TextEditingController();

  BlueCloudSyncService get _syncService =>
      widget.syncService ?? BlueCloudSyncService();

  ForAiOnlyChatBridge get _routerBridge =>
      widget.routerBridge ?? ForAiOnlyChatBridge();

  bool get _isDesktopPlatform =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  bool get _isMobilePlatform =>
      !kIsWeb && (Platform.isIOS || Platform.isAndroid);

  String? get _configuredAiebEndpoint =>
      ForAiModelSettings.normalizeAiebRouterEndpoint(
        _settings.aiebRouterEndpoint,
      );

  @override
  void initState() {
    super.initState();
    _showAiebEndpointEditor = _isMobilePlatform;
    unawaited(_load());
  }

  @override
  void dispose() {
    _aiebEndpointController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final accountId = prefs.getString(_cloudUserIdKey);
    final settings = await ForAiModelSettingsService.load(
      accountId: accountId,
      prefs: prefs,
    );
    final cachedPriority = accountId != null && accountId.trim().isNotEmpty
        ? await BlueCloudSyncService.readCachedRouterPriority(
            accountId: accountId,
            prefs: prefs,
          )
        : null;
    if (!mounted) return;
    _aiebEndpointController.text = settings.aiebRouterEndpoint ?? '';
    setState(() {
      _accountId = accountId;
      _settings = settings;
      _routerPriority = cachedPriority;
      if (settings.aiebRouterEndpoint != null &&
          settings.aiebRouterEndpoint!.isNotEmpty) {
        _showAiebEndpointEditor = true;
      }
      _loading = false;
    });
    if (accountId != null && accountId.trim().isNotEmpty) {
      unawaited(_loadRouterPriority(silent: true));
    }
    unawaited(_loadLocalAccountChain(routerEndpoint: settings.aiebRouterEndpoint));
  }

  ForAiRouterPrioritySnapshot _mergeSnapshotWithChainAccounts(
    ForAiRouterPrioritySnapshot snapshot,
    List<ForAiRouterAccountStatus> chainAccounts, {
    double? thresholdPercent,
    int? chainRevision,
  }) {
    if (chainAccounts.isEmpty) return snapshot;
    final mergedIds = <String>[...snapshot.accountIds];
    for (final account in chainAccounts) {
      if (!mergedIds.contains(account.id)) {
        mergedIds.add(account.id);
      }
    }
    return snapshot.copyWith(
      accountIds: List<String>.unmodifiable(mergedIds),
      accounts: snapshot.accounts.isNotEmpty ? snapshot.accounts : chainAccounts,
      thresholdPercent: snapshot.thresholdPercent ?? thresholdPercent,
      chainRevision: chainRevision ?? snapshot.chainRevision,
    );
  }

  Future<void> _loadLocalAccountChain({
    String? routerEndpoint,
    bool reportErrors = false,
  }) async {
    final effectiveEndpoint = ForAiModelSettings.normalizeAiebRouterEndpoint(
      routerEndpoint ?? _settings.aiebRouterEndpoint,
    );
    if (widget.accountChainLoader == null &&
        !_isDesktopPlatform &&
        effectiveEndpoint == null) {
      return;
    }
    try {
      final payload = widget.accountChainLoader != null
          ? await widget.accountChainLoader!()
          : await _routerBridge.fetchAccountChainPayload(
              routerEndpoint: effectiveEndpoint,
            );
      if (!mounted) return;
      if (payload == null) {
        if (reportErrors) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('aieb account-chain 상태를 조회하지 못했습니다. 주소를 확인해 주세요.'),
            ),
          );
        }
        return;
      }
      final accounts =
          ForAiRouterPrioritySnapshot.parseAccountsFromChainPayload(payload);
      final chainRevision =
          ForAiRouterPrioritySnapshot.parseRevisionFromChainPayload(payload);
      final modelOptions = ForAiRouterModelOption.fromAccountChain(payload);
      final rawThreshold =
          payload['thresholdPercent'] ??
          payload['threshold'] ??
          (payload['accountRouter'] is Map
              ? (payload['accountRouter'] as Map)['thresholdPercent'] ??
                    (payload['accountRouter'] as Map)['threshold']
              : null);
      final parsedThreshold = rawThreshold is num ? rawThreshold.toDouble() : null;
      setState(() {
        _localChainAccounts = accounts;
        _localChainRevision = chainRevision;
        _routerModelOptions = modelOptions;
        if (parsedThreshold != null) {
          _localThresholdPercent = parsedThreshold;
        }
        if (_routerPriority != null && !_priorityEdited) {
          _routerPriority = _mergeSnapshotWithChainAccounts(
            _routerPriority!,
            accounts,
            thresholdPercent: parsedThreshold ?? _localThresholdPercent,
            chainRevision: chainRevision,
          );
        }
      });
    } catch (_) {
      if (reportErrors && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('aieb account-chain 조회 중 연결에 실패했습니다.'),
          ),
        );
      }
    }
  }

  Future<void> _refreshLocalAccountChain() async {
    if (_routerBusy) return;
    setState(() => _routerBusy = true);
    try {
      await _loadLocalAccountChain(reportErrors: true);
    } finally {
      if (mounted) setState(() => _routerBusy = false);
    }
  }

  Future<void> _saveAiebEndpoint() async {
    if (_saving || _routerBusy) return;
    final raw = _aiebEndpointController.text.trim();
    if (raw.isEmpty) {
      await _save(_settings.copyWith(clearAiebRouterEndpoint: true));
      if (mounted && !_isDesktopPlatform && widget.accountChainLoader == null) {
        setState(() {
          _localChainAccounts = const <ForAiRouterAccountStatus>[];
          _localChainRevision = null;
          _localThresholdPercent = null;
          _routerModelOptions = const <ForAiRouterModelOption>[];
        });
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('aieb 라우터 주소를 기본값으로 초기화했습니다.')),
        );
      }
      return;
    }
    final normalized = ForAiModelSettings.normalizeAiebRouterEndpoint(raw);
    if (normalized == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('올바른 http:// 또는 https:// 라우터 주소를 입력해 주세요.'),
          ),
        );
      }
      return;
    }
    _aiebEndpointController.text = normalized;
    await _save(_settings.copyWith(aiebRouterEndpoint: normalized));
    setState(() => _routerBusy = true);
    try {
      await _loadLocalAccountChain(
        routerEndpoint: normalized,
        reportErrors: true,
      );
    } finally {
      if (mounted) setState(() => _routerBusy = false);
    }
  }

  Future<void> _save(ForAiModelSettings next) async {
    if (_saving || _loading) return;
    setState(() => _saving = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_cloudUserIdKey) != _accountId) {
        await _load();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('계정이 바뀌어 최신 설정을 다시 불러왔어요.')),
          );
        }
        return;
      }
      final persisted = next.copyWith(
        routerModelEffortLevels: <String, List<String>>{
          ..._settings.routerModelEffortLevels,
          for (final option in _routerModelOptions)
            option.modelId: option.effortLevels,
        },
      );
      await ForAiModelSettingsService.save(
        persisted,
        accountId: _accountId,
        prefs: prefs,
      );
      if (mounted) setState(() => _settings = persisted);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('모델 설정을 저장하지 못했어요. 다시 시도해 주세요.')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _loadRouterPriority({bool silent = false}) async {
    if (_routerBusy || _accountId == null) return;
    setState(() => _routerBusy = true);
    try {
      final snapshot = await _syncService.readRouterPriority();
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_cloudUserIdKey) != _accountId) {
        throw StateError('계정이 바뀌었습니다.');
      }
      if (mounted) {
        setState(() {
          _routerPriority = _mergeSnapshotWithChainAccounts(
            snapshot,
            _localChainAccounts,
            thresholdPercent: _localThresholdPercent,
            chainRevision: _localChainRevision,
          );
          _conflictServerPriority = null;
          _priorityEdited = false;
        });
      }
      if (!silent) {
        await _loadLocalAccountChain();
      }
    } catch (error) {
      if (mounted && !silent) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Router 우선순위를 불러오지 못했어요: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _routerBusy = false);
    }
  }

  void _reorderRouterAccounts(int oldIndex, int targetIndex) {
    final snapshot = _routerPriority;
    if (snapshot == null || !snapshot.isCloudCurrent || _routerBusy) return;
    if (oldIndex < 0 ||
        oldIndex >= snapshot.accountIds.length ||
        targetIndex < 0 ||
        targetIndex >= snapshot.accountIds.length ||
        oldIndex == targetIndex) {
      return;
    }
    final ids = [...snapshot.accountIds];
    final item = ids.removeAt(oldIndex);
    ids.insert(targetIndex, item);
    setState(() {
      _routerPriority = snapshot.copyWith(
        accountIds: List<String>.unmodifiable(ids),
      );
      _priorityEdited = true;
    });
  }

  void _moveRouterAccount(int index, int delta) {
    final snapshot = _routerPriority;
    final target = index + delta;
    if (snapshot == null ||
        target < 0 ||
        target >= snapshot.accountIds.length) {
      return;
    }
    final ids = [...snapshot.accountIds];
    final item = ids.removeAt(index);
    ids.insert(target, item);
    setState(() {
      _routerPriority = snapshot.copyWith(
        accountIds: List<String>.unmodifiable(ids),
      );
      _priorityEdited = true;
    });
  }

  ForAiRouterPrioritySnapshot _mergeSnapshotStatus(
    ForAiRouterPrioritySnapshot next,
    ForAiRouterPrioritySnapshot? previous,
  ) {
    if (next.accounts.isNotEmpty || previous == null) return next;
    if (previous.accounts.isEmpty) return next;
    return next.copyWith(
      accounts: previous.accounts,
      thresholdPercent: next.thresholdPercent ?? previous.thresholdPercent,
      chainRevision: next.chainRevision ?? previous.chainRevision,
    );
  }

  Future<void> _saveRouterPriority({int? expectedRevisionOverride}) async {
    final snapshot = _routerPriority;
    if (_routerBusy || snapshot == null || !snapshot.isCloudCurrent) return;
    setState(() => _routerBusy = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_cloudUserIdKey) != _accountId) {
        throw StateError('계정이 바뀌었습니다.');
      }
      final saved = await _syncService.writeRouterPriority(
        accountIds: snapshot.accountIds,
        expectedRevision: expectedRevisionOverride ?? snapshot.revision,
      );
      if (mounted) {
        setState(() {
          _routerPriority = _mergeSnapshotStatus(saved, snapshot);
          _conflictServerPriority = null;
          _priorityEdited = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Router 우선순위를 Blue Cloud에 저장했어요.')),
        );
      }
    } on ForAiRouterPriorityConflict catch (error) {
      if (mounted) {
        setState(() {
          _conflictServerPriority = _mergeSnapshotStatus(
            error.latest,
            snapshot,
          );
          _priorityEdited = true;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('다른 기기에서 순서가 바뀌었습니다. 내 순서를 유지하거나 서버 순서를 적용하세요.'),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Router 우선순위를 저장하지 못했어요: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _routerBusy = false);
    }
  }

  Map<String, ForAiRouterAccountStatus> _buildAccountStatusMap(
    ForAiRouterPrioritySnapshot? snapshot,
  ) {
    final map = <String, ForAiRouterAccountStatus>{};
    if (snapshot != null) {
      for (final account in snapshot.accounts) {
        map[account.id] = account;
      }
    }
    for (final account in _localChainAccounts) {
      map[account.id] = account;
    }
    return map;
  }

  ({String label, Color color, bool eligible}) _describeAvailability(
    ForAiRouterAccountStatus? status,
    double? thresholdPercent,
  ) {
    if (status == null) {
      return (
        label: '상태 미확인',
        color: Theme.of(context).colorScheme.outline,
        eligible: false,
      );
    }
    if (!status.enabled) {
      return (
        label: '비활성 (disabled)',
        color: Theme.of(context).colorScheme.outline,
        eligible: false,
      );
    }
    final avail = status.availability.trim().toLowerCase();
    if (ForAiOnlyChatBridge.isAuthenticationRequiredStatus(avail)) {
      return (
        label: '인증 필요 ($avail)',
        color: const Color(0xFFB3261E),
        eligible: false,
      );
    }
    if (ForAiOnlyChatBridge.isQuotaExhaustedStatus(avail) ||
        (status.remainingPercent != null && status.remainingPercent! <= 0)) {
      final tag = ForAiOnlyChatBridge.isQuotaExhaustedStatus(avail)
          ? avail
          : 'quota_limited';
      return (
        label: '할당량 제한 ($tag)',
        color: const Color(0xFFB35C00),
        eligible: false,
      );
    }
    if (avail == 'provider_error') {
      return (
        label: '프로바이더 오류 (provider_error)',
        color: const Color(0xFFB3261E),
        eligible: false,
      );
    }
    if (status.failureReason != null && status.failureReason!.isNotEmpty) {
      return (
        label: '오류 (${status.failureReason})',
        color: const Color(0xFFB3261E),
        eligible: false,
      );
    }
    if (thresholdPercent != null &&
        status.remainingPercent != null &&
        status.remainingPercent! < thresholdPercent) {
      return (
        label:
            '임계치 미만 (${status.remainingPercent}% < ${thresholdPercent.round()}%)',
        color: const Color(0xFFB35C00),
        eligible: false,
      );
    }
    if (avail == 'available' ||
        avail == 'healthy' ||
        avail == 'ready' ||
        avail == 'ok') {
      return (
        label: '가용 (available)',
        color: const Color(0xFF1B7F4B),
        eligible: true,
      );
    }
    return (
      label: status.availability,
      color: Theme.of(context).colorScheme.outline,
      eligible: false,
    );
  }

  String _formatQuotaLabel(ForAiRouterAccountStatus? status) {
    if (status == null) return '할당량 정보 없음';
    if (status.remainingPercent == null) {
      return '할당량 null (제한 없음)';
    }
    return '할당량 ${status.remainingPercent}%';
  }

  Widget _buildChainSummaryBanner({
    required List<String> orderedIds,
    required Map<String, ForAiRouterAccountStatus> statusMap,
    required double? thresholdPercent,
  }) {
    if (statusMap.isEmpty || orderedIds.isEmpty) {
      return const SizedBox.shrink();
    }
    String? activeId;
    int activeRank = -1;
    var availableCount = 0;
    var authRequiredCount = 0;
    for (var i = 0; i < orderedIds.length; i++) {
      final id = orderedIds[i];
      final status = statusMap[id];
      final desc = _describeAvailability(status, thresholdPercent);
      if (desc.eligible) {
        availableCount += 1;
        if (activeId == null) {
          activeId = id;
          activeRank = i + 1;
        }
      } else if (ForAiOnlyChatBridge.isAuthenticationRequiredStatus(
        status?.availability,
      )) {
        authRequiredCount += 1;
      }
    }
    final activeStatus = activeId != null ? statusMap[activeId] : null;
    final activeModelText = activeStatus?.model?.isNotEmpty == true
        ? '${activeStatus!.model} ($activeId)'
        : activeId;
    final summaryText = activeModelText != null
        ? '활성 후보: $activeRank순위 $activeModelText · 가용 $availableCount/${orderedIds.length}'
        : '가용한 계정이 없습니다 (0/${orderedIds.length})';
    final detailText = authRequiredCount > 0
        ? ' · 인증 필요 $authRequiredCount개'
        : '';

    return Container(
      key: const ValueKey('for-ai-router-chain-summary'),
      margin: const EdgeInsets.only(top: 10, bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: activeId != null
            ? const Color(0xFF1B7F4B).withValues(alpha: 0.08)
            : const Color(0xFFB3261E).withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: activeId != null
              ? const Color(0xFF1B7F4B).withValues(alpha: 0.25)
              : const Color(0xFFB3261E).withValues(alpha: 0.25),
        ),
      ),
      child: Text(
        '$summaryText$detailText',
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          fontWeight: FontWeight.w600,
          color: activeId != null
              ? const Color(0xFF145A36)
              : const Color(0xFF8C1D18),
        ),
      ),
    );
  }

  Widget _buildPriorityRow({
    required int index,
    required int totalCount,
    required String accountId,
    required ForAiRouterAccountStatus? status,
    required double? thresholdPercent,
    required bool isActiveRoute,
    required bool canReorder,
  }) {
    final avail = _describeAvailability(status, thresholdPercent);
    final quotaLabel = _formatQuotaLabel(status);
    final modelName = status?.model;
    final displayTitle = (modelName != null && modelName.isNotEmpty)
        ? '$modelName · ${status?.label ?? accountId}'
        : (status?.label ?? accountId);

    return Container(
      key: ValueKey('for-ai-router-priority-row-$index'),
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      decoration: BoxDecoration(
        color: isActiveRoute
            ? const Color(0xFF1B7F4B).withValues(alpha: 0.05)
            : Theme.of(context).colorScheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isActiveRoute
              ? const Color(0xFF1B7F4B).withValues(alpha: 0.35)
              : Theme.of(context).colorScheme.outlineVariant,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          if (canReorder)
            ReorderableDragStartListener(
              index: index,
              child: Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Icon(
                  Icons.drag_handle,
                  key: ValueKey('for-ai-router-priority-drag-$index'),
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
            ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: isActiveRoute
                            ? const Color(0xFF1B7F4B)
                            : Theme.of(context).colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '${index + 1}순위',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: isActiveRoute
                              ? Colors.white
                              : Theme.of(
                                  context,
                                ).colorScheme.onSecondaryContainer,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        displayTitle,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                if (modelName != null && modelName.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  SelectableText(
                    accountId,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ] else if (status?.label != null &&
                    status!.label != accountId) ...<Widget>[
                  const SizedBox(height: 2),
                  SelectableText(
                    accountId,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Container(
                      key: ValueKey('for-ai-router-account-status-$index'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: avail.color.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        avail.label,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: avail.color,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      quotaLabel,
                      key: ValueKey('for-ai-router-account-quota-$index'),
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                if (status?.failureReason != null &&
                    status!.failureReason!.isNotEmpty &&
                    status.failureReason != status.availability) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    '사유: ${status.failureReason}',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: const Color(0xFFB3261E),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (canReorder)
            Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                IconButton(
                  key: ValueKey('for-ai-router-priority-up-$index'),
                  tooltip: '위로',
                  visualDensity: VisualDensity.compact,
                  onPressed: _routerBusy || index == 0
                      ? null
                      : () => _moveRouterAccount(index, -1),
                  icon: const Icon(Icons.arrow_upward, size: 18),
                ),
                IconButton(
                  key: ValueKey('for-ai-router-priority-down-$index'),
                  tooltip: '아래로',
                  visualDensity: VisualDensity.compact,
                  onPressed: _routerBusy || index == totalCount - 1
                      ? null
                      : () => _moveRouterAccount(index, 1),
                  icon: const Icon(Icons.arrow_downward, size: 18),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _routerPriorityCard() {
    final snapshot = _routerPriority;
    final statusMap = _buildAccountStatusMap(snapshot);
    final orderedIds = snapshot != null
        ? snapshot.accountIds
        : _localChainAccounts.map((a) => a.id).toList(growable: false);
    final thresholdPercent =
        snapshot?.thresholdPercent ?? _localThresholdPercent;
    final canReorder =
        snapshot != null && snapshot.isCloudCurrent && !_routerBusy;

    String? firstEligibleId;
    for (final id in orderedIds) {
      if (_describeAvailability(statusMap[id], thresholdPercent).eligible) {
        firstEligibleId = id;
        break;
      }
    }

    return Card(
      key: const ValueKey('for-ai-router-priority-card'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'AI Router 모델 · 계정 우선순위',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                if (!_isMobilePlatform && !_showAiebEndpointEditor)
                  IconButton(
                    key: const ValueKey('for-ai-aieb-endpoint-toggle'),
                    tooltip: _configuredAiebEndpoint != null
                        ? 'aieb 주소: $_configuredAiebEndpoint'
                        : '모바일/원격 aieb 라우터 주소 설정',
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        setState(() => _showAiebEndpointEditor = true),
                    icon: Icon(
                      Icons.link_rounded,
                      size: 18,
                      color: _configuredAiebEndpoint != null
                          ? const Color(0xFF1B7F4B)
                          : null,
                    ),
                  ),
                if (_priorityEdited)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFD49B28).withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '저장 전',
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: const Color(0xFF8A5A00),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              snapshot == null
                  ? (_localChainAccounts.isNotEmpty
                        ? '로컬 계정 체인 상태 (읽기 전용${_localChainRevision != null ? ' · rev $_localChainRevision' : ''}) · 로그인 후 Cloud 우선순위를 편집할 수 있습니다.'
                        : 'Blue Cloud에 저장된 모델·계정 순서를 불러와 편집합니다.')
                  : snapshot.isCloudCurrent
                  ? 'Cloud 최신본 · rev ${snapshot.revision}${_localChainRevision != null ? ' · 로컬 체인 rev $_localChainRevision' : ''}${thresholdPercent != null ? ' · 임계치 ${thresholdPercent.round()}%' : ''}'
                  : '기기에 저장된 캐시 · 오프라인 상태에서는 저장할 수 없습니다.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            _buildChainSummaryBanner(
              orderedIds: orderedIds,
              statusMap: statusMap,
              thresholdPercent: thresholdPercent,
            ),
            if (orderedIds.isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              if (canReorder)
                ReorderableListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  buildDefaultDragHandles: false,
                  itemCount: orderedIds.length,
                  onReorderItem: _reorderRouterAccounts,
                  itemBuilder: (context, index) {
                    final id = orderedIds[index];
                    return _buildPriorityRow(
                      index: index,
                      totalCount: orderedIds.length,
                      accountId: id,
                      status: statusMap[id],
                      thresholdPercent: thresholdPercent,
                      isActiveRoute: id == firstEligibleId,
                      canReorder: true,
                    );
                  },
                )
              else
                Column(
                  children: <Widget>[
                    for (var index = 0; index < orderedIds.length; index++)
                      _buildPriorityRow(
                        index: index,
                        totalCount: orderedIds.length,
                        accountId: orderedIds[index],
                        status: statusMap[orderedIds[index]],
                        thresholdPercent: thresholdPercent,
                        isActiveRoute: orderedIds[index] == firstEligibleId,
                        canReorder: false,
                      ),
                  ],
                ),
            ],
            if (_conflictServerPriority != null) ...<Widget>[
              const SizedBox(height: 10),
              Container(
                key: const ValueKey('for-ai-router-priority-conflict'),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFFB3261E).withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: const Color(0xFFB3261E).withValues(alpha: 0.25),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text(
                      '우선순위 충돌 (서버 rev ${_conflictServerPriority!.revision})',
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: const Color(0xFF8C1D18),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '서버 순서: ${_conflictServerPriority!.accountIds.join(' → ')}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        OutlinedButton(
                          key: const ValueKey(
                            'for-ai-router-priority-apply-server',
                          ),
                          onPressed: _routerBusy
                              ? null
                              : () {
                                  setState(() {
                                    _routerPriority = _conflictServerPriority;
                                    _conflictServerPriority = null;
                                    _priorityEdited = false;
                                  });
                                },
                          child: const Text('서버 순서 적용'),
                        ),
                        FilledButton(
                          key: const ValueKey(
                            'for-ai-router-priority-retry-local',
                          ),
                          onPressed: _routerBusy
                              ? null
                              : () => _saveRouterPriority(
                                  expectedRevisionOverride:
                                      _conflictServerPriority!.revision,
                                ),
                          child: Text(
                            '내 순서로 다시 저장 (rev ${_conflictServerPriority!.revision})',
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 8),
            if (_showAiebEndpointEditor || _isMobilePlatform)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    TextField(
                      key: const ValueKey('for-ai-aieb-endpoint-input'),
                      controller: _aiebEndpointController,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      enabled: !_saving && !_routerBusy,
                      decoration: const InputDecoration(
                        labelText: 'AI Account Router (aieb) 주소',
                        hintText: '예: http://192.168.0.10:18880',
                        helperText: '모바일(iOS)에서 로컬/LAN/터널 aieb 체인을 조회할 때 사용합니다.',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerRight,
                      child: OutlinedButton(
                        key: const ValueKey('for-ai-aieb-endpoint-save'),
                        onPressed: _saving || _routerBusy
                            ? null
                            : _saveAiebEndpoint,
                        child: const Text('주소 저장 · 조회'),
                      ),
                    ),
                  ],
                ),
              ),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              children: <Widget>[
                OutlinedButton(
                  key: const ValueKey('for-ai-router-priority-refresh'),
                  onPressed:
                      _routerBusy ||
                          (_accountId == null &&
                              widget.accountChainLoader == null &&
                              !_isDesktopPlatform &&
                              _configuredAiebEndpoint == null)
                      ? null
                      : () => _accountId != null
                            ? _loadRouterPriority()
                            : _refreshLocalAccountChain(),
                  child: const Text('불러오기'),
                ),
                FilledButton(
                  key: const ValueKey('for-ai-router-priority-save'),
                  onPressed:
                      _routerBusy ||
                          snapshot == null ||
                          !snapshot.isCloudCurrent ||
                          _conflictServerPriority != null
                      ? null
                      : () => _saveRouterPriority(),
                  child: const Text('순서 저장'),
                ),
              ],
            ),
            if (_routerBusy) const LinearProgressIndicator(),
          ],
        ),
      ),
    );
  }

  Widget _modelDropdown({
    required String keyName,
    required String label,
    required String value,
    required ValueChanged<String?> onChanged,
  }) => DropdownButtonFormField<String>(
    key: ValueKey(keyName),
    initialValue: value,
    decoration: InputDecoration(labelText: label),
    items: <DropdownMenuItem<String>>[
      ...kAntigravityModelCatalog.map(
        (model) => DropdownMenuItem(
          value: model,
          enabled: isForAiOnlyChatModelSupported(model),
          child: Text(
            isForAiOnlyChatModelSupported(model)
                ? model
                : '$model · Only Chat 라우팅 미지원',
          ),
        ),
      ),
      ..._routerModelOptions
          .where((option) => !isForAiStaticRouterModelId(option.modelId))
          .map(
            (option) => DropdownMenuItem(
              value: option.modelId,
              child: Text(option.label),
            ),
          ),
      ..._settings.routerModelEffortLevels.keys
          .where(
            (model) =>
                !kAntigravityModelCatalog.contains(model) &&
                !isForAiStaticRouterModelId(model) &&
                !_routerModelOptions.any((option) => option.modelId == model),
          )
          .map((model) => DropdownMenuItem(value: model, child: Text(model))),
    ],
    onChanged: _saving ? null : onChanged,
  );

  bool _supportsEffort(String model) =>
      supportsForAiModelEffort(model) ||
      (_routerModelOptions
              .where((option) => option.modelId == model)
              .any((option) => option.effortLevels.isNotEmpty) ||
          _settings.routerModelEffortLevels[model]?.isNotEmpty == true);

  List<String> _effortsFor(String model) {
    for (final option in _routerModelOptions) {
      if (option.modelId == model && option.effortLevels.isNotEmpty) {
        return option.effortLevels;
      }
    }
    return _settings.routerModelEffortLevels[model] ??
        (supportsForAiModelEffort(model)
            ? kForAiModelEffortLevels
            : const <String>[]);
  }

  String _normalizeEffortForModel(String model, String currentEffort) {
    final efforts = _effortsFor(model);
    if (efforts.isEmpty || efforts.contains(currentEffort)) {
      return currentEffort;
    }
    return efforts.contains('medium') ? 'medium' : efforts.first;
  }

  Widget _effortDropdown({
    required String keyName,
    required String label,
    required String value,
    required List<String> efforts,
    required bool enabled,
    required ValueChanged<String?> onChanged,
  }) => DropdownButtonFormField<String>(
    key: ValueKey(keyName),
    initialValue: efforts.contains(value)
        ? value
        : (efforts.isNotEmpty ? efforts.first : null),
    decoration: InputDecoration(labelText: label),
    items: efforts
        .map((effort) => DropdownMenuItem(value: effort, child: Text(effort)))
        .toList(growable: false),
    onChanged: _saving || !enabled ? null : onChanged,
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('AI 모델 · 코딩 난이도')),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : ListView(
            padding: const EdgeInsets.all(20),
            children: <Widget>[
              Text(
                _accountId == null
                    ? '로그아웃 상태 · 이 기기의 설정으로 저장'
                    : 'Blue Cloud 계정별 설정으로 이 기기에 저장',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              const Text(
                '자동 우선순위는 AI Router 경로를 사용합니다. 계정 순서는 아래에서 Blue Cloud로 불러와 저장할 수 있습니다. '
                'GPT-6 Luna를 직접 고르면 해당 모델 ID를 고정 전송합니다. 모델과 난이도 선택은 계정별 기기 설정입니다.',
              ),
              const SizedBox(height: 16),
              _routerPriorityCard(),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Text(
                        '기본 모델 설정',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 12),
                      _modelDropdown(
                        keyName: 'for-ai-default-model',
                        label: '기본 모델',
                        value: _settings.defaultModel,
                        onChanged: (value) {
                          if (value != null) {
                            unawaited(
                              _save(
                                _settings.copyWith(
                                  defaultModel: value,
                                  defaultEffort: _normalizeEffortForModel(
                                    value,
                                    _settings.defaultEffort,
                                  ),
                                ),
                              ),
                            );
                          }
                        },
                      ),
                      const SizedBox(height: 12),
                      _effortDropdown(
                        keyName: 'for-ai-default-effort',
                        label: '코딩 난이도',
                        value: _settings.defaultEffort,
                        efforts: _effortsFor(_settings.defaultModel),
                        enabled: _supportsEffort(_settings.defaultModel),
                        onChanged: (value) {
                          if (value != null) {
                            unawaited(
                              _save(_settings.copyWith(defaultEffort: value)),
                            );
                          }
                        },
                      ),
                    ],
                  ),
                ),
              ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      SwitchListTile.adaptive(
                        key: const ValueKey('for-ai-special-scenario-enabled'),
                        contentPadding: EdgeInsets.zero,
                        value: _settings.enableSpecialScenario,
                        onChanged: _saving
                            ? null
                            : (value) => unawaited(
                                _save(
                                  _settings.copyWith(
                                    enableSpecialScenario: value,
                                  ),
                                ),
                              ),
                        title: const Text('10회 중 1회 특수 시나리오'),
                        subtitle: const Text('특수 시나리오용 모델과 난이도를 따로 저장합니다.'),
                      ),
                      if (_settings.enableSpecialScenario) ...<Widget>[
                        const SizedBox(height: 8),
                        _modelDropdown(
                          keyName: 'for-ai-special-model',
                          label: '특수 시나리오 모델',
                          value: _settings.specialScenarioModel,
                          onChanged: (value) {
                            if (value != null) {
                              unawaited(
                                _save(
                                  _settings.copyWith(
                                    specialScenarioModel: value,
                                    specialScenarioEffort:
                                        _normalizeEffortForModel(
                                          value,
                                          _settings.specialScenarioEffort,
                                        ),
                                  ),
                                ),
                              );
                            }
                          },
                        ),
                        const SizedBox(height: 12),
                        _effortDropdown(
                          keyName: 'for-ai-special-effort',
                          label: '특수 시나리오 난이도',
                          value: _settings.specialScenarioEffort,
                          efforts: _effortsFor(_settings.specialScenarioModel),
                          enabled: _supportsEffort(
                            _settings.specialScenarioModel,
                          ),
                          onChanged: (value) {
                            if (value != null) {
                              unawaited(
                                _save(
                                  _settings.copyWith(
                                    specialScenarioEffort: value,
                                  ),
                                ),
                              );
                            }
                          },
                        ),
                        const SizedBox(height: 8),
                      ],
                    ],
                  ),
                ),
              ),
              Card(
                key: const ValueKey('for-ai-router-policy-card'),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      SwitchListTile.adaptive(
                        key: const ValueKey('for-ai-router-fallback-enabled'),
                        contentPadding: EdgeInsets.zero,
                        value: _settings.enableAccountFallback,
                        onChanged: _saving
                            ? null
                            : (value) => unawaited(
                                _save(
                                  _settings.copyWith(
                                    enableAccountFallback: value,
                                  ),
                                ),
                              ),
                        title: const Text('계정 오류 시 다음 순위 자동 fallback'),
                        subtitle: const Text(
                          '상위 계정이 인증 필요·할당량 부족일 때 다음 가용 계정으로 자동 전환합니다.',
                        ),
                      ),
                      SwitchListTile.adaptive(
                        key: const ValueKey('for-ai-router-auto-recover'),
                        contentPadding: EdgeInsets.zero,
                        value: _settings.autoRecoverPrimaryAccount,
                        onChanged: _saving
                            ? null
                            : (value) => unawaited(
                                _save(
                                  _settings.copyWith(
                                    autoRecoverPrimaryAccount: value,
                                  ),
                                ),
                              ),
                        title: const Text('상위 계정 정상화 시 자동 복귀'),
                        subtitle: const Text(
                          'fallback 상태에서 상위 계정 가용성이 회복되면 실행 전 자동으로 복귀합니다.',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_saving)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Center(child: LinearProgressIndicator()),
                ),
            ],
          ),
  );
}
