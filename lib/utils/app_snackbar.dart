/// Consistent app-wide SnackBar feedback.
///
/// One entry point so every confirmation and error message is floating,
/// theme-styled, replaces any visible snack instead of queueing behind it,
/// and can carry a single action (typically Undo).
library;

import 'package:flutter/material.dart';

void showAppSnackBar(
  BuildContext context,
  String message, {
  String? actionLabel,
  VoidCallback? onAction,
  bool isError = false,
  Duration? duration,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  final scheme = Theme.of(context).colorScheme;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        message,
        style: isError ? TextStyle(color: scheme.onErrorContainer) : null,
      ),
      backgroundColor: isError ? scheme.errorContainer : null,
      behavior: SnackBarBehavior.floating,
      duration: duration ?? const Duration(seconds: 4),
      action: (actionLabel != null && onAction != null)
          ? SnackBarAction(
              label: actionLabel,
              textColor: isError ? scheme.onErrorContainer : null,
              onPressed: onAction,
            )
          : null,
    ),
  );
}
