import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../data/quick_note_store.dart';
import '../services/for_ai_mac_connection.dart';

const _voiceChannel = MethodChannel('appmemo/voice_notes');
const _blueCloudApi = 'https://brainwire-f2gf.onrender.com';
const _blueCloudTokenKey = 'bluecloud_token';
const _blueCloudUserIdKey = 'bluecloud_cloud_user_id';

class QuickNoteScreen extends StatefulWidget {
  const QuickNoteScreen({super.key});

  @override
  State<QuickNoteScreen> createState() => _QuickNoteScreenState();
}

class _QuickNoteScreenState extends State<QuickNoteScreen>
    with WidgetsBindingObserver {
  final _text = TextEditingController();
  final _focusNode = FocusNode();
  Timer? _saveTimer;
  late QuickNoteStore _store;
  late String _noteId;
  late DateTime _createdAt;
  List<String> _appNames = defaultQuickNoteAppNames;
  String _selectedAppName = 'For AI';
  String? _recordingId;
  String _voiceBase = '';
  String _saveState = '이 기기에 저장됩니다';
  String? _cloudUser;
  bool _loading = true;
  bool _saving = false;
  String _lastText = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _voiceChannel.setMethodCallHandler(_handleVoiceEvent);
    _text.addListener(_onTextChanged);
    _initialize();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveTimer?.cancel();
    _text.removeListener(_onTextChanged);
    if (_recordingId != null) unawaited(_stopVoice());
    unawaited(_saveNow());
    _voiceChannel.setMethodCallHandler(null);
    _text.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _initialize() async {
    final preferences = await SharedPreferences.getInstance();
    _store = QuickNoteStore(preferences);
    _appNames = _store.readAppNames();
    _noteId = _store.newId();
    _createdAt = DateTime.now();
    unawaited(_restoreCloudAccount(preferences));
    if (!mounted) return;
    setState(() => _loading = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  Future<void> _restoreCloudAccount(SharedPreferences preferences) async {
    final token = await readForAiCloudToken(preferences);
    if (token == null || token.isEmpty) return;
    try {
      final response = await http
          .get(
            Uri.parse('$_blueCloudApi/api/auth/me'),
            headers: <String, String>{
              'Authorization': 'Bearer $token',
              'X-Cloud-App': 'for-ai',
            },
          )
          .timeout(const Duration(seconds: 12));
      if (response.statusCode == 401) {
        await clearForAiCloudToken(preferences);
        await preferences.remove(_blueCloudUserIdKey);
        return;
      }
      if (response.statusCode != 200) return;
      final payload = jsonDecode(response.body) as Map<String, dynamic>;
      final user = payload['user'] is Map
          ? Map<String, dynamic>.from(payload['user'] as Map)
          : payload;
      if (mounted) setState(() => _cloudUser = user['username'] as String?);
    } catch (_) {
      // Keep the saved session on transient network errors.
    }
  }

  void _onTextChanged() {
    if (_loading || _text.text == _lastText) return;
    _lastText = _text.text;
    _saveTimer?.cancel();
    if (_saveState != '저장 중…') {
      setState(() => _saveState = '저장 중…');
    }
    _saveTimer = Timer(const Duration(milliseconds: 350), _saveNow);
  }

  Future<void> _saveNow() async {
    if (_loading || _saving || _text.text.trim().isEmpty) return;
    _saving = true;
    try {
      await _store.save(
        _noteId,
        _text.text,
        _createdAt,
        appName: _selectedAppName,
      );
      if (mounted) setState(() => _saveState = '저장됨');
    } finally {
      _saving = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _saveTimer?.cancel();
      unawaited(_saveNow());
      if (_recordingId != null) unawaited(_stopVoice());
    }
  }

  Future<void> _handleVoiceEvent(MethodCall call) async {
    if (!mounted || _recordingId == null) return;
    if (call.method == 'recognitionError') {
      final message = call.arguments?.toString() ?? '음성을 인식하지 못했어요.';
      await _stopVoice();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
      return;
    }
    if (call.method != 'transcript' || call.arguments is! Map) return;
    final data = Map<String, dynamic>.from(call.arguments as Map);
    if (data['noteId'] != _recordingId) return;
    if (call.method == 'transcript') {
      final transcript = data['text'] as String? ?? '';
      final base = _voiceBase.trimRight();
      _text.value = TextEditingValue(
        text: base.isEmpty ? transcript : '$base\n$transcript',
        selection: TextSelection.collapsed(
          offset: (base.isEmpty ? transcript : '$base\n$transcript').length,
        ),
      );
      if (data['isFinal'] == true) {
        setState(() => _recordingId = null);
      }
    }
  }

  Future<void> _startVoice() async {
    if (!Platform.isIOS) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('음성 입력은 iPhone에서 사용할 수 있어요.')),
      );
      return;
    }
    final id = _noteId;
    _voiceBase = _text.text;
    setState(() => _recordingId = id);
    try {
      final started = await _voiceChannel.invokeMethod<bool>(
        'start',
        <String, String>{'noteId': id},
      );
      if (started != true) throw PlatformException(code: 'speech_unavailable');
    } on PlatformException catch (error) {
      if (mounted) {
        setState(() => _recordingId = null);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(error.message ?? '마이크 또는 음성 인식 권한을 확인해 주세요.')),
        );
      }
    }
  }

  Future<void> _stopVoice() async {
    try {
      await _voiceChannel.invokeMethod<void>('stop');
    } on PlatformException {
      // The native recorder may already have stopped as the app became inactive.
    }
    if (mounted) setState(() => _recordingId = null);
    await _saveNow();
  }

  Future<void> _newNote() async {
    await _saveNow();
    if (!mounted) return;
    setState(() {
      _noteId = _store.newId();
      _createdAt = DateTime.now();
      _text.clear();
      _saveState = '이 기기에 저장됩니다';
    });
    _focusNode.requestFocus();
  }

  Future<void> _addAppSection() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('앱 메모 섹션 추가'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(hintText: '앱 이름'),
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('취소'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('추가'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || name == null || name.trim().isEmpty) return;
    await _saveNow();
    if (!mounted) return;
    final names = await _store.addAppName(name);
    setState(() {
      _appNames = names;
      _selectedAppName = names.firstWhere(
        (item) => item.toLowerCase() == name.trim().toLowerCase(),
        orElse: () => _selectedAppName,
      );
    });
    await _startNoteForSection();
    _focusNode.requestFocus();
  }

  Future<void> _selectAppSection(String name) async {
    if (_selectedAppName == name) return;
    await _saveNow();
    if (!mounted) return;
    setState(() => _selectedAppName = name);
    await _startNoteForSection();
    _focusNode.requestFocus();
  }

  Future<void> _startNoteForSection() async {
    if (!mounted) return;
    setState(() {
      _noteId = _store.newId();
      _createdAt = DateTime.now();
      _text.clear();
      _saveState = '이 기기에 저장됩니다';
    });
  }

  Future<void> _showHistory() async {
    if (_loading) return;
    await _saveNow();
    final notes = _store.read()
      ..sort(
        (a, b) => (b['updatedAt'] as String? ?? '').compareTo(
          a['updatedAt'] as String? ?? '',
        ),
      );
    if (!mounted) return;
    final selected = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: notes.isEmpty
            ? const Padding(
                padding: EdgeInsets.all(28),
                child: Text('저장된 메모가 아직 없어요.'),
              )
            : ListView.builder(
                shrinkWrap: true,
                itemCount: notes.length,
                itemBuilder: (context, index) {
                  final note = notes[index];
                  final updated = DateTime.tryParse(
                    note['updatedAt'] as String? ?? '',
                  )?.toLocal();
                  return ListTile(
                    title: Text(
                      (note['text'] as String? ?? '').replaceAll('\n', ' '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${note['appName'] as String? ?? '일반'} · ${updated == null ? '' : _dateLabel(updated)}',
                    ),
                    leading: CircleAvatar(
                      radius: 17,
                      child: Text(
                        (note['appName'] as String? ?? '일반').characters.first,
                      ),
                    ),
                    onTap: () => Navigator.pop(context, note),
                  );
                },
              ),
      ),
    );
    if (selected == null || !mounted) return;
    setState(() {
      _noteId = selected['id'] as String;
      _createdAt =
          DateTime.tryParse(selected['createdAt'] as String? ?? '') ??
          DateTime.now();
      _text.text = selected['text'] as String? ?? '';
      _selectedAppName = selected['appName'] as String? ?? '일반';
      if (!_appNames.contains(_selectedAppName)) {
        _appNames = <String>[_selectedAppName, ..._appNames];
      }
      _saveState = '저장됨';
    });
    _focusNode.requestFocus();
  }

  String _dateLabel(DateTime date) =>
      '${date.year}.${date.month.toString().padLeft(2, '0')}.${date.day.toString().padLeft(2, '0')}  ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';

  Future<void> _connectBlueCloud() async {
    final credentials = await showDialog<Map<String, String>>(
      context: context,
      builder: (_) => const _BlueCloudLoginDialog(),
    );
    if (credentials == null ||
        credentials['username']!.isEmpty ||
        credentials['password']!.isEmpty) {
      return;
    }
    try {
      final response = await http
          .post(
            Uri.parse('$_blueCloudApi/api/auth/login'),
            headers: const <String, String>{
              'Content-Type': 'application/json',
              'X-Cloud-App': 'for-ai',
            },
            body: jsonEncode(credentials),
          )
          .timeout(const Duration(seconds: 20));
      final payload = jsonDecode(response.body) as Map<String, dynamic>;
      if (response.statusCode != 200) {
        throw HttpException(payload['error']?.toString() ?? '로그인에 실패했어요.');
      }
      final user = Map<String, dynamic>.from(payload['user'] as Map);
      final userId = user['cloudUserId']?.toString();
      final token = payload['token']?.toString();
      if (userId == null || userId.isEmpty || token == null || token.isEmpty) {
        throw const FormatException('Blue Cloud 응답에 계정 정보가 부족해요.');
      }
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(_blueCloudTokenKey, token);
      await preferences.setString(_blueCloudUserIdKey, userId);
      if (mounted) setState(() => _cloudUser = user['username'] as String?);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  Future<void> _showChatGptStatus() async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('ChatGPT 연결'),
        content: const Text(
          '이 앱에는 ChatGPT 로그인 클라이언트가 아직 등록되어 있지 않아요. ChatGPT 플랜 사용 연결은 앱별 OpenAI 등록과 승인 또는 공개 오픈소스 클라이언트 절차가 필요합니다. 현재는 ChatGPT 계정으로 로그인하거나 대화를 가져오지 않습니다.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('확인'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        title: const Text('메모'),
        actions: <Widget>[
          IconButton(
            tooltip: '새 메모',
            onPressed: _loading ? null : _newNote,
            icon: const Icon(Icons.add_rounded),
          ),
          IconButton(
            tooltip: '저장된 메모',
            onPressed: _loading ? null : _showHistory,
            icon: const Icon(Icons.history_rounded),
          ),
          PopupMenuButton<String>(
            tooltip: '계정 연결',
            icon: Icon(
              _cloudUser == null
                  ? Icons.cloud_outlined
                  : Icons.cloud_done_rounded,
            ),
            onSelected: (value) {
              if (value == 'bluecloud') unawaited(_connectBlueCloud());
              if (value == 'chatgpt') unawaited(_showChatGptStatus());
            },
            itemBuilder: (_) => <PopupMenuEntry<String>>[
              PopupMenuItem(
                value: 'bluecloud',
                child: Text(
                  _cloudUser == null
                      ? 'Blue Cloud 로그인'
                      : 'Blue Cloud · $_cloudUser',
                ),
              ),
              const PopupMenuItem(value: 'chatgpt', child: Text('ChatGPT 연결')),
            ],
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SafeArea(
              top: false,
              child: Column(
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
                    child: Row(
                      children: <Widget>[
                        const Padding(
                          padding: EdgeInsets.only(right: 8),
                          child: Text(
                            '앱',
                            style: TextStyle(
                              color: Color(0xFF66806F),
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: <Widget>[
                                for (final appName in _appNames)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: ChoiceChip(
                                      label: Text(appName),
                                      selected: _selectedAppName == appName,
                                      onSelected: (_) =>
                                          _selectAppSection(appName),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        IconButton(
                          key: const ValueKey('addAppSection'),
                          tooltip: '앱 메모 섹션 추가',
                          onPressed: _addAppSection,
                          icon: const Icon(Icons.add_circle_outline_rounded),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(22, 6, 22, 0),
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      spacing: 12,
                      runSpacing: 6,
                      children: <Widget>[
                        Text(
                          _dateLabel(_createdAt),
                          style: const TextStyle(
                            color: Color(0xFF8A8A8A),
                            fontSize: 13,
                          ),
                        ),
                        Text(
                          _saveState,
                          style: const TextStyle(
                            color: Color(0xFF66806F),
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(22, 18, 22, 8),
                      child: TextField(
                        controller: _text,
                        focusNode: _focusNode,
                        autofocus: true,
                        expands: true,
                        minLines: null,
                        maxLines: null,
                        textAlignVertical: TextAlignVertical.top,
                        keyboardType: TextInputType.multiline,
                        textCapitalization: TextCapitalization.sentences,
                        style: const TextStyle(
                          fontSize: 20,
                          height: 1.65,
                          color: Color(0xFF222222),
                        ),
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          hintText: '여기에 바로 적어 보세요…',
                          hintStyle: TextStyle(color: Color(0xFFB5B5B5)),
                        ),
                      ),
                    ),
                  ),
                  SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
                      child: Row(
                        children: <Widget>[
                          IconButton.filledTonal(
                            tooltip: _recordingId == null ? '음성으로 입력' : '녹음 중지',
                            onPressed: _recordingId == null
                                ? _startVoice
                                : _stopVoice,
                            icon: Icon(
                              _recordingId == null
                                  ? Icons.mic_none_rounded
                                  : Icons.stop_rounded,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 180),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 11,
                              ),
                              decoration: BoxDecoration(
                                color: _recordingId == null
                                    ? const Color(0xFFF7F7F7)
                                    : const Color(0xFFFFF1F0),
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: Row(
                                children: <Widget>[
                                  if (_recordingId != null) ...<Widget>[
                                    const SizedBox(
                                      width: 8,
                                      height: 8,
                                      child: DecoratedBox(
                                        decoration: BoxDecoration(
                                          color: Color(0xFFE45858),
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 9),
                                    const Text(
                                      '녹음 중 · 음성을 글로 바꾸고 있어요',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: Color(0xFF8A3E3E),
                                      ),
                                    ),
                                  ] else
                                    const Text(
                                      '말하면 글로 입력돼요',
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: Color(0xFF858585),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}

class _BlueCloudLoginDialog extends StatefulWidget {
  const _BlueCloudLoginDialog();

  @override
  State<_BlueCloudLoginDialog> createState() => _BlueCloudLoginDialogState();
}

class _BlueCloudLoginDialogState extends State<_BlueCloudLoginDialog> {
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
