import 'package:flutter/material.dart';

/// Top-right icon row: undo, redo, copy all, cut all, add photos.
class MobileMemoEditorToolbar extends StatelessWidget {
  const MobileMemoEditorToolbar({
    required this.iconColor,
    required this.canUndo,
    required this.canRedo,
    required this.onUndo,
    required this.onRedo,
    required this.onCopyAll,
    required this.onCutAll,
    required this.onAddImages,
    super.key,
  });

  final Color iconColor;
  final bool canUndo;
  final bool canRedo;
  final VoidCallback onUndo;
  final VoidCallback onRedo;
  final VoidCallback onCopyAll;
  final VoidCallback onCutAll;
  final VoidCallback onAddImages;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _tool(
          tooltip: 'Undo',
          icon: Icons.undo_rounded,
          onPressed: canUndo ? onUndo : null,
        ),
        _tool(
          tooltip: 'Redo',
          icon: Icons.redo_rounded,
          onPressed: canRedo ? onRedo : null,
        ),
        _tool(
          tooltip: 'Copy all',
          icon: Icons.copy_all_rounded,
          onPressed: onCopyAll,
        ),
        _tool(
          tooltip: 'Cut all',
          icon: Icons.content_cut_rounded,
          onPressed: onCutAll,
        ),
        _tool(
          tooltip: 'Add photos',
          icon: Icons.add_photo_alternate_outlined,
          onPressed: onAddImages,
        ),
      ],
    );
  }

  Widget _tool({
    required String tooltip,
    required IconData icon,
    required VoidCallback? onPressed,
  }) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon, color: iconColor),
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.all(6),
      constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
    );
  }
}
