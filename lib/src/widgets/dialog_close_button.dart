import 'package:flutter/material.dart';

/// Shared close button for dialog and sheet headers.
class DialogCloseButton extends StatelessWidget {
  const DialogCloseButton({super.key, this.onPressed, this.disabled = false});

  /// Defaults to popping the current route.
  final VoidCallback? onPressed;

  /// Disables the button while keeping the same icon and tooltip.
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: disabled
          ? null
          : (onPressed ?? () => Navigator.of(context).pop()),
      icon: const Icon(Icons.close),
      tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
    );
  }
}
