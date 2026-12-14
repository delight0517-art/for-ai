import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/for_ai_rust_core_ffi.dart';
import 'package:memo_squares/services/for_ai_three_way_note_merge.dart';

ForAiNote note(String body, {List<String> images = const []}) {
  final now = DateTime.utc(2026, 11, 20, 12);
  return ForAiNote(
    id: 'n1',
    title: 'Note',
    body: body,
    imagePaths: images,
    createdAt: now,
    updatedAt: now,
  );
}

String? rustCoreLibraryPath() {
  final configured = Platform.environment['FOR_AI_RUST_CORE_DYLIB'];
  if (configured != null &&
      configured.isNotEmpty &&
      File(configured).existsSync()) {
    return configured;
  }
  final bundled =
      '${Directory.current.path}/tools/for-ai-bridge/bin/libfor_ai_core.dylib';
  return File(bundled).existsSync() ? bundled : null;
}

void main() {
  final rustLibraryPath = rustCoreLibraryPath();
  test('preserves independent local and remote additions', () {
    final result = ForAiThreeWayNoteMerge.mergeTextDart(
      base: 'first\nlast',
      local: 'first\nlocal\nlast',
      remote: 'first\nlast\nremote',
    );
    expect(result, contains('local'));
    expect(result, contains('remote'));
    expect(
      ForAiThreeWayNoteMerge.mergeTextDart(
        base: 'first\nlast',
        local: result,
        remote: 'first\nlast\nremote',
      ),
      result,
    );
  });

  test('keeps a local deletion while accepting a remote-only addition', () {
    final result = ForAiThreeWayNoteMerge.mergeTextDart(
      base: 'keep\ndelete\nanchor',
      local: 'keep\nanchor',
      remote: 'keep\ndelete\nanchor\nremote',
    );
    expect(result, isNot(contains('delete')));
    expect(result, contains('remote'));
  });

  test('keeps a local addition without restoring a remote-only deletion', () {
    expect(
      ForAiThreeWayNoteMerge.mergeTextDart(
        base: 'keep\nremove\nanchor',
        local: 'keep\nremove\nanchor\nlocal addition',
        remote: 'keep\nanchor',
      ),
      'keep\nanchor\nlocal addition',
    );
  });

  test('merges concurrent additions without duplicating shared lines', () {
    expect(
      ForAiThreeWayNoteMerge.mergeTextDart(
        base: 'anchor',
        local: 'anchor\nshared\nlocal addition',
        remote: 'anchor\nshared\nremote addition',
      ),
      'anchor\nshared\nlocal addition\nremote addition',
    );
  });

  test('preserves conflicting edits from both devices', () {
    final result = ForAiThreeWayNoteMerge.mergeTextDart(
      base: 'old line',
      local: 'local edit',
      remote: 'remote edit',
    );
    expect(result, contains('local edit'));
    expect(result, contains('remote edit'));
  });

  test('merges note bodies and retains images from concurrent changes', () {
    final merged = ForAiThreeWayNoteMerge.mergeNotes(
      baseNotes: [
        note('base', images: ['/base.jpg']),
      ],
      localNotes: [
        note('base\nlocal', images: ['/local.jpg', '/base.jpg']),
      ],
      remoteNotes: [
        note('base\nremote', images: ['/base.jpg', '/remote.jpg']),
      ],
    );
    expect(merged, hasLength(1));
    expect(merged.single.body, contains('local'));
    expect(merged.single.body, contains('remote'));
    expect(merged.single.imagePaths.map((p) => p.split('/').last), [
      'local.jpg',
      'base.jpg',
      'remote.jpg',
    ]);
    expect(merged.single.updatedAt.isAfter(note('base').updatedAt), isTrue);
  });

  test('uses a non-destructive union until a device has a common base', () {
    expect(
      ForAiThreeWayNoteMerge.mergeTextDart(
        base: '',
        local: 'local note',
        remote: 'remote note',
      ),
      'local note\nremote note',
    );
  });

  test('sanitizes repeated rows and prose on unchanged merge paths', () {
    const base = '# Requests\n- [ ] keep this request';
    const repeated = 'A repeated imported paragraph stays once.';
    final raw = '$base\n- [ ] keep this request\n$repeated\n$repeated';
    final merged = ForAiThreeWayNoteMerge.mergeTextDart(
      base: base,
      local: raw,
      remote: base,
    );
    expect(merged, '$base\n$repeated');
    expect(
      ForAiThreeWayNoteMerge.mergeTextDart(
        base: merged,
        local: merged,
        remote: merged,
      ),
      merged,
    );
  });

  test('keeps identical checklist rows in separate OS sections', () {
    const item = '- [ ] same work on this platform';
    expect(
      ForAiThreeWayNoteMerge.mergeTextDart(
        base: '',
        local: '# Windows\n$item\n\n# Mac\n$item',
        remote: '',
      ),
      '# Windows\n$item\n\n# Mac\n$item',
    );
  });

  test(
    'keeps Dart and Rust three-way results aligned',
    () {
      if (rustLibraryPath == null) return;
      final native = ForAiRustCoreFfi.fromLibrary(
        DynamicLibrary.open(rustLibraryPath),
      );
      for (final values in <(String, String, String)>[
        ('first\nlast', 'first\nlocal\nlast', 'first\nlast\nremote'),
        ('keep\ndelete', 'keep', 'keep\ndelete\nremote'),
        (
          'keep\nremove\nanchor',
          'keep\nremove\nanchor\nlocal addition',
          'keep\nanchor',
        ),
        (
          'anchor',
          'anchor\nshared\nlocal addition',
          'anchor\nshared\nremote addition',
        ),
        ('old', 'local edit', 'remote edit'),
        ('', 'local note', 'remote note'),
        (
          '# Requests\n- [ ] keep this request',
          '# Requests\n- [ ] keep this request\n- [ ] keep this request\n'
              'A repeated imported paragraph stays once.\n'
              'A repeated imported paragraph stays once.',
          '# Requests\n- [ ] keep this request',
        ),
      ]) {
        expect(
          native.mergeThreeWay(
            base: values.$1,
            local: values.$2,
            remote: values.$3,
          ),
          ForAiThreeWayNoteMerge.mergeTextDart(
            base: values.$1,
            local: values.$2,
            remote: values.$3,
          ),
        );
      }
    },
    skip: rustLibraryPath == null
        ? 'For AI Rust core dylib is not available'
        : false,
  );
}
