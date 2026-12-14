import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Foldable export code with one-tap copy — avoids scrolling a huge Base64 block.
class CollapsibleBackupCode extends StatefulWidget {
  const CollapsibleBackupCode({
    required this.code,
    super.key,
    this.previewLength = 56,
  });

  final String code;
  final int previewLength;

  @override
  State<CollapsibleBackupCode> createState() => _CollapsibleBackupCodeState();
}

class _CollapsibleBackupCodeState extends State<CollapsibleBackupCode> {
  bool _expanded = false;

  String get _preview {
    if (widget.code.length <= widget.previewLength) {
      return widget.code;
    }
    return '${widget.code.substring(0, widget.previewLength)}…';
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.code));
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Backup code copied.'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mono = theme.textTheme.bodySmall?.copyWith(
      fontFamily: 'monospace',
      fontSize: 11,
    );
    final surface = theme.colorScheme.surfaceContainerHighest.withValues(
      alpha: 0.55,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                _expanded ? 'Full backup code' : 'Backup code (collapsed)',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: _copy,
              icon: const Icon(Icons.copy_rounded, size: 18),
              label: const Text('Copy'),
            ),
            TextButton(
              onPressed: () => setState(() => _expanded = !_expanded),
              child: Text(_expanded ? 'Collapse' : 'Expand'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        AnimatedCrossFade(
          duration: const Duration(milliseconds: 200),
          crossFadeState: _expanded
              ? CrossFadeState.showSecond
              : CrossFadeState.showFirst,
          firstChild: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: theme.colorScheme.outlineVariant),
            ),
            child: SelectableText(_preview, style: mono),
          ),
          secondChild: Container(
            constraints: const BoxConstraints(maxHeight: 140),
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: theme.colorScheme.outlineVariant),
            ),
            child: SingleChildScrollView(
              child: SelectableText(widget.code, style: mono),
            ),
          ),
        ),
      ],
    );
  }
}
