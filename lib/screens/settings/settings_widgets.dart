part of '../settings_screen.dart';

/// Settings page section widgets: reader sheet, sliders, font segment, account card.
class _SettingsReaderSheet extends StatefulWidget {
  final ReadingPreferences initial;
  final SettingsNotifier notifier;
  const _SettingsReaderSheet({required this.initial, required this.notifier});

  @override
  State<_SettingsReaderSheet> createState() => _SettingsReaderSheetState();
}

class _SettingsReaderSheetState extends State<_SettingsReaderSheet> {
  AppLocalizations get _l10n => AppLocalizations.of(context);

  late double _fontSize = widget.initial.fontSize;
  late double _lineHeight = widget.initial.lineHeight;
  late bool _widenMeasure = widget.initial.widenMeasure;
  late String _bodyFont = widget.initial.bodyFont;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ground = isDark ? AppColors.groundElev : AppColors.paperRaised;
    final ink = isDark ? AppColors.paperOnGround : AppColors.ink;
    final ruleColor = isDark ? AppColors.ruleOnGround : AppColors.rule;
    return Container(
      decoration: BoxDecoration(
        color: ground,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(AppRadius.sheetTop),
        ),
      ),
      padding: EdgeInsets.fromLTRB(
        AppSpacing.s6,
        AppSpacing.s3,
        AppSpacing.s6,
        AppSpacing.s8 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: ruleColor,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.s4),
          Text(_l10n.readerPrefsTitle, style: AppType.titleLarge(color: ink)),
          const SizedBox(height: AppSpacing.s5),
          _SliderRow(
            label: _l10n.fontSizeLabel,
            value: _fontSize,
            min: 14,
            max: 22,
            display: '${_fontSize.round()} PT',
            onChange: (v) async {
              setState(() => _fontSize = v);
              await widget.notifier.setFontSize(v);
            },
          ),
          const SizedBox(height: AppSpacing.s4),
          _SliderRow(
            label: _l10n.lineHeightLabel,
            value: _lineHeight,
            min: 1.4,
            max: 1.8,
            display: _lineHeight.toStringAsFixed(2),
            onChange: (v) async {
              setState(() => _lineHeight = v);
              await widget.notifier.setLineHeight(v);
            },
          ),
          const SizedBox(height: AppSpacing.s3),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              'WIDEN MEASURE',
              style: AppType.monoEyebrow(
                color: isDark ? AppColors.paperOnGroundSoft : AppColors.inkSoft,
              ),
            ),
            subtitle: Text(
              _widenMeasure
                  ? 'Expanded reading column for wide screens.'
                  : 'Standard editorial column (caps line length at ~65 characters).',
              style: AppType.bodyMedium(
                color: isDark ? AppColors.paperOnGround : AppColors.ink,
              ),
            ),
            value: _widenMeasure,
            activeThumbColor: AppColors.primary,
            onChanged: (v) async {
              setState(() => _widenMeasure = v);
              await widget.notifier.setWidenMeasure(v);
            },
          ),
          const SizedBox(height: AppSpacing.s4),
          Row(
            children: [
              Text(
                'BODY FONT',
                style: AppType.monoEyebrow(
                  color: isDark
                      ? AppColors.paperOnGroundSoft
                      : AppColors.inkSoft,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s2),
          Container(
            decoration: BoxDecoration(
              color: isDark ? AppColors.ground : AppColors.paperRaised,
              borderRadius: BorderRadius.circular(AppRadius.button),
              border: Border.all(color: ruleColor),
            ),
            padding: const EdgeInsets.all(4),
            child: Row(
              children: [
                _FontSegment(
                  label: 'DM SANS',
                  selected: _bodyFont == 'dm',
                  onTap: () async {
                    setState(() => _bodyFont = 'dm');
                    await widget.notifier.setBodyFont('dm');
                  },
                ),
                _FontSegment(
                  label: 'LORA',
                  selected: _bodyFont == 'lora',
                  onTap: () async {
                    setState(() => _bodyFont = 'lora');
                    await widget.notifier.setBodyFont('lora');
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.s5),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(
              minimumSize: const Size(double.infinity, 48),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppRadius.button),
              ),
            ),
            child: Text(
              _l10n.dialogOk.toUpperCase(),
              style: AppType.labelLarge(
                color: Theme.of(context).colorScheme.onPrimary,
              ).copyWith(letterSpacing: 1.4),
            ),
          ),
        ],
      ),
    );
  }
}

class _SliderRow extends StatelessWidget {
  final String label;
  final double value;
  final double min;
  final double max;
  final String display;
  final ValueChanged<double> onChange;

  const _SliderRow({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.display,
    required this.onChange,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final soft = isDark ? AppColors.paperOnGroundSoft : AppColors.inkSoft;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              label,
              style: AppType.monoEyebrow(
                color: soft,
              ).copyWith(letterSpacing: 0.8),
            ),
            const Spacer(),
            Text(
              display,
              style: AppType.monoDateline(
                color: AppColors.primary,
              ).copyWith(fontWeight: FontWeight.w600),
            ),
          ],
        ),
        Slider(
          value: value.clamp(min, max).toDouble(),
          min: min,
          max: max,
          activeColor: AppColors.primary,
          inactiveColor: AppColors.primary.withValues(alpha: 0.2),
          onChanged: onChange,
        ),
      ],
    );
  }
}

class _FontSegment extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _FontSegment({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: AppMotion.fast,
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.s3),
          decoration: BoxDecoration(
            color: selected
                ? AppColors.primary.withValues(alpha: 0.10)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(AppRadius.chip),
            border: selected
                ? Border.all(color: AppColors.primary, width: 1.5)
                : Border.all(color: Colors.transparent, width: 1.5),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            style: AppType.monoEyebrow(
              color: selected
                  ? AppColors.primary
                  : (Theme.of(context).brightness == Brightness.dark
                        ? AppColors.paperOnGroundSoft
                        : AppColors.inkSoft),
            ).copyWith(letterSpacing: 0.6),
          ),
        ),
      ),
    );
  }
}

class _AccountCard extends StatefulWidget {
  const _AccountCard();

  @override
  State<_AccountCard> createState() => _AccountCardState();
}

class _AccountCardState extends State<_AccountCard> {
  StreamSubscription<User?>? _sub;
  bool? _mfaEnabled;

  @override
  void initState() {
    super.initState();
    if (getIt.isRegistered<AuthService>()) {
      _sub = getIt<AuthService>().authStateChanges.listen((_) {
        if (mounted) setState(() {});
        _refreshMfaStatus();
      });
      _refreshMfaStatus();
    }
  }

  Future<void> _refreshMfaStatus() async {
    if (!getIt.isRegistered<AuthService>()) return;
    try {
      final enabled = await getIt<AuthService>().hasSecondFactor();
      if (mounted) setState(() => _mfaEnabled = enabled);
    } catch (_) {
      // Backend without multi-factor support: treat as disabled.
      if (mounted) setState(() => _mfaEnabled = false);
    }
  }

  Future<void> _showEnableTwoFactor() async {
    final l10n = AppLocalizations.of(context);
    final user = getIt<AuthService>().currentUser;
    if (user == null) return;
    final TotpEnrollment enrollment;
    try {
      enrollment = await getIt<AuthService>().startTotpEnrollment(
        accountName: user.email,
      );
    } catch (_) {
      if (!mounted) return;
      showAppSnackBar(context, l10n.twoFactorUnavailable, isError: true);
      return;
    }
    if (!mounted) return;
    final controller = TextEditingController();
    String? errorText;
    var busy = false;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> submit() async {
            final code = controller.text.replaceAll(RegExp(r'\D'), '');
            if (code.length != 6) {
              setDialogState(() => errorText = l10n.twoFactorWrongCode);
              return;
            }
            setDialogState(() {
              busy = true;
              errorText = null;
            });
            try {
              await getIt<AuthService>().completeTotpEnrollment(
                enrollment.secret,
                code,
              );
              if (ctx.mounted) Navigator.pop(ctx, true);
            } catch (_) {
              if (!ctx.mounted) return;
              setDialogState(() {
                busy = false;
                errorText = l10n.twoFactorWrongCode;
              });
            }
          }

          return AlertDialog(
            title: Text(l10n.twoFactorEnableTitle),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l10n.twoFactorEnableInstructions),
                const SizedBox(height: 8),
                SelectableText(
                  enrollment.secret.secretKey,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.2,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  decoration: InputDecoration(
                    labelText: l10n.twoFactorCodeLabel,
                    errorText: errorText,
                  ),
                  onSubmitted: (_) {
                    if (!busy) submit();
                  },
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(ctx, false),
                child: Text(l10n.dialogCancel),
              ),
              FilledButton(
                onPressed: busy ? null : submit,
                child: Text(l10n.twoFactorVerify),
              ),
            ],
          );
        },
      ),
    );
    controller.dispose();
    if (ok == true) {
      await _refreshMfaStatus();
      if (mounted) showAppSnackBar(context, l10n.twoFactorEnabledSnack);
    }
  }

  Future<void> _confirmDisableTwoFactor() async {
    final l10n = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.twoFactorDisableTitle),
        content: Text(l10n.twoFactorDisableBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.dialogCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.twoFactorDisableAction),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await getIt<AuthService>().disableSecondFactor();
      await _refreshMfaStatus();
      if (mounted) showAppSnackBar(context, l10n.twoFactorDisabledSnack);
    } catch (_) {
      if (mounted) {
        showAppSnackBar(context, l10n.twoFactorUnavailable, isError: true);
      }
    }
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    super.dispose();
  }

  Future<void> _openLogin() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => const LoginScreen()));
  }

  Future<void> _confirmSignOut() async {
    final l10n = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.signOutTitle),
        content: Text(l10n.signOutBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.dialogCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l10n.signOutConfirm),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await getIt<AuthService>().signOut();
    }
  }

  // R-2: Play requires an in-app account-deletion path for any app that
  // creates accounts. Delete is deliberately typed (the user must retype
  // DELETE) and states exactly what is removed.
  Future<void> _confirmDeleteAccount() async {
    final l10n = AppLocalizations.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final controller = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.deleteAccountTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.deleteAccountBody),
            const SizedBox(height: 16),
            Text(
              l10n.deleteAccountTypePrompt,
              style: AppType.bodyMedium(color: colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: controller,
              builder: (context, value, _) {
                final typed = value.text.trim();
                final mismatch = typed.isNotEmpty && typed != 'DELETE';
                return TextField(
                  controller: controller,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    hintText: 'DELETE',
                    errorText: mismatch
                        ? l10n.deleteAccountMismatchError
                        : null,
                  ),
                );
              },
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(l10n.dialogCancel),
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller,
            builder: (context, value, _) => FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: colorScheme.error,
                foregroundColor: colorScheme.onError,
              ),
              onPressed: value.text.trim() == 'DELETE'
                  ? () => Navigator.pop(ctx, true)
                  : null,
              child: Text(l10n.deleteAccountConfirm),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      await getIt<AuthService>().deleteAccount();
      if (!mounted) return;
      showAppSnackBar(context, l10n.deleteAccountDoneSnack);
    } catch (e) {
      if (!mounted) return;
      showAppSnackBar(context, l10n.deleteAccountFailedSnack, isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final hasAuth = getIt.isRegistered<AuthService>();
    final user = hasAuth ? getIt<AuthService>().currentUser : null;

    final tile = user == null
        ? ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 4,
            ),
            leading: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(AppRadius.chip),
              ),
              child: Icon(
                Icons.person_outline,
                size: 20,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            title: Text(
              l10n.loginTitle,
              style: AppType.titleMedium(color: colorScheme.onSurface),
            ),
            subtitle: Text(
              l10n.accountSignedOutSubtitle,
              style: AppType.bodyMedium(color: colorScheme.onSurfaceVariant),
            ),
            trailing: Icon(
              Icons.chevron_right,
              color: colorScheme.onSurfaceVariant,
            ),
            onTap: hasAuth ? _openLogin : null,
          )
        : ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 4,
            ),
            leading: CircleAvatar(
              radius: 20,
              backgroundImage:
                  (user.photoURL != null && user.photoURL!.isNotEmpty)
                  ? NetworkImage(user.photoURL!)
                  : null,
              child: (user.photoURL == null || user.photoURL!.isEmpty)
                  ? Text(
                      (user.displayName?.isNotEmpty ?? false)
                          ? user.displayName![0].toUpperCase()
                          : '?',
                      style: AppType.titleMedium(color: colorScheme.onSurface),
                    )
                  : null,
            ),
            title: Text(
              user.displayName?.isNotEmpty ?? false
                  ? user.displayName!
                  : (user.email ?? ''),
              style: AppType.titleMedium(color: colorScheme.onSurface),
            ),
            subtitle: Text(
              user.email ?? '',
              style: AppType.bodyMedium(color: colorScheme.onSurfaceVariant),
            ),
            trailing: TextButton(
              onPressed: _confirmSignOut,
              child: Text(l10n.accountSignOut),
            ),
          );

    final twoFactorEnabled = _mfaEnabled == true;
    final twoFactorTile = ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(AppRadius.chip),
        ),
        child: Icon(
          Icons.verified_user_outlined,
          size: 20,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      title: Text(
        l10n.twoFactorTitle,
        style: AppType.titleMedium(color: colorScheme.onSurface),
      ),
      subtitle: Text(
        twoFactorEnabled ? l10n.twoFactorOn : l10n.twoFactorOff,
        style: AppType.bodyMedium(color: colorScheme.onSurfaceVariant),
      ),
      trailing: Switch(
        value: twoFactorEnabled,
        onChanged: (value) {
          if (value) {
            _showEnableTwoFactor();
          } else {
            _confirmDisableTwoFactor();
          }
        },
      ),
      onTap: () {
        if (twoFactorEnabled) {
          _confirmDisableTwoFactor();
        } else {
          _showEnableTwoFactor();
        }
      },
    );

    final deleteTile = ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: colorScheme.error.withAlpha(38),
          borderRadius: BorderRadius.circular(AppRadius.chip),
        ),
        child: Icon(
          Icons.delete_forever_outlined,
          size: 20,
          color: colorScheme.error,
        ),
      ),
      title: Text(
        l10n.deleteAccountTitle,
        style: AppType.titleMedium(color: colorScheme.error),
      ),
      subtitle: Text(
        l10n.deleteAccountSubtitle,
        style: AppType.bodyMedium(color: colorScheme.onSurfaceVariant),
      ),
      onTap: _confirmDeleteAccount,
    );

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withAlpha(77),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colorScheme.outline),
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: user == null
              ? [tile]
              : [
                  tile,
                  Divider(height: 1, indent: 72, color: colorScheme.outline),
                  twoFactorTile,
                  Divider(height: 1, indent: 72, color: colorScheme.outline),
                  deleteTile,
                ],
        ),
      ),
    );
  }
}
