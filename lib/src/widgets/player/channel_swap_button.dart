import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/settings/player_settings.dart';
import '../../../l10n/app_localizations.dart';

/// Player-bar toggle for swapping the left and right stereo channels.
///
/// The setting applies immediately to the active Android player without
/// interrupting playback, and its state is kept for the next launch.
class ChannelSwapButton extends ConsumerWidget {
  const ChannelSwapButton({super.key, this.isLandscape = false});

  final bool isLandscape;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final enabled = ref.watch(channelSwapProvider);
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          onPressed: () {
            ref.read(channelSwapProvider.notifier).setEnabled(!enabled);
          },
          tooltip: S.of(context).channelSwap,
          icon: Icon(
            Icons.swap_horiz,
            color: enabled ? colorScheme.primary : null,
          ),
          iconSize: isLandscape ? 24 : null,
        ),
        if (!isLandscape) const SizedBox(height: 14),
      ],
    );
  }
}
