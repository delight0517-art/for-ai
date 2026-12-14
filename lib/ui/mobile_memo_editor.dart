import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../data/memo_safety_net.dart';
import '../data/models.dart';
import '../format/memo_paste_normalizer.dart';
import '../format/memo_text_format.dart';
import '../services/for_ai_rust_core_ffi.dart';
import '../services/memo_keyboard_guard.dart';
import '../debug/agent_debug_log.dart';
import '../widgets/keyboard_dismiss_overlay.dart';
import 'desktop_text_field_options.dart';
import 'memo_tab_image_gallery.dart';
import 'mobile_memo_dismiss_shell.dart';
import 'mobile_memo_editor_toolbar.dart';
import 'sticky_board_style.dart';

/// iPhone-only memo editor rebuilt for reliable keyboard + focus.
///
/// Follows a strict **focus hierarchy** (title / body / tab-rename) and avoids
/// gesture-arena fights: no scale "genie" on rebuild, no full-screen drag over
/// the body. Dismiss uses [MobileMemoDismissShell] (top handle + left edge only).
/// Board ↔ editor uses [Hero]. Body uses [ScrollViewKeyboardDismissBehavior.onDrag].
class MobileMemoEditor extends StatefulWidget {
  const MobileMemoEditor({
    required this.memo,
    required this.settings,
    required this.onMemoChanged,
    this.onBackToBoard,
    this.onSwitchMemo,
    this.onPickMemo,
    this.boardMemos = const <MemoSquare>[],
    this.onSafetyPulse,
    super.key,
  });

  final MemoSquare memo;
  final MemoUiSettings settings;
  final ValueChanged<MemoSquare> onMemoChanged;
  final VoidCallback? onBackToBoard;
  final ValueChanged<int>? onSwitchMemo;
  final ValueChanged<String>? onPickMemo;
  final List<MemoSquare> boardMemos;
  final VoidCallback? onSafetyPulse;

  @override
  State<MobileMemoEditor> createState() => _MobileMemoEditorState();
}

class _MobileMemoEditorState extends State<MobileMemoEditor> {
  static const int _maxGalleryImagesPerTab = 30;
  static const int _maxImagesPerPick = 5;

  /// Typing debounce — avoids parent rebuild + disk I/O stealing TextField focus.
  static const Duration _typingPersistDebounce = Duration(milliseconds: 1000);
  static const Duration _typingSafetyDebounce = Duration(milliseconds: 2500);

  late MemoSquare _memo;
  late MemoRichTextController _bodyController;
  late TextEditingController _titleController;
  late FocusNode _bodyFocus;
  late FocusNode _titleFocus;

  TextEditingController? _tabTitleController;
  FocusNode? _tabTitleFocus;
  int? _renamingTabIndex;

  Timer? _emitDebounce;
  Timer? _safetyDebounce;
  Timer? _nameCommitDebounce;

  final List<String> _undoStack = <String>[];
  final List<String> _redoStack = <String>[];
  bool _suppressUndoPush = false;
  String _lastUndoCheckpoint = '';
  final Map<String, String> _syncedBaseByTabId = <String, String>{};
  int _localEditEpoch = 0;
  int _syncedEditEpoch = 0;
  DateTime? _lastBodyEditAt;

  bool get _anyFieldFocused =>
      _bodyFocus.hasFocus ||
      _titleFocus.hasFocus ||
      (_tabTitleFocus?.hasFocus ?? false);

  @override
  void initState() {
    super.initState();
    _memo = widget.memo;
    _bodyController = MemoRichTextController(text: _memo.activeTab.content);
    _lastUndoCheckpoint = _sanitizeUtf16(_memo.activeTab.content);
    _bodyController.addListener(_onBodyChanged);

    _titleController = TextEditingController(text: _memo.name);
    _titleFocus = FocusNode();
    _bodyFocus = FocusNode();

    _titleFocus.addListener(_onTitleFocusChanged);
    _bodyFocus.addListener(_onBodyFocusChanged);
  }

  @override
  void didUpdateWidget(covariant MobileMemoEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.memo.id != widget.memo.id) {
      _applyExternalMemo(widget.memo, forceBody: true);
      return;
    }
    if (widget.memo.updatedAtIso == _memo.updatedAtIso) {
      return;
    }
    if (_anyFieldFocused) {
      return;
    }
    _applyExternalMemo(widget.memo, forceBody: false);
  }

  void _applyExternalMemo(MemoSquare incoming, {required bool forceBody}) {
    _memo = incoming;
    _titleController.text = _memo.name;
    final tab = _memo.activeTab;
    final incomingText = _sanitizeUtf16(tab.content);
    if (forceBody) {
      if (_bodyController.text != incomingText) {
        _bodyController
          ..removeListener(_onBodyChanged)
          ..text = incomingText;
        _bodyController.addListener(_onBodyChanged);
        _lastUndoCheckpoint = _bodyController.text;
      }
      _syncedBaseByTabId[tab.id] = incomingText;
      _syncedEditEpoch = _localEditEpoch;
      return;
    }

    final localText = _bodyController.text;
    if (localText == incomingText) {
      _syncedBaseByTabId[tab.id] = incomingText;
      _syncedEditEpoch = _localEditEpoch;
      return;
    }

    final lastAgeMs = _lastBodyEditAt == null
        ? 999999
        : DateTime.now().difference(_lastBodyEditAt!).inMilliseconds;
    final cursorOffset = _bodyController.selection.isValid
        ? _bodyController.selection.baseOffset
        : localText.length;
    final decision = ForAiRustCoreFfi.reconcileWithFallback(
      base: _syncedBaseByTabId[tab.id] ?? '',
      local: localText,
      remote: incomingText,
      cursorUtf16: cursorOffset,
      isTypingActive: _anyFieldFocused,
      lastLocalEditAgeMs: lastAgeMs,
      typingQuietWindowMs: 3000,
      localEditEpoch: _localEditEpoch,
      syncedEditEpoch: _syncedEditEpoch,
    );
    if (decision.shouldApplyToEditor) {
      final safeOffset = decision.cursorUtf16.clamp(0, decision.mergedText.length);
      _bodyController.removeListener(_onBodyChanged);
      _bodyController.value = TextEditingValue(
        text: decision.mergedText,
        selection: TextSelection.collapsed(offset: safeOffset),
      );
      _bodyController.addListener(_onBodyChanged);
      _lastUndoCheckpoint = decision.mergedText;
    }
    if (!decision.needsPush) {
      _syncedBaseByTabId[tab.id] = decision.mergedText;
      _syncedEditEpoch = _localEditEpoch;
    }
  }

  @override
  void dispose() {
    _emitDebounce?.cancel();
    _safetyDebounce?.cancel();
    _nameCommitDebounce?.cancel();
    _bodyController.removeListener(_onBodyChanged);
    _bodyController.dispose();
    _titleFocus.removeListener(_onTitleFocusChanged);
    _bodyFocus.removeListener(_onBodyFocusChanged);
    _titleFocus.dispose();
    _bodyFocus.dispose();
    _titleController.dispose();
    _disposeTabRename();
    super.dispose();
  }

  void _disposeTabRename() {
    _tabTitleController?.dispose();
    _tabTitleFocus?.dispose();
    _tabTitleController = null;
    _tabTitleFocus = null;
    _renamingTabIndex = null;
  }

  void _logInput(String action, {Map<String, Object?> extra = const {}}) {
    final kb = MediaQuery.viewInsetsOf(context).bottom;
    final parts = <String>[
      'body=${_bodyFocus.hasFocus}',
      'title=${_titleFocus.hasFocus}',
      'renamingTab=$_renamingTabIndex',
      'kb=${kb.round()}',
      for (final e in extra.entries) '${e.key}=${e.value}',
    ];
    unawaited(MemoSafetyNet.appendLog('input: $action ${parts.join(' ')}'));
  }

  void _onTitleFocusChanged() {
    if (_titleFocus.hasFocus) {
      _nameCommitDebounce?.cancel();
      MemoEditorSession.markTitleEditing(_memo.id);
      _logInput('title.focus');
      MemoKeyboardGuard.instance.recordShow(target: 'name', memoId: _memo.id);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_titleFocus.hasFocus) {
          return;
        }
        _selectAll(_titleController);
      });
      return;
    }
    MemoEditorSession.clearTitleEditing(_memo.id);
    _nameCommitDebounce?.cancel();
    _nameCommitDebounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted || _titleFocus.hasFocus) {
        return;
      }
      _commitName(reason: 'blur');
    });
  }

  void _onBodyFocusChanged() {
    if (_bodyFocus.hasFocus) {
      _finishTabRename();
      _logInput('body.focus');
      MemoKeyboardGuard.instance.recordShow(target: 'body', memoId: _memo.id);
    }
  }

  void _selectAll(TextEditingController c) {
    final len = c.text.length;
    c.selection = TextSelection(baseOffset: 0, extentOffset: len);
  }

  void _commitName({required String reason}) {
    final trimmed = _titleController.text.trim();
    _logInput('title.commit', extra: <String, Object?>{'reason': reason});
    if (trimmed.isEmpty || trimmed == _memo.name) {
      _titleController.text = _memo.name;
      return;
    }
    _memo = _memo.copyWith(
      name: trimmed,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    widget.onMemoChanged(_memo);
  }

  List<String> get _activeGallery =>
      List<String>.from(_memo.activeTab.galleryImages);

  void _showBriefSnack(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(milliseconds: 1400),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  void _scheduleDebouncedPublish({bool immediate = false}) {
    if (immediate) {
      _emitDebounce?.cancel();
      _safetyDebounce?.cancel();
      widget.onMemoChanged(_memo);
      widget.onSafetyPulse?.call();
      return;
    }
    _emitDebounce?.cancel();
    _emitDebounce = Timer(_typingPersistDebounce, () {
      if (!mounted) {
        return;
      }
      widget.onMemoChanged(_memo);
    });
    _safetyDebounce?.cancel();
    _safetyDebounce = Timer(_typingSafetyDebounce, () {
      if (!mounted) {
        return;
      }
      widget.onSafetyPulse?.call();
    });
  }

  void _publishMemo({bool immediate = false}) {
    _memo = _memo.copyWith(updatedAtIso: DateTime.now().toIso8601String());
    _scheduleDebouncedPublish(immediate: immediate);
  }

  void _updateActiveTab(MemoInnerTab tab, {bool immediate = false}) {
    final tabs = List<MemoInnerTab>.from(_memo.tabs);
    tabs[_memo.selectedTabIndex] = tab;
    _memo = _memo.copyWith(tabs: tabs);
    _publishMemo(immediate: immediate);
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _copyAll() async {
    final text = _bodyController.text;
    if (text.isEmpty) {
      _showBriefSnack('Nothing to copy');
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    _logInput('toolbar.copyAll', extra: <String, Object?>{'len': text.length});
    _showBriefSnack('Copied');
  }

  Future<void> _cutAll() async {
    final text = _bodyController.text;
    if (text.isEmpty) {
      _showBriefSnack('Nothing to cut');
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (!_suppressUndoPush && text != _lastUndoCheckpoint) {
      _undoStack.add(_lastUndoCheckpoint);
      if (_undoStack.length > 10) {
        _undoStack.removeAt(0);
      }
      _redoStack.clear();
    }
    _suppressUndoPush = true;
    _bodyController.text = '';
    _suppressUndoPush = false;
    _onBodyChanged();
    _logInput('toolbar.cutAll');
    _showBriefSnack('Cut to clipboard');
  }

  Future<String?> _fileToDataUri(XFile picked) async {
    final bytes = await File(picked.path).readAsBytes();
    final lower = picked.name.toLowerCase();
    final mime = lower.endsWith('.jpg') || lower.endsWith('.jpeg')
        ? 'image/jpeg'
        : lower.endsWith('.gif')
        ? 'image/gif'
        : lower.endsWith('.webp')
        ? 'image/webp'
        : 'image/png';
    return 'data:$mime;base64,${base64Encode(bytes)}';
  }

  Future<void> _appendGalleryImages(
    List<String> dataUris, {
    bool insertAtCursor = false,
  }) async {
    if (dataUris.isEmpty) {
      return;
    }
    final tab = _memo.activeTab;
    final room = _maxGalleryImagesPerTab - tab.galleryImages.length;
    if (room <= 0) {
      _showBriefSnack('Max $_maxGalleryImagesPerTab photos per tab');
      return;
    }
    final toAdd = dataUris.take(room).toList(growable: false);
    if (toAdd.length < dataUris.length) {
      _showBriefSnack('Only $room more photo(s) fit on this tab');
    }
    final startIdx = tab.galleryImages.length;
    final merged = List<String>.from(tab.galleryImages)..addAll(toAdd);
    var nextBody = tab.content;
    if (insertAtCursor) {
      final sel = _bodyController.selection;
      final cur = _bodyController.text;
      final at = sel.isValid && sel.start >= 0 && sel.start <= cur.length
          ? sel.start
          : cur.length;
      final markers = [
        for (var i = 0; i < toAdd.length; i++) '\n![사진 #${startIdx + i + 1}](photo://${startIdx + i + 1})\n',
      ].join();
      nextBody = cur.replaceRange(at, at, markers);
      _bodyController.value = TextEditingValue(
        text: nextBody,
        selection: TextSelection.collapsed(offset: at + markers.length),
      );
    }
    _updateActiveTab(
      tab.copyWith(galleryImages: merged, content: nextBody),
      immediate: true,
    );
    _logInput(
      'gallery.add',
      extra: <String, Object?>{
        'added': toAdd.length,
        'total': merged.length,
        'inlineCursor': insertAtCursor,
      },
    );
  }

  void _removeGalleryImageAt(int index) {
    final tab = _memo.activeTab;
    final images = List<String>.from(tab.galleryImages);
    if (index < 0 || index >= images.length) {
      return;
    }
    images.removeAt(index);
    _updateActiveTab(tab.copyWith(galleryImages: images), immediate: true);
    _logInput('gallery.remove', extra: <String, Object?>{'index': index});
  }

  Future<void> _openAddPhotosSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.add_photo_alternate_outlined),
              title: const Text('글 커서 위치에 본문 사진 삽입'),
              onTap: () {
                Navigator.pop(ctx);
                unawaited(_pickGalleryImages(multi: false, insertAtCursor: true));
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Photo library (up to 5)'),
              onTap: () {
                Navigator.pop(ctx);
                unawaited(_pickGalleryImages(multi: true));
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('Camera'),
              onTap: () {
                Navigator.pop(ctx);
                unawaited(_pickGalleryImages(camera: true));
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _pickGalleryImages({
    bool camera = false,
    bool multi = false,
    bool insertAtCursor = false,
  }) async {
    try {
      final picker = ImagePicker();
      final List<XFile> files;
      if (camera) {
        final shot = await picker.pickImage(
          source: ImageSource.camera,
          maxWidth: 2048,
          imageQuality: 86,
        );
        files = shot == null ? <XFile>[] : <XFile>[shot];
      } else if (multi) {
        files = await picker.pickMultiImage(
          maxWidth: 2048,
          imageQuality: 86,
          limit: _maxImagesPerPick,
        );
      } else {
        final one = await picker.pickImage(
          source: ImageSource.gallery,
          maxWidth: 2048,
          imageQuality: 86,
        );
        files = one == null ? <XFile>[] : <XFile>[one];
      }
      if (files.isEmpty) {
        return;
      }
      final uris = <String>[];
      for (final f in files) {
        final uri = await _fileToDataUri(f);
        if (uri != null) {
          uris.add(uri);
        }
      }
      await _appendGalleryImages(uris, insertAtCursor: insertAtCursor);
      if (uris.isNotEmpty && mounted) {
        _showBriefSnack(
          uris.length == 1 ? 'Photo added' : '${uris.length} photos added',
        );
      }
    } catch (e) {
      if (mounted) {
        _showBriefSnack('Could not add photos: $e');
      }
    }
  }

  void _flushBodyToMemo() {
    final sanitized = _sanitizeUtf16(_bodyController.text);
    final idx = _memo.selectedTabIndex;
    final tabs = List<MemoInnerTab>.from(_memo.tabs);
    if (tabs[idx].content == sanitized) {
      return;
    }
    tabs[idx] = tabs[idx].copyWith(content: sanitized);
    _memo = _memo.copyWith(
      tabs: tabs,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    widget.onMemoChanged(_memo);
  }

  void _onBodyChanged() {
    // Selection/composing updates must not copy the note or restart autosave.
    if (_bodyController.text == _memo.activeTab.content) return;
    _localEditEpoch += 1;
    _lastBodyEditAt = DateTime.now();
    final brokenScrub = memoStripBrokenImageTokens(_bodyController.text);
    if (brokenScrub.text != _bodyController.text) {
      _bodyController
        ..removeListener(_onBodyChanged)
        ..text = brokenScrub.text;
      _bodyController.addListener(_onBodyChanged);
    }
    final sanitized = _sanitizeUtf16(_bodyController.text);
    final idx = _memo.selectedTabIndex;
    final tabs = List<MemoInnerTab>.from(_memo.tabs);
    tabs[idx] = tabs[idx].copyWith(content: sanitized);
    _memo = _memo.copyWith(
      tabs: tabs,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    if (!_suppressUndoPush && sanitized != _lastUndoCheckpoint) {
      _undoStack.add(_lastUndoCheckpoint);
      if (_undoStack.length > 10) {
        _undoStack.removeAt(0);
      }
      _redoStack.clear();
      _lastUndoCheckpoint = sanitized;
    }
    _scheduleDebouncedPublish();
  }

  void _selectTab(int index) {
    if (index == _memo.selectedTabIndex) {
      return;
    }
    _finishTabRename();
    _commitName(reason: 'tabSwitch');
    _flushBodyToMemo();
    _logInput('tab.select', extra: <String, Object?>{'index': index});
    _memo = _memo.copyWith(
      selectedTabIndex: index,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    _undoStack.clear();
    _redoStack.clear();
    final text = _sanitizeUtf16(_memo.activeTab.content);
    _bodyController
      ..removeListener(_onBodyChanged)
      ..text = text;
    _bodyController.addListener(_onBodyChanged);
    _lastUndoCheckpoint = text;
    widget.onMemoChanged(_memo);
    setState(() {});
  }

  void _onTabChipTap(int index) {
    if (_renamingTabIndex == index) {
      return;
    }
    if (index == _memo.selectedTabIndex) {
      _startTabRename(index);
      return;
    }
    _selectTab(index);
  }

  void _startTabRename(int index) {
    if (_renamingTabIndex == index) {
      return;
    }
    _finishTabRename();
    _logInput('tab.beginTap', extra: <String, Object?>{'index': index});
    final c = TextEditingController(text: _memo.tabs[index].title);
    final f = FocusNode();
    f.addListener(() {
      if (f.hasFocus) {
        return;
      }
      if (_renamingTabIndex == index) {
        _finishTabRename();
      }
    });
    setState(() {
      _renamingTabIndex = index;
      _tabTitleController = c;
      _tabTitleFocus = f;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _renamingTabIndex != index) {
        return;
      }
      f.requestFocus();
      _selectAll(c);
      _logInput('tab.focus', extra: <String, Object?>{'index': index});
      MemoKeyboardGuard.instance.recordShow(target: 'tab', memoId: _memo.id);
    });
  }

  void _finishTabRename() {
    final index = _renamingTabIndex;
    final controller = _tabTitleController;
    if (index == null || controller == null) {
      _disposeTabRename();
      return;
    }
    final newTitle = controller.text.trim();
    _logInput('tab.commit', extra: <String, Object?>{'index': index});
    _disposeTabRename();
    if (newTitle.isEmpty || newTitle == _memo.tabs[index].title) {
      setState(() {});
      return;
    }
    final tabs = List<MemoInnerTab>.from(_memo.tabs);
    tabs[index] = tabs[index].copyWith(title: newTitle);
    _memo = _memo.copyWith(
      tabs: tabs,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    widget.onMemoChanged(_memo);
    setState(() {});
  }

  void _addTab() {
    _finishTabRename();
    _commitName(reason: 'addTab');
    _flushBodyToMemo();
    final tabs = List<MemoInnerTab>.from(_memo.tabs)
      ..add(MemoInnerTab.newTab(index: _memo.tabs.length + 1));
    _memo = _memo.copyWith(
      tabs: tabs,
      selectedTabIndex: tabs.length - 1,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    _undoStack.clear();
    _redoStack.clear();
    final text = '';
    _bodyController
      ..removeListener(_onBodyChanged)
      ..text = text;
    _bodyController.addListener(_onBodyChanged);
    _lastUndoCheckpoint = text;
    widget.onMemoChanged(_memo);
    setState(() {});
  }

  void _onBoardPressed() {
    final kb = MediaQuery.viewInsetsOf(context).bottom;
    final focused = _anyFieldFocused;
    final primary = FocusManager.instance.primaryFocus;
    // #region agent log
    agentDebugLog(
      hypothesisId: 'A',
      location: 'mobile_memo_editor.dart:_onBoardPressed',
      message: 'Board tapped',
      data: <String, Object?>{
        'kb': kb.round(),
        'focused': focused,
        'body': _bodyFocus.hasFocus,
        'title': _titleFocus.hasFocus,
      },
    );
    // #endregion
    if (kb > 0 || focused) {
      if (primary != null && primary.hasFocus) {
        primary.unfocus();
      } else {
        KeyboardDismissOverlay.dismissKeyboard();
      }
      _logInput(
        'board.tap.keyboardOnly',
        extra: <String, Object?>{'kb': kb.round(), 'focused': focused},
      );
      return;
    }
    _leaveToBoard(forced: false);
  }

  void _leaveToBoard({bool forced = false}) {
    // #region agent log
    agentDebugLog(
      hypothesisId: 'B',
      location: 'mobile_memo_editor.dart:_leaveToBoard',
      message: 'leaveToBoard called',
      data: <String, Object?>{
        'forced': forced,
        'blocked':
            !forced && MemoKeyboardGuard.instance.shouldBlockEditorClose(),
      },
    );
    // #endregion
    if (!forced && MemoKeyboardGuard.instance.shouldBlockEditorClose()) {
      _logInput('backToBoard.blockedByGuard');
      _showBriefSnack(
        'Keyboard just opened — tap Board again to leave, or Hide keyboard first.',
      );
      return;
    }
    _logInput('back.tap', extra: <String, Object?>{'forced': forced});
    _finishTabRename();
    _commitName(reason: 'back');
    _flushBodyToMemo();
    FocusManager.instance.primaryFocus?.unfocus();
    MemoKeyboardGuard.instance.recordHide(
      reason: 'backToBoard',
      memoId: _memo.id,
      caller: forced ? 'forced' : 'user',
    );
    widget.onBackToBoard?.call();
  }

  void _undo() {
    if (_undoStack.isEmpty) {
      return;
    }
    final prev = _undoStack.removeLast();
    _redoStack.add(_bodyController.text);
    _suppressUndoPush = true;
    _bodyController.text = prev;
    _suppressUndoPush = false;
    _onBodyChanged();
  }

  void _redo() {
    if (_redoStack.isEmpty) {
      return;
    }
    final next = _redoStack.removeLast();
    _undoStack.add(_bodyController.text);
    _suppressUndoPush = true;
    _bodyController.text = next;
    _suppressUndoPush = false;
    _onBodyChanged();
  }

  String _sanitizeUtf16(String text) {
    // The normal editor path must not allocate a second full-size list and
    // string for every keypress. Only materialize the cleaned copy if the
    // input actually contains an unpaired surrogate (usually a transient IME
    // edge case).
    var needsCleanup = false;
    for (var i = 0; i < text.length; i++) {
      final unit = text.codeUnitAt(i);
      if (unit >= 0xD800 && unit <= 0xDBFF) {
        if (i + 1 < text.length) {
          final next = text.codeUnitAt(i + 1);
          if (next >= 0xDC00 && next <= 0xDFFF) {
            i++;
            continue;
          }
        }
        needsCleanup = true;
        break;
      }
      if (unit >= 0xDC00 && unit <= 0xDFFF) {
        needsCleanup = true;
        break;
      }
    }
    if (!needsCleanup) return text;

    final units = text.codeUnits;
    final out = <int>[];
    var i = 0;
    while (i < units.length) {
      final u = units[i];
      if (u >= 0xD800 && u <= 0xDBFF) {
        if (i + 1 < units.length) {
          final v = units[i + 1];
          if (v >= 0xDC00 && v <= 0xDFFF) {
            out.add(u);
            out.add(v);
            i += 2;
            continue;
          }
        }
        i += 1;
        continue;
      }
      if (u >= 0xDC00 && u <= 0xDFFF) {
        i += 1;
        continue;
      }
      out.add(u);
      i += 1;
    }
    return String.fromCharCodes(out);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final textColor = s.textColor;
    final family = s.fontFamily == 'System' ? null : s.fontFamily;
    final fs = 16.0 * s.fontScale;
    final accent = s.accentColor;
    final kbOpen = MediaQuery.viewInsetsOf(context).bottom > 0;

    final noteColor = stickyColorForMemoId(_memo.id);

    final editor = Material(
      color: noteColor.withValues(alpha: 0.96),
      elevation: 4,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: Scaffold(
        resizeToAvoidBottomInset: true,
        backgroundColor: Colors.transparent,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SizedBox(height: MediaQuery.paddingOf(context).top + 4),
            RepaintBoundary(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 0),
                child: Row(
                  children: <Widget>[
                    TextButton.icon(
                      onPressed: _onBoardPressed,
                      icon: Icon(Icons.arrow_back_rounded, color: textColor),
                      label: Text(
                        'Board',
                        style: TextStyle(
                          color: textColor,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const Spacer(),
                    MobileMemoEditorToolbar(
                      iconColor: textColor.withValues(alpha: 0.82),
                      canUndo: _undoStack.isNotEmpty,
                      canRedo: _redoStack.isNotEmpty,
                      onUndo: _undo,
                      onRedo: _redo,
                      onCopyAll: () => unawaited(_copyAll()),
                      onCutAll: () => unawaited(_cutAll()),
                      onAddImages: () => unawaited(_openAddPhotosSheet()),
                    ),
                    if (kbOpen)
                      TextButton(
                        onPressed: () {
                          KeyboardDismissOverlay.dismissKeyboard();
                          _logInput(
                            'keyboard.hide',
                            extra: <String, Object?>{'reason': 'hideButton'},
                          );
                        },
                        child: Text(
                          'Hide keyboard',
                          style: TextStyle(
                            color: textColor,
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    if (widget.onPickMemo != null)
                      IconButton(
                        tooltip: 'All memos',
                        icon: Icon(Icons.view_list_rounded, color: textColor),
                        onPressed: () => widget.onPickMemo?.call(_memo.id),
                      ),
                  ],
                ),
              ),
            ),
            RepaintBoundary(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: TextField(
                  key: ValueKey<String>('mobile_title_${_memo.id}'),
                  controller: _titleController,
                  focusNode: _titleFocus,
                  style: TextStyle(
                    fontFamily: family,
                    fontSize: 17 * s.fontScale,
                    fontWeight: FontWeight.w700,
                    color: textColor,
                  ),
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _commitName(reason: 'doneKey'),
                  onTap: () {
                    _logInput('title.tap');
                    _selectAll(_titleController);
                  },
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    hintText: 'Memo title',
                    border: InputBorder.none,
                    isDense: true,
                    hintStyle: TextStyle(
                      color: textColor.withValues(alpha: 0.4),
                    ),
                  ),
                ),
              ),
            ),
            const Divider(height: 1),
            RepaintBoundary(
              child: SizedBox(
                height: 48,
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: ListView.separated(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        scrollDirection: Axis.horizontal,
                        itemCount: _memo.tabs.length,
                        separatorBuilder: (_, int _) =>
                            const SizedBox(width: 6),
                        itemBuilder: (context, int index) {
                          final selected = index == _memo.selectedTabIndex;
                          final renaming = _renamingTabIndex == index;
                          if (renaming && _tabTitleController != null) {
                            return SizedBox(
                              width: 128,
                              child: TextField(
                                key: ValueKey<String>(
                                  'mobile_tab_${_memo.id}_$index',
                                ),
                                controller: _tabTitleController,
                                focusNode: _tabTitleFocus,
                                style: TextStyle(
                                  fontFamily: family,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: textColor,
                                ),
                                textInputAction: TextInputAction.done,
                                onSubmitted: (_) => _finishTabRename(),
                                onTap: () => _selectAll(_tabTitleController!),
                                decoration: const InputDecoration(
                                  isDense: true,
                                  border: OutlineInputBorder(),
                                  contentPadding: EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 8,
                                  ),
                                ),
                              ),
                            );
                          }
                          return ChoiceChip(
                            label: Text(_memo.tabs[index].title),
                            selected: selected,
                            onSelected: (_) => _onTabChipTap(index),
                            selectedColor: accent.withValues(alpha: 0.2),
                            labelStyle: TextStyle(
                              fontFamily: family,
                              fontWeight: selected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: textColor,
                            ),
                          );
                        },
                      ),
                    ),
                    IconButton(
                      tooltip: 'New tab',
                      icon: Icon(Icons.add_rounded, color: textColor),
                      onPressed: _addTab,
                    ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: RepaintBoundary(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      return SingleChildScrollView(
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                minHeight: constraints.maxHeight,
                              ),
                              child: TextField(
                                key: ValueKey<String>(
                                  'mobile_body_${_memo.id}_tab${_memo.selectedTabIndex}',
                                ),
                                controller: _bodyController,
                                focusNode: _bodyFocus,
                                maxLines: null,
                                minLines: 1,
                                keyboardType: TextInputType.multiline,
                                textInputAction: TextInputAction.newline,
                                textAlignVertical: TextAlignVertical.top,
                                autocorrect:
                                    MemoDesktopTextFieldOptions.autocorrect,
                                enableSuggestions: MemoDesktopTextFieldOptions
                                    .enableSuggestions,
                                inputFormatters: <TextInputFormatter>[
                                  MemoPasteMarkdownNormalizer(),
                                ],
                                style: TextStyle(
                                  fontFamily: family,
                                  color: textColor,
                                  fontSize: fs,
                                  height: 1.38,
                                ),
                                decoration: InputDecoration(
                                  hintText: 'Start writing your idea…',
                                  border: InputBorder.none,
                                  hintStyle: TextStyle(
                                    color: textColor.withValues(alpha: 0.35),
                                  ),
                                ),
                              ),
                            ),
                            MemoTabImageGallery(
                              imageDataUris: _activeGallery,
                              onRemoveAt: _removeGalleryImageAt,
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return MobileMemoDismissShell(
      onDismiss: () {
        // #region agent log
        agentDebugLog(
          hypothesisId: 'B',
          location: 'mobile_memo_editor.dart:DismissShell.onDismiss',
          message: 'shell dismiss gesture committed',
        );
        // #endregion
        _leaveToBoard(forced: false);
      },
      child: Hero(tag: memoHeroTag(_memo.id), child: editor),
    );
  }
}
