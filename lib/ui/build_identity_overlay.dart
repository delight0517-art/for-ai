import 'package:flutter/material.dart';

import 'build_identity_chip.dart';
import 'platform_copy.dart';

/// Tappable build fingerprint (desktop / Mac — hidden on iPhone home to save space).
class BuildIdentityCornerBadge extends StatelessWidget {
  const BuildIdentityCornerBadge({super.key});

  @override
  Widget build(BuildContext context) {
    if (PlatformCopy.isAppleMobile) {
      return const SizedBox.shrink();
    }
    final mq = MediaQuery.of(context);
    final lift = mq.viewInsets.bottom;
    return Positioned(
      left: 8,
      bottom: 6 + lift,
      child: SafeArea(
        top: false,
        left: false,
        right: false,
        minimum: EdgeInsets.zero,
        child: const BuildIdentityChip(dense: true),
      ),
    );
  }
}
