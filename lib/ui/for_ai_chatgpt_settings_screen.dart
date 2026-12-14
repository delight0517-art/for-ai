import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/for_ai_chatgpt_service.dart';

class ForAiChatGptSettingsScreen extends StatefulWidget {
  const ForAiChatGptSettingsScreen({super.key});

  @override
  State<ForAiChatGptSettingsScreen> createState() =>
      _ForAiChatGptSettingsScreenState();
}

class _ForAiChatGptSettingsScreenState
    extends State<ForAiChatGptSettingsScreen> {
  static const _service = ForAiChatGptService();
  bool _loading = true;
  bool _busy = false;
  bool _connected = false;
  String? _email;
  Map<String, Object?> _usage = const <String, Object?>{};

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final connected = await _service.isConnected();
    final email = await _service.accountEmail();
    final usage = await _service.localUsage();
    if (!mounted) return;
    setState(() {
      _connected = connected;
      _email = email;
      _usage = usage;
      _loading = false;
    });
  }

  Future<void> _connect() async {
    setState(() => _busy = true);
    try {
      await _service.signIn();
      await _reload();
      if (mounted && _connected) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('ChatGPT 플랜이 연결됐어요.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error.toString().replaceFirst('Bad state: ', '')),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _disconnect() async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('ChatGPT 연결을 끊을까요?'),
        content: const Text(
          '이 기기의 로그인 토큰을 지우고 OpenAI 연결 해제를 요청합니다. 저장된 음성 노트는 유지돼요.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('연결 해제'),
          ),
        ],
      ),
    );
    if (accepted != true) return;
    setState(() => _busy = true);
    await _service.disconnect();
    await _reload();
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _openUsage() async {
    final uri = Uri.parse('https://chatgpt.com/settings/usage');
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication) &&
        mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('ChatGPT 사용량 설정을 열지 못했어요.')));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('ChatGPT 연결')),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : ListView(
            padding: const EdgeInsets.all(20),
            children: <Widget>[
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          const Icon(Icons.auto_awesome, size: 26),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              _connected
                                  ? 'ChatGPT 플랜 연결됨'
                                  : '내 ChatGPT 플랜 사용하기',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                          if (_connected)
                            const Icon(Icons.check_circle, color: Colors.green),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        _connected
                            ? _email ?? '연결된 계정'
                            : '개발자 API 키 없이, 이 기기에서 로그인해 허용한 ChatGPT 플랜으로 선택한 음성 기록을 다듬어요.',
                      ),
                      if (!_connected) ...<Widget>[
                        const SizedBox(height: 14),
                        FilledButton.icon(
                          onPressed: _busy ? null : _connect,
                          icon: _busy
                              ? const SizedBox.square(
                                  dimension: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.login),
                          label: const Text('Continue with ChatGPT'),
                        ),
                      ] else ...<Widget>[
                        const SizedBox(height: 12),
                        Text('이 기기에서 완료한 교정 ${_usage['count'] ?? 0}회'),
                        TextButton.icon(
                          onPressed: _openUsage,
                          icon: const Icon(Icons.open_in_new),
                          label: const Text('ChatGPT 사용량 관리'),
                        ),
                        TextButton(
                          onPressed: _busy ? null : _disconnect,
                          child: const Text('이 기기에서 연결 해제'),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              const Card(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    '음성 원본과 노트는 이 기기에 남아요. 사용자가 “GPT로 다듬기”를 선택한 노트 텍스트만 OpenAI로 직접 전송되고, 오디오·다른 노트·BlueCloud 인증 정보는 보내지 않아요. ChatGPT 대화 기록에도 저장하지 않도록 요청합니다.',
                    style: TextStyle(height: 1.45),
                  ),
                ),
              ),
            ],
          ),
  );
}
