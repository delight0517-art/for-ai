import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../services/for_ai_onlychat_bridge.dart';
import '../services/for_ai_os_parity_service.dart';

const forAiMacSetupPrompt =
    '''이 Mac의 For AI 피드백을 Only Chat 작업 큐에 연결하고 현재 상태를 검증해 주세요.
원본: ~/.for-ai/repo
플러그인 소스: ~/.for-ai/repo/tools/for-ai-connector
1. 기존 앱/소스/소유권과 허용 프로젝트를 먼저 확인하고 변경을 보존하세요.
2. Only Chat 소스의 인증된 POST /api/forai-feedback/ingest 수신 경로와 실행 중인 로컬 서버를 확인하세요.
3. 기존 For AI 연결 플러그인과 tools/for-ai-bridge/for_ai_onlychat_sync.py를 재사용하고, 연결 토큰을 OS 보안 저장소에 저장하세요.
4. For AI와 Detox의 고정 프로젝트 범위, 피드백 ID 중복 방지, Only Chat 상태 회신, 사용자 중지 처리를 검증하세요. 비밀번호나 API 키를 채팅에 요청하거나 출력하지 마세요.''';

class ForAiConnectorScreen extends StatefulWidget {
  final ForAiOnlyChatBridge? bridge;

  const ForAiConnectorScreen({super.key, this.bridge});

  @override
  State<ForAiConnectorScreen> createState() => _ForAiConnectorScreenState();
}

class _ForAiConnectorScreenState extends State<ForAiConnectorScreen> {
  late final ForAiOnlyChatBridge _bridge = widget.bridge ?? ForAiOnlyChatBridge();
  final ForAiOsParityService _parityService = ForAiOsParityService();
  final TextEditingController _tokenController = TextEditingController();

  Map<String, dynamic>? _status;
  String? _error;
  String? _code;
  bool _busy = false;
  bool _forAi = true;
  bool _detox = true;
  bool _errandRadar = true;
  Timer? _refresh;

  OnlyChatRuntimeEndpoint? _loopbackEndpoint;
  OnlyChatFeedbackStatus? _loopbackStatus;
  bool _hasSavedToken = false;
  String? _loopbackMessage;
  List<ForAiOsParityItem> _parityItems = [];

  @override
  void initState() {
    super.initState();
    unawaited(_loadLoopbackAndParity());
    if (Platform.isMacOS) {
      unawaited(_load());
      _refresh = Timer.periodic(const Duration(seconds: 5), (_) => _load());
    } else if (Platform.isWindows) {
      _refresh = Timer.periodic(
        const Duration(seconds: 8),
        (_) => unawaited(_loadLoopbackAndParity()),
      );
    }
  }

  @override
  void dispose() {
    _refresh?.cancel();
    _tokenController.dispose();
    super.dispose();
  }

  Future<void> _loadLoopbackAndParity() async {
    final endpoint = await _bridge.discoverEndpoint();
    final savedToken = await _bridge.readIngressToken();
    final status = await _bridge.fetchStatus();
    final parity = await _parityService.loadRegistry();
    if (!mounted) return;
    setState(() {
      _loopbackEndpoint = endpoint;
      _hasSavedToken = savedToken != null && savedToken.isNotEmpty;
      _loopbackStatus = status;
      _parityItems = parity;
    });
  }

  Future<void> _saveToken() async {
    final raw = _tokenController.text.trim();
    if (raw.isEmpty) return;
    setState(() => _busy = true);
    try {
      await _bridge.saveIngressToken(raw);
      _tokenController.clear();
      if (!mounted) return;
      setState(() {
        _hasSavedToken = true;
        _loopbackMessage = 'OnlyChat 수신 토큰을 OS 보안 저장소에 안전하게 저장했습니다.';
      });
      await _loadLoopbackAndParity();
    } catch (e) {
      if (!mounted) return;
      setState(() => _loopbackMessage = '토큰 저장 실패: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _controlOnlyChatTask(Map<String, dynamic> task, String action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _bridge.controlTask(task['feedbackId'].toString(), action);
      await _loadLoopbackAndParity();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(action == 'pause' ? '작업을 안전한 지점에서 일시중지합니다.' : '저장된 세션부터 작업을 재개합니다.'),
        ));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('작업 제어 실패: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<Map<String, dynamic>> _request(
    String command, [
    Map<String, dynamic>? body,
  ]) async {
    final support = await getApplicationSupportDirectory();
    final config =
        jsonDecode(
              await File(
                '${support.path}/Connector/connection.json',
              ).readAsString(),
            )
            as Map;
    final uri = Uri.parse('http://127.0.0.1:49637/$command');
    final headers = {
      'Authorization': 'Bearer ${config['uiToken']}',
      'Content-Type': 'application/json',
    };
    final response =
        await (body == null
                ? http.get(uri, headers: headers)
                : http.post(uri, headers: headers, body: jsonEncode(body)))
            .timeout(const Duration(seconds: 8));
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    if (response.statusCode != 200) {
      throw StateError(data['error'] as String? ?? 'Mac 연결 도구에 연결하지 못했어요.');
    }
    return data;
  }

  Future<void> _load() async {
    try {
      final status = await _request('status');
      if (mounted) {
        setState(() {
          _status = status;
          _error = null;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _error =
              'Mac 수신 도구(49637)에 연결되지 않았습니다. 위 로컬 OnlyChat 연결 또는 Mac 커넥터를 확인하세요.',
        );
      }
    }
  }

  Future<void> _action(String command) async {
    setState(() => _busy = true);
    try {
      final result = await _request(
        command,
        command == 'code'
            ? {
                'scopes': [
                  if (_forAi) 'for_ai',
                  if (_detox) 'detox',
                  if (_errandRadar) 'errand_radar',
                ],
              }
            : {},
      );
      if (mounted && command == 'code') {
        setState(() => _code = result['code'] as String?);
      }
      await _load();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Color _parityColor(String status) {
    switch (status) {
      case 'implemented':
        return const Color(0xFF16A34A);
      case 'pending':
        return const Color(0xFFD97706);
      case 'needs_verification':
        return const Color(0xFF2563EB);
      default:
        return const Color(0xFF64748B);
    }
  }

  String _parityLabel(String status) {
    switch (status) {
      case 'implemented':
        return '구현 완료';
      case 'pending':
        return '적용 대기';
      case 'needs_verification':
        return '검증 필요';
      default:
        return '미지원';
    }
  }

  @override
  Widget build(BuildContext context) {
    final mac = Platform.isMacOS;
    final win = Platform.isWindows;
    final paired = _status?['paired'] == true;
    final enabled = _status?['enabled'] == true;
    final requests = (_status?['requests'] as List?) ?? [];
    final st = _loopbackStatus;

    return Scaffold(
      appBar: AppBar(
        title: Text(win ? 'Windows · Only Chat 연결' : 'Mac · Only Chat 연결'),
        actions: [
          IconButton(
            onPressed: _busy
                ? null
                : () {
                    unawaited(_loadLoopbackAndParity());
                    if (mac) unawaited(_load());
                  },
            icon: const Icon(Icons.refresh),
            tooltip: '연결 상태 새로고침',
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text(
            win ? 'Windows For AI ↔ Only Chat\n실시간 자동 연동' : '휴대폰·Mac의 요청을\nOnly Chat 작업으로',
            style: Theme.of(context).textTheme.headlineMedium,
          ),
          const SizedBox(height: 12),
          const Text(
            'For AI 노트와 교차 기기 전달함(Blue Cloud)을 Only Chat의 토큰 인증 Loopback 수신 경로(/api/forai-feedback/ingest)에 직접 연결합니다.',
          ),
          const SizedBox(height: 20),

          // Cross-platform OnlyChat Loopback Bridge Card (Windows & Mac)
          Card(
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: Theme.of(context).dividerColor),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        st?.reachable == true
                            ? Icons.check_circle
                            : Icons.link_off,
                        color: st?.reachable == true
                            ? const Color(0xFF16A34A)
                            : const Color(0xFFD97706),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          st?.reachable == true
                              ? '로컬 OnlyChat 연결됨 (${_loopbackEndpoint?.url ?? ''})'
                              : '로컬 OnlyChat 대기 중 (endpoint.json 탐색)',
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 15,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    st?.reachable == true
                        ? '자동 시작: ${st!.enabled ? "켜짐" : "꺼짐"} · 대기 피드백 ${st.pendingCount}건 (임계치 ${st.threshold}) · 실행 슬롯 ${st.availableSlots ?? "?"}/${st.maxSlots ?? "?"}'
                        : (st?.error ?? 'Only Chat 앱을 실행하면 자동으로 연결 주소를 감지합니다.'),
                    style: const TextStyle(fontSize: 12.5),
                  ),
                  if (st != null && st.tasks.isNotEmpty) ...[
                    const Divider(height: 24),
                    const Text('Only Chat 자동 작업', style: TextStyle(fontWeight: FontWeight.w700)),
                    for (final task in st.tasks)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(task['project']?.toString() ?? 'For AI'),
                        subtitle: Text(task['status'] == 'running'
                            ? '실행 중 · 일시중지는 안전한 작업 단위가 끝난 뒤 적용됩니다.'
                            : task['status'] == 'paused' ? '일시중지됨 · 저장된 지점에서 재개 가능' : '대기 중'),
                        trailing: task['status'] == 'paused'
                            ? OutlinedButton.icon(
                                onPressed: _busy ? null : () => _controlOnlyChatTask(task, 'resume'),
                                icon: const Icon(Icons.play_arrow), label: const Text('재개'))
                            : OutlinedButton.icon(
                                onPressed: _busy ? null : () => _controlOnlyChatTask(task, 'pause'),
                                icon: const Icon(Icons.pause), label: const Text('일시중지')),
                      ),
                  ],
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _tokenController,
                          obscureText: true,
                          decoration: InputDecoration(
                            labelText: _hasSavedToken
                                ? 'OnlyChat 수신 토큰 (OS 보안 저장소에 저장됨 · 재설정 시 입력)'
                                : 'OnlyChat 수신 토큰 (ocf_...)',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      FilledButton(
                        onPressed: _busy ? null : _saveToken,
                        child: const Text('토큰 저장'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _busy ? null : _loadLoopbackAndParity,
                        icon: const Icon(Icons.sync, size: 16),
                        label: const Text('연결 상태 확인'),
                      ),
                      if (_hasSavedToken)
                        TextButton(
                          onPressed: _busy
                              ? null
                              : () async {
                                  await _bridge.clearIngressToken();
                                  await _loadLoopbackAndParity();
                                },
                          child: const Text('저장 토큰 삭제'),
                        ),
                    ],
                  ),
                  if (_loopbackMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _loopbackMessage!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF168A76),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          const SizedBox(height: 24),
          Text(
            'Mac ↔ Windows 기능 호환 상태 (OS Parity)',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 8),
          for (final item in _parityItems)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(color: Theme.of(context).dividerColor),
              ),
              child: ListTile(
                dense: true,
                title: Text(
                  item.title,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  '${item.sourceOs} → ${item.targetOs} · v${item.version}${item.notes.isNotEmpty ? ' · ${item.notes}' : ''}',
                ),
                trailing: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: _parityColor(item.status).withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    _parityLabel(item.status),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: _parityColor(item.status),
                    ),
                  ),
                ),
              ),
            ),

          if (mac) ...[
            const Divider(height: 36),
            Text(
              paired
                  ? (enabled ? 'Mac 로컬 커넥터: 연결됨 · 자동 수신 중' : 'Mac 로컬 커넥터: 연결됨 · 자동 수신 꺼짐')
                  : 'Mac 로컬 커넥터 대기 (49637)',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            CheckboxListTile(
              value: _forAi,
              onChanged: _busy ? null : (v) => setState(() => _forAi = v!),
              title: const Text('For AI 프로젝트 허용'),
            ),
            CheckboxListTile(
              value: _detox,
              onChanged: _busy ? null : (v) => setState(() => _detox = v!),
              title: const Text('Detox 프로젝트 허용'),
            ),
            CheckboxListTile(
              value: _errandRadar,
              onChanged: _busy ? null : (v) => setState(() => _errandRadar = v!),
              title: const Text('챙겨줘 (Errand Radar) 프로젝트 허용'),
            ),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                FilledButton(
                  onPressed: _busy || (!_forAi && !_detox && !_errandRadar)
                      ? null
                      : () => _action('code'),
                  child: const Text('연결 코드 만들기'),
                ),
                if (paired)
                  FilledButton.tonal(
                    onPressed: _busy
                        ? null
                        : () => _action(enabled ? 'pause' : 'enable'),
                    child: Text(enabled ? '자동 수신 중지' : '자동 수신 켜기'),
                  ),
                if (paired)
                  OutlinedButton(
                    onPressed: _busy ? null : () => _action('scan'),
                    child: const Text('지금 수신 확인'),
                  ),
                if (paired)
                  TextButton(
                    onPressed: _busy ? null : () => _action('disconnect'),
                    child: const Text('연결 해제'),
                  ),
              ],
            ),
            if (_code != null) ...[
              const SizedBox(height: 16),
              SelectableText('\$for-ai-connect $_code'),
              TextButton.icon(
                onPressed: () => Clipboard.setData(
                  ClipboardData(text: '\$for-ai-connect $_code'),
                ),
                icon: const Icon(Icons.copy),
                label: const Text('For AI 페어링 문구 복사'),
              ),
            ],
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            if (requests.isNotEmpty) ...[
              const Divider(height: 24),
              const Text('Mac 커넥터 요청 내역'),
              for (final raw in requests)
                Builder(
                  builder: (context) {
                    final row = raw as Map;
                    return ListTile(
                      title: Text(
                        row['preview'] as String? ?? row['id'] as String,
                      ),
                      subtitle: Text(row['status']?.toString() ?? ''),
                    );
                  },
                ),
            ],
          ],
          const SizedBox(height: 16),
          TextButton.icon(
            onPressed: () => Clipboard.setData(
              const ClipboardData(text: forAiMacSetupPrompt),
            ),
            icon: const Icon(Icons.copy),
            label: const Text('크로스 플랫폼 연결 안내 복사'),
          ),
        ],
      ),
    );
  }
}
