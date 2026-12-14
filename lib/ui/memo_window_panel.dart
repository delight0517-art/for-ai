import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../data/memo_safety_net.dart';
import '../data/models.dart';
import '../format/memo_paste_normalizer.dart';
import '../format/memo_text_format.dart';
import '../services/clipboard_image_reader.dart';
import '../services/app_build_identity.dart';
import '../services/event_log.dart';
import '../services/memo_keyboard_guard.dart';
import 'desktop_text_field_options.dart';
import 'platform_copy.dart';

/// Content of one simulated desktop window: app name, inner tabs, body editor.
class MemoWindowPanel extends StatefulWidget {
  const MemoWindowPanel({
    required this.memo,
    required this.settings,
    required this.onMemoChanged,
    required this.onTitleBarPanUpdate,
    required this.onResizeDragUpdate,
    required this.onMinimize,
    required this.onToggleMaximize,
    required this.onClose,
    required this.onFocus,
    this.onMobileBackToBoard,
    this.onMobileSwitchMemo,
    this.onMobilePickMemo,
    this.boardMemos = const <MemoSquare>[],
    this.onSafetyPulse,
    super.key,
  });

  final MemoSquare memo;
  final MemoUiSettings settings;
  final ValueChanged<MemoSquare> onMemoChanged;
  final GestureDragUpdateCallback onTitleBarPanUpdate;
  final GestureDragUpdateCallback onResizeDragUpdate;
  final VoidCallback onMinimize;
  final VoidCallback onToggleMaximize;
  final VoidCallback onClose;
  final VoidCallback onFocus;

  /// iPhone-only: pressed when the user wants to close every open window
  /// and return to the board (swipe down or top-left back).
  final VoidCallback? onMobileBackToBoard;

  /// iPhone-only: positive direction = next memo on the board, negative = previous.
  final ValueChanged<int>? onMobileSwitchMemo;

  final ValueChanged<String>? onMobilePickMemo;

  final List<MemoSquare> boardMemos;

  /// Extra disk snapshot while dictation / IME composition is active (crash guard).
  final VoidCallback? onSafetyPulse;

  @override
  State<MemoWindowPanel> createState() => _MemoWindowPanelState();
}

class _MemoWindowPanelState extends State<MemoWindowPanel>
    with TickerProviderStateMixin {
  late MemoRichTextController _contentController;
  late MemoSquare _memo;
  late FocusNode _bodyFocus;

  // Inline name editing (mobile-first; works on desktop too).
  late TextEditingController _nameController;
  late FocusNode _nameFocus;
  bool _editingName = false;

  // Inline tab rename.
  int? _editingTabIndex;
  TextEditingController? _tabRenameController;
  FocusNode? _tabRenameFocus;

  // Lightweight scale-in animation for iPhone open feel (magnify).
  late AnimationController _appear;

  // Two-finger horizontal swipe → memo navigation (mobile only).
  // We count active pointers manually so a normal 1-finger drag inside the
  // editor body never triggers memo switching.
  int _activePointers = 0;
  Offset? _twoFingerOrigin;
  double _twoFingerDx = 0.0;
  static const double _twoFingerSwipeThreshold = 80.0;

  // Cumulative drag displacement on the top pull-handle. Lets a slow downward
  static const double _backSwipeEdgeWidth = 40.0;
  static const double _backSwipeCommitDistance = 88.0;
  static const double _backSwipeDragSlopPx = 20.0;
  static const Duration _mobileTypingPersistDebounce =
      Duration(milliseconds: 1000);
  late AnimationController _navHint;
  int _navHintDirection = 0; // -1 = back, +1 = forward, 0 = idle

  /// Interactive swipe from the left edge → slide memo off-screen to the board.
  double _backSwipeDx = 0;
  bool _backSwipeActive = false;
  bool _backSwipePending = false;
  double _backSwipeAccumulatedDx = 0;

  Timer? _emitDebounce;
  Timer? _compositionSafetyTimer;
  bool _hadOpenComposition = false;
  final List<String> _undoStack = <String>[];
  final List<String> _redoStack = <String>[];
  bool _suppressUndoPush = false;
  String _lastCommittedBody = '';

  /// Last body text that was pushed to the parent (undo checkpoints on persist, not each key).
  String _lastUndoCheckpoint = '';

  Timer? _inlineNameCommitDebounce;
  Timer? _inlineTabCommitDebounce;

  @override
  void initState() {
    super.initState();
    _bodyFocus = FocusNode();
    _memo = widget.memo;
    _contentController = MemoRichTextController(
      text: _memo.activeTab.content,
    )..onImageTap = _showImageActionSheet;
    _lastCommittedBody = _sanitizeUtf16(_memo.activeTab.content);
    _lastUndoCheckpoint = _lastCommittedBody;
    _contentController.addListener(_emitContent);

    _nameController = TextEditingController(text: _memo.name);
    _nameFocus = FocusNode();
    _nameFocus.addListener(_onNameFocusChange);

    _appear = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
      reverseDuration: const Duration(milliseconds: 280),
      value: PlatformCopy.isAppleMobile ? 1.0 : 0.0,
    );
    _navHint = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 520),
    );
    if (!PlatformCopy.isAppleMobile) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _appear.forward();
        }
      });
    }
  }

  void _twoFingerOnPointerDown(PointerDownEvent e) {
    _activePointers++;
    if (_activePointers == 2) {
      _twoFingerOrigin = e.position;
      _twoFingerDx = 0.0;
    }
  }

  void _twoFingerOnPointerMove(PointerMoveEvent e) {
    if (_activePointers >= 2 && _twoFingerOrigin != null) {
      _twoFingerDx = e.position.dx - _twoFingerOrigin!.dx;
    }
  }

  void _twoFingerOnPointerEnd() {
    final dx = _twoFingerDx;
    if (_activePointers == 2 && dx.abs() > _twoFingerSwipeThreshold) {
      final dir = dx > 0 ? -1 : 1; // swipe right = back (prev), left = next
      _flashNavHint(dir);
      EventLog.instance.log(
        'memo.twoFingerSwipe',
        where: 'memo:${_memo.id}',
        details: <String, Object?>{'dx': dx.round(), 'dir': dir},
      );
      _switchAdjacentMemo(dir);
    }
    _activePointers = (_activePointers - 1).clamp(0, 10);
    if (_activePointers < 2) {
      _twoFingerOrigin = null;
      _twoFingerDx = 0.0;
    }
  }

  void _flashNavHint(int dir) {
    setState(() => _navHintDirection = dir);
    HapticFeedback.lightImpact();
    _navHint.forward(from: 0).whenComplete(() {
      if (!mounted) {
        return;
      }
      setState(() => _navHintDirection = 0);
    });
  }

  Widget _buildNavHintOverlay() {
    if (_navHintDirection == 0) {
      return const SizedBox.shrink();
    }
    final isBack = _navHintDirection < 0;
    return Positioned.fill(
      child: IgnorePointer(
        child: AnimatedBuilder(
          animation: _navHint,
          builder: (ctx, _) {
            final v = _navHint.value;
            // Triangular fade: ramp up in first 35%, fade out the rest.
            final fade = (v < 0.35 ? v / 0.35 : (1.0 - v) / 0.65)
                .clamp(0.0, 1.0);
            final slide = 18 * (1.0 - fade);
            return Align(
              alignment: isBack
                  ? Alignment.centerLeft
                  : Alignment.centerRight,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: 24 + (isBack ? slide : -slide).abs(),
                ),
                child: Opacity(
                  opacity: fade,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(28),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          isBack
                              ? Icons.arrow_back_rounded
                              : Icons.arrow_forward_rounded,
                          color: Colors.white,
                          size: 20,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          isBack ? 'Previous memo' : 'Next memo',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  void didUpdateWidget(covariant MemoWindowPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.memo.id != widget.memo.id) {
      _contentController.removeListener(_emitContent);
      _memo = widget.memo;
      _undoStack.clear();
      _replaceContentControllerForActiveTab(forceSyncFromActiveTab: true);
      _contentController.addListener(_emitContent);
      _nameController.text = _memo.name;
    } else if (oldWidget.memo.updatedAtIso != widget.memo.updatedAtIso &&
        widget.memo.updatedAtIso != _memo.updatedAtIso) {
      final incoming = widget.memo;
      final sameTab = incoming.selectedTabIndex == _memo.selectedTabIndex;
      final sameBody =
          incoming.tabs[incoming.selectedTabIndex.clamp(0, incoming.tabs.length - 1)]
              .content ==
          _contentController.text;
      _memo = incoming;
      // iCloud/survival bumps updatedAtIso — rebuilding the TextField here
      // was stealing focus and replaying the open animation perceptually.
      if (!PlatformCopy.isAppleMobile || !sameTab || !sameBody) {
        _replaceContentControllerForActiveTab();
      }
      if (!_editingName) {
        _nameController.text = _memo.name;
      }
    }
  }

  @override
  void dispose() {
    _compositionSafetyTimer?.cancel();
    _emitDebounce?.cancel();
    _inlineNameCommitDebounce?.cancel();
    _inlineTabCommitDebounce?.cancel();
    _contentController.removeListener(_emitContent);
    _contentController.dispose();
    _bodyFocus.dispose();
    _nameFocus.removeListener(_onNameFocusChange);
    _nameFocus.dispose();
    _nameController.dispose();
    _tabRenameController?.dispose();
    _tabRenameFocus?.dispose();
    _appear.dispose();
    _navHint.dispose();
    super.dispose();
  }

  void _notifyMemoChangedToParent() {
    // Defer past the current platform text-input frame (dictation / IME teardown).
    scheduleMicrotask(() {
      if (!mounted) {
        return;
      }
      try {
        final body = _sanitizeUtf16(_contentController.text);
        if (!_suppressUndoPush && body != _lastUndoCheckpoint) {
          _undoStack.add(_lastUndoCheckpoint);
          if (_undoStack.length > 10) {
            _undoStack.removeAt(0);
          }
          _redoStack.clear();
          _lastUndoCheckpoint = body;
        }
        widget.onMemoChanged(_memo);
      } catch (_) {
        // Avoid cascading errors while the engine finishes marked text.
      }
    });
  }

  void _pulseSafetyDeferred() {
    scheduleMicrotask(() {
      if (!mounted) {
        return;
      }
      try {
        widget.onSafetyPulse?.call();
      } catch (_) {}
    });
  }

  void _emitContent() {
    try {
      final composing = _contentController.value.composing;
      final composingNow = composing.isValid && !composing.isCollapsed;
      if (composingNow) {
        _hadOpenComposition = true;
        _emitDebounce?.cancel();
        _compositionSafetyTimer?.cancel();
        _compositionSafetyTimer = Timer(const Duration(seconds: 3), () {
          _compositionSafetyTimer = null;
          _pulseSafetyDeferred();
        });
        return;
      }
      _compositionSafetyTimer?.cancel();
      _compositionSafetyTimer = null;

      // Belt-and-suspenders: if any IME slipped a mutilated image token past
      // the controller's value-setter guard, scrub it here before the giant
      // base64 wall ever reaches storage / preview.
      final brokenScrub = memoStripBrokenImageTokens(_contentController.text);
      if (brokenScrub.text != _contentController.text) {
        _contentController.removeListener(_emitContent);
        final cursor = brokenScrub.deletedAt.isNotEmpty
            ? brokenScrub.deletedAt.first
            : brokenScrub.text.length;
        _contentController.value = TextEditingValue(
          text: brokenScrub.text,
          selection: TextSelection.collapsed(
            offset: cursor.clamp(0, brokenScrub.text.length),
          ),
        );
        _contentController.addListener(_emitContent);
      }

      final sanitized = _sanitizeUtf16(_contentController.text);

      final selected = _memo.selectedTabIndex;
      final tabs = List<MemoInnerTab>.from(_memo.tabs);
      tabs[selected] = tabs[selected].copyWith(content: sanitized);
      _memo = _memo.copyWith(
        tabs: tabs,
        updatedAtIso: DateTime.now().toIso8601String(),
      );
      _lastCommittedBody = sanitized;
      // Rebuilding the whole panel on every keystroke on iPhone dropped keyboard
      // focus; mobile has no inline preview that needs live setState here.
      if (mounted && !PlatformCopy.isAppleMobile) {
        setState(() {});
      }

      _emitDebounce?.cancel();
      final flushImmediately = _hadOpenComposition;
      _hadOpenComposition = false;
      if (flushImmediately) {
        _notifyMemoChangedToParent();
        _pulseSafetyDeferred();
        return;
      }
      final debounce = PlatformCopy.isAppleMobile
          ? _mobileTypingPersistDebounce
          : const Duration(milliseconds: 420);
      _emitDebounce = Timer(debounce, () {
        if (!mounted) {
          return;
        }
        _notifyMemoChangedToParent();
      });
    } catch (_) {
      // Dictation can leave the controller in a transient state; skip this tick.
    }
  }

  void _undoContent() {
    if (_undoStack.isEmpty) {
      return;
    }
    final prev = _undoStack.removeLast();
    _redoStack.add(_contentController.text);
    if (_redoStack.length > 10) {
      _redoStack.removeAt(0);
    }
    _applyHistoryText(prev);
  }

  void _redoContent() {
    if (_redoStack.isEmpty) {
      return;
    }
    final next = _redoStack.removeLast();
    _undoStack.add(_contentController.text);
    if (_undoStack.length > 10) {
      _undoStack.removeAt(0);
    }
    _applyHistoryText(next);
  }

  void _applyHistoryText(String text) {
    _suppressUndoPush = true;
    _contentController.removeListener(_emitContent);
    _contentController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _contentController.addListener(_emitContent);
    final selected = _memo.selectedTabIndex;
    final tabs = List<MemoInnerTab>.from(_memo.tabs);
    tabs[selected] = tabs[selected].copyWith(content: text);
    _memo = _memo.copyWith(
      tabs: tabs,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    _lastCommittedBody = text;
    _lastUndoCheckpoint = text;
    widget.onMemoChanged(_memo);
    _suppressUndoPush = false;
    setState(() {});
  }

  void _pushManualUndoCheckpoint() {
    final body = _contentController.text;
    if (body == _lastUndoCheckpoint) {
      return;
    }
    _undoStack.add(_lastUndoCheckpoint);
    if (_undoStack.length > 10) {
      _undoStack.removeAt(0);
    }
    _redoStack.clear();
    _lastUndoCheckpoint = body;
  }

  void _selectAllBodyText() {
    final text = _contentController.text;
    _contentController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: text.length,
    );
    _bodyFocus.requestFocus();
  }

  Future<void> _copyAllBodyText() async {
    final text = _contentController.text;
    if (text.isEmpty) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Nothing to copy.')),
      );
      return;
    }
    _selectAllBodyText();
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied all (${text.length} characters).')),
    );
    EventLog.instance.log('editor.copyAll', where: 'memo:${_memo.id}');
  }

  Future<void> _cutAllBodyText() async {
    final text = _contentController.text;
    if (text.isEmpty) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Nothing to cut.')),
      );
      return;
    }
    _pushManualUndoCheckpoint();
    _selectAllBodyText();
    await Clipboard.setData(ClipboardData(text: text));
    _contentController.removeListener(_emitContent);
    _contentController.value = const TextEditingValue();
    _contentController.addListener(_emitContent);
    final tabs = List<MemoInnerTab>.from(_memo.tabs);
    final selected = _memo.selectedTabIndex;
    tabs[selected] = tabs[selected].copyWith(content: '');
    _memo = _memo.copyWith(
      tabs: tabs,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    _lastCommittedBody = '';
    _lastUndoCheckpoint = '';
    widget.onMemoChanged(_memo);
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Cut all (${text.length} characters).')),
    );
    EventLog.instance.log('editor.cutAll', where: 'memo:${_memo.id}');
    setState(() {});
  }

  void _addInnerTab() {
    EventLog.instance.log(
      'tab.add',
      where: 'memo:${_memo.id}',
      details: <String, Object?>{'count': _memo.tabs.length + 1},
    );
    final tabs = List<MemoInnerTab>.from(_memo.tabs)
      ..add(MemoInnerTab.newTab(index: _memo.tabs.length + 1));
    _memo = _memo.copyWith(
      tabs: tabs,
      selectedTabIndex: tabs.length - 1,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    _undoStack.clear();
    _redoStack.clear();
    _replaceContentControllerForActiveTab(forceSyncFromActiveTab: true);
    widget.onMemoChanged(_memo);
    setState(() {});
  }

  Future<void> _confirmDeleteTabWithDialog(int index) async {
    if (_memo.tabs.length <= 1) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Each memo needs at least one tab.')),
      );
      return;
    }
    final tab = _memo.tabs[index];
    if (!mounted) {
      return;
    }
    final delete = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) {
        return AlertDialog(
          title: const Text('Delete tab?'),
          content: Text(
            'Remove “${tab.title}” and its text? You can undo right after.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );
    if (delete == true && mounted) {
      HapticFeedback.mediumImpact();
      _confirmDeleteTabInline(index);
    }
  }

  void _confirmDeleteTabInline(int index) {
    if (_memo.tabs.length <= 1) {
      return;
    }
    final removed = _memo.tabs[index];
    final messenger = ScaffoldMessenger.maybeOf(context);
    _removeTabAt(index);
    messenger?.clearSnackBars();
    messenger?.showSnackBar(
      SnackBar(
        content: Text('Removed tab “${removed.title}”.'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () => _restoreRemovedTab(index, removed),
        ),
      ),
    );
  }

  void _restoreRemovedTab(int originalIndex, MemoInnerTab tab) {
    final tabs = List<MemoInnerTab>.from(_memo.tabs);
    final clampedIndex = originalIndex.clamp(0, tabs.length);
    tabs.insert(clampedIndex, tab);
    _memo = _memo.copyWith(
      tabs: tabs,
      selectedTabIndex: clampedIndex,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    _undoStack.clear();
    _redoStack.clear();
    _replaceContentControllerForActiveTab(forceSyncFromActiveTab: true);
    widget.onMemoChanged(_memo);
    setState(() {});
  }

  void _removeTabAt(int index) {
    if (_memo.tabs.length <= 1) {
      return;
    }
    final tabs = List<MemoInnerTab>.from(_memo.tabs)..removeAt(index);
    var newSel = _memo.selectedTabIndex;
    if (index < newSel) {
      newSel -= 1;
    } else if (index == newSel) {
      newSel = newSel.clamp(0, tabs.length - 1);
    }
    _memo = _memo.copyWith(
      tabs: tabs,
      selectedTabIndex: newSel.clamp(0, tabs.length - 1),
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    _undoStack.clear();
    _redoStack.clear();
    _replaceContentControllerForActiveTab(forceSyncFromActiveTab: true);
    widget.onMemoChanged(_memo);
    setState(() {});
  }

  void _selectInnerTab(int index) {
    if (_editingName) {
      _commitInlineName(reason: 'tabSwitch');
    }
    if (_editingTabIndex != null) {
      _commitInlineTab(_editingTabIndex!);
    }
    if (index == _memo.selectedTabIndex) {
      return;
    }
    EventLog.instance.log(
      'tab.select',
      where: 'memo:${_memo.id}',
      details: <String, Object?>{'from': _memo.selectedTabIndex, 'to': index},
    );
    _memo = _memo.copyWith(
      selectedTabIndex: index,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    _undoStack.clear();
    _redoStack.clear();
    _replaceContentControllerForActiveTab(forceSyncFromActiveTab: true);
    widget.onMemoChanged(_memo);
    setState(() {});
  }

  /// When [forceSyncFromActiveTab] is true (user switched tabs, added/removed a
  /// tab, or opened a different memo), always load the active tab's text even
  /// if dictation / IME still has an open composition. Otherwise a tap on
  /// another tab could change the highlight while the editor kept the old tab.
  void _replaceContentControllerForActiveTab({
    bool forceSyncFromActiveTab = false,
  }) {
    final tab = _memo.activeTab;
    final composing = _contentController.value.composing;
    if (!forceSyncFromActiveTab &&
        composing.isValid &&
        !composing.isCollapsed) {
      return;
    }
    final safeText = _sanitizeUtf16(tab.content);
    _contentController
      ..removeListener(_emitContent)
      ..value = TextEditingValue(
        text: safeText,
        selection: TextSelection.collapsed(offset: safeText.length),
      )
      ..addListener(_emitContent);
    _lastCommittedBody = safeText;
    _lastUndoCheckpoint = safeText;
  }

  Future<void> _insertImageFromFile() async {
    EventLog.instance.log('image.pick.desktop', where: 'memo:${_memo.id}');
    final file = await openFile(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(
          label: 'Images',
          extensions: <String>['png', 'jpg', 'jpeg', 'gif', 'webp'],
        ),
      ],
    );
    if (file == null) {
      return;
    }
    try {
      final bytes = await file.readAsBytes();
      final ext = file.name.split('.').last.toLowerCase();
      final mime = switch (ext) {
        'jpg' || 'jpeg' => 'image/jpeg',
        'gif' => 'image/gif',
        'webp' => 'image/webp',
        _ => 'image/png',
      };
      _pushManualUndoCheckpoint();
      memoInsertInlineImageToken(
        _contentController,
        'data:$mime;base64,${base64Encode(bytes)}',
      );
      _emitContent();
      setState(() {});
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not insert image.')),
        );
      }
    }
  }

  Future<void> _insertImageFromMobile({required ImageSource source}) async {
    EventLog.instance.log(
      'image.pick.mobile',
      where: 'memo:${_memo.id}',
      details: <String, Object?>{'src': source.name},
    );
    try {
      final picker = ImagePicker();
      final picked = await picker.pickImage(
        source: source,
        maxWidth: 2048,
        imageQuality: 86,
      );
      if (picked == null) {
        return;
      }
      final bytes = await File(picked.path).readAsBytes();
      final lower = picked.name.toLowerCase();
      final mime = lower.endsWith('.jpg') || lower.endsWith('.jpeg')
          ? 'image/jpeg'
          : lower.endsWith('.gif')
              ? 'image/gif'
              : lower.endsWith('.webp')
                  ? 'image/webp'
                  : 'image/png';
      _pushManualUndoCheckpoint();
      memoInsertInlineImageToken(
        _contentController,
        'data:$mime;base64,${base64Encode(bytes)}',
      );
      _emitContent();
      setState(() {});
    } catch (e) {
      EventLog.instance.log(
        'image.pick.error',
        where: 'memo:${_memo.id}',
        details: <String, Object?>{'msg': e.toString()},
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not insert image: $e')),
        );
      }
    }
  }

  Future<void> _showMobileAddMediaSheet() async {
    final accent = widget.settings.accentColor;
    await showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  width: 44,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                ListTile(
                  leading: Icon(Icons.photo_library_rounded, color: accent),
                  title: const Text('Choose from gallery'),
                  onTap: () {
                    Navigator.of(sheetCtx).maybePop();
                    unawaited(
                      _insertImageFromMobile(source: ImageSource.gallery),
                    );
                  },
                ),
                ListTile(
                  leading: Icon(Icons.photo_camera_rounded, color: accent),
                  title: const Text('Take a photo'),
                  onTap: () {
                    Navigator.of(sheetCtx).maybePop();
                    unawaited(
                      _insertImageFromMobile(source: ImageSource.camera),
                    );
                  },
                ),
                ListTile(
                  leading: Icon(Icons.content_paste_rounded, color: accent),
                  title: const Text('Paste from clipboard'),
                  subtitle: const Text(
                    'Works when an image data URI is copied.',
                  ),
                  onTap: () {
                    Navigator.of(sheetCtx).maybePop();
                    unawaited(_pasteImageTokenFromClipboard());
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildMobilePlusButton(Color accentColor) {
    final viewInsets = MediaQuery.viewInsetsOf(context).bottom;
    // When the keyboard is open the pull-down bar is pinned at the
    // keyboard's top edge (~48 px tall). Stack the + above that bar so the
    // two affordances don't collide.
    final liftAboveHandle = viewInsets > 0 ? 120.0 : 14.0;
    return Positioned(
      right: 14,
      bottom: viewInsets + liftAboveHandle,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: () => unawaited(_showMobileAddMediaSheet()),
          child: Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: const Color(0xFF6B7280).withValues(alpha: 0.28),
              shape: BoxShape.circle,
              border: Border.all(
                color: const Color(0xFF6B7280).withValues(alpha: 0.18),
                width: 0.5,
              ),
            ),
            child: const Icon(
              Icons.add_rounded,
              color: Color(0xCC1F2937),
              size: 20,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _pasteImageTokenFromClipboard() async {
    EventLog.instance.log(
      'image.paste.try',
      where: 'memo:${_memo.id}',
    );
    // 1. Native clipboard image (UIPasteboard / NSPasteboard) — copy a photo
    //    from Photos, Safari, Preview, screenshot, etc.
    final bytes = await ClipboardImageReader.readImage();
    if (bytes != null && bytes.isNotEmpty) {
      _pushManualUndoCheckpoint();
      memoInsertInlineImageToken(
        _contentController,
        'data:image/png;base64,${base64Encode(bytes)}',
      );
      _emitContent();
      setState(() {});
      EventLog.instance.log(
        'image.paste.ok',
        where: 'memo:${_memo.id}',
        details: <String, Object?>{'src': 'native', 'bytes': bytes.length},
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Photo pasted.'),
            duration: Duration(seconds: 1),
          ),
        );
      }
      return;
    }
    // 2. Text fallback — accepts an already-encoded `data:image/...;base64,…`
    //    URI in case the user pasted an export from another tool.
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text != null && text.startsWith('data:image/')) {
      _pushManualUndoCheckpoint();
      memoInsertInlineImageToken(_contentController, text);
      _emitContent();
      setState(() {});
      EventLog.instance.log(
        'image.paste.ok',
        where: 'memo:${_memo.id}',
        details: <String, Object?>{'src': 'dataUri'},
      );
      return;
    }
    EventLog.instance.log(
      'image.paste.empty',
      where: 'memo:${_memo.id}',
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'No image on the clipboard. Try the + button → Gallery instead.',
          ),
        ),
      );
    }
  }

  /// Apple-Notes-style action sheet for an inline photo. Fires when the user
  /// taps or long-presses a rendered image. Keeps the actions short: copy the
  /// underlying data URI to the clipboard, save (desktop only via file
  /// dialog), or delete the photo from the note.
  Future<void> _showImageActionSheet(String token, String dataUri) async {
    if (!mounted) {
      return;
    }
    EventLog.instance.log('image.actions.open', where: 'memo:${_memo.id}');
    final accent = widget.settings.accentColor;
    final canSaveToFile = !PlatformCopy.isAppleMobile;
    await showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  width: 44,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                ListTile(
                  leading: Icon(Icons.copy_rounded, color: accent),
                  title: const Text('Copy'),
                  subtitle: const Text('Copy photo data URI to clipboard'),
                  onTap: () {
                    Navigator.of(sheetCtx).maybePop();
                    unawaited(_copyImageToken(dataUri));
                  },
                ),
                if (canSaveToFile)
                  ListTile(
                    leading: Icon(Icons.save_alt_rounded, color: accent),
                    title: const Text('Save…'),
                    onTap: () {
                      Navigator.of(sheetCtx).maybePop();
                      unawaited(_saveImageBytes(dataUri));
                    },
                  ),
                ListTile(
                  leading: const Icon(Icons.delete_outline_rounded,
                      color: Color(0xFFB91C1C)),
                  title: const Text('Delete photo'),
                  textColor: const Color(0xFFB91C1C),
                  onTap: () {
                    Navigator.of(sheetCtx).maybePop();
                    _deleteImageToken(token);
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _copyImageToken(String dataUri) async {
    await Clipboard.setData(ClipboardData(text: dataUri));
    EventLog.instance.log('image.actions.copy', where: 'memo:${_memo.id}');
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Photo copied. Paste back with the clipboard button.'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _saveImageBytes(String dataUri) async {
    final bytes = memoDecodeDataUriImage(dataUri);
    if (bytes == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not decode photo.')),
        );
      }
      return;
    }
    try {
      final location = await getSaveLocation(
        suggestedName: 'memo-photo-${DateTime.now().millisecondsSinceEpoch}.png',
        acceptedTypeGroups: const <XTypeGroup>[
          XTypeGroup(label: 'PNG', extensions: <String>['png']),
        ],
      );
      if (location == null) {
        return;
      }
      await File(location.path).writeAsBytes(bytes);
      EventLog.instance.log('image.actions.save', where: 'memo:${_memo.id}');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Saved to ${location.path}.')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not save: $e')),
        );
      }
    }
  }

  void _deleteImageToken(String token) {
    _pushManualUndoCheckpoint();
    _contentController.removeInlineImageToken(token);
    EventLog.instance.log('image.actions.delete', where: 'memo:${_memo.id}');
    _emitContent();
    if (!mounted) {
      return;
    }
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Photo deleted.'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: _undoContent,
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  String _sanitizeUtf16(String text) {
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

  // ---- Inline name editing -------------------------------------------------

  double get _keyboardInsetPx {
    if (!mounted) {
      return 0;
    }
    return MediaQuery.viewInsetsOf(context).bottom;
  }

  void _onMobileBackPressed() {
    _logInput('back.tap');
    EventLog.instance.log(
      'memo.close.byBackButton',
      where: 'memo:${_memo.id}',
    );
    unawaited(_backToBoard(forced: false));
  }

  void _onMobileBodyTap() {
    if (_editingName) {
      _commitInlineName(reason: 'bodyTap');
    }
    if (_editingTabIndex != null) {
      _commitInlineTab(_editingTabIndex!);
    }
    _logInput('body.tap', extra: <String, Object?>{'hadFocus': _bodyFocus.hasFocus});
    if (!_bodyFocus.hasFocus) {
      _bodyFocus.requestFocus();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      _logInput(
        _bodyFocus.hasFocus ? 'body.focusAfterTap' : 'body.focusFailedAfterTap',
        extra: <String, Object?>{'kb': _keyboardInsetPx.round()},
      );
      if (_bodyFocus.hasFocus) {
        MemoKeyboardGuard.instance.recordShow(
          target: 'body',
          memoId: _memo.id,
        );
      }
    });
  }

  void _logInput(
    String action, {
    Map<String, Object?> extra = const <String, Object?>{},
  }) {
    if (!PlatformCopy.isAppleMobile) {
      return;
    }
    final kb = _keyboardInsetPx;
    final details = <String, Object?>{
      'body': _bodyFocus.hasFocus,
      'name': _nameFocus.hasFocus,
      'editingName': _editingName,
      'kb': kb.round(),
      ...extra,
    };
    final detailStr = details.entries
        .map((e) => '${e.key}=${e.value}')
        .join(' ');
    unawaited(
      MemoSafetyNet.appendLog('input: $action $detailStr'),
    );
    EventLog.instance.log(
      'input.$action',
      where: 'memo:${_memo.id}',
      details: details,
    );
  }

  void _onNameFocusChange() {
    if (_nameFocus.hasFocus) {
      _inlineNameCommitDebounce?.cancel();
      return;
    }
    if (!_editingName) {
      return;
    }
    _inlineNameCommitDebounce?.cancel();
    final delay = PlatformCopy.isAppleMobile
        ? const Duration(milliseconds: 200)
        : Duration.zero;
    _inlineNameCommitDebounce = Timer(delay, () {
      if (!mounted || _nameFocus.hasFocus || !_editingName) {
        return;
      }
      _commitInlineName(reason: 'blur');
    });
  }

  void _beginEditName() {
    if (_editingName) {
      return;
    }
    _logInput('title.beginTap');
    if (_editingTabIndex != null) {
      _commitInlineTab(_editingTabIndex!);
    }
    if (_bodyFocus.hasFocus) {
      _bodyFocus.unfocus();
    }
    setState(() {
      _editingName = true;
      _nameController.text = _memo.name;
      _nameController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _nameController.text.length,
      );
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_editingName) {
        return;
      }
      _nameFocus.requestFocus();
      _logInput('title.focus', extra: <String, Object?>{'kb': _keyboardInsetPx.round()});
      MemoKeyboardGuard.instance.recordShow(
        target: 'name',
        memoId: _memo.id,
      );
    });
  }

  void _commitInlineName({String reason = 'unknown'}) {
    if (!_editingName) {
      return;
    }
    _inlineNameCommitDebounce?.cancel();
    _logInput('title.commit', extra: <String, Object?>{'reason': reason});
    final newName = _nameController.text.trim();
    if (_nameFocus.hasFocus) {
      _nameFocus.unfocus();
    }
    setState(() => _editingName = false);
    if (newName.isEmpty || newName == _memo.name) {
      _nameController.text = _memo.name;
      return;
    }
    _memo = _memo.copyWith(
      name: newName,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    widget.onMemoChanged(_memo);
  }

  // ---- Inline tab editing --------------------------------------------------

  void _beginEditTab(int index) {
    if (_editingName) {
      _commitInlineName(reason: 'tabEdit');
    }
    if (_editingTabIndex != null && _editingTabIndex != index) {
      _commitInlineTab(_editingTabIndex!);
    }
    if (_editingTabIndex == index) {
      return;
    }
    _logInput('tab.beginTap', extra: <String, Object?>{'index': index});
    if (_bodyFocus.hasFocus) {
      _bodyFocus.unfocus();
    }
    _tabRenameController?.dispose();
    _tabRenameFocus?.dispose();
    final c = TextEditingController(text: _memo.tabs[index].title);
    c.selection = TextSelection(
      baseOffset: 0,
      extentOffset: c.text.length,
    );
    final f = FocusNode();
    f.addListener(() {
      if (f.hasFocus) {
        _inlineTabCommitDebounce?.cancel();
        return;
      }
      if (_editingTabIndex != index) {
        return;
      }
      _inlineTabCommitDebounce?.cancel();
      final delay = PlatformCopy.isAppleMobile
          ? const Duration(milliseconds: 200)
          : Duration.zero;
      _inlineTabCommitDebounce = Timer(delay, () {
        if (!mounted || f.hasFocus || _editingTabIndex != index) {
          return;
        }
        _commitInlineTab(index);
      });
    });
    setState(() {
      _editingTabIndex = index;
      _tabRenameController = c;
      _tabRenameFocus = f;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _editingTabIndex == index) {
        f.requestFocus();
        _logInput('tab.focus', extra: <String, Object?>{'index': index});
        MemoKeyboardGuard.instance.recordShow(
          target: 'tab',
          memoId: _memo.id,
        );
      }
    });
  }

  void _commitInlineTab(int index) {
    final controller = _tabRenameController;
    if (controller == null || _editingTabIndex != index) {
      return;
    }
    _inlineTabCommitDebounce?.cancel();
    _logInput('tab.commit', extra: <String, Object?>{'index': index});
    final newTitle = controller.text.trim();
    final focus = _tabRenameFocus;
    if (focus != null && focus.hasFocus) {
      focus.unfocus();
    }
    setState(() {
      _editingTabIndex = null;
    });
    if (newTitle.isEmpty || newTitle == _memo.tabs[index].title) {
      return;
    }
    final tabs = List<MemoInnerTab>.from(_memo.tabs);
    tabs[index] = tabs[index].copyWith(title: newTitle);
    _memo = _memo.copyWith(
      tabs: tabs,
      updatedAtIso: DateTime.now().toIso8601String(),
    );
    widget.onMemoChanged(_memo);
  }

  void _hideKeyboard({required String reason}) {
    final caller = StackTrace.current
        .toString()
        .split('\n')
        .skip(1)
        .take(2)
        .join(' | ');
    MemoKeyboardGuard.instance.recordHide(
      reason: reason,
      memoId: _memo.id,
      caller: caller,
    );
    _logInput(
      'keyboard.hide',
      extra: <String, Object?>{'reason': reason, 'caller': caller},
    );
    _bodyFocus.unfocus();
    _nameFocus.unfocus();
    SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
  }

  void _onBackSwipeStart(DragStartDetails details) {
    if (!PlatformCopy.isAppleMobile) {
      return;
    }
    if (details.localPosition.dx > _backSwipeEdgeWidth) {
      return;
    }
    _backSwipePending = true;
    _backSwipeAccumulatedDx = 0;
    _backSwipeActive = false;
  }

  void _onBackSwipeUpdate(DragUpdateDetails details) {
    if (_backSwipePending) {
      _backSwipeAccumulatedDx += details.delta.dx;
      if (_backSwipeAccumulatedDx < _backSwipeDragSlopPx) {
        return;
      }
      _backSwipePending = false;
      _backSwipeActive = true;
      EventLog.instance.log(
        'gesture.backSwipe.start',
        where: 'memo:${_memo.id}',
      );
    }
    if (!_backSwipeActive) {
      return;
    }
    final width = MediaQuery.sizeOf(context).width;
    setState(() {
      _backSwipeDx = (_backSwipeDx + details.delta.dx).clamp(0.0, width);
    });
  }

  Future<void> _onBackSwipeEnd(DragEndDetails details) async {
    _backSwipePending = false;
    _backSwipeAccumulatedDx = 0;
    if (!_backSwipeActive) {
      return;
    }
    _backSwipeActive = false;
    final vx = details.velocity.pixelsPerSecond.dx;
    final width = MediaQuery.sizeOf(context).width;
    final shouldClose =
        _backSwipeDx > _backSwipeCommitDistance || vx > 520;
    if (shouldClose) {
      EventLog.instance.log(
        'gesture.backSwipe.commit',
        where: 'memo:${_memo.id}',
        details: <String, Object?>{
          'dx': _backSwipeDx.round(),
          'vx': vx.round(),
        },
      );
      setState(() => _backSwipeDx = width);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      if (!mounted) {
        return;
      }
      setState(() => _backSwipeDx = 0);
      await _backToBoard();
      return;
    }
    EventLog.instance.log('gesture.backSwipe.cancel', where: 'memo:${_memo.id}');
    setState(() => _backSwipeDx = 0);
  }

  void _onBackSwipeCancel() {
    _backSwipePending = false;
    _backSwipeAccumulatedDx = 0;
    if (!_backSwipeActive) {
      return;
    }
    _backSwipeActive = false;
    setState(() => _backSwipeDx = 0);
  }

  Future<void> _backToBoard({bool forced = false}) async {
    if (PlatformCopy.isAppleMobile &&
        MemoKeyboardGuard.instance.shouldBlockEditorClose(forced: forced)) {
      _logInput('backToBoard.blockedByGuard');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Keyboard just opened. Don\'t swipe the top gray bar — '
              'it closes the memo. Use Done or Hide keyboard first.',
            ),
            duration: Duration(seconds: 3),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    _hideKeyboard(reason: 'backToBoard');
    if (_editingName) {
      _commitInlineName(reason: 'backToBoard');
    }
    if (_editingTabIndex != null) {
      _commitInlineTab(_editingTabIndex!);
    }
    if (mounted) {
      setState(() {
        _backSwipeDx = 0;
        _backSwipeActive = false;
      });
    }
    if (PlatformCopy.isAppleMobile) {
      try {
        await _appear.reverse().orCancel;
      } catch (_) {
        // Animation canceled (e.g. another close started); ignore.
      }
    }
    if (!mounted) {
      return;
    }
    final exit = widget.onMobileBackToBoard;
    if (exit != null) {
      exit();
    } else {
      widget.onMinimize();
    }
  }

  void _switchAdjacentMemo(int direction) {
    if (_editingName) {
      _commitInlineName(reason: 'switchMemo');
    }
    if (_editingTabIndex != null) {
      _commitInlineTab(_editingTabIndex!);
    }
    final switcher = widget.onMobileSwitchMemo;
    if (switcher == null) {
      return;
    }
    switcher(direction);
  }

  // ---- Widget builders -----------------------------------------------------

  /// Custom selection toolbar — iPhone keeps a **short** strip (Copy/Cut/Paste
  /// / Select all when present) plus **Bold** and **Underline** so Apple’s
  /// toolbar cap does not drop formatting off the end.
  Widget _buildSelectionMenu(
    BuildContext context,
    EditableTextState state,
  ) {
    final pool = List<ContextMenuButtonItem>.from(
      state.contextMenuButtonItems,
    );

    ContextMenuButtonItem? takeWhere(
      bool Function(ContextMenuButtonItem) test,
    ) {
      for (var i = 0; i < pool.length; i++) {
        if (test(pool[i])) {
          return pool.removeAt(i);
        }
      }
      return null;
    }

    bool labelOneOf(ContextMenuButtonItem i, List<String> exactLower) {
      final t = (i.label ?? '').trim().toLowerCase();
      return exactLower.contains(t);
    }

    bool labelSelectAll(ContextMenuButtonItem i) {
      final t = (i.label ?? '').trim().toLowerCase();
      return t.contains('select all') ||
          t.contains('select_all') ||
          t == '全选' ||
          t == 'すべて選択';
    }

    final copy = takeWhere(
      (i) => labelOneOf(i, <String>['copy', '복사', 'コピー', '拷贝']),
    );
    final cut = takeWhere(
      (i) => labelOneOf(i, <String>['cut', '잘라내기', '切り取り', '剪切']),
    );
    final paste = takeWhere(
      (i) => labelOneOf(
        i,
        <String>['paste', '붙여넣기', '粘贴', '貼り付け', 'ペースト'],
      ),
    );
    final selectAll = takeWhere(labelSelectAll);

    final bold = ContextMenuButtonItem(
      label: 'Bold',
      onPressed: () {
        ContextMenuController.removeAny();
        _pushManualUndoCheckpoint();
        memoWrapSelection(_contentController, '**', '**');
        _emitContent();
      },
    );
    final underline = ContextMenuButtonItem(
      label: 'Underline',
      onPressed: () {
        ContextMenuController.removeAny();
        _pushManualUndoCheckpoint();
        memoWrapSelection(_contentController, '<u>', '</u>');
        _emitContent();
      },
    );

    final buttonItems = <ContextMenuButtonItem>[];

    if (PlatformCopy.isAppleMobile) {
      final extractedAny =
          copy != null || cut != null || paste != null || selectAll != null;
      if (extractedAny) {
        if (copy != null) {
          buttonItems.add(copy);
        }
        if (cut != null) {
          buttonItems.add(cut);
        }
        if (paste != null) {
          buttonItems.add(paste);
        }
        if (selectAll != null) {
          buttonItems.add(selectAll);
        }
      } else {
        // System labels did not match (e.g. symbol-only). Keep a short slice
        // so Bold/Underline are not truncated off the end of the toolbar.
        buttonItems.addAll(
          List<ContextMenuButtonItem>.from(
            state.contextMenuButtonItems,
          ).take(5),
        );
      }
      buttonItems.add(bold);
      buttonItems.add(underline);
    } else {
      if (copy != null) {
        buttonItems.add(copy);
      }
      if (cut != null) {
        buttonItems.add(cut);
      }
      if (paste != null) {
        buttonItems.add(paste);
      }
      if (selectAll != null) {
        buttonItems.add(selectAll);
      }
      buttonItems.addAll(pool);
      buttonItems.add(bold);
      buttonItems.add(underline);
    }

    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: state.contextMenuAnchors,
      buttonItems: buttonItems,
    );
  }

  /// Ctrl/Cmd+Z and Ctrl/Cmd+Shift+Z (and Ctrl/Cmd+Y redo) while the memo body
  /// field has focus — works on iPhone / iPad with an external keyboard too.
  Widget _wrapMemoEditorShortcuts(Widget child) {
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true): _undoContent,
        const SingleActivator(LogicalKeyboardKey.keyZ, meta: true): _undoContent,
        const SingleActivator(
          LogicalKeyboardKey.keyZ,
          control: true,
          shift: true,
        ): _redoContent,
        const SingleActivator(
          LogicalKeyboardKey.keyZ,
          meta: true,
          shift: true,
        ): _redoContent,
        const SingleActivator(LogicalKeyboardKey.keyY, control: true): _redoContent,
        const SingleActivator(LogicalKeyboardKey.keyY, meta: true): _redoContent,
      },
      child: child,
    );
  }

  Widget _buildBodyTextField({
    required String? family,
    required Color innerText,
    required double fontSize,
    required Color accentColor,
    bool autofocus = false,
  }) {
    return TextField(
      key: ValueKey<String>(
        'panel_body_${_memo.id}_tab${_memo.selectedTabIndex}',
      ),
      focusNode: _bodyFocus,
      autofocus: autofocus,
      onTap: PlatformCopy.isAppleMobile ? _onMobileBodyTap : null,
      controller: _contentController,
      expands: true,
      maxLines: null,
      minLines: null,
      keyboardType: TextInputType.multiline,
      textInputAction: TextInputAction.newline,
      textAlignVertical: TextAlignVertical.top,
      autocorrect: MemoDesktopTextFieldOptions.autocorrect,
      enableSuggestions: MemoDesktopTextFieldOptions.enableSuggestions,
      smartDashesType: MemoDesktopTextFieldOptions.smartDashesType,
      smartQuotesType: MemoDesktopTextFieldOptions.smartQuotesType,
      spellCheckConfiguration:
          MemoDesktopTextFieldOptions.spellCheckConfiguration,
      inputFormatters: <TextInputFormatter>[
        MemoPasteMarkdownNormalizer(),
      ],
      contextMenuBuilder: _buildSelectionMenu,
      style: TextStyle(
        fontFamily: family,
        color: innerText,
        fontSize: fontSize,
        height: 1.38,
      ),
      decoration: InputDecoration(
        alignLabelWithHint: true,
        hintText: PlatformCopy.isAppleMobile
            ? 'Start writing your idea…'
            : '**bold**  <u>underline</u>  — ${PlatformCopy.undoHint}',
        hintStyle: TextStyle(color: innerText.withValues(alpha: 0.55)),
        enabledBorder: OutlineInputBorder(
          borderSide: BorderSide(color: innerText.withValues(alpha: 0.28)),
        ),
        focusedBorder: OutlineInputBorder(
          borderSide: BorderSide(color: accentColor, width: 1.4),
        ),
      ),
    );
  }

  Widget _buildTitle({
    required bool mobile,
    required Color innerText,
    required String? family,
    required double fontScale,
  }) {
    final style = TextStyle(
      fontFamily: family,
      color: innerText,
      fontWeight: FontWeight.w700,
      fontSize: 15 * fontScale,
    );
    if (_editingName) {
      return TextField(
        key: ValueKey<String>('panel_title_${_memo.id}'),
        focusNode: _nameFocus,
        controller: _nameController,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _commitInlineName(reason: 'doneKey'),
        onTapOutside: PlatformCopy.isAppleMobile
            ? null
            : (_) => _commitInlineName(reason: 'tapOutside'),
        style: style,
        autocorrect: false,
        enableSuggestions: false,
        decoration: const InputDecoration(
          border: InputBorder.none,
          isDense: true,
          contentPadding: EdgeInsets.symmetric(vertical: 6),
          hintText: 'Memo name',
        ),
      );
    }
    final text = Text(
      _memo.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
    final child = Padding(
      padding: EdgeInsets.symmetric(vertical: mobile ? 6 : 4),
      child: text,
    );
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: mobile ? _beginEditName : null,
      onDoubleTap: mobile ? null : _beginEditName,
      child: child,
    );
  }

  Widget _buildTab({
    required int index,
    required bool mobile,
    required Color textColor,
    required Color accentColor,
    required String? family,
  }) {
    final tab = _memo.tabs[index];
    final selected = index == _memo.selectedTabIndex;
    final isEditing = _editingTabIndex == index;
    if (isEditing) {
      return Container(
        constraints: const BoxConstraints(minWidth: 96),
        decoration: BoxDecoration(
          color: accentColor.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: accentColor.withValues(alpha: 0.6)),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: IntrinsicWidth(
          child: TextField(
            key: ValueKey<String>('panel_tab_${_memo.id}_$index'),
            focusNode: _tabRenameFocus,
            controller: _tabRenameController,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _commitInlineTab(index),
            onTapOutside: PlatformCopy.isAppleMobile
                ? null
                : (_) => _commitInlineTab(index),
            autocorrect: false,
            enableSuggestions: false,
            style: TextStyle(
              fontFamily: family,
              color: textColor,
              fontWeight: FontWeight.w600,
            ),
            decoration: const InputDecoration(
              border: InputBorder.none,
              isDense: true,
              contentPadding: EdgeInsets.symmetric(vertical: 8),
            ),
          ),
        ),
      );
    }
    return GestureDetector(
      onDoubleTap: mobile ? null : () => _beginEditTab(index),
      onLongPress: () => unawaited(_confirmDeleteTabWithDialog(index)),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () {
            if (mobile && selected) {
              _beginEditTab(index);
            } else {
              _selectInnerTab(index);
            }
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: EdgeInsets.symmetric(
              horizontal: mobile ? 12 : 10,
              vertical: 8,
            ),
            decoration: BoxDecoration(
              color: selected
                  ? accentColor.withValues(alpha: 0.18)
                  : Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: selected
                    ? accentColor.withValues(alpha: 0.6)
                    : textColor.withValues(alpha: 0.22),
              ),
            ),
            child: Text(
              tab.title,
              style: TextStyle(
                fontFamily: family,
                color: textColor,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDesktopFormattingBar({
    required Color innerText,
  }) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: <Widget>[
          IconButton(
            tooltip: 'Bold',
            onPressed: () {
              _pushManualUndoCheckpoint();
              memoWrapSelection(_contentController, '**', '**');
              _emitContent();
            },
            icon: Text(
              'B',
              style: TextStyle(
                fontWeight: FontWeight.w900,
                color: innerText,
                fontSize: 16,
              ),
            ),
          ),
          IconButton(
            tooltip: 'Underline',
            onPressed: () {
              _pushManualUndoCheckpoint();
              memoWrapSelection(_contentController, '<u>', '</u>');
              _emitContent();
            },
            icon: Text(
              'U',
              style: TextStyle(
                decoration: TextDecoration.underline,
                color: innerText,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          IconButton(
            tooltip: PlatformCopy.undoHint,
            onPressed: _undoContent,
            icon: Icon(Icons.undo_rounded, color: innerText, size: 22),
          ),
          IconButton(
            tooltip: 'Redo',
            onPressed: _redoContent,
            icon: Icon(Icons.redo_rounded, color: innerText, size: 22),
          ),
          IconButton(
            tooltip: 'Insert image',
            onPressed: _insertImageFromFile,
            icon: Icon(
              Icons.add_photo_alternate_outlined,
              color: innerText,
              size: 22,
            ),
          ),
          IconButton(
            tooltip: 'Paste image token',
            onPressed: _pasteImageTokenFromClipboard,
            icon: Icon(
              Icons.content_paste_go_rounded,
              color: innerText,
              size: 22,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              'History ${_undoStack.length}/10',
              style: TextStyle(
                color: innerText.withValues(alpha: 0.62),
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMobileTopBar({
    required Color innerText,
    required String? family,
    required double fontScale,
  }) {
    // iPhone: visual handle only — pan-to-close was dismissing the keyboard.
    // Leave via Board (single tap).
    final dragHandle = SizedBox(
      width: double.infinity,
      height: 28,
      child: Center(
        child: Container(
          width: 44,
          height: 5,
          decoration: BoxDecoration(
            color: innerText.withValues(alpha: 0.28),
            borderRadius: BorderRadius.circular(3),
          ),
        ),
      ),
    );
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: innerText.withValues(alpha: 0.10)),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          dragHandle,
          Row(
            children: <Widget>[
              TextButton.icon(
                onPressed: _onMobileBackPressed,
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  minimumSize: const Size(72, 44),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: Icon(Icons.arrow_back_rounded, color: innerText, size: 20),
                label: Text(
                  'Board',
                  style: TextStyle(
                    color: innerText,
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                  ),
                ),
              ),
              const Spacer(),
              if (MediaQuery.viewInsetsOf(context).bottom > 0)
                TextButton(
                  onPressed: () => _hideKeyboard(reason: 'topBarButton'),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(44, 44),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(
                    'Hide keyboard',
                    style: TextStyle(
                      color: innerText,
                      fontWeight: FontWeight.w700,
                      fontSize: 13,
                    ),
                  ),
                ),
              IconButton(
                tooltip: 'Switch memo',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                icon: Icon(Icons.view_list_rounded, color: innerText, size: 22),
                onPressed: widget.onMobilePickMemo == null
                    ? null
                    : () => unawaited(_openMobileMemoPicker()),
              ),
              IconButton(
                tooltip: AppBuildIdentity.instance.releaseLabel,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 40, minHeight: 44),
                icon: Icon(Icons.tag_outlined, color: innerText, size: 20),
                onPressed: () => unawaited(_copyBuildId()),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 2, 10, 4),
            child: _buildTitle(
              mobile: true,
              innerText: innerText,
              family: family,
              fontScale: fontScale,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _copyBuildId() async {
    await Clipboard.setData(
      ClipboardData(text: AppBuildIdentity.instance.copyableFingerprint),
    );
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Build ID copied.'),
        duration: Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _openMobileMemoPicker() async {
    final pick = widget.onMobilePickMemo;
    if (pick == null || widget.boardMemos.isEmpty) {
      return;
    }
    final sorted = List<MemoSquare>.from(widget.boardMemos)
      ..sort((a, b) => b.updatedAtIso.compareTo(a.updatedAtIso));
    final theme = Theme.of(context);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetCtx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        'Switch memo',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: sorted.length,
                  itemBuilder: (context, index) {
                    final m = sorted[index];
                    final selected = m.id == _memo.id;
                    return ListTile(
                      leading: Icon(
                        selected
                            ? Icons.radio_button_checked
                            : Icons.sticky_note_2_outlined,
                        color: widget.settings.accentColor,
                      ),
                      title: Text(
                        m.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight:
                              selected ? FontWeight.w800 : FontWeight.w500,
                        ),
                      ),
                      subtitle: Text(
                        m.updatedAtIso.isEmpty
                            ? ''
                            : 'Edited ${m.updatedAtIso.substring(0, 16)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: selected
                          ? null
                          : () {
                              Navigator.of(sheetCtx).pop();
                              pick(m.id);
                            },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Wide grab strip flush above the keyboard — tap or swipe down to dismiss.
  Widget _buildMobileHideKeyboardFloater(Color accentColor) {
    final viewInsets = MediaQuery.viewInsetsOf(context).bottom;
    if (viewInsets <= 0) {
      return const SizedBox.shrink();
    }
    return Positioned(
      left: 0,
      right: 0,
      bottom: viewInsets,
      child: Material(
        elevation: 6,
        color: const Color(0xFFF8FAFC),
        child: InkWell(
          onTap: () => _hideKeyboard(reason: 'keyboardBarTap'),
          child: SizedBox(
              height: 52,
              width: double.infinity,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Container(
                    width: 52,
                    height: 5,
                    margin: const EdgeInsets.only(bottom: 6),
                    decoration: BoxDecoration(
                      color: accentColor.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      Icon(
                        Icons.keyboard_hide_outlined,
                        size: 20,
                        color: accentColor,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        'Hide keyboard',
                        style: TextStyle(
                          color: accentColor,
                          fontWeight: FontWeight.w800,
                          fontSize: 14,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 22,
                        color: accentColor.withValues(alpha: 0.85),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final textColor = s.textColor;
    final fs = 16.0 * s.fontScale;
    final family = s.fontFamily == 'System' ? null : s.fontFamily;
    final mobile = PlatformCopy.isAppleMobile;
    final chromeTop = <Color>[
      const Color(0xFFFFFFFF).withValues(alpha: 0.98),
      Color.lerp(s.primaryColor, Colors.white, 0.55)!.withValues(alpha: 0.92),
    ];
    final innerText = textColor;

    final core = Material(
      elevation: 4,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: textColor.withValues(alpha: 0.14)),
          gradient: LinearGradient(colors: chromeTop),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (mobile)
              _buildMobileTopBar(
                innerText: innerText,
                family: family,
                fontScale: s.fontScale,
              )
            else
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanUpdate: widget.onTitleBarPanUpdate,
                onTap: widget.onFocus,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        color: innerText.withValues(alpha: 0.12),
                      ),
                    ),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        Icons.drag_indicator_rounded,
                        color: innerText.withValues(alpha: 0.55),
                        size: 22,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _buildTitle(
                          mobile: false,
                          innerText: innerText,
                          family: family,
                          fontScale: s.fontScale,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Minimize',
                        icon: Icon(
                          Icons.horizontal_rule_rounded,
                          color: innerText,
                          size: 20,
                        ),
                        onPressed: widget.onMinimize,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 36,
                          minHeight: 36,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Maximize / restore',
                        icon: Icon(
                          Icons.open_in_full_rounded,
                          color: innerText,
                          size: 18,
                        ),
                        onPressed: widget.onToggleMaximize,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 36,
                          minHeight: 36,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Close window (memo stays on board)',
                        icon: Icon(
                          Icons.close_rounded,
                          color: innerText,
                          size: 22,
                        ),
                        onPressed: widget.onClose,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 36,
                          minHeight: 36,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            Expanded(
              child: Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: mobile ? null : (_) => widget.onFocus(),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    mobile ? 8 : 12,
                    mobile ? 6 : 12,
                    mobile ? 8 : 12,
                    mobile ? 8 : 12,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      SizedBox(
                        height: mobile ? 48 : 44,
                        child: Row(
                          children: <Widget>[
                            Expanded(
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                itemCount: _memo.tabs.length,
                                separatorBuilder: (_, int _) =>
                                    const SizedBox(width: 8),
                                itemBuilder: (context, index) {
                                  return Center(
                                    child: _buildTab(
                                      index: index,
                                      mobile: mobile,
                                      textColor: textColor,
                                      accentColor: s.accentColor,
                                      family: family,
                                    ),
                                  );
                                },
                              ),
                            ),
                            const SizedBox(width: 4),
                            if (mobile) ...<Widget>[
                              IconButton(
                                tooltip: 'Undo',
                                iconSize: 22,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 44,
                                  minHeight: 44,
                                ),
                                icon: Icon(
                                  Icons.undo_rounded,
                                  color: innerText.withValues(
                                    alpha: _undoStack.isEmpty ? 0.28 : 1.0,
                                  ),
                                ),
                                onPressed:
                                    _undoStack.isEmpty ? null : _undoContent,
                              ),
                              IconButton(
                                tooltip: 'Redo',
                                iconSize: 22,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 44,
                                  minHeight: 44,
                                ),
                                icon: Icon(
                                  Icons.redo_rounded,
                                  color: innerText.withValues(
                                    alpha: _redoStack.isEmpty ? 0.28 : 1.0,
                                  ),
                                ),
                                onPressed:
                                    _redoStack.isEmpty ? null : _redoContent,
                              ),
                              PopupMenuButton<String>(
                                tooltip: 'Copy or cut all',
                                iconSize: 20,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 40,
                                  minHeight: 40,
                                ),
                                icon: Icon(
                                  Icons.select_all_rounded,
                                  color: innerText,
                                ),
                                onSelected: (String value) {
                                  if (value == 'copy') {
                                    unawaited(_copyAllBodyText());
                                  } else if (value == 'cut') {
                                    unawaited(_cutAllBodyText());
                                  }
                                },
                                itemBuilder: (BuildContext context) =>
                                    <PopupMenuEntry<String>>[
                                  const PopupMenuItem<String>(
                                    value: 'copy',
                                    child: ListTile(
                                      dense: true,
                                      contentPadding: EdgeInsets.zero,
                                      leading: Icon(Icons.copy_rounded),
                                      title: Text('Copy all'),
                                    ),
                                  ),
                                  const PopupMenuItem<String>(
                                    value: 'cut',
                                    child: ListTile(
                                      dense: true,
                                      contentPadding: EdgeInsets.zero,
                                      leading: Icon(Icons.content_cut_rounded),
                                      title: Text('Cut all'),
                                    ),
                                  ),
                                ],
                              ),
                              IconButton(
                                tooltip: 'Add tab',
                                iconSize: 20,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 36,
                                  minHeight: 36,
                                ),
                                icon: Icon(
                                  Icons.add_rounded,
                                  color: innerText,
                                ),
                                onPressed: _addInnerTab,
                              ),
                            ] else
                              OutlinedButton.icon(
                                onPressed: _addInnerTab,
                                icon: const Icon(Icons.add, size: 18),
                                label: const Text('Tab'),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      if (!mobile) ...<Widget>[
                        _buildDesktopFormattingBar(innerText: innerText),
                        const SizedBox(height: 4),
                      ],
                      Expanded(
                        child: mobile
                            ? _wrapMemoEditorShortcuts(
                                _buildBodyTextField(
                                  family: family,
                                  innerText: innerText,
                                  fontSize: fs,
                                  accentColor: s.accentColor,
                                  autofocus: false,
                                ),
                              )
                            : _wrapMemoEditorShortcuts(
                                _buildBodyTextField(
                                  family: family,
                                  innerText: innerText,
                                  fontSize: fs,
                                  accentColor: s.accentColor,
                                  autofocus: false,
                                ),
                              ),
                      ),
                      if (!mobile) ...<Widget>[
                        const SizedBox(height: 8),
                        Container(
                          constraints: const BoxConstraints(maxHeight: 160),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.72),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: innerText.withValues(alpha: 0.16),
                            ),
                          ),
                          child: SingleChildScrollView(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: memoBuildRichPreviewWidgets(
                                _contentController.text,
                                textStyle: TextStyle(
                                  fontFamily: family,
                                  color: innerText,
                                  fontSize: 13.5 * s.fontScale,
                                  height: 1.35,
                                ),
                                imageBorderColor: innerText.withValues(
                                  alpha: 0.14,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            if (!mobile)
              Align(
                alignment: Alignment.bottomRight,
                child: GestureDetector(
                  onPanUpdate: widget.onResizeDragUpdate,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 6, bottom: 6),
                    child: Icon(
                      Icons.drag_handle_rounded,
                      size: 18,
                      color: innerText.withValues(alpha: 0.5),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );

    if (!mobile) {
      return core;
    }

    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final width = MediaQuery.sizeOf(context).width;
    final swipeFade = width <= 0
        ? 1.0
        : (1.0 - (_backSwipeDx / width).clamp(0.0, 1.0) * 0.35);

    // No genie scale on iPhone while editing — it replayed on every rebuild and
    // fought the keyboard. Close still uses _appear.reverse() in _backToBoard.
    return Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        Listener(
          behavior: HitTestBehavior.deferToChild,
          onPointerDown: _twoFingerOnPointerDown,
          onPointerMove: _twoFingerOnPointerMove,
          onPointerUp: (_) => _twoFingerOnPointerEnd(),
          onPointerCancel: (_) => _twoFingerOnPointerEnd(),
          child: Padding(
            padding: EdgeInsets.only(bottom: bottomInset),
            child: core,
          ),
        ),
        Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          width: _backSwipeEdgeWidth,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onHorizontalDragStart: _onBackSwipeStart,
            onHorizontalDragUpdate: _onBackSwipeUpdate,
            onHorizontalDragEnd: _onBackSwipeEnd,
            onHorizontalDragCancel: _onBackSwipeCancel,
          ),
        ),
        if (_backSwipeDx > 8)
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 4 + _backSwipeDx.clamp(0, width),
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: s.accentColor.withValues(alpha: 0.12 * swipeFade),
                  borderRadius: const BorderRadius.horizontal(
                    right: Radius.circular(2),
                  ),
                ),
              ),
            ),
          ),
        _buildMobilePlusButton(s.accentColor),
        _buildNavHintOverlay(),
        _buildMobileHideKeyboardFloater(s.accentColor),
      ],
    );
  }
}
