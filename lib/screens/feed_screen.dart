import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:share_plus/share_plus.dart';
import 'package:provider/provider.dart';

import '../models/article.dart';
import '../l10n/generated/app_localizations.dart';
import '../repositories/article_repository.dart';
import '../services/storage_service.dart';
import '../services/cloud_sync_service.dart';
import '../services/settings_service.dart';
import '../services/feed_database.dart';
import '../services/update_service.dart';
import '../providers/theme_provider.dart';
import '../providers/settings_notifier.dart';
import '../services/analytics_service.dart';
import '../widgets/card_stack.dart';
import '../widgets/continuous_feed_list.dart';
import '../widgets/expanded_article_card.dart';
import '../widgets/folio_rule.dart';
import '../widgets/update_dialog.dart';
import '../widgets/bento_saved_articles.dart';
import '../widgets/shimmer_loading.dart';
import '../widgets/grain_overlay.dart';
import '../utils/constants.dart';
import '../utils/design_tokens.dart';
import '../utils/error_handler.dart';
import '../utils/app_snackbar.dart';
import '../utils/mute_filter.dart';
import '../utils/saved_export.dart';
import '../services/new_article_announcer.dart';
import '../services/rss_feed_service.dart';
import '../di/service_locator.dart';
import 'settings_screen.dart';
import 'paywall_screen.dart';

part 'feed/feed_actions.dart';
part 'feed/feed_view.dart';

/// Main RSS Feed Screen - Card view only
class RssFeedScreen extends StatefulWidget {
  final bool showSavedArticles;

  /// When set, the feed is locked to a single source (drill-in from the
  /// Sources screen). The app bar shows the source name and category
  /// chips / Folio Rule are hidden so the view reads as a focused list.
  final String? sourceId;

  const RssFeedScreen({
    super.key,
    this.showSavedArticles = false,
    this.sourceId,
  });

  @override
  State<RssFeedScreen> createState() => _RssFeedScreenState();
}

class _RssFeedScreenState extends State<RssFeedScreen>
    with WidgetsBindingObserver {
  List<Article> _articles = [];
  List<Article> _savedArticles = [];
  List<Article> _displayedArticles = [];
  String _selectedFilter = 'All';
  int _selectedTab = 0;
  bool _isLoading = false;
  String? _errorMessage;
  bool _autoRefreshEnabled = true; // lifted by lifecycle observer
  DateTime? _lastRefreshTime;
  bool _isOnline = true;
  bool _isSearchActive = false;
  String _searchQuery = '';
  String _viewMode = 'stack'; // 'stack' or 'continuous'
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  Timer? _autoRefreshTimer;
  Timer? _searchDebounceTimer;
  Timer? _newArticlesTimer;

  // Full-text (body) search state. `_bodyHits` is null when no body search
  // has run for the current query (or FTS5 is unavailable); non-null holds
  // the hit count even for free users (count shown, results locked).
  // `_bodyHitArticles` is the Pro-only resolved list merged into the
  // visible results underneath the title hits.
  List<BodySearchHit>? _bodyHits;
  List<Article> _bodyHitArticles = [];
  StreamSubscription<void>? _cloudSyncSub;
  StreamSubscription<void>? _repoArticlesSub;
  // Single-flight guard for refresh calls (manually tap, connectivity
  // tick, auto-refresh tick can all fire close together). Drains the
  // call heap to one in-flight; the rest become no-ops.
  Future<void>? _refreshInFlight;
  // Time of last successful refresh; suppresses repeat calls within
  // this window even when no current in-flight call exists.
  DateTime? _lastRefreshAt;
  // Last time the free-tier save-cap snackbar was shown on the swipe
  // path; caps hint frequency to once per 5 minutes.
  DateTime? _lastCapHintAt;

  final List<String> _categories = AppConfig.categories;
  final Connectivity _connectivity = Connectivity();
  final StorageService _storage = getIt<StorageService>();
  final ArticleRepository _articleRepository = getIt<ArticleRepository>();
  final SettingsService _settingsService = getIt<SettingsService>();
  // Subscribed source IDs — loaded from SettingsService. Empty set means
  // "no filter applied yet" (first run before _loadSubscribedIds returns).
  Set<String> _subscribedIds = {};
  SettingsNotifier? _settingsNotifier;

  // Muted keywords: mirrored from the notifier so _getFilteredArticles
  // stays synchronous. Kept fresh by _onSettingsChanged (attached in
  // didChangeDependencies), which recomputes the visible list when the
  // terms change.
  List<String> _mutedTerms = const [];

  int get _unreadCount =>
      _articles.where((a) => !a.isRead && !a.isSaved).length;
  TextTheme get _textTheme => Theme.of(context).textTheme;
  AppLocalizations get _l10n => AppLocalizations.of(context);

  /// App-bar title. A source drill-in shows the source name so the view
  /// reads as "the Verge" rather than a generic feed header.
  String get _appBarTitle {
    final sourceId = widget.sourceId;
    if (sourceId != null) {
      final name = getIt<RssFeedService>().getSourceById(sourceId)?.name;
      if (name != null) return name;
      final matching = _articles.where((a) => a.sourceId == sourceId);
      if (matching.isNotEmpty) return matching.first.sourceName;
      return _l10n.navFeed;
    }
    switch (_selectedTab) {
      case 1:
        return _l10n.navSaved;
      case 2:
        return _l10n.navSettings;
      default:
        return 'Curated Feeds';
    }
  }


  @override
  void initState() {
    super.initState();
    _selectedTab = widget.showSavedArticles ? 1 : 0;
    WidgetsBinding.instance.addObserver(this);
    _loadData();
    _checkConnectivity();
    _checkForUpdates();
    _loadViewMode();
    _loadSubscribedIds();
    _armNewArticlesTimer();
    // Reload from local storage when a cloud sync lands (sign-in restore,
    // cross-device changes). Guarded: tests run without the sync service.
    if (getIt.isRegistered<CloudSyncService>()) {
      _cloudSyncSub = getIt<CloudSyncService>().articlesRestored.listen((_) {
        // Cloud sync writes storage directly, so the repository's process
        // snapshot is stale by the time this fires: revalidate it.
        if (mounted) unawaited(_loadData(forceRefresh: true));
      });
    }

    _repoArticlesSub = _articleRepository.onArticlesChanged.listen((_) {
      if (mounted) {
        final cached = _articleRepository.cachedArticles;
        final cachedSaved = _articleRepository.cachedSavedArticles;
        setState(() {
          if (cached != null) {
            _articles = List.of(cached);
            _displayedArticles = _getFilteredArticles();
          }
          if (cachedSaved != null) {
            _savedArticles = List.of(cachedSaved);
          }
        });
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    switch (state) {
      case AppLifecycleState.resumed:
        _autoRefreshEnabled = true;
        _connectivitySubscription?.resume();
        _armAutoRefresh();
        _loadSubscribedIds();
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        _autoRefreshEnabled = false;
        _autoRefreshTimer?.cancel();
        _autoRefreshTimer = null;
        _connectivitySubscription?.pause();
        break;
      case AppLifecycleState.detached:
        break;
    }
  }


  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final settings = context.read<SettingsNotifier>();
    if (!_muteListenerAttached) {
      // Mirror muted keywords up front and recompute when they change (the
      // notifier notifies on every settings write; the listEquals guard in
      // _onSettingsChanged keeps unrelated writes from recomputing).
      _settingsNotifier = settings;
      _mutedTerms = List.of(settings.mutedTerms);
      settings.addListener(_onSettingsChanged);
      _muteListenerAttached = true;
    }
    final shouldRefresh =
        _autoRefreshTimer == null ||
        settings.autoRefresh != _lastAutoRefresh ||
        settings.refreshInterval != _lastRefreshInterval;
    if (shouldRefresh) {
      _setupAutoRefresh(settings);
    }
  }

  bool _lastAutoRefresh = false;
  int _lastRefreshInterval = 0;

  // Muted keywords: the notifier lives in the widget tree (Provider, not
  // getIt), so attach the mirror listener on first dependency resolution.
  bool _muteListenerAttached = false;


  /// Schedule a single auto-refresh timer; used both at startup and on
  /// resume. We don't use `Timer.periodic` directly because the Dart
  /// isolate still has to drain the timer queue on resume — pausing
  /// the schedule lets us avoid spurious refreshes the moment the
  /// user comes back.


  @override
  void dispose() {
    _settingsNotifier?.removeListener(_onSettingsChanged);
    WidgetsBinding.instance.removeObserver(this);
    _connectivitySubscription?.cancel();
    _autoRefreshTimer?.cancel();
    _searchDebounceTimer?.cancel();
    _newArticlesTimer?.cancel();
    _cloudSyncSub?.cancel();
    _repoArticlesSub?.cancel();
    super.dispose();
  }


  /// Load the local feed. [forceRefresh] revalidates the repository's
  /// process snapshot against storage — the cloud-sync restore path uses
  /// it, because that path writes storage underneath the cache.


  // R-1: the cap-hit SnackBar names Pro but routes nowhere — the moment a
  // user has demonstrated intent to pay was the moment the app did not
  // offer the purchase. Route to the paywall instead (the 5-minute hint
  // throttle above is retained, or rapid swiping would push a screen per
  // gesture).


  /// Full-text search over article bodies (FTS5). Runs on the debounced
  /// query for the feed tab. Free users get the match count only — the
  /// results are Pro (see the locked teaser in _buildEmptyState); Pro
  /// users get the hits merged underneath the title hits. Null hits mean
  /// the device's SQLite lacks FTS5 and the feature is silently off.


  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final appBarTitleColor = colorScheme.onSurface;

    return Stack(
      children: [
        Container(
          decoration: BoxDecoration(
            color: isDark ? null : colorScheme.surface,
            gradient: isDark
                ? const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    stops: [0.0, 0.6, 1.0],
                    colors: [
                      ThemeProvider.darkGradientStart,
                      ThemeProvider.darkGradientMid,
                      ThemeProvider.darkGradientEnd,
                    ],
                  )
                : null,
          ),
        ),
        const GrainOverlay(),
        Scaffold(
          backgroundColor: Colors.transparent,
          extendBodyBehindAppBar: true,
          appBar: AppBar(
            backgroundColor: colorScheme.surface.withValues(
              alpha: isDark ? 0.0 : 1.0,
            ),
            elevation: isDark ? 0 : 2,
            shadowColor: isDark ? null : colorScheme.shadow,
            title: Text(
              _appBarTitle,
              style: _textTheme.headlineMedium?.copyWith(
                fontSize: 24,
                color: appBarTitleColor,
              ),
            ),
            actions: [
              // Mark-all-read with undo. Labelled, not icon-only: "Mark
              // all read" was one of five unexplained glyphs in the bar,
              // and its done_all icon reads as a read-state badge, not
              // an action.
              if (_selectedTab == 0 && _unreadCount > 0)
                // The AppBar's trailing row is mainAxisSize.min with no
                // scroll: its children never shrink, so on a 320dp bar this
                // labelled action plus the count chip and refresh glyph
                // overflowed by up to 192px. Flexible lets it give up its
                // natural width and the label ellipsizes instead.
                Flexible(
                  child: Semantics(
                    button: true,
                    label: _l10n.markAllReadSemantic(_unreadCount),
                    child: Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: TextButton.icon(
                        onPressed: () {
                          HapticFeedback.lightImpact();
                          _onMarkAllRead();
                        },
                        icon: Icon(
                          Icons.done_all_outlined,
                          size: 18,
                          color: appBarTitleColor,
                        ),
                        label: Text(
                          _l10n.markAllAsReadAction,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _textTheme.labelLarge?.copyWith(
                            color: appBarTitleColor,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: const Size(0, 40),
                        ),
                      ),
                    ),
                  ),
                ),
              // View-mode toggle (Stack / Continuous) moved OUT of the
              // app bar: it is a preference, not a per-session action,
              // and it duplicated the same control in Settings. Keeping
              // one glyph in the bar for it added a fifth unexplained
              // icon. Continuous mode is also always reachable by simply
              // scrolling the stack's card list downward (the folio dot
              // below marks all read, which is the genuinely global
              // action).
              if (_selectedTab == 0 &&
                  widget.sourceId != null &&
                  _articles.isNotEmpty)
                // Same trailing row: keep the count readable but never let it
                // force the bar past the viewport.
                Flexible(
                  child: Container(
                    margin: const EdgeInsets.only(right: 8),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    // Reskin: unread count reads as a data chip, not a brand
                    // pill. groundElev fill + hairline + mono number; the amber
                    // dot earns the attention, not the whole container. Folio
                    // carries the same count on the feed tab; this chip shows
                    // on the source drill-in where Folio is hidden.
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(AppRadius.badge),
                      border: Border.all(
                        color: colorScheme.outlineVariant,
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Semantics(
                          label: '$_unreadCount unread articles',
                          child: Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              color: _unreadCount > 0
                                  ? colorScheme.primary
                                  : colorScheme.outline,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '$_unreadCount',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: GoogleFonts.jetBrainsMono(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: appBarTitleColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              Flexible(
                child: Semantics(
                  button: true,
                  label: _isLoading
                      ? _l10n.loadingLabel
                      : _l10n.refreshFeedsLabel,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: IconButton(
                      onPressed: _isLoading
                          ? null
                          : () {
                              HapticFeedback.lightImpact();
                              if (_selectedTab == 0) {
                                _refreshFeeds();
                              } else {
                                _refreshSavedArticles();
                              }
                            },
                      icon: _isLoading
                          ? SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  appBarTitleColor,
                                ),
                              ),
                            )
                          : Icon(
                              Icons.refresh_rounded,
                              color: appBarTitleColor,
                            ),
                    ),
                  ),
                ),
              ),
              Flexible(
                child: Semantics(
                  button: true,
                  label: _isSearchActive
                      ? _l10n.closeSearchLabel
                      : _l10n.searchArticlesLabel,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: IconButton(
                      onPressed: () {
                        HapticFeedback.lightImpact();
                        setState(() {
                          _isSearchActive = !_isSearchActive;
                          if (!_isSearchActive) {
                            _searchQuery = '';
                            _bodyHits = null;
                            _bodyHitArticles = [];
                            _displayedArticles = _getFilteredArticles();
                          }
                        });
                      },
                      icon: Icon(
                        _isSearchActive
                            ? Icons.close_rounded
                            : Icons.search_rounded,
                        color: appBarTitleColor,
                      ),
                    ),
                  ),
                ),
              ),
              Semantics(
                button: true,
                label: _l10n.moreOptionsLabel,
                child: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: PopupMenuButton<String>(
                    // more_horiz reads as "menu" to a first-time user;
                    // more_vert reads as "dismiss" or a drag handle.
                    icon: Icon(
                      Icons.more_horiz_outlined,
                      color: appBarTitleColor,
                    ),
                    color: colorScheme.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    onSelected: (value) async {
                      if (value == 'check_updates') {
                        // Hidden on Play builds: the store handles updates.
                        if (AppConfig.isPlayStoreBuild) return;
                        final updateInfo = await UpdateService.checkForUpdates(
                          forceCheck: true,
                        );
                        if (context.mounted) {
                          if (updateInfo != null) {
                            await showUpdateDialog(
                              context: context,
                              updateInfo: updateInfo,
                            );
                          } else if (UpdateService.lastCheckRateLimited) {
                            _showSnackBar(
                              'Update check rate-limited by GitHub. Try again later.',
                              isError: true,
                            );
                          } else if (!UpdateService.lastCheckSucceeded) {
                            _showSnackBar(
                              'Could not connect to update server.',
                              isError: true,
                            );
                          } else {
                            _showSnackBar(_l10n.upToDateMessage);
                          }
                        }
                      } else if (value == 'export_saved') {
                        // Tier 2: the Saved collection as Markdown — every
                        // kept article with its note, shareable to any
                        // notes app.
                        if (_savedArticles.isEmpty) return;
                        final markdown = buildSavedExportMarkdown(
                          _savedArticles,
                        );
                        unawaited(
                          AnalyticsService.logSavedExport(
                            articleCount: _savedArticles.length,
                          ),
                        );
                        await SharePlus.instance.share(
                          ShareParams(text: markdown),
                        );
                      } else if (value == 'settings') {
                        unawaited(
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) => const SettingsScreen(),
                            ),
                          ),
                        );
                      }
                    },
                    itemBuilder: (context) => [
                      if (!AppConfig.isPlayStoreBuild)
                        PopupMenuItem(
                          value: 'check_updates',
                          child: Row(
                            children: [
                              const Icon(Icons.system_update),
                              const SizedBox(width: 12),
                              Text(_l10n.checkForUpdates),
                            ],
                          ),
                        ),
                      if (_selectedTab == 1 && _savedArticles.isNotEmpty)
                        PopupMenuItem(
                          value: 'export_saved',
                          child: Row(
                            children: [
                              const Icon(Icons.ios_share),
                              const SizedBox(width: 12),
                              Text(_l10n.exportSavedLabel),
                            ],
                          ),
                        ),
                      PopupMenuItem(
                        value: 'settings',
                        child: Row(
                          children: [
                            const Icon(Icons.settings),
                            const SizedBox(width: 12),
                            Text(_l10n.settingsTitle),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                // Folio Rule — signature masthead. Only on the feed tab,
                // and hidden on a source drill-in (its counts are feed-wide).
                if (_selectedTab == 0 && widget.sourceId == null)
                  Consumer<SettingsNotifier>(
                    builder: (context, settings, _) {
                      return FolioRule(
                        date: DateTime.now(),
                        edition: settings.edition,
                        articleCount: _displayedArticles.length,
                        unreadCount: _unreadCount,
                        isPro: settings.isPro,
                        // The amber dot doubles as the "mark all read"
                        // affordance — it ONLY exists when there is
                        // something unread, so tapping it is the
                        // fastest path to a clean slate. Stack mode
                        // and Continuous mode both use the same action.
                        onTapDot: _unreadCount > 0 ? _onMarkAllRead : null,
                      );
                    },
                  ),
                // Search bar - theme-aware styling
                if (_isSearchActive)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    child: TextField(
                      autofocus: true,
                      textInputAction: TextInputAction.search,
                      decoration: InputDecoration(
                        hintText: _l10n.searchHint,
                        hintStyle: _textTheme.bodyLarge?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                          fontSize: 15,
                        ),
                        filled: true,
                        fillColor: colorScheme.surfaceContainerHighest,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(AppRadius.badge),
                          borderSide: BorderSide(
                            color: colorScheme.outlineVariant,
                            width: 1,
                          ),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(AppRadius.badge),
                          borderSide: BorderSide(
                            color: colorScheme.outlineVariant,
                            width: 1,
                          ),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(AppRadius.badge),
                          borderSide: BorderSide(
                            color: colorScheme.primary,
                            width: 2,
                          ),
                        ),
                        suffixIcon: _searchQuery.isNotEmpty
                            ? Semantics(
                                button: true,
                                label: _l10n.clearSearchCta,
                                child: IconButton(
                                  icon: Icon(
                                    Icons.clear_rounded,
                                    color: appBarTitleColor,
                                  ),
                                  onPressed: () {
                                    _searchDebounceTimer?.cancel();
                                    setState(() {
                                      _searchQuery = '';
                                      _bodyHits = null;
                                      _bodyHitArticles = [];
                                      _displayedArticles =
                                          _getFilteredArticles();
                                    });
                                  },
                                ),
                              )
                            : null,
                      ),
                      style: _textTheme.bodyLarge?.copyWith(
                        color: appBarTitleColor,
                        fontSize: 16,
                      ),
                      onChanged: (value) {
                        _searchDebounceTimer?.cancel();
                        _searchDebounceTimer = Timer(
                          const Duration(milliseconds: 250),
                          () {
                            if (mounted) {
                              setState(() {
                                _searchQuery = value;
                                _displayedArticles = _getFilteredArticles();
                              });
                              unawaited(_runBodySearch(value));
                            }
                          },
                        );
                      },
                    ),
                  ),

                // Category filter chips for feeds tab — hidden on a source
                // drill-in, which is already a single-category view.
                if (_selectedTab == 0 &&
                    !_isSearchActive &&
                    widget.sourceId == null &&
                    (_articles.isNotEmpty || _isLoading)) ...[
                  Container(
                    height: 50,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: ListView.builder(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      itemCount: _categories.length,
                      itemBuilder: (context, index) {
                        final category = _categories[index];
                        final isSelected = _selectedFilter == category;

                        return Padding(
                          padding: const EdgeInsets.only(right: 10),
                          child: Semantics(
                            button: true,
                            label: 'Filter by $category',
                            selected: isSelected,
                            child: InkWell(
                              onTap: () {
                                HapticFeedback.selectionClick();
                                setState(() {
                                  _selectedFilter = category;
                                  _displayedArticles = _getFilteredArticles();
                                });
                              },
                              borderRadius: BorderRadius.circular(
                                AppRadius.badge,
                              ),
                              splashColor: colorScheme.primary.withValues(
                                alpha: 0.08,
                              ),
                              child: AnimatedContainer(
                                duration: AppMotion.fast,
                                // §10 quality floor: ≥44dp touch target.
                                constraints: const BoxConstraints(
                                  minHeight: 44,
                                ),
                                alignment: Alignment.center,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 20,
                                  vertical: 12,
                                ),
                                // Reskin: chip is not an amber fill. Selected =
                                // surface + paper text + amber underline; idle =
                                // transparent surface w/ hairline. Amber is the
                                // attention color, not a neutral accent.
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? colorScheme.surfaceContainerHighest
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(
                                    AppRadius.badge,
                                  ),
                                  border: Border(
                                    bottom: BorderSide(
                                      color: isSelected
                                          ? colorScheme.primary
                                          : Colors.transparent,
                                      width: 2,
                                    ),
                                  ),
                                ),
                                child: Text(
                                  category,
                                  style: _textTheme.labelLarge?.copyWith(
                                    color: isSelected
                                        ? colorScheme.onSurface
                                        : colorScheme.onSurfaceVariant,
                                    fontSize: 14,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 8),
                ],

                // Search results indicator
                if (_isSearchActive && _searchQuery.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.search_rounded,
                          size: 16,
                          color: colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          _l10n.searchResultsCount(
                            _displayedArticles.length,
                            _searchQuery,
                          ),
                          style: _textTheme.bodyMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),

                // Offline indicator
                if (!_isOnline && _selectedTab == 0)
                  Container(
                    margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(AppRadius.badge),
                      border: Border.all(
                        color: colorScheme.error.withValues(alpha: 0.3),
                        width: 1,
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.cloud_off_rounded,
                          size: 16,
                          color: colorScheme.error,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Offline — showing cached content',
                            style: GoogleFonts.jetBrainsMono(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              letterSpacing: 0.3,
                              color: colorScheme.onErrorContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),

                if (!_isOnline) const SizedBox(height: 8),

                // Content
                Expanded(
                  child: RefreshIndicator(
                    color: colorScheme.primary,
                    backgroundColor: colorScheme.surface,
                    strokeWidth: 2.5,
                    onRefresh: _isLoading
                        ? () async {}
                        : () async {
                            if (_selectedTab == 0) {
                              await _refreshFeeds();
                            } else {
                              await _refreshSavedArticles();
                            }
                          },
                    child: _isLoading && _articles.isEmpty
                        ? _buildLoadingState()
                        : _selectedTab == 0
                        ? _buildCardView()
                        : _buildSavedArticlesView(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
