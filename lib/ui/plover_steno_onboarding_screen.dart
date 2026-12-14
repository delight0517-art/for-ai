import 'package:flutter/material.dart';

import '../services/for_ai_onlychat_bridge.dart';
import '../services/plover_steno_onboarding_course.dart';

/// Interactive beginner onboarding course screen for `plover_steno`:
/// Device Setup -> Home Position -> Checkpoint Map -> First Steno Word.
class PloverStenoOnboardingScreen extends StatefulWidget {
  const PloverStenoOnboardingScreen({
    super.key,
    this.bridge,
  });

  final ForAiOnlyChatBridge? bridge;

  @override
  State<PloverStenoOnboardingScreen> createState() =>
      _PloverStenoOnboardingScreenState();
}

class _PloverStenoOnboardingScreenState
    extends State<PloverStenoOnboardingScreen> {
  late final ForAiOnlyChatBridge _bridge = widget.bridge ?? ForAiOnlyChatBridge();
  final TextEditingController _inputController = TextEditingController();
  final TextEditingController _tutorController = TextEditingController();
  final ScrollController _chatScrollController = ScrollController();

  PloverStenoCourseProgress _progress = const PloverStenoCourseProgress();
  late String _activeCheckpointId =
      PloverStenoOnboardingCourse.checkpoints.first.id;
  bool _loading = true;
  bool _askingTutor = false;
  Map<String, dynamic>? _resolvedRoute;
  String? _feedbackMessage;
  bool _feedbackSuccess = false;
  final List<PloverStenoTutorMessage> _tutorMessages =
      <PloverStenoTutorMessage>[
    const PloverStenoTutorMessage(
      id: 'welcome',
      isUser: false,
      text:
          '안녕하세요! 속기 키보드(plover_steno) OnlyChat(8899)+aieb 저가형 튜터입니다.\n'
          '아래 [사용법 · 기능 · 설정] 가이드를 누르거나 질문을 입력하면 즉시 답변하고 OnlyChat으로 연동합니다.',
      checkpointId: 'cp-01-device-setup',
      category: '가이드',
      routeNote: '내장 튜터 준비 완료 · 저비용 모델 자동 라우팅',
    ),
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _inputController.dispose();
    _tutorController.dispose();
    _chatScrollController.dispose();
    super.dispose();
  }

  void _scrollChatToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScrollController.hasClients) return;
      _chatScrollController.jumpTo(
        _chatScrollController.position.maxScrollExtent,
      );
    });
  }

  Future<void> _load() async {
    final loaded = await PloverStenoOnboardingCourse.loadProgress();
    if (!mounted) return;
    setState(() {
      _progress = loaded;
      _activeCheckpointId = loaded.currentCheckpointId;
      _loading = false;
    });
    await _refreshTutorRoute();
  }

  Future<void> _refreshTutorRoute() async {
    try {
      final route = await _bridge.resolvePloverTutorRoute();
      if (!mounted) return;
      setState(() {
        _resolvedRoute = route;
      });
    } catch (_) {
      // Keep default offline low-cost profile fallback when OnlyChat is offline.
    }
  }

  String get _activeLowCostModelLabel {
    final model = _resolvedRoute?['selectedModel']?.toString();
    if (model != null && model.isNotEmpty) return model;
    final preferred =
        ForAiOnlyChatBridge.ploverTutorRoutingProfile['preferredModels']
            as List?;
    if (preferred != null && preferred.isNotEmpty) {
      return preferred.first.toString();
    }
    return 'qwen2.5:3b';
  }

  Future<void> _verifyCurrentInput() async {
    final res = PloverStenoOnboardingCourse.verifyInput(
      current: _progress,
      checkpointId: _activeCheckpointId,
      rawInput: _inputController.text,
    );
    await PloverStenoOnboardingCourse.saveProgress(res.progress);
    if (!mounted) return;
    setState(() {
      _progress = res.progress;
      _feedbackMessage = res.message;
      _feedbackSuccess = res.passed;
      if (res.passed) {
        _inputController.clear();
        if (res.nextCheckpointId != null) {
          _activeCheckpointId = res.nextCheckpointId!;
        }
      }
    });
  }

  Future<void> _resetCourse() async {
    final reset = await PloverStenoOnboardingCourse.resetProgress();
    if (!mounted) return;
    setState(() {
      _progress = reset;
      _activeCheckpointId = PloverStenoOnboardingCourse.checkpoints.first.id;
      _inputController.clear();
      _feedbackMessage = '온보딩 코스 진행도를 초기화했습니다.';
      _feedbackSuccess = true;
    });
  }

  Future<void> _askTutor(
    PloverStenoCheckpoint checkpoint, {
    String? presetQuestion,
    String category = '질의',
  }) async {
    final customQ = _tutorController.text.trim();
    final question =
        (presetQuestion != null && presetQuestion.trim().isNotEmpty)
            ? presetQuestion.trim()
            : (customQ.isEmpty ? checkpoint.tutorHint : customQ);
    final userMsg = PloverStenoTutorMessage(
      id: 'u-${DateTime.now().microsecondsSinceEpoch}',
      isUser: true,
      text: question,
      checkpointId: checkpoint.id,
      category: category,
    );
    setState(() {
      _askingTutor = true;
      _tutorMessages.add(userMsg);
      if (presetQuestion == null && customQ.isNotEmpty) {
        _tutorController.clear();
      }
    });
    _scrollChatToBottom();

    final instantReply = PloverStenoOnboardingCourse.buildInstantTutorReply(
      question: question,
      checkpoint: checkpoint,
      progress: _progress,
    );

    String routeNote;
    try {
      final receipt = await _bridge.sendPloverTutorQuery(
        question: question,
        checkpointId: checkpoint.id,
        context:
            'step=${checkpoint.order}/${PloverStenoOnboardingCourse.checkpoints.length}, '
            'protocol=${_progress.selectedProtocol}, '
            'completed=${_progress.completedCheckpointIds.join(",")}',
      );
      final selectedModel = receipt.selectedModel ?? _activeLowCostModelLabel;
      final routerTarget = receipt.routerTarget ?? 'aieb';
      routeNote =
          'OnlyChat(8899)+$routerTarget 저가형 튜터 전송 완료 '
          '(모델: $selectedModel, ${receipt.dispatchReason ?? "queued"})';
      if (mounted && receipt.selectedModel != null) {
        _resolvedRoute = <String, dynamic>{
          ...?_resolvedRoute,
          'connected': true,
          'routerTarget': routerTarget,
          'costTier': receipt.costTier ?? 'low_cost',
          'selectedModel': selectedModel,
        };
      }
    } catch (_) {
      routeNote =
          '내장 가이드 즉시 응답 (OnlyChat 8899 오프라인 폴백 · '
          '기본 라우팅: aieb/$_activeLowCostModelLabel)';
    }

    if (!mounted) return;
    setState(() {
      _tutorMessages.add(
        PloverStenoTutorMessage(
          id: 't-${DateTime.now().microsecondsSinceEpoch}',
          isUser: false,
          text: instantReply,
          checkpointId: checkpoint.id,
          category: category,
          routeNote: routeNote,
        ),
      );
      _askingTutor = false;
    });
    _scrollChatToBottom();
  }

  @override
  Widget build(BuildContext context) {
    final checkpoints = PloverStenoOnboardingCourse.checkpoints;
    final activeCp =
        PloverStenoOnboardingCourse.findById(_activeCheckpointId) ??
            checkpoints.first;

    return Scaffold(
      appBar: AppBar(
        title: const Text('속기 키보드(plover_steno) 온보딩 코스'),
        actions: <Widget>[
          TextButton.icon(
            onPressed: _resetCourse,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('초기화'),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: <Widget>[
                _buildProgressBanner(checkpoints.length),
                const SizedBox(height: 16),
                _buildCheckpointMap(checkpoints),
                const SizedBox(height: 16),
                _buildActiveCheckpointCard(activeCp),
                const SizedBox(height: 16),
                _buildTutorCard(activeCp),
              ],
            ),
    );
  }

  Widget _buildProgressBanner(int totalCount) {
    final completed = _progress.completedCount;
    final done = _progress.isCourseCompleted;
    return Card(
      color: done ? const Color(0xFFECFDF5) : const Color(0xFFF8FAFC),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  done ? Icons.emoji_events_rounded : Icons.keyboard_alt_rounded,
                  color: done ? const Color(0xFF059669) : const Color(0xFF2563EB),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    done
                        ? '입문자 온보딩 코스 완주 완료! (첫 단어: ${_progress.firstWordInput})'
                        : '입문자 체크포인트 진행률 ($completed / $totalCount)',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            LinearProgressIndicator(
              value: _progress.completionRatio,
              minHeight: 8,
              borderRadius: BorderRadius.circular(999),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCheckpointMap(List<PloverStenoCheckpoint> checkpoints) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: checkpoints.map((cp) {
        final isDone = _progress.isCompleted(cp.id);
        final isCurrent = cp.id == _activeCheckpointId;
        return ChoiceChip(
          selected: isCurrent,
          avatar: Icon(
            isDone
                ? Icons.check_circle_rounded
                : (isCurrent ? Icons.play_circle_fill : Icons.radio_button_unchecked),
            size: 18,
            color: isDone ? const Color(0xFF059669) : null,
          ),
          label: Text('${cp.order}. ${cp.title}'),
          onSelected: (_) {
            setState(() {
              _activeCheckpointId = cp.id;
              _feedbackMessage = null;
            });
          },
        );
      }).toList(),
    );
  }

  Widget _buildActiveCheckpointCard(PloverStenoCheckpoint cp) {
    final isDone = _progress.isCompleted(cp.id);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                CircleAvatar(
                  radius: 14,
                  backgroundColor: isDone
                      ? const Color(0xFF059669)
                      : const Color(0xFF2563EB),
                  child: Text(
                    '${cp.order}',
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        cp.title,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        cp.subtitle,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF64748B),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const Divider(height: 24),
            ...cp.guideSteps.map(
              (step) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(step, style: const TextStyle(fontSize: 13)),
              ),
            ),
            if (cp.mapTargets.isNotEmpty) ...<Widget>[
              const SizedBox(height: 10),
              const Text(
                '체크포인트 맵 달성 현황:',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: cp.mapTargets.map((target) {
                  final hit = _progress.verifiedMapTargets.contains(target);
                  return Chip(
                    avatar: Icon(
                      hit ? Icons.check_circle : Icons.circle_outlined,
                      size: 16,
                      color: hit ? const Color(0xFF059669) : null,
                    ),
                    label: Text(target),
                  );
                }).toList(),
              ),
            ],
            const SizedBox(height: 12),
            TextField(
              key: const Key('plover_onboarding_input'),
              controller: _inputController,
              decoration: InputDecoration(
                labelText: '검증 입력 (${cp.expectedDisplay})',
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              onSubmitted: (_) => _verifyCurrentInput(),
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                FilledButton.icon(
                  key: const Key('plover_onboarding_verify_btn'),
                  onPressed: _verifyCurrentInput,
                  icon: const Icon(Icons.verified_rounded, size: 18),
                  label: const Text('단계 검증하기'),
                ),
                const SizedBox(width: 8),
                Text(
                  '누적 시도: ${_progress.attemptCount}회',
                  style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                ),
              ],
            ),
            if (_feedbackMessage != null) ...<Widget>[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: _feedbackSuccess
                      ? const Color(0xFFECFDF5)
                      : const Color(0xFFFEF2F2),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  _feedbackMessage!,
                  style: TextStyle(
                    fontSize: 13,
                    color: _feedbackSuccess
                        ? const Color(0xFF065F46)
                        : const Color(0xFF991B1B),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTutorCard(PloverStenoCheckpoint cp) {
    return Card(
      key: const Key('plover_tutor_card'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Expanded(
                  child: Text(
                    '🤖 OnlyChat(8899) + aieb 튜터 채팅 & 시작 가이드',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                Container(
                  key: const Key('plover_tutor_route_badge'),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEFF6FF),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    'aieb 저가형 자동 라우팅 · $_activeLowCostModelLabel',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF1D4ED8),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '앱 사용법·기능·설정 또는 현재 단계(${cp.id})를 즉시 질문하세요.',
              style: const TextStyle(fontSize: 12, color: Color(0xFF64748B)),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                ...PloverStenoOnboardingCourse.starterGuideTopics.map(
                  (topic) => ActionChip(
                    key: Key('plover_tutor_chip_${topic.id}'),
                    avatar: const Icon(Icons.help_outline_rounded, size: 16),
                    label: Text(topic.label, style: const TextStyle(fontSize: 12)),
                    onPressed: _askingTutor
                        ? null
                        : () => _askTutor(
                              cp,
                              presetQuestion: topic.question,
                              category: topic.category,
                            ),
                  ),
                ),
                ActionChip(
                  key: const Key('plover_tutor_chip_current_hint'),
                  avatar: const Icon(Icons.lightbulb_outline_rounded, size: 16),
                  label: Text(
                    '현재 단계(${cp.order}) 힌트',
                    style: const TextStyle(fontSize: 12),
                  ),
                  onPressed: _askingTutor
                      ? null
                      : () => _askTutor(
                            cp,
                            presetQuestion: cp.tutorHint,
                            category: '단계 힌트',
                          ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              key: const Key('plover_tutor_chat_list'),
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 280),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: ListView.separated(
                controller: _chatScrollController,
                shrinkWrap: true,
                itemCount: _tutorMessages.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, index) {
                  final msg = _tutorMessages[index];
                  return Align(
                    alignment: msg.isUser
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 640),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: msg.isUser
                            ? const Color(0xFF2563EB)
                            : Colors.white,
                        borderRadius: BorderRadius.circular(10),
                        border: msg.isUser
                            ? null
                            : Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            msg.text,
                            style: TextStyle(
                              fontSize: 13,
                              color: msg.isUser
                                  ? Colors.white
                                  : const Color(0xFF0F172A),
                            ),
                          ),
                          if (msg.routeNote.isNotEmpty) ...<Widget>[
                            const SizedBox(height: 4),
                            Text(
                              msg.routeNote,
                              style: const TextStyle(
                                fontSize: 11,
                                color: Color(0xFF64748B),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    key: const Key('plover_tutor_input'),
                    controller: _tutorController,
                    decoration: InputDecoration(
                      hintText: cp.tutorHint,
                      labelText: '튜터에게 즉시 질문 (사용법·기능·설정)',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    onSubmitted: (_) => _askingTutor ? null : _askTutor(cp),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  key: const Key('plover_tutor_send_btn'),
                  onPressed: _askingTutor ? null : () => _askTutor(cp),
                  icon: _askingTutor
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.send_rounded, size: 16),
                  label: const Text('질문 전송'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
