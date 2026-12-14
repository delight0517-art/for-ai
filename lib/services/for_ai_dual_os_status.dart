enum DualOsCategory {
  bothPending,
  windowsTodo,
  macTodo,
  bothCompleted,
}

enum ForAiOsScope { both, windowsOnly, macOnly }

class ForAiDualOsStatus {
  final DualOsCategory category;
  final bool windowsDone;
  final bool macDone;
  final ForAiOsScope scope;

  const ForAiDualOsStatus({
    required this.category,
    required this.windowsDone,
    required this.macDone,
    this.scope = ForAiOsScope.both,
  });

  String get id {
    switch (category) {
      case DualOsCategory.bothPending:
        return 'both_pending';
      case DualOsCategory.windowsTodo:
        return 'windows_todo';
      case DualOsCategory.macTodo:
        return 'mac_todo';
      case DualOsCategory.bothCompleted:
        return 'both_completed';
    }
  }

  String get label {
    switch (category) {
      case DualOsCategory.bothPending:
        return '둘다 미완';
      case DualOsCategory.windowsTodo:
        return '윈도우 할것';
      case DualOsCategory.macTodo:
        return '맥 할것';
      case DualOsCategory.bothCompleted:
        return '둘다 완료';
    }
  }

  bool get isBothCompleted => category == DualOsCategory.bothCompleted;
  bool get windowsApplicable => scope != ForAiOsScope.macOnly;
  bool get macApplicable => scope != ForAiOsScope.windowsOnly;
  String get scopeLabel => switch (scope) {
        ForAiOsScope.both => 'Win + Mac 공통',
        ForAiOsScope.windowsOnly => 'Windows 전용',
        ForAiOsScope.macOnly => 'Mac 전용',
      };
}

class ForAiDualOsStatusHelper {
  static final RegExp _footerTagRe = RegExp(
    r'<!--\s*for_ai_os_status:\s*win=(true|false)\s*,\s*mac=(true|false)\s*-->',
    caseSensitive: false,
  );
  static final RegExp _scopeTagRe = RegExp(
    r'<!--\s*for_ai_os_scope:\s*(both|windows|mac)\s*-->',
    caseSensitive: false,
  );
  static final RegExp _checkedBoxRe = RegExp(r'^\s*[-*]\s*\[[xX]\]');
  static final RegExp _uncheckedBoxRe = RegExp(r'^\s*[-*]\s*\[\s\]');
  static final RegExp _autoFooterStartRe = RegExp(
    r'^\s*(?:[-*]\s*\[[ xX]\]\s*)?─── 🤖 Auto FOR AI',
  );
  static final RegExp _autoStatusLineRe = RegExp(
    r'^\s*(?:[-*]\s*\[[ xX]\]\s*)?(?:\[Auto FOR AI 상태\]|상태\s*:\s*[✅⏸️❌🔄⚠️⏳📋📥]|모델/실행\s*:|비고\s*:|마지막\s*업데이트\s*:|처리\s*시각\s*:)',
  );
  static final RegExp _dividerOnlyRe = RegExp(
    r'^\s*(?:[-*]\s*\[[ xX]\]\s*)?─{3,}\s*$',
  );

  static ForAiDualOsStatus analyze(String title, String body) {
    final combined = '$title\n$body';
    final scope = _parseScope(combined);
    final tagMatches = _footerTagRe.allMatches(combined);
    final tagMatch = tagMatches.isEmpty ? null : tagMatches.last;

    // Section-aware checkbox scan to prevent single-OS completion false positives.
    String section = 'shared';
    int winChecked = 0, winUnchecked = 0;
    int macChecked = 0, macUnchecked = 0;
    int sharedChecked = 0, sharedUnchecked = 0;
    var inAutoFooter = false;

    for (final rawLine in body.split('\n')) {
      final line = rawLine.trim();
      if (_autoFooterStartRe.hasMatch(line)) {
        inAutoFooter = true;
        continue;
      }
      if (inAutoFooter) {
        if (line.startsWith('─')) {
          inAutoFooter = false;
        }
        continue;
      }
      if (_autoStatusLineRe.hasMatch(line) || _dividerOnlyRe.hasMatch(line)) {
        continue;
      }
      final lower = line.toLowerCase();
      if (line.startsWith('#') ||
          lower.endsWith(':') ||
          lower.contains('후속 과제') ||
          lower.contains('구현')) {
        if ((lower.contains('windows') || lower.contains('윈도우')) &&
            !(lower.contains('mac') || lower.contains('맥'))) {
          section = 'windows';
        } else if ((lower.contains('mac') ||
                lower.contains('맥') ||
                lower.contains('ios')) &&
            !(lower.contains('windows') || lower.contains('윈도우'))) {
          section = 'mac';
        } else if (lower.contains('공통') ||
            lower.contains('both') ||
            lower.contains('양쪽')) {
          section = 'shared';
        }
      }

      final isChecked = _checkedBoxRe.hasMatch(rawLine);
      final isUnchecked = _uncheckedBoxRe.hasMatch(rawLine);
      if (!isChecked && !isUnchecked) continue;

      String target = section;
      if ((lower.contains('windows') || lower.contains('윈도우')) &&
          !(lower.contains('mac') || lower.contains('맥'))) {
        target = 'windows';
      } else if ((lower.contains('mac') ||
              lower.contains('맥') ||
              lower.contains('ios')) &&
          !(lower.contains('windows') || lower.contains('윈도우'))) {
        target = 'mac';
      }

      if (target == 'windows') {
        if (isChecked) {
          winChecked++;
        } else {
          winUnchecked++;
        }
      } else if (target == 'mac') {
        if (isChecked) {
          macChecked++;
        } else {
          macUnchecked++;
        }
      } else {
        if (isChecked) {
          sharedChecked++;
        } else {
          sharedUnchecked++;
        }
      }
    }

    final hasWinItems = winChecked + winUnchecked > 0;
    final hasMacItems = macChecked + macUnchecked > 0;
    final hasSharedItems = sharedChecked + sharedUnchecked > 0;

    if (hasWinItems || hasMacItems) {
      final winDone = hasWinItems
          ? (winUnchecked == 0 && winChecked > 0)
          : (hasSharedItems && sharedUnchecked == 0 && sharedChecked > 0);
      final macDone = hasMacItems
          ? (macUnchecked == 0 && macChecked > 0)
          : (hasSharedItems && sharedUnchecked == 0 && sharedChecked > 0);
      return _fromFlags(winDone: winDone, macDone: macDone, scope: scope);
    }

    if (hasSharedItems) {
      final allDone = sharedUnchecked == 0 && sharedChecked > 0;
      return _fromFlags(winDone: allDone, macDone: allDone, scope: scope);
    }

    if (tagMatch != null) {
      return _fromFlags(
        winDone: tagMatch.group(1)!.toLowerCase() == 'true',
        macDone: tagMatch.group(2)!.toLowerCase() == 'true',
        scope: scope,
      );
    }

    if (combined.contains('양쪽(Win+Mac) 완료') ||
        combined.contains('both_completed')) {
      return _fromFlags(winDone: true, macDone: true, scope: scope);
    }
    if (combined.contains('Mac 완료 (Windows 대기)')) {
      return _fromFlags(winDone: false, macDone: true, scope: scope);
    }
    if (combined.contains('Windows 완료 (Mac 대기)')) {
      return _fromFlags(winDone: true, macDone: false, scope: scope);
    }

    return _fromFlags(winDone: false, macDone: false, scope: scope);
  }

  static ForAiOsScope _parseScope(String text) {
    final value = _scopeTagRe.firstMatch(text)?.group(1)?.toLowerCase();
    return switch (value) {
      'windows' => ForAiOsScope.windowsOnly,
      'mac' => ForAiOsScope.macOnly,
      _ => ForAiOsScope.both,
    };
  }

  static String setScope(String body, ForAiOsScope scope) {
    final value = switch (scope) {
      ForAiOsScope.both => 'both',
      ForAiOsScope.windowsOnly => 'windows',
      ForAiOsScope.macOnly => 'mac',
    };
    final tag = '<!-- for_ai_os_scope: $value -->';
    final cleaned = body.replaceAll(_scopeTagRe, '').trimRight();
    return cleaned.isEmpty ? tag : '$cleaned\n\n$tag';
  }

  static String setOsDone(
    String body, {
    required String os,
    required bool done,
    String title = '',
  }) {
    final current = analyze(title, body);
    if ((os == 'windows' && !current.windowsApplicable) ||
        (os == 'mac' && !current.macApplicable)) {
      return body;
    }
    final winDone = os == 'windows' ? done : current.windowsDone;
    final macDone = os == 'mac' ? done : current.macDone;
    final footerLabel = formatFooterLabel(winDone: winDone, macDone: macDone);
    final tag = '<!-- for_ai_os_status: win=$winDone,mac=$macDone -->';

    var cleaned = body
        .replaceAll(_footerTagRe, '')
        .replaceAll(RegExp(r'\n?\[Auto FOR AI 상태\][^\n]*'), '')
        .trimRight();
    final footerLine = '[Auto FOR AI 상태] $footerLabel $tag';
    if (cleaned.isEmpty) return footerLine;
    return '$cleaned\n\n$footerLine';
  }

  static String formatFooterLabel({
    required bool winDone,
    required bool macDone,
  }) {
    if (winDone && macDone) return '양쪽(Win+Mac) 완료';
    if (macDone && !winDone) return 'Mac 완료 (Windows 대기)';
    if (winDone && !macDone) return 'Windows 완료 (Mac 대기)';
    return '양쪽(Win+Mac) 대기';
  }

  static ForAiDualOsStatus _fromFlags({
    required bool winDone,
    required bool macDone,
    required ForAiOsScope scope,
  }) {
    final DualOsCategory category;
    if (winDone && macDone) {
      category = DualOsCategory.bothCompleted;
    } else if (macDone && !winDone) {
      category = DualOsCategory.windowsTodo;
    } else if (winDone && !macDone) {
      category = DualOsCategory.macTodo;
    } else {
      category = DualOsCategory.bothPending;
    }
    return ForAiDualOsStatus(
      category: category,
      windowsDone: winDone,
      macDone: macDone,
      scope: scope,
    );
  }
}
