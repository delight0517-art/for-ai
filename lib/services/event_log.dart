import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'app_build_identity.dart';

/// Lightweight ring buffer of user interaction events with optional disk
/// persistence. Used to understand WHY a memo/tab is being opened so we can
/// debug "random tab keeps opening" type complaints.
///
/// Append events through [log]. Read the in-memory buffer with [snapshot] or
/// [listenable]. The disk file rotates at ~256 KB; ten oldest events are
/// dropped from RAM as new ones arrive.
class EventLog {
  EventLog._();

  static const int _ringCapacity = 400;
  static const int _diskMaxBytes = 256 * 1024;

  static final EventLog instance = EventLog._();

  final Queue<EventLogEntry> _ring = Queue<EventLogEntry>();
  final ValueNotifier<int> _revision = ValueNotifier<int>(0);
  File? _file;
  IOSink? _sink;
  bool _initStarted = false;
  bool _diskReady = false;

  ValueListenable<int> get listenable => _revision;

  /// All events currently held in RAM (newest first).
  List<EventLogEntry> snapshot() => _ring.toList(growable: false).reversed.toList();

  Future<void> _ensureFile() async {
    if (_initStarted) {
      return;
    }
    _initStarted = true;
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}/event_log.txt');
      if (!await f.exists()) {
        await f.create(recursive: true);
      } else {
        final size = await f.length();
        if (size > _diskMaxBytes) {
          await f.writeAsString('');
        }
      }
      _file = f;
      _sink = f.openWrite(mode: FileMode.append);
      _diskReady = true;
    } catch (_) {
      // Disk logging is optional; keep working in memory only.
    }
  }

  /// Where the event log file lives on disk, if available.
  Future<String?> filePath() async {
    if (!_initStarted) {
      await _ensureFile();
    }
    return _file?.path;
  }

  void log(
    String kind, {
    String? where,
    Map<String, Object?> details = const <String, Object?>{},
  }) {
    final entry = EventLogEntry(
      at: DateTime.now(),
      kind: kind,
      where: where,
      details: details,
    );
    _ring.addLast(entry);
    while (_ring.length > _ringCapacity) {
      _ring.removeFirst();
    }
    _revision.value = _revision.value + 1;

    if (!_initStarted) {
      unawaited(_ensureFile());
    }
    if (_diskReady) {
      try {
        _sink?.writeln(entry.toLine());
      } catch (_) {}
    }
  }

  Future<void> flush() async {
    try {
      await _sink?.flush();
    } catch (_) {}
  }

  Future<void> clearAll() async {
    _ring.clear();
    _revision.value = _revision.value + 1;
    try {
      await _sink?.flush();
      await _sink?.close();
    } catch (_) {}
    _sink = null;
    _initStarted = false;
    _diskReady = false;
    try {
      final f = _file;
      if (f != null && await f.exists()) {
        await f.writeAsString('');
      }
    } catch (_) {}
    await _ensureFile();
  }
}

class EventLogEntry {
  EventLogEntry({
    required this.at,
    required this.kind,
    required this.where,
    required this.details,
  });

  final DateTime at;
  final String kind;
  final String? where;
  final Map<String, Object?> details;

  String toLine() {
    final timestamp = at.toIso8601String();
    final tag = AppBuildIdentity.instance.logTag;
    final w = where == null || where!.isEmpty ? '' : ' @$where';
    final extras = details.isEmpty
        ? ''
        : ' ${details.entries.map((e) => '${e.key}=${e.value}').join(' ')}';
    return '$timestamp $tag [$kind]$w$extras';
  }

  String formatted() => toLine();
}
