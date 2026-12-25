part of '../paywall_screen.dart';

/// Paywall page section widgets: error state, purchase content, pro thanks.
class _ErrorState extends StatelessWidget {
  const _ErrorState({
    required this.message,
    required this.onRetry,
    required this.l10n,
    required this.onSurface,
    required this.onSurfaceVariant,
    required this.ruleColor,
  });

  final String? message;
  final VoidCallback onRetry;
  final AppLocalizations l10n;
  final Color onSurface;
  final Color onSurfaceVariant;
  final Color ruleColor;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.cloud_off_outlined, size: 48, color: onSurfaceVariant),
        const SizedBox(height: AppSpacing.s4),
        Text(
          l10n.paywallStoreUnavailable,
          style: AppType.headlineSmall(color: onSurface),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.s2),
        if (message != null)
          Text(
            message!,
            style: AppType.bodyMedium(color: onSurfaceVariant),
            textAlign: TextAlign.center,
          ),
        const SizedBox(height: AppSpacing.s6),
        FilledButton(
          onPressed: onRetry,
          style: FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.s8,
              vertical: AppSpacing.s4,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.button),
            ),
          ),
          child: Text(
            l10n.retryCta,
            style: AppType.labelLarge(
              color: Theme.of(context).colorScheme.onPrimary,
            ).copyWith(letterSpacing: 1.2),
          ),
        ),
      ],
    );
  }
}

class _PurchaseContent extends StatelessWidget {
  const _PurchaseContent({
    required this.l10n,
    required this.price,
    required this.product,
    required this.onBuy,
    required this.onRestore,
    required this.onSurface,
    required this.onSurfaceVariant,
    required this.ruleColor,
  });

  final AppLocalizations l10n;
  final String? price;
  final ProductDetails? product;
  final VoidCallback onBuy;
  final VoidCallback onRestore;
  final Color onSurface;
  final Color onSurfaceVariant;
  final Color ruleColor;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          l10n.paywallHeading,
          style: AppType.displayMedium(color: onSurface),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.s6),
        if (price != null)
          Text(price!, style: AppType.titleLarge(color: AppColors.primary)),
        const SizedBox(height: AppSpacing.s8),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: product != null ? onBuy : null,
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.s8,
                vertical: AppSpacing.s4,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(AppRadius.button),
              ),
              backgroundColor: AppColors.primary,
              foregroundColor: Theme.of(context).colorScheme.onPrimary,
            ),
            child: Text(
              l10n.buyOnce(price ?? ''),
              style: AppType.labelLarge(
                color: Theme.of(context).colorScheme.onPrimary,
              ).copyWith(letterSpacing: 1.2),
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.s4),
        TextButton(
          onPressed: onRestore,
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.s6,
              vertical: AppSpacing.s3,
            ),
          ),
          child: Text(
            l10n.restorePurchase,
            style: AppType.monoEyebrow(
              color: onSurfaceVariant,
            ).copyWith(letterSpacing: 1.0),
          ),
        ),
      ],
    );
  }
}

class _ProThanks extends StatelessWidget {
  const _ProThanks({
    required this.onRestore,
    required this.l10n,
    required this.onSurface,
    required this.onSurfaceVariant,
  });

  final VoidCallback onRestore;
  final AppLocalizations l10n;
  final Color onSurface;
  final Color onSurfaceVariant;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(
          Icons.check_circle_outline,
          size: 64,
          color: Color(0xFF057A55), // Deep emerald from constants
        ),
        const SizedBox(height: AppSpacing.s4),
        Text(l10n.proThanks, style: AppType.displayMedium(color: onSurface)),
        const SizedBox(height: AppSpacing.s2),
        Text(
          l10n.proThanksBody,
          style: AppType.bodyMedium(color: onSurfaceVariant),
        ),
        const SizedBox(height: AppSpacing.s6),
        TextButton(
          onPressed: onRestore,
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.s6,
              vertical: AppSpacing.s3,
            ),
          ),
          child: Text(
            l10n.restorePurchase,
            style: AppType.monoEyebrow(
              color: onSurfaceVariant,
            ).copyWith(letterSpacing: 1.0),
          ),
        ),
      ],
    );
  }
}
