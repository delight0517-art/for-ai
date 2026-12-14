import 'package:flutter/material.dart';

import '../services/for_ai_risesync_history_service.dart';

class ForAiRiseSyncHistoryScreen extends StatefulWidget {
  const ForAiRiseSyncHistoryScreen({super.key});

  @override
  State<ForAiRiseSyncHistoryScreen> createState() =>
      _ForAiRiseSyncHistoryScreenState();
}

class _ForAiRiseSyncHistoryScreenState
    extends State<ForAiRiseSyncHistoryScreen> {
  final _service = ForAiRiseSyncHistoryService();
  late Future<List<Map<String, dynamic>>> _history;
  late Future<ForAiRiseSyncRemoteState> _remoteState;
  bool _requesting = false;

  @override
  void initState() {
    super.initState();
    _history = _service.loadMine();
    _remoteState = _service.loadRemoteState();
  }

  void _reload() => setState(() {
    _history = _service.loadMine();
    _remoteState = _service.loadRemoteState();
  });

  Future<void> _setNapAlarmEnabled(bool enabled) async {
    setState(() => _requesting = true);
    try {
      await _service.requestNapAlarmEnabled(enabled);
      _reload();
    } catch (error) {
      if (!mounted) return;
      final message = error is ForAiRiseSyncHistoryException
          ? error.message
          : '원격 낮잠 알람 요청을 저장하지 못했어요.';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    } finally {
      if (mounted) setState(() => _requesting = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('RiseSync 수면 기록'),
      actions: [
        IconButton(
          tooltip: '새로고침',
          onPressed: _reload,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: Column(
      children: [
        FutureBuilder<ForAiRiseSyncRemoteState>(
          future: _remoteState,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const LinearProgressIndicator();
            }
            if (snapshot.hasError) {
              final message = snapshot.error is ForAiRiseSyncHistoryException
                  ? (snapshot.error as ForAiRiseSyncHistoryException).message
                  : 'RiseSync 설정을 불러오지 못했어요.';
              return Padding(
                padding: const EdgeInsets.all(16),
                child: Text(message, textAlign: TextAlign.center),
              );
            }
            final state = snapshot.data!;
            final selected = state.commandStatus == 'applied'
                ? (state.napAlarmsEnabled ??
                      state.requestedNapAlarmsEnabled ??
                      false)
                : (state.requestedNapAlarmsEnabled ??
                      state.napAlarmsEnabled ??
                      false);
            return Card(
              margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Column(
                children: [
                  SwitchListTile(
                    title: const Text('낮잠 알람 원격 설정'),
                    subtitle: Text(_napControlStatus(state)),
                    value: selected,
                    onChanged: _requesting
                        ? null
                        : (value) => _setNapAlarmEnabled(value),
                    secondary: _requesting
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.alarm),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Text(
                      '연결된 RiseSync 기기가 다음 동기화 때 적용해요. 켜려면 그 기기에 위치 항상 허용과 등록된 낮잠 장소·Wi-Fi 설정이 필요해요. 요청은 24시간 뒤 만료돼요.',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
        Expanded(
          child: FutureBuilder<List<Map<String, dynamic>>>(
            future: _history,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              if (snapshot.hasError) {
                final message = snapshot.error is ForAiRiseSyncHistoryException
                    ? (snapshot.error as ForAiRiseSyncHistoryException).message
                    : 'RiseSync 기록을 불러오지 못했어요.';
                return _HistoryMessage(message: message, onRetry: _reload);
              }
              final logs = snapshot.data ?? const [];
              return RefreshIndicator(
                onRefresh: () async {
                  final state = _service.loadRemoteState();
                  final history = _service.loadMine();
                  setState(() {
                    _remoteState = state;
                    _history = history;
                  });
                  try {
                    await Future.wait([state, history]);
                  } catch (_) {}
                },
                child: logs.isEmpty
                    ? ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        children: const [
                          SizedBox(height: 60),
                          _HistoryMessage(
                            message: '최근 3일 안에 동기화된 RiseSync 기록이 없어요.',
                          ),
                        ],
                      )
                    : ListView.separated(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.all(16),
                        itemCount: logs.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) =>
                            _RiseSyncLogCard(log: logs[index]),
                      ),
              );
            },
          ),
        ),
      ],
    ),
  );
}

String _napControlStatus(ForAiRiseSyncRemoteState state) {
  switch (state.commandStatus) {
    case 'applied':
      return state.napAlarmsEnabled == true
          ? 'RiseSync 기기에서 켜짐'
          : 'RiseSync 기기에서 꺼짐';
    case 'blocked_setup':
      return '켜기 거부됨 · 위치 권한과 낮잠 장소 설정을 확인해 주세요';
    case 'expired':
      return '요청 만료 · 다시 요청해 주세요';
    case 'invalid':
      return '요청 형식을 확인하지 못했어요 · 다시 요청해 주세요';
  }
  if (state.requestedNapAlarmsEnabled != null) {
    return state.requestedNapAlarmsEnabled == true
        ? '켜기 요청 대기 중'
        : '끄기 요청 대기 중';
  }
  if (state.napAlarmsEnabled == null) return '기기에서 상태를 아직 동기화하지 않았어요';
  return state.napAlarmsEnabled == true ? '현재 켜짐' : '현재 꺼짐';
}

class _RiseSyncLogCard extends StatelessWidget {
  const _RiseSyncLogCard({required this.log});

  final Map<String, dynamic> log;

  @override
  Widget build(BuildContext context) {
    final date = DateTime.tryParse(
      log['decidedAt']?.toString() ?? '',
    )?.toLocal();
    final napMinutes = log['napDurationMinutes'];
    final sleepStart = DateTime.tryParse(
      log['estimatedSleepStartAt']?.toString() ?? '',
    )?.toLocal();
    final fireDate = DateTime.tryParse(
      log['napFireDate']?.toString() ?? '',
    )?.toLocal();
    final alarms = log['alarmTimes'] is List
        ? (log['alarmTimes'] as List)
              .map((value) => DateTime.tryParse(value.toString())?.toLocal())
              .whereType<DateTime>()
              .toList()
        : const <DateTime>[];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              date == null ? '기록' : _formatDate(date),
              style: Theme.of(context).textTheme.titleSmall,
            ),
            if (log['decisionKind'] != null) Text('유형: ${log['decisionKind']}'),
            if (sleepStart != null)
              Text('예상 수면 시작: ${_formatDate(sleepStart)}'),
            if (alarms.isNotEmpty)
              Text('설정 알람: ${alarms.map(_formatDate).join(', ')}'),
            if (napMinutes is num) Text('낮잠: ${napMinutes.round()}분'),
            if (fireDate != null) Text('낮잠 알람: ${_formatDate(fireDate)}'),
            if (log['napWasCancelled'] == true) const Text('낮잠 알람이 취소됐어요.'),
            if (log['alarmScheduleErrorCode'] != null)
              Text('알람 예약 오류: ${log['alarmScheduleErrorCode']}'),
            if (log['firedSoundOutcome'] != null)
              Text('알람 소리 결과: ${log['firedSoundOutcome']}'),
          ],
        ),
      ),
    );
  }
}

String _formatDate(DateTime date) =>
    '${date.year}.${date.month.toString().padLeft(2, '0')}.${date.day.toString().padLeft(2, '0')} '
    '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';

class _HistoryMessage extends StatelessWidget {
  const _HistoryMessage({required this.message, this.onRetry});

  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          if (onRetry != null) ...[
            const SizedBox(height: 12),
            OutlinedButton(onPressed: onRetry, child: const Text('다시 시도')),
          ],
        ],
      ),
    ),
  );
}
