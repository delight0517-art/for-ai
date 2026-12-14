import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_build_identity.dart';

/// Tap-to-copy build fingerprint (release label + semver + build).
class BuildIdentityChip extends StatelessWidget {
  const BuildIdentityChip({
    super.key,
    this.dense = false,
    this.align = Alignment.centerLeft,
  });

  final bool dense;
  final Alignment align;

  Future<void> _onTap(BuildContext context) async {
    final id = AppBuildIdentity.instance;
    final text = id.copyableFingerprint;
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Copied build ID: ${id.releaseLabel}'),
        duration: const Duration(seconds: 2),
      ),
    );
    HapticFeedback.lightImpact();
  }

  Future<void> _showDetailSheet(BuildContext context) async {
    final id = AppBuildIdentity.instance;
    final theme = Theme.of(context);
    await showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  'Build identity',
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 8),
                SelectableText(
                  id.copyableFingerprint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'Menlo',
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: id.copyableFingerprint),
                    );
                    if (ctx.mounted) {
                      Navigator.of(ctx).pop();
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Full build ID copied.')),
                      );
                    }
                  },
                  icon: const Icon(Icons.copy_rounded),
                  label: const Text('Copy full build ID'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final id = AppBuildIdentity.instance;
    return ValueListenableBuilder<int>(
      valueListenable: id.revision,
      builder: (BuildContext context, int rev, Widget? child) {
        final primary = id.releaseLabel;
        final secondary = id.semverBuildLine;
        return Align(
          alignment: align,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: () => _onTap(context),
              onLongPress: () => _showDetailSheet(context),
              borderRadius: BorderRadius.circular(8),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface.withValues(
                    alpha: dense ? 0.82 : 0.9,
                  ),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: theme.colorScheme.outline.withValues(alpha: 0.22),
                  ),
                ),
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: dense ? 8 : 10,
                    vertical: dense ? 4 : 6,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        primary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontSize: dense ? 12 : 13,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.2,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                      Text(
                        secondary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: dense ? 10 : 10.5,
                          fontWeight: FontWeight.w600,
                          color: theme.colorScheme.onSurface.withValues(
                            alpha: 0.6,
                          ),
                        ),
                      ),
                      if (!dense)
                        Text(
                          'Tap to copy · hold for details',
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontSize: 9,
                            color: theme.colorScheme.onSurface.withValues(
                              alpha: 0.45,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
