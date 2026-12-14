import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import '../data/memo_safety_net.dart';
import 'event_log.dart';

class BugReportStore {
  BugReportStore(this.directory);
  final Directory directory;
  Future<File> _file(String id) async {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,100}$').hasMatch(id)) {
      throw const FormatException('invalid_report_id');
    }
    await directory.create(recursive: true);
    return File('${directory.path}/$id.json');
  }

  Future<void> save(String id, String report) async {
    final file = await _file(id);
    final temporary = File('${file.path}.pending');
    await temporary.writeAsString(
      jsonEncode({'id': id, 'report': report}),
      flush: true,
    );
    await temporary.rename(file.path);
  }

  Future<void> queueForDelivery(String id) async {
    final file = await _file(id);
    if (await file.exists()) await file.rename('${file.path}.queued');
  }

  Future<Map<String, dynamic>?> latest() async {
    await directory.create(recursive: true);
    final files = await directory
        .list()
        .where((f) => f is File && f.path.endsWith('.json'))
        .cast<File>()
        .toList();
    files.sort((a, b) => b.path.compareTo(a.path));
    for (final file in files) {
      try {
        return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      } on FormatException {
        /* Retain unreadable originals. */
      }
    }
    return null;
  }

  Future<void> acknowledge(String id) async {
    final file = await _file(id);
    final queued = File('${file.path}.queued');
    // Keep the full original locally after receipt; only the pending flag ends.
    if (await file.exists()) {
      await file.rename('${file.path}.sent');
    } else if (await queued.exists()) {
      await queued.rename('${file.path}.sent');
    }
  }
}

class BugReport {
  static final _latest = ValueNotifier<String?>(null);
  static String? pendingId;
  static bool _restored = false;
  static Future<void> _writes = Future<void>.value();
  static ValueNotifier<String?> get latest {
    if (!_restored) {
      _restored = true;
      unawaited(restore());
    }
    return _latest;
  }

  static Future<BugReportStore> _store() async => BugReportStore(
    Directory(
      '${(await getApplicationSupportDirectory()).path}/for-ai-bug-reports',
    ),
  );
  static String _preview(String report) => report.length <= 14000
      ? report
      : '${report.substring(0, 13930)}\n[긴 보고서 일부 생략 · 원본 전체는 기기에 보존]';
  static Future<void> restore() async {
    try {
      final saved = await (await _store()).latest();
      if (saved == null || pendingId != null) return;
      pendingId = saved['id'] as String;
      _latest.value = _preview(saved['report'] as String);
    } on Object {
      /* Startup remains usable; original files remain untouched. */
    }
  }

  static Future<void> acknowledge(String id) async {
    await _writes;
    await (await _store()).acknowledge(id);
    if (pendingId == id) {
      pendingId = null;
      _latest.value = null;
    }
  }

  static Future<void> queueForDelivery(String? id) async {
    await _writes;
    if (id != null) await (await _store()).queueForDelivery(id);
    if (pendingId == id) {
      pendingId = null;
      _latest.value = null;
    }
  }

  static void record(Object error, StackTrace? stack) {
    final actions = EventLog.instance
        .snapshot()
        .take(20)
        .toList()
        .reversed
        .map(
          (e) => '${e.at.toIso8601String()} ${e.kind} @${e.where ?? 'unknown'}',
        )
        .join('\n');
    final report = redact(
      'For AI error\n${DateTime.now().toIso8601String()}\nRecent actions (no memo text):\n$actions\n$error\n${stack ?? ''}',
    );
    unawaited(_recordText(report).catchError((Object _) {}));
    unawaited(MemoSafetyNet.appendLog('bug-report: $report'));
  }

  /// Imported runtime recovery must be durable before its source is acknowledged.
  static Future<void> recordAndWait(Object report) =>
      _recordText(redact(report is String ? report : jsonEncode(report)));

  static Future<void> _recordText(String report) {
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    pendingId = id;
    _writes = _writes
        .catchError((Object _) {})
        .then((_) async => (await _store()).save(id, report));
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _latest.value = _preview(report),
    );
    return _writes;
  }

  static String redact(String value) => value
      .replaceAll(RegExp(r'sk-[A-Za-z0-9_-]+'), '[redacted-key]')
      .replaceAll(
        RegExp(r'Bearer\s+\S+', caseSensitive: false),
        'Bearer [redacted]',
      )
      // QR login and callback URLs can carry short-lived credentials in query
      // parameters. Diagnostics may be forwarded, so never include those values.
      .replaceAllMapped(
        RegExp(
          r'([?&#](?:access_token|refresh_token|id_token|auth|authorization|token|code|key|secret|signature|sig|ticket|session)=)[^&#\s<>]+',
          caseSensitive: false,
        ),
        (match) => '${match[1]}[redacted]',
      );
}
