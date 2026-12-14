import '../data/for_ai_note_store.dart';

class ForAiIdleDispatchCandidate {
  final ForAiNote note;
  final String revision;

  const ForAiIdleDispatchCandidate({
    required this.note,
    required this.revision,
  });
}

/// Finds newly edited notes with unfinished checklist work after a short idle grace.
class ForAiIdleNoteDispatcher {
  final Duration idleDelay;
  final Duration retryDelay;
  final Map<String, _Observation> _observations = {};

  ForAiIdleNoteDispatcher({
    this.idleDelay = const Duration(seconds: 25),
    this.retryDelay = const Duration(minutes: 1),
  });

  void seed(Iterable<ForAiNote> notes, DateTime now) {
    for (final note in notes) {
      _observations[note.id] = _Observation(_revision(note), now);
    }
  }

  List<ForAiIdleDispatchCandidate> scan(
    Iterable<ForAiNote> notes,
    DateTime now,
  ) {
    final candidates = <ForAiIdleDispatchCandidate>[];
    final activeIds = <String>{};
    for (final note in notes) {
      activeIds.add(note.id);
      final revision = _revision(note);
      final observation = _observations[note.id];
      if (observation == null) {
        _observations[note.id] = _Observation(revision, now);
        continue;
      }
      if (observation.revision != revision) {
        _observations[note.id] = _Observation(revision, now, armed: true);
        continue;
      }
      if (!observation.armed ||
          !_hasOpenChecklist(note) ||
          now.difference(observation.changedAt) < idleDelay ||
          observation.delivered ||
          (observation.lastAttemptAt != null &&
              now.difference(observation.lastAttemptAt!) < retryDelay)) {
        continue;
      }
      observation.lastAttemptAt = now;
      candidates.add(
        ForAiIdleDispatchCandidate(note: note.copyWith(), revision: revision),
      );
    }
    _observations.removeWhere((id, _) => !activeIds.contains(id));
    return candidates;
  }

  bool isCurrent(
    ForAiIdleDispatchCandidate candidate,
    Iterable<ForAiNote> notes,
  ) {
    final current = notes.where((note) => note.id == candidate.note.id);
    return current.isNotEmpty && _revision(current.first) == candidate.revision;
  }

  void markDelivered(ForAiIdleDispatchCandidate candidate) {
    final observation = _observations[candidate.note.id];
    if (observation?.revision == candidate.revision) {
      observation!.delivered = true;
    }
  }

  static final RegExp _autoFooterStartRe = RegExp(
    r'^(?:[-*]\s*\[[ xX]\]\s*)?───\s*🤖\s*Auto FOR AI',
  );
  static final RegExp _autoStatusLineRe = RegExp(
    r'^(?:[-*]\s*\[[ xX]\]\s*)?(?:\[Auto FOR AI 상태\]|(?:상태|모델/실행|비고|마지막\s*업데이트|처리\s*시각)\s*:)',
  );
  static final RegExp _dividerOnlyRe = RegExp(
    r'^(?:[-*]\s*\[[ xX]\]\s*)?[─—\-=_]{3,}$',
  );
  static final RegExp _openCheckboxRe = RegExp(r'^\s*-\s*\[\s\]\s+\S');

  static bool _hasOpenChecklist(ForAiNote note) {
    var inAutoFooter = false;
    for (final rawLine in note.body.split('\n')) {
      final trimmed = rawLine.trim();
      if (_autoFooterStartRe.hasMatch(trimmed)) {
        inAutoFooter = true;
        continue;
      }
      if (inAutoFooter) {
        if (trimmed.startsWith('─')) {
          inAutoFooter = false;
        }
        continue;
      }
      if (_autoStatusLineRe.hasMatch(trimmed) ||
          _dividerOnlyRe.hasMatch(trimmed)) {
        continue;
      }
      if (_openCheckboxRe.hasMatch(rawLine)) {
        return true;
      }
    }
    return false;
  }

  static String _revision(ForAiNote note) =>
      '${note.updatedAt.toUtc().microsecondsSinceEpoch}:${note.title.length}:${note.body.length}:${note.imagePaths.length}:${note.attachments.length}';
}

class _Observation {
  final String revision;
  final DateTime changedAt;
  DateTime? lastAttemptAt;
  bool delivered = false;
  final bool armed;

  _Observation(this.revision, this.changedAt, {this.armed = false});
}
