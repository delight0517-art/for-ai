import '../data/memo_trash_store.dart';
import '../data/models.dart';
import 'for_ai_rust_core_ffi.dart';

/// Merge two devices' boards + trash using **per-memo timestamps** (newest wins).
///
/// For each memo id we compare the latest **edit** on a board vs the latest **delete**
/// (trash `deletedAt`). Whichever is more recent decides whether the memo is on the
/// board or only in trash—so an old Mac copy cannot overwrite a newer iPhone edit,
/// and a recent delete on one device beats an older copy on the other.
class MemoCloudMerge {
  MemoCloudMerge._();

  static DateTime _memoU(MemoSquare m) =>
      DateTime.tryParse(m.updatedAtIso)?.toUtc() ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  static MemoSquare _mergeConcurrentTabs(
    MemoSquare chosen,
    MemoSquare other, {
    required bool chosenIsLocal,
  }) {
    final otherById = <String, MemoInnerTab>{
      for (final t in other.tabs) t.id: t,
    };
    var changed = false;
    final mergedTabs = <MemoInnerTab>[];
    for (final tab in chosen.tabs) {
      final peer = otherById[tab.id];
      if (peer == null || peer.content == tab.content) {
        mergedTabs.add(tab);
        continue;
      }
      final localContent = chosenIsLocal ? tab.content : peer.content;
      final remoteContent = chosenIsLocal ? peer.content : tab.content;
      final decision = ForAiRustCoreFfi.reconcileWithFallback(
        base: '',
        local: localContent,
        remote: remoteContent,
        cursorUtf16: localContent.length,
        isTypingActive: false,
        lastLocalEditAgeMs: 999999,
      );
      if (decision.mergedText != tab.content && decision.mergedText.isNotEmpty) {
        mergedTabs.add(tab.copyWith(content: decision.mergedText));
        changed = true;
      } else {
        mergedTabs.add(tab);
      }
    }
    return changed ? chosen.copyWith(tabs: mergedTabs) : chosen;
  }

  static MemoSquare _pickNewerBoard(MemoSquare? a, MemoSquare? b) {
    if (a == null) {
      return b!;
    }
    if (b == null) {
      return a;
    }
    final ta = _memoU(a);
    final tb = _memoU(b);
    if (tb.isAfter(ta)) {
      return b;
    }
    if (ta.isAfter(tb)) {
      return a;
    }
    return tb.millisecondsSinceEpoch >= ta.millisecondsSinceEpoch ? b : a;
  }

  static MemoTrashEntry _pickNewerTrash(MemoTrashEntry? a, MemoTrashEntry? b) {
    if (a == null) {
      return b!;
    }
    if (b == null) {
      return a;
    }
    return b.deletedAt.isAfter(a.deletedAt) ? b : a;
  }

  /// Merges local + remote snapshot. [remoteExportedAt] may be null for legacy files.
  static MemoCloudMergeResult merge({
    required List<MemoSquare> localMemos,
    required List<MemoSquare> remoteMemos,
    required List<MemoTrashEntry> localTrash,
    required List<MemoTrashEntry> remoteTrash,
    required MemoUiSettings localSettings,
    required MemoUiSettings remoteSettings,
    required Map<String, MemoWindowState> localWindows,
    required Map<String, MemoWindowState> remoteWindows,
    required List<String> localOrder,
    required List<String> remoteOrder,
    required DateTime? remoteExportedAt,
    required DateTime? localLastUploadedAt,
  }) {
    final localBoard = <String, MemoSquare>{for (final m in localMemos) m.id: m};
    final remoteBoard = <String, MemoSquare>{for (final m in remoteMemos) m.id: m};
    MemoTrashEntry? firstTrash(List<MemoTrashEntry> list, String id) {
      for (final e in list) {
        if (e.memo.id == id) {
          return e;
        }
      }
      return null;
    }

    final ids = <String>{...localBoard.keys, ...remoteBoard.keys};
    for (final e in localTrash) {
      ids.add(e.memo.id);
    }
    for (final e in remoteTrash) {
      ids.add(e.memo.id);
    }

    final mergedMemos = <MemoSquare>[];
    final mergedTrashById = <String, MemoTrashEntry>{};
    final boardWinLocal = <String, bool>{};

    for (final id in ids) {
      final bL = localBoard[id];
      final bR = remoteBoard[id];
      final tL = firstTrash(localTrash, id);
      final tR = firstTrash(remoteTrash, id);

      var boardTime = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      if (bL != null) {
        final t = _memoU(bL);
        if (t.isAfter(boardTime)) {
          boardTime = t;
        }
      }
      if (bR != null) {
        final t = _memoU(bR);
        if (t.isAfter(boardTime)) {
          boardTime = t;
        }
      }

      var trashTime = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      if (tL != null && tL.deletedAt.toUtc().isAfter(trashTime)) {
        trashTime = tL.deletedAt.toUtc();
      }
      if (tR != null && tR.deletedAt.toUtc().isAfter(trashTime)) {
        trashTime = tR.deletedAt.toUtc();
      }

      final hasBoard = bL != null || bR != null;
      final hasTrash = tL != null || tR != null;
      if (!hasBoard && !hasTrash) {
        continue;
      }

      final trashWins = hasTrash && (!hasBoard || trashTime.isAfter(boardTime));
      if (!trashWins) {
        final chosen = _pickNewerBoard(bL, bR);
        final isLocalWinner =
            bR == null || (bL != null && !_memoU(bR).isAfter(_memoU(bL)));
        final reconciled = (bL != null && bR != null)
            ? _mergeConcurrentTabs(
                chosen,
                isLocalWinner ? bR : bL,
                chosenIsLocal: isLocalWinner,
              )
            : chosen;
        mergedMemos.add(reconciled);
        boardWinLocal[id] = isLocalWinner;
        continue;
      }

      mergedTrashById[id] = _pickNewerTrash(tL, tR);
    }

    final mergedTrash = mergedTrashById.values.toList();
    final memoIds = mergedMemos.map((m) => m.id).toSet();
    mergedTrash.removeWhere((e) => memoIds.contains(e.memo.id));

    final settings = (remoteExportedAt != null &&
            (localLastUploadedAt == null || remoteExportedAt.isAfter(localLastUploadedAt)))
        ? remoteSettings
        : localSettings;

    final mergedWindows = <String, MemoWindowState>{};
    for (final id in memoIds) {
      final preferLocal = boardWinLocal[id] ?? true;
      final primary = preferLocal ? localWindows[id] : remoteWindows[id];
      final fallback = preferLocal ? remoteWindows[id] : localWindows[id];
      mergedWindows[id] = primary ?? fallback ?? MemoWindowState.defaultOpen(
            cascadeIndex: mergedWindows.length,
            maxW: 800,
            maxH: 600,
          );
    }

    final order = <String>[];
    void addIds(Iterable<String> ids) {
      for (final id in ids) {
        if (memoIds.contains(id) && !order.contains(id)) {
          order.add(id);
        }
      }
    }

    addIds(localOrder);
    addIds(remoteOrder);
    for (final m in mergedMemos) {
      if (!order.contains(m.id)) {
        order.add(m.id);
      }
    }

    mergedMemos.sort((a, b) => _memoU(b).compareTo(_memoU(a)));

    return MemoCloudMergeResult(
      memos: mergedMemos,
      trash: mergedTrash,
      settings: settings,
      windowStates: mergedWindows,
      windowOrder: order,
    );
  }
}

class MemoCloudMergeResult {
  MemoCloudMergeResult({
    required this.memos,
    required this.trash,
    required this.settings,
    required this.windowStates,
    required this.windowOrder,
  });

  final List<MemoSquare> memos;
  final List<MemoTrashEntry> trash;
  final MemoUiSettings settings;
  final Map<String, MemoWindowState> windowStates;
  final List<String> windowOrder;
}
