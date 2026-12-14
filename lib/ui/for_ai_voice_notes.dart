import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../services/for_ai_chatgpt_service.dart';

const forAiVoiceNotesKey = 'for_ai_voice_notes_v1';
const _voiceChannel = MethodChannel('appmemo/voice_notes');
const _processedRetention = Duration(days: 30);
bool get _supportsVoiceInput => Platform.isIOS || Platform.isMacOS;

class ForAiVoiceNotes extends StatefulWidget {
  const ForAiVoiceNotes({
    super.key,
    required this.onUseNote,
    required this.onNotesChanged,
  });

  final ValueChanged<Map<String, dynamic>> onUseNote;
  final VoidCallback onNotesChanged;

  @override
  State<ForAiVoiceNotes> createState() => _ForAiVoiceNotesState();
}

class _ForAiVoiceNotesState extends State<ForAiVoiceNotes>
    with WidgetsBindingObserver {
  final List<Map<String, dynamic>> _notes = <Map<String, dynamic>>[];
  Timer? _saveTimer;
  String? _recordingId;
  bool _loading = true;
  int _loadGeneration = 0;
  final Set<String> _rewritingIds = <String>{};

  // Personal voice notes belong to this device, not to a BlueCloud account.
  String get _storageKey => forAiVoiceNotesKey;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _voiceChannel.setMethodCallHandler(_handleNativeCall);
    _loadNotes();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _flushPendingSave();
    }
  }

  void _flushPendingSave() {
    if (_loading) return;
    _saveTimer?.cancel();
    _saveTimer = null;
    unawaited(_saveNotes());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _flushPendingSave();
    if (_recordingId != null && _supportsVoiceInput) {
      unawaited(_voiceChannel.invokeMethod<void>('stop'));
    }
    super.dispose();
  }

  Future<void> _loadNotes() async {
    final generation = ++_loadGeneration;
    final prefs = await SharedPreferences.getInstance();
    final keys = <String>[
      ...prefs.getKeys().where(
        (key) => key.startsWith('${forAiVoiceNotesKey}_'),
      ),
      _storageKey,
    ];
    final byId = <String, Map<String, dynamic>>{};
    final withoutId = <Map<String, dynamic>>[];
    var valid = true;
    for (final key in keys) {
      final raw = prefs.getString(key);
      if (raw == null) continue;
      try {
        for (final item in jsonDecode(raw) as List) {
          if (item is! Map) continue;
          final note = Map<String, dynamic>.from(item);
          final id = note['id'] as String?;
          if (id == null || id.isEmpty) {
            withoutId.add(note);
          } else {
            byId[id] = note;
          }
        }
      } catch (_) {
        // Do not overwrite or remove any source copy if one is malformed.
        valid = false;
      }
    }
    final loaded = <Map<String, dynamic>>[...byId.values, ...withoutId];
    final beforeCleanup = jsonEncode(loaded);
    final now = DateTime.now();
    loaded.removeWhere((note) {
      final processedAt = DateTime.tryParse(
        note['processedAt'] as String? ?? '',
      );
      return processedAt != null &&
          now.difference(processedAt) >= _processedRetention;
    });
    for (final note in loaded) {
      if (note['status'] == 'recording') note['status'] = 'interrupted';
    }
    if (!mounted || generation != _loadGeneration) return;
    setState(() {
      _notes
        ..clear()
        ..addAll(loaded);
      _loading = false;
    });
    if (valid) {
      final saved = await prefs.setString(_storageKey, jsonEncode(loaded));
      if (saved) {
        for (final key in keys.where((key) => key != _storageKey)) {
          await prefs.remove(key);
        }
      }
      if (jsonEncode(loaded) != beforeCleanup || keys.length > 1) {
        widget.onNotesChanged();
      }
    }
  }

  Future<void> _handleNativeCall(MethodCall call) async {
    if (!mounted) return;
    if (call.method == 'transcript' && call.arguments is Map) {
      final data = Map<String, dynamic>.from(call.arguments as Map);
      final id = data['noteId'] as String?;
      if (id == null || id != _recordingId) return;
      final index = _notes.indexWhere((note) => note['id'] == id);
      if (index < 0) return;
      setState(() {
        _notes[index]['text'] = data['text'] as String? ?? '';
        if (data['isFinal'] == true) {
          _notes[index]['status'] = 'ready';
          if (_recordingId == id) _recordingId = null;
        }
      });
      _scheduleSave();
      if (data['isFinal'] == true) widget.onNotesChanged();
    } else if (call.method == 'recognitionError') {
      final message = call.arguments?.toString() ?? '음성을 인식하지 못했어요.';
      if (mounted) {
        setState(() {
          if (_recordingId != null) {
            final index = _notes.indexWhere(
              (note) => note['id'] == _recordingId,
            );
            if (index >= 0) _notes[index]['status'] = 'interrupted';
          }
          _recordingId = null;
        });
        _scheduleSave();
        widget.onNotesChanged();
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    }
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 350), _saveNotes);
  }

  Future<void> _saveNotes() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode(_notes));
  }

  Future<void> _toggleRecording() async {
    if (!_supportsVoiceInput) return;
    if (_recordingId != null) {
      final id = _recordingId!;
      try {
        await _voiceChannel.invokeMethod<void>('stop');
      } on PlatformException catch (error) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(error.message ?? '녹음을 멈추지 못했어요.')),
          );
        }
      }
      final index = _notes.indexWhere((note) => note['id'] == id);
      if (index >= 0) {
        _notes[index]['status'] =
            (_notes[index]['text'] as String? ?? '').trim().isEmpty
            ? 'interrupted'
            : 'ready';
      }
      if (mounted) setState(() => _recordingId = null);
      await _saveNotes();
      if (mounted) widget.onNotesChanged();
      return;
    }

    final now = DateTime.now();
    final id = const Uuid().v4();
    final note = <String, dynamic>{
      'id': id,
      'text': '',
      'createdAt': now.toIso8601String(),
      'status': 'recording',
    };
    setState(() {
      _notes.insert(0, note);
      _recordingId = id;
    });
    await _saveNotes();
    try {
      final started = await _voiceChannel.invokeMethod<bool>(
        'start',
        <String, String>{'noteId': id},
      );
      if (started != true) {
        throw PlatformException(
          code: 'speech_unavailable',
          message: '한국어 음성 인식을 시작할 수 없어요.',
        );
      }
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() {
          _notes.removeWhere(
            (item) =>
                item['id'] == id && (item['text'] as String? ?? '').isEmpty,
          );
          _recordingId = null;
        });
      }
      await _saveNotes();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(error.message ?? '마이크 또는 음성 인식 권한을 확인해 주세요.')),
        );
      }
    }
  }

  Future<void> _editNote(Map<String, dynamic> note) async {
    final controller = TextEditingController(
      text: note['text'] as String? ?? '',
    );
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('음성 기록 확인'),
        content: TextField(
          controller: controller,
          autofocus: true,
          minLines: 4,
          maxLines: 10,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('저장'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || result == null) return;
    note['text'] = result;
    if (note['status'] == 'interrupted') note['status'] = 'ready';
    setState(() {});
    await _saveNotes();
    widget.onNotesChanged();
  }

  Future<void> _rewriteNote(Map<String, dynamic> note) async {
    final text = (note['text'] as String? ?? '').trim();
    final id = note['id']?.toString();
    if (text.isEmpty || id == null || _rewritingIds.contains(id)) return;
    final connected = await const ForAiChatGptService().isConnected();
    if (!mounted) return;
    if (!connected) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('For AI 위쪽의 ChatGPT 설정에서 먼저 연결해 주세요.')),
        );
      }
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('이 음성 기록을 GPT로 다듬을까요?'),
        content: const Text(
          '선택한 노트의 텍스트만 OpenAI로 전송해 음성 인식 오타와 띄어쓰기를 다듬어요. 음성 파일과 다른 노트는 보내지 않으며, 결과는 확인한 뒤 직접 저장해야 반영됩니다.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('전송하고 다듬기'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _rewritingIds.add(id));
    try {
      final rewritten = await const ForAiChatGptService().rewriteTranscript(
        text,
      );
      if (!mounted) return;
      final controller = TextEditingController(text: rewritten);
      final accepted = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('다듬은 기록을 확인하세요'),
          content: TextField(
            controller: controller,
            minLines: 5,
            maxLines: 12,
            decoration: const InputDecoration(border: OutlineInputBorder()),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('원문 유지'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('다듬은 문장 저장'),
            ),
          ],
        ),
      );
      if (accepted == true && mounted) {
        note['text'] = controller.text.trim();
        await _saveNotes();
        widget.onNotesChanged();
      }
      controller.dispose();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error.toString().replaceFirst('Bad state: ', '')),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _rewritingIds.remove(id));
    }
  }

  Future<void> _markProcessed(Map<String, dynamic> note) async {
    final processedAt = DateTime.now();
    note['status'] = 'processed';
    note['processedAt'] = processedAt.toIso8601String();
    note['expiresAt'] = processedAt.add(_processedRetention).toIso8601String();
    setState(() {});
    await _saveNotes();
    widget.onNotesChanged();
  }

  Future<void> _shareNote(Map<String, dynamic> note) async {
    final text = (note['text'] as String? ?? '').trim();
    if (text.isEmpty) return;
    if (!Platform.isIOS) {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('노트 내용을 클립보드에 복사했어요.')));
      }
      return;
    }
    try {
      await _voiceChannel.invokeMethod<void>('shareText', <String, String>{
        'text': text,
      });
    } on PlatformException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(error.message ?? '공유 메뉴를 열지 못했어요.')),
        );
      }
    }
  }

  Future<void> _deleteNote(Map<String, dynamic> note) async {
    if (!mounted) return;
    final rawText = (note['text'] as String? ?? '').trim();
    final preview = rawText.isEmpty
        ? '이 음성 노트를 삭제하시겠습니까?'
        : '\'${rawText.length > 24 ? '${rawText.substring(0, 24)}…' : rawText}\' 노트를 삭제하시겠습니까?';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('노트 삭제'),
        content: Text(preview),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('취소'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            child: const Text('삭제'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _notes.removeWhere((item) => item['id'] == note['id']));
    await _saveNotes();
    widget.onNotesChanged();
  }

  String _hourLabel(String iso) {
    final date = DateTime.tryParse(iso)?.toLocal() ?? DateTime.now();
    final mm = date.month.toString().padLeft(2, '0');
    final dd = date.day.toString().padLeft(2, '0');
    final hh = date.hour.toString().padLeft(2, '0');
    return '${date.year}.$mm.$dd · $hh:00–$hh:59';
  }

  @override
  Widget build(BuildContext context) {
    final grouped = <String, List<Map<String, dynamic>>>{};
    final sorted = _notes.toList()
      ..sort(
        (a, b) =>
            (b['createdAt'] as String).compareTo(a['createdAt'] as String),
      );
    for (final note in sorted) {
      grouped
          .putIfAbsent(
            _hourLabel(note['createdAt'] as String),
            () => <Map<String, dynamic>>[],
          )
          .add(note);
    }
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: Color(0xFFDDE7E4)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Expanded(
                  child: Text(
                    '음성 아이디어 노트',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17),
                  ),
                ),
                if (_supportsVoiceInput)
                  FilledButton.tonalIcon(
                    onPressed: _loading ? null : _toggleRecording,
                    icon: Icon(
                      _recordingId == null
                          ? Icons.mic_none
                          : Icons.stop_circle_outlined,
                    ),
                    label: Text(_recordingId == null ? '음성 받아쓰기' : '받아쓰기 중지'),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            const Text(
              '지원되는 iPhone과 Mac에서 한국어 음성을 기기 안에서 글로 바꿔요. 오디오 파일은 저장하지 않으며 받아쓴 노트만 이 기기에 남고 BlueCloud로 자동 전송되지 않아요. 작업 요청에 넣은 글은 요청 전송 때 함께 전송될 수 있어요. 처리 완료 노트는 30일 뒤 이 기기에서 정리합니다.',
              style: TextStyle(color: Color(0xFF6F7F82), height: 1.45),
            ),
            if (_recordingId != null) ...<Widget>[
              const SizedBox(height: 12),
              const LinearProgressIndicator(minHeight: 2),
              const SizedBox(height: 8),
              Text(
                _notes.firstWhere(
                          (note) => note['id'] == _recordingId,
                          orElse: () => const <String, dynamic>{},
                        )['text']
                        as String? ??
                    '듣고 있어요…',
              ),
            ],
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (grouped.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 16),
                child: Text('아직 저장된 음성 노트가 없어요.'),
              )
            else
              ...grouped.entries.map(
                (group) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    const Divider(height: 22),
                    Text(
                      group.key,
                      style: const TextStyle(
                        color: Color(0xFF168A76),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    ...group.value.map((note) {
                      final status = note['status'] as String? ?? 'ready';
                      final time = DateTime.tryParse(
                        note['createdAt'] as String? ?? '',
                      )?.toLocal();
                      final stamp = time == null
                          ? ''
                          : '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          note['text'] as String? ??
                              (status == 'interrupted'
                                  ? '중단된 녹음 — 편집해 내용을 복구하세요.'
                                  : ''),
                        ),
                        subtitle: Text(
                          '$stamp · ${status == 'processed'
                              ? '처리 완료'
                              : status == 'interrupted'
                              ? '중단됨'
                              : status == 'recording'
                              ? '기록 중'
                              : '검토 전'}${note['expiresAt'] is String ? ' · 30일 보관' : ''}',
                        ),
                        trailing: _rewritingIds.contains(note['id'])
                            ? const SizedBox.square(
                                dimension: 22,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : PopupMenuButton<String>(
                                enabled: status != 'recording',
                                onSelected: (value) {
                                  if (value == 'edit') {
                                    unawaited(_editNote(note));
                                  }
                                  if (value == 'rewrite') {
                                    unawaited(_rewriteNote(note));
                                  }
                                  if (value == 'use') widget.onUseNote(note);
                                  if (value == 'share') {
                                    unawaited(_shareNote(note));
                                  }
                                  if (value == 'processed') {
                                    unawaited(_markProcessed(note));
                                  }
                                  if (value == 'delete') {
                                    unawaited(_deleteNote(note));
                                  }
                                },
                                itemBuilder: (_) => <PopupMenuEntry<String>>[
                                  const PopupMenuItem(
                                    value: 'edit',
                                    child: Text('문장 수정'),
                                  ),
                                  const PopupMenuItem(
                                    value: 'rewrite',
                                    child: Text('GPT로 다듬기'),
                                  ),
                                  const PopupMenuItem(
                                    value: 'use',
                                    child: Text('작업 요청에 넣기'),
                                  ),
                                  const PopupMenuItem(
                                    value: 'share',
                                    child: Text('AirDrop 등으로 기기 간 보내기'),
                                  ),
                                  if (status != 'processed')
                                    const PopupMenuItem(
                                      value: 'processed',
                                      child: Text('처리 완료로 표시'),
                                    ),
                                  const PopupMenuItem(
                                    value: 'delete',
                                    child: Text('노트 삭제'),
                                  ),
                                ],
                              ),
                      );
                    }),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
