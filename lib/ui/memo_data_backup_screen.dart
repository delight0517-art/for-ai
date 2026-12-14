import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../data/memo_backup_code.dart';
import '../services/memo_survival_backup_service.dart';
import 'collapsible_backup_code.dart';

/// Isle-style folder backup + entry to backup-code sheet callbacks.
class MemoDataBackupScreen extends StatefulWidget {
  const MemoDataBackupScreen({
    required this.exportCode,
    required this.onRefreshExportCode,
    required this.onRestoreReplaceAll,
    required this.onRestoreMerge,
    super.key,
  });

  final String exportCode;
  final Future<String> Function() onRefreshExportCode;
  final Future<void> Function(String raw) onRestoreReplaceAll;
  final Future<void> Function(String raw) onRestoreMerge;

  @override
  State<MemoDataBackupScreen> createState() => _MemoDataBackupScreenState();
}

class _MemoDataBackupScreenState extends State<MemoDataBackupScreen> {
  final _restoreCtrl = TextEditingController();
  bool _busy = false;
  String _folderPath = '';
  String _lastSyncLabel = '—';
  late String _exportCode;

  @override
  void initState() {
    super.initState();
    _exportCode = widget.exportCode;
    _refreshStatus();
  }

  @override
  void dispose() {
    _restoreCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshStatus() async {
    final path = await MemoSurvivalBackupService.backupFolderLabel();
    final at = MemoSurvivalBackupService.lastSyncAt;
    if (!mounted) {
      return;
    }
    setState(() {
      _folderPath = path;
      _lastSyncLabel = at == null
          ? 'Never'
          : '${at.toLocal().year}-${at.toLocal().month.toString().padLeft(2, '0')}-'
              '${at.toLocal().day.toString().padLeft(2, '0')} '
              '${at.toLocal().hour.toString().padLeft(2, '0')}:'
              '${at.toLocal().minute.toString().padLeft(2, '0')}';
    });
  }

  void _dismissKeyboard() {
    FocusManager.instance.primaryFocus?.unfocus();
  }

  Future<void> _safePop() async {
    _dismissKeyboard();
    await Future<void>.delayed(const Duration(milliseconds: 16));
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _syncNow() async {
    setState(() => _busy = true);
    try {
      await MemoSurvivalBackupService.syncNow();
      await _refreshStatus();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Saved to backup folder.')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _restoreFromFolder({required bool merge}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Restore from folder'),
        content: Text(
          merge
              ? 'Merge the backup file with what is on this device?'
              : 'Replace everything on this device with the backup file?',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(merge ? 'Merge' : 'Replace all'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) {
      return;
    }
    setState(() => _busy = true);
    try {
      final pack = await MemoSurvivalBackupService.restorePackFromFolder();
      final raw = MemoBackupCode.encode(pack);
      if (merge) {
        await widget.onRestoreMerge(raw);
      } else {
        await widget.onRestoreReplaceAll(raw);
      }
      await _refreshStatus();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Restored ${pack.memos.length} memo(s) from folder.',
            ),
          ),
        );
        await _safePop();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Restore failed: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _pickFolder() async {
    setState(() => _busy = true);
    try {
      final path = await MemoSurvivalBackupService.pickBackupFolder();
      await _refreshStatus();
      if (mounted && path != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Backup folder: $path')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _restoreFromCode({required bool merge}) async {
    _dismissKeyboard();
    final raw = _restoreCtrl.text.trim();
    if (raw.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Paste a backup code first.')),
      );
      return;
    }
    setState(() => _busy = true);
    try {
      if (merge) {
        await widget.onRestoreMerge(raw);
      } else {
        await widget.onRestoreReplaceAll(raw);
      }
      if (mounted) {
        await _safePop();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Invalid backup code — ${e.toString().split('\n').first}',
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _refreshCode() async {
    setState(() => _busy = true);
    try {
      final code = await widget.onRefreshExportCode();
      if (mounted) {
        setState(() => _exportCode = code);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Data backup'),
        actions: <Widget>[
          TextButton(onPressed: _safePop, child: const Text('Close')),
        ],
      ),
      body: GestureDetector(
        onTap: _dismissKeyboard,
        behavior: HitTestBehavior.opaque,
        child: ListView(
          padding: EdgeInsets.fromLTRB(20, 12, 20, 20 + bottom),
          children: <Widget>[
            Text(
              'Start here: copy a backup code or use a folder that survives reinstall.',
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.4),
            ),
            const SizedBox(height: 16),
            CollapsibleBackupCode(code: _exportCode),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FilledButton.icon(
                  onPressed: _busy ? null : _refreshCode,
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('Refresh code'),
                ),
              ],
            ),
            const SizedBox(height: 20),
            Text(
              'Restore from code',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _restoreCtrl,
              maxLines: 4,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _dismissKeyboard(),
              decoration: const InputDecoration(
                hintText: 'Paste backup code…',
                border: OutlineInputBorder(),
              ),
            ),
            TextButton.icon(
              onPressed: _dismissKeyboard,
              icon: const Icon(Icons.keyboard_hide_outlined, size: 18),
              label: const Text('Hide keyboard'),
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: _busy
                  ? null
                  : () => _restoreFromCode(merge: false),
              child: _busy
                  ? const SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Text('Restore (Replace all)'),
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _busy ? null : () => _restoreFromCode(merge: true),
              child: const Text('Restore (Merge)'),
            ),
            const Divider(height: 32),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer.withValues(
                  alpha: 0.35,
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    'Survives reinstall',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    MemoSurvivalBackupService.platformSurvivalHint,
                    style: theme.textTheme.bodySmall?.copyWith(height: 1.4),
                  ),
                  const SizedBox(height: 10),
                  SelectableText(
                    'Folder: $_folderPath\ncurrent.json · Last sync: $_lastSyncLabel',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _busy ? null : _syncNow,
              icon: const Icon(Icons.save_outlined),
              label: const Text('Back up now (current.json)'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _busy
                  ? null
                  : () => _restoreFromFolder(merge: false),
              icon: const Icon(Icons.restore),
              label: const Text('Restore from this folder'),
            ),
            if (Platform.isMacOS ||
                Platform.isWindows ||
                Platform.isLinux) ...<Widget>[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: _busy
                    ? null
                    : MemoSurvivalBackupService.openBackupFolderInFinder,
                icon: const Icon(Icons.folder_open),
                label: const Text('Open backup folder'),
              ),
            ],
            OutlinedButton.icon(
              onPressed: _busy ? null : _pickFolder,
              icon: const Icon(Icons.drive_folder_upload_outlined),
              label: const Text('Change folder (iCloud · external disk)'),
            ),
          ],
        ),
      ),
    );
  }
}
