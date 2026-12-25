part of '../sources_screen.dart';

/// Sources page section widgets: add-source tile, source tile, category group.
class _AddSourceTile extends StatelessWidget {
  final VoidCallback onTap;

  const _AddSourceTile({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: AppLocalizations.of(context).sourcesAddCustomSemantic,
      child: InkWell(
        onTap: () {
          unawaited(HapticFeedback.selectionClick());
          onTap();
        },
        borderRadius: BorderRadius.circular(AppRadius.chip),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.s2,
            vertical: AppSpacing.s3,
          ),
          decoration: BoxDecoration(
            border: Border.all(color: cs.outline.withValues(alpha: 0.4)),
            borderRadius: BorderRadius.circular(AppRadius.chip),
          ),
          child: Row(
            children: [
              const Icon(Icons.add_rounded, size: 18, color: AppColors.primary),
              const SizedBox(width: AppSpacing.s3),
              Text(
                AppLocalizations.of(context).sourcesAddFeedUrl,
                style: AppType.monoEyebrow(
                  color: cs.onSurface,
                ).copyWith(letterSpacing: 0.8),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SourceTile extends StatelessWidget {
  final RssSource source;
  final String subtitle;
  final bool isSubscribed;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  const _SourceTile({
    required this.source,
    required this.subtitle,
    required this.isSubscribed,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: AppLocalizations.of(
        context,
      ).sourceTileSemantic(source.name, subtitle),
      child: GestureDetector(
        onTap: onTap,
        onLongPress: onLongPress,
        behavior: HitTestBehavior.opaque,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.s3),
          child: Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: source.color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(AppRadius.chip),
                ),
                child: Icon(source.icon, size: 18, color: source.color),
              ),
              const SizedBox(width: AppSpacing.s3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(source.name, style: AppType.titleMedium()),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: AppType.monoDateline(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.s2 + 2,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: cs.outline.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(AppRadius.chip),
                ),
                child: Text(
                  source.category.toUpperCase(),
                  style: AppType.monoEyebrow(
                    color: cs.onSurfaceVariant,
                  ).copyWith(letterSpacing: 0.6, fontSize: 10),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CategoryGroup extends StatelessWidget {
  final String category;
  final List<RssSource> sources;
  final Set<String> subscriptions;
  final Future<void> Function(RssSource) onToggle;

  const _CategoryGroup({
    required this.category,
    required this.sources,
    required this.subscriptions,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s2),
          child: Text(
            category.toUpperCase(),
            style: AppType.monoEyebrow(
              color: cs.onSurfaceVariant,
            ).copyWith(fontSize: 10, letterSpacing: 1.0),
          ),
        ),
        const SizedBox(height: AppSpacing.s2),
        for (final s in sources) ...[
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.s2,
              vertical: AppSpacing.s3,
            ),
            child: Semantics(
              button: true,
              selected: subscriptions.contains(s.id),
              label: subscriptions.contains(s.id)
                  ? AppLocalizations.of(
                      context,
                    ).sourceSubscribedSemantic(s.name)
                  : AppLocalizations.of(
                      context,
                    ).sourceNotSubscribedSemantic(s.name),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onToggle(s),
                child: Row(
                  children: [
                    Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: s.color.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(AppRadius.chip),
                      ),
                      child: Icon(s.icon, size: 14, color: s.color),
                    ),
                    const SizedBox(width: AppSpacing.s3),
                    Expanded(
                      child: Text(
                        s.name,
                        style: AppType.titleMedium().copyWith(fontSize: 14),
                      ),
                    ),
                    AnimatedContainer(
                      duration: AppMotion.fast,
                      width: 18,
                      height: 18,
                      decoration: BoxDecoration(
                        color: subscriptions.contains(s.id)
                            ? AppColors.primary
                            : Colors.transparent,
                        border: Border.all(
                          color: subscriptions.contains(s.id)
                              ? AppColors.primary
                              : cs.outline,
                          width: 1.5,
                        ),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      alignment: Alignment.center,
                      child: subscriptions.contains(s.id)
                          ? Icon(Icons.check, size: 12, color: cs.onPrimary)
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
