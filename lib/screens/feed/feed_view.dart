part of '../feed_screen.dart';

/// Feed page view sections: empty, loading, card and saved list builders.
extension _FeedViewSections on _RssFeedScreenState {
  Widget _buildEmptyState() {
    final colorScheme = Theme.of(context).colorScheme;
    final isSearchEmpty = _isSearchActive && _searchQuery.isNotEmpty;
    final icon = isSearchEmpty
        ? Icons.search_off_rounded
        : _selectedTab == 0
        ? Icons.style_outlined
        : Icons.bookmark_outline_rounded;
    final title = isSearchEmpty
        ? _l10n.searchNoResultsTitle(_searchQuery)
        : _selectedTab == 0
        ? _l10n.emptyFeedTitle
        : _l10n.savedEmptyTitle;

    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(
            parent: BouncingScrollPhysics(),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.all(32),
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(AppRadius.card),
                      border: Border.all(
                        color: colorScheme.outlineVariant.withValues(
                          alpha: 0.3,
                        ),
                        width: 1,
                      ),
                    ),
                    child: Semantics(
                      label: title,
                      child: Icon(
                        icon,
                        size: 72,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    _errorMessage ?? title,
                    style: _textTheme.headlineSmall?.copyWith(
                      color: colorScheme.onSurface,
                      fontSize: 22,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  if (_errorMessage != null) ...[
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      onPressed: _refreshFeeds,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(_l10n.retryCta),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 24,
                          vertical: 14,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                    ),
                  ] else if (isSearchEmpty) ...[
                    const SizedBox(height: 12),
                    TextButton.icon(
                      onPressed: () {
                        setState(() {
                          _searchQuery = '';
                          _isSearchActive = false;
                          _bodyHits = null;
                          _bodyHitArticles = [];
                          _displayedArticles = _getFilteredArticles();
                        });
                      },
                      icon: const Icon(Icons.clear_rounded, size: 18),
                      label: Text(_l10n.clearSearchCta),
                    ),
                    // Body search (FTS5) is Pro. The count is free — the
                    // results are not: demonstrated intent routes to the
                    // paywall (R-1 pattern).
                    if (_bodyHits != null &&
                        _bodyHits!.isNotEmpty &&
                        !context.read<SettingsNotifier>().isPro) ...[
                      const SizedBox(height: 8),
                      Text(
                        _l10n.bodySearchLockedTitle(_bodyHits!.length),
                        style: _textTheme.bodyMedium?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: () => _promptUpgrade(trigger: 'body_search'),
                        icon: const Icon(Icons.lock_outline_rounded, size: 16),
                        label: Text(_l10n.bodySearchLockedCta),
                      ),
                    ],
                  ] else if (_selectedTab == 0 &&
                      _articles.isEmpty &&
                      !_isLoading) ...[
                    const SizedBox(height: 12),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 40),
                      child: Text(
                        _l10n.emptyFeedHint,
                        textAlign: TextAlign.center,
                        style: _textTheme.bodyMedium?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildLoadingState() {
    // Use shimmer skeleton instead of basic spinner
    return const FeedLoadingSkeleton();
  }

  Widget _buildCardView() {
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        // Refreshing banner when loading with cached content
        AnimatedSize(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeInOut,
          child: _isLoading && _articles.isNotEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    // Reskin: refreshing banner reads as a quiet groundElev
                    // strip + hairline + mono label, not an amber container.
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(AppRadius.badge),
                      border: Border.all(
                        color: colorScheme.outlineVariant,
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.6,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          _l10n.refreshingBanner,
                          style: GoogleFonts.jetBrainsMono(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            letterSpacing: 0.4,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        // Body-search banner: hits merged underneath the title hits.
        if (_isSearchActive &&
            _searchQuery.isNotEmpty &&
            _bodyHitArticles.isNotEmpty) ...[
          Container(
            margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(AppRadius.badge),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.article_rounded,
                  size: 14,
                  color: colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    _l10n.bodySearchBanner,
                    style: _textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ],
        // Card stack content
        Expanded(
          child: _displayedArticles.isEmpty && !_isLoading
              ? _buildEmptyState()
              : (_viewMode == 'stack'
                    ? CardStack(
                        articles: _displayedArticles,
                        onSwipeRight: _onSwipeRight,
                        onSwipeLeft: _onSwipeLeft,
                        onTap: _onTapCard,
                        emptyState: _buildEmptyState(),
                        isFilterActive: _selectedFilter != 'All',
                      )
                    : ContinuousFeedList(
                        articles: _displayedArticles,
                        onTap: _onTapCard,
                      )),
        ),
      ],
    );
  }

  Widget _buildSavedArticlesView() {
    return BentoSavedArticlesGrid(
      articles: _savedArticles,
      onTap: (index) => _onTapSavedArticle(index),
      onToggleSave: (index) => _onToggleSave(_savedArticles[index]),
      onDismiss: (index) => _removeSavedArticle(index),
      isEmpty: _savedArticles.isEmpty,
    );
  }
}
