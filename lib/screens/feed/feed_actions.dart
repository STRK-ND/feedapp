part of '../feed_screen.dart';

/// Feed page data loading, navigation, swipe and search actions.
extension _FeedActions on _RssFeedScreenState {
  Future<void> _loadSubscribedIds() async {
    final ids = await _settingsService.getSubscribedSourceIds();
    if (!mounted) return;
    setState(() {
      _subscribedIds = ids;
      _displayedArticles = _getFilteredArticles();
    });
  }

  Future<void> _loadViewMode() async {
    // SettingsNotifier has already been initialized and has the
    // persisted view mode in memory. Mirror it locally so toggling
    // updates both surfaces.
    final notifier = context.read<SettingsNotifier>();
    final mode = notifier.viewMode;
    if (!mounted) return;
    setState(() => _viewMode = mode);
  }

  void _onSettingsChanged() {
    final notifier = _settingsNotifier;
    if (notifier == null) return;
    final muted = notifier.mutedTerms;
    if (listEquals(muted, _mutedTerms)) return;
    _mutedTerms = List.of(muted);
    if (mounted) {
      setState(() {
        _displayedArticles = _getFilteredArticles();
      });
    }
  }

  void _setupAutoRefresh(SettingsNotifier settings) {
    _autoRefreshTimer?.cancel();
    _autoRefreshTimer = null;
    _lastAutoRefresh = settings.autoRefresh;
    _lastRefreshInterval = settings.refreshInterval;
    if (!_autoRefreshEnabled ||
        !settings.autoRefresh ||
        settings.refreshInterval <= 0) {
      return;
    }
    // Single-shot schedule — does NOT keep firing while the app is
    // backgrounded. _restartAutoRefresh() is called from the
    // lifecycle observer's resume hook (see `_handleLifecycle`).
    _armAutoRefresh();
  }

  void _armAutoRefresh() {
    _autoRefreshTimer?.cancel();
    final settings = context.read<SettingsNotifier>();
    if (!settings.autoRefresh || settings.refreshInterval <= 0) return;
    if (!_autoRefreshEnabled || !mounted) return;
    _autoRefreshTimer = Timer(
      Duration(minutes: settings.refreshInterval),
      _onAutoRefreshFired,
    );
  }

  void _onAutoRefreshFired() {
    if (!mounted) return;
    _refreshFeeds().whenComplete(() {
      if (mounted) _armAutoRefresh();
    });
  }

  /// 30-minute foreground reminder: checks for articles newer than the last
  /// announced watermark and shows the in-app popup + local notification.
  void _armNewArticlesTimer() {
    _newArticlesTimer?.cancel();
    _newArticlesTimer = Timer.periodic(NewArticleAnnouncer.interval, (_) {
      unawaited(_onNewArticlesTick());
    });
  }

  Future<void> _onNewArticlesTick() async {
    if (!mounted || !_autoRefreshEnabled) return;
    try {
      await NewArticleAnnouncer.checkInApp(
        repository: _articleRepository,
        settings: _settingsService,
      );
    } catch (e) {
      ErrorHandler.addBreadcrumb(
        'New articles check failed: $e',
        category: 'notifications',
      );
    }
  }

  Future<void> _checkConnectivity() async {
    final connectivityResult = await _connectivity.checkConnectivity();
    if (!mounted) return;
    setState(() {
      _isOnline = connectivityResult.contains(ConnectivityResult.none) == false;
    });

    await _connectivitySubscription?.cancel();
    _connectivitySubscription = _connectivity.onConnectivityChanged.listen((
      results,
    ) {
      if (!mounted) return;
      final wasOnline = _isOnline;
      final isOnline = results.contains(ConnectivityResult.none) == false;
      // Same-state events (Wi-Fi <-> cellular handoffs, signal-strength
      // churn) are common on commutes and must not wake the radio: only
      // an offline -> online transition refreshes.
      if (isOnline == wasOnline) return;
      setState(() => _isOnline = isOnline);

      if (isOnline && !wasOnline && _articles.isNotEmpty) {
        _refreshFeeds();
      }
    });
  }

  Future<void> _loadData({bool forceRefresh = false}) async {
    try {
      final results = await Future.wait([
        _settingsService.getMaxArticles(),
        _articleRepository.fetchAllArticles(forceRefresh: forceRefresh),
        _articleRepository.fetchSavedArticles(forceRefresh: forceRefresh),
        _storage.loadLastRefreshTime(),
      ]);

      final maxArticles = results[0] as int;
      final articles = results[1] as Result<List<Article>>;
      final savedResult = results[2] as Result<List<Article>>;
      final lastRefresh = results[3] as DateTime?;

      // A failed local read keeps the previous list rather than blanking
      // it — the cached feed is still on screen while the error surfaces.
      final loadedArticles = articles.isSuccess
          ? (articles.data ?? <Article>[])
          : _articles;
      final loadedSaved = savedResult.isSuccess
          ? (savedResult.data ?? <Article>[])
          : _savedArticles;

      if (mounted) {
        setState(() {
          _articles = loadedArticles.take(maxArticles).toList();
          // Same interpreter as the refresh path: a cold launch must not
          // bypass the shared filter (a source/category/search selection
          // from a previous session would otherwise leak through).
          _displayedArticles = _getFilteredArticles();
          _savedArticles = loadedSaved;
          _lastRefreshTime = lastRefresh;
        });
      }

      if (_isOnline) unawaited(_refreshFeeds());
    } catch (e) {
      unawaited(ErrorHandler.logError('Failed to load data', error: e));
      if (mounted) {
        setState(() {
          _articles = [];
          _displayedArticles = [];
          _savedArticles = [];
        });
      }
    }
  }

  Future<void> _checkForUpdates() async {
    // Play Store builds never self-update — the store is the only
    // distribution channel there.
    if (AppConfig.isPlayStoreBuild) return;
    await Future<void>.delayed(Duration.zero); // yield to frame, then check
    if (!mounted) return;

    // P-2: NO forceCheck here. The hourly throttle in checkForUpdates
    // exists for exactly this path — passing forceCheck:true disabled it,
    // so every cold start spent one of GitHub's 60 unauthenticated
    // requests/hour. Those are bucketed per source IP, so CGNAT/NAT users
    // share one budget. The manual "Check for updates" menu item keeps
    // forceCheck:true — that is the correct use of it.
    final updateInfo = await UpdateService.checkForUpdates();

    if (mounted && updateInfo != null) {
      await showUpdateDialog(context: context, updateInfo: updateInfo);
    }
  }

  Future<void> _refreshFeeds() async {
    // Single-flight + short minimum-interval guard. Connectivity
    // changes, manual taps, and auto-refresh can all trigger this
    // method back-to-back — coalesce into one network call per
    // ~10 seconds to avoid burn-on-mobile-radios.
    final existing = _refreshInFlight;
    if (existing != null) {
      debugPrint('[Feed] Refresh already in flight; awaiting result.');
      await existing;
      return;
    }
    final last = _lastRefreshAt;
    if (last != null && DateTime.now().difference(last).inSeconds < 10) {
      debugPrint('[Feed] Refresh skipped (within 10s min interval).');
      return;
    }

    final completer = Completer<void>();
    _refreshInFlight = completer.future;
    try {
      await _performRefresh();
    } finally {
      _refreshInFlight = null;
      if (!completer.isCompleted) completer.complete();
    }
  }

  Future<void> _performRefresh() async {
    debugPrint('[Feed] Starting refresh...');
    await AnalyticsService.logFeedRefresh();

    final connectivityResult = await _connectivity.checkConnectivity();
    if (!mounted) return;
    debugPrint('[Feed] Connectivity result: $connectivityResult');

    if (connectivityResult.contains(ConnectivityResult.none)) {
      debugPrint('[Feed] Device is offline!');
      setState(() {
        _isLoading = false;
        _errorMessage = _l10n.offlineBanner;
      });
      return;
    }

    debugPrint('[Feed] Device is online, fetching articles...');
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final result = await _articleRepository.fetchNewArticles();
      if (!mounted) return;
      final maxArticles = await _settingsService.getMaxArticles();
      if (!mounted) return;

      if (result.isSuccess) {
        final newArticles = (result.data ?? []).take(maxArticles).toList();
        debugPrint(
          '[Feed] Repository returned ${newArticles.length} new articles (max: $maxArticles)',
        );

        // Stamp AFTER success so a failed/offline attempt doesn't suppress a
        // retry for the 10s min-interval window (data-layer M5).
        _lastRefreshAt = DateTime.now();
        setState(() {
          _articles = newArticles;
          _displayedArticles = _getFilteredArticles();
          _lastRefreshTime = DateTime.now();
          _isLoading = false;
        });
        unawaited(_storage.saveLastRefreshTime(_lastRefreshTime));

        // Bump the editorial edition number on every successful refresh.
        if (mounted) {
          final next = await context.read<SettingsNotifier>().bumpEdition();
          EditionState.current = next;
          setState(() {});
        }

        debugPrint(
          '[Feed] Refresh complete. Total articles: ${_articles.length}',
        );
      } else {
        debugPrint('[Feed] ERROR: ${result.error}');
        setState(() {
          _errorMessage = result.error ?? _l10n.refreshFailedFallback;
          _isLoading = false;
        });
      }
    } catch (e) {
      debugPrint('[Feed] ERROR during refresh: $e');
      unawaited(ErrorHandler.logError('Failed to refresh feeds', error: e));
      if (!mounted) return;
      setState(() {
        _errorMessage = ErrorHandler.getUserMessage(e);
        _isLoading = false;
      });
    }
  }

  void _promptUpgrade({required String trigger}) {
    unawaited(
      AnalyticsService.logPaywallShown(
        trigger: trigger,
        savedCount: _savedArticles.length,
      ),
    );
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const PaywallScreen(entry: PaywallEntry.saveCap),
      ),
    );
  }

  void _onSwipeRight(int index) {
    if (index >= _displayedArticles.length) return;

    final article = _displayedArticles[index];
    final articleIndex = _articles.indexWhere((a) => a.id == article.id);

    if (articleIndex == -1) return;

    // Same free-tier cap as _onToggleSave (the swipe path previously
    // bypassed it). A 5-minute grace window lets a user who just hit the
    // cap still swipe-save a few items before the UI enforces it strictly.
    final isAlreadySaved = _savedArticles.any((a) => a.id == article.id);
    final isPro = context.read<SettingsNotifier>().isPro;
    if (!isPro &&
        !isAlreadySaved &&
        _savedArticles.length >= AppConfig.freeSavedArticlesCap) {
      final now = DateTime.now();
      if (_lastCapHintAt == null ||
          now.difference(_lastCapHintAt!) > const Duration(minutes: 5)) {
        _lastCapHintAt = now;
        AnalyticsService.logCapHit(savedCount: _savedArticles.length);
        _promptUpgrade(trigger: 'save_cap_swipe');
      }
      return;
    }

    setState(() {
      _savedArticles = List.from(_savedArticles);
      _articles[articleIndex].isSaved = true;

      if (!isAlreadySaved) {
        _savedArticles.insert(0, article);
      }

      // Flag-and-keep, not remove: the worker returns the full feed every
      // refresh and the merge keeps existing articles by id (dropping the
      // fresh copy). Removing the article left its isSaved flag un-persisted
      // and the merge re-added it unread+unsaved — saved articles reappeared
      // in triage after the next refresh. The feed filter excludes isSaved
      // (see _getFilteredArticles) so it leaves the stack by filtering, not
      // deletion.
      _displayedArticles = _getFilteredArticles();
    });

    // Row-level persist: a save touches two rows, not the whole cache.
    _articleRepository.syncFrom(_articles, _savedArticles);
    unawaited(_storage.saveArticle(_articles[articleIndex]));
    unawaited(_storage.saveSavedArticle(_articles[articleIndex]));
    _showSnackBar(_l10n.articleSavedSnack);
  }

  void _onSwipeLeft(int index) {
    if (index >= _displayedArticles.length) return;

    final article = _displayedArticles[index];
    final articleIndex = _articles.indexWhere((a) => a.id == article.id);

    if (articleIndex == -1) return;

    setState(() {
      _articles[articleIndex].isRead = true;
      // Flag-and-keep, not remove: same reason as _onSwipeRight. The merge
      // in fetchNewArticles keeps existing articles by id; removing here
      // left isRead un-persisted and the worker re-added the article
      // unread. The feed filter hides isRead, so it leaves triage by
      // filtering, not deletion.
      _displayedArticles = _getFilteredArticles();
    });

    // Row-level persist: a read flag touches one row, not the whole cache.
    _articleRepository.syncFrom(_articles, _savedArticles);
    unawaited(_storage.saveArticle(_articles[articleIndex]));
    _showSnackBar(
      _l10n.articleMarkedReadSnack,
      actionLabel: _l10n.undoAction,
      onAction: () {
        if (!mounted) return;
        setState(() {
          _articles[articleIndex].isRead = false;
          _displayedArticles = _getFilteredArticles();
        });
        _articleRepository.syncFrom(_articles, _savedArticles);
        unawaited(_storage.saveArticle(_articles[articleIndex]));
      },
    );
  }

  void _onToggleSave(Article article) {
    // Free users cap at AppConfig.freeSavedArticlesCap saved articles;
    // Pro users are unlimited. Un-saving is always allowed. ponytail:
    // no retroactive trim on Pro → Free downgrade; user keeps existing
    // saves and is blocked at the next attempt.
    final isSaving = !article.isSaved;
    if (isSaving) {
      final isPro = context.read<SettingsNotifier>().isPro;
      if (!isPro && _savedArticles.length >= AppConfig.freeSavedArticlesCap) {
        AnalyticsService.logCapHit(savedCount: _savedArticles.length);
        _promptUpgrade(trigger: 'save_cap_button');
        return;
      }
    }

    setState(() {
      article.isSaved = !article.isSaved;

      if (article.isSaved) {
        if (!_savedArticles.any((a) => a.id == article.id)) {
          _savedArticles = [article, ..._savedArticles];
        }
        ErrorHandler.addBreadcrumb(
          'Article saved: ${article.title}',
          category: 'feed',
        );
      } else {
        _savedArticles = _savedArticles
            .where((a) => a.id != article.id)
            .toList();
        ErrorHandler.addBreadcrumb(
          'Article unsaved: ${article.title}',
          category: 'feed',
        );
      }
      _displayedArticles = _getFilteredArticles();
    });

    // Row-level persist: a toggle touches one feed row plus one saved row.
    _articleRepository.syncFrom(_articles, _savedArticles);
    unawaited(_storage.saveArticle(article));
    if (article.isSaved) {
      unawaited(_storage.saveSavedArticle(article));
    } else {
      unawaited(_storage.removeSavedArticle(article.id));
    }
  }

  void _onTapCard(int index) {
    if (index >= _displayedArticles.length) return;

    final article = _displayedArticles[index];
    final articleIndex = _articles.indexWhere((a) => a.id == article.id);

    if (articleIndex == -1) return;
    if (articleIndex >= _articles.length) return;

    AnalyticsService.logArticleOpen(
      articleId: article.id,
      title: article.title,
    );
    ErrorHandler.addBreadcrumb(
      'Article opened: ${article.title}',
      category: 'navigation',
    );

    setState(() {
      _articles[articleIndex].isRead = true;
    });
    // Row-level persist: a read flag touches one row.
    _articleRepository.syncFrom(_articles, _savedArticles);
    unawaited(_storage.saveArticle(_articles[articleIndex]));

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => ExpandedArticleCard(
        article: _articles[articleIndex],
        onClose: () {
          // Persist fetchedFullContent set in the reader (data-layer L9).
          _articleRepository.syncFrom(_articles, _savedArticles);
          unawaited(_storage.saveArticle(_articles[articleIndex]));
          Navigator.pop(context);
        },
        onToggleSave: () {
          _onToggleSave(_articles[articleIndex]);
        },
      ),
    ).then((_) {
      if (mounted) {
        setState(() {
          _displayedArticles = _getFilteredArticles();
        });
      }
    });
  }

  List<Article> _getFilteredArticles() {
    var articles = _selectedTab == 0
        ? _articles.where((a) => !a.isRead && !a.isSaved).toList()
        : _savedArticles;

    // Filter by subscribed sources (empty set = no filter applied yet).
    if (_subscribedIds.isNotEmpty) {
      articles = articles
          .where((a) => _subscribedIds.contains(a.sourceId))
          .toList();
    }

    // Drill-in from the Sources screen — lock to a single source.
    if (widget.sourceId != null) {
      articles = articles.where((a) => a.sourceId == widget.sourceId).toList();
    }

    if (_selectedFilter != 'All' && _selectedTab == 0) {
      final rssService = getIt<RssFeedService>();
      articles = articles.where((a) {
        final source = rssService.getSourceById(a.sourceId);
        return source?.category == _selectedFilter;
      }).toList();
    }

    // Muted keywords hide matching articles from the feed tab. The Saved
    // tab is never filtered — saving an article was a deliberate act.
    if (_selectedTab == 0 && _mutedTerms.isNotEmpty) {
      articles = articles
          .where((a) => !articleMatchesMutedTerms(a, _mutedTerms))
          .toList();
    }

    if (_searchQuery.isNotEmpty) {
      final query = _searchQuery.toLowerCase();
      articles = articles
          .where(
            (a) =>
                a.title.toLowerCase().contains(query) ||
                a.description.toLowerCase().contains(query) ||
                a.sourceName.toLowerCase().contains(query),
          )
          .toList();
    }

    // Body-search hits (FTS5): appended after the title pass so instant
    // title hits rank first and body hits land underneath, deduped. Read
    // and saved articles are deliberately searchable here — a query is an
    // explicit act, and hiding a read article from search would make the
    // index lie.
    if (_selectedTab == 0 &&
        _isSearchActive &&
        _searchQuery.isNotEmpty &&
        _bodyHitArticles.isNotEmpty) {
      final seenIds = <String>{for (final a in articles) a.id};
      final extra = _bodyHitArticles
          .where((a) => !seenIds.contains(a.id))
          .toList();
      if (extra.isNotEmpty) articles = [...articles, ...extra];
    }

    return articles;
  }

  Future<void> _runBodySearch(String query) async {
    final trimmed = query.trim();
    if (!_isSearchActive || trimmed.isEmpty || _selectedTab != 0) {
      if (mounted && (_bodyHits != null || _bodyHitArticles.isNotEmpty)) {
        setState(() {
          _bodyHits = null;
          _bodyHitArticles = [];
          _displayedArticles = _getFilteredArticles();
        });
      }
      return;
    }

    final hits = await _articleRepository.searchBodies(trimmed);
    if (!mounted) return;
    if (hits == null) {
      setState(() {
        _bodyHits = null;
        _bodyHitArticles = [];
        _displayedArticles = _getFilteredArticles();
      });
      return;
    }

    final isPro = context.read<SettingsNotifier>().isPro;
    if (!isPro) {
      if (hits.isNotEmpty) {
        unawaited(
          AnalyticsService.logBodySearchLocked(matchCount: hits.length),
        );
      }
      setState(() {
        _bodyHits = hits;
        _bodyHitArticles = []; // results stay locked for free users
        _displayedArticles = _getFilteredArticles();
      });
      return;
    }

    // Resolve hits against the screen's own loaded list — it is the same
    // validated snapshot the repository exposes (1.2.1), and it is what
    // the list views render.
    final byId = {for (final a in _articles) a.id: a};
    final resolved = [
      for (final hit in hits)
        if (byId[hit.id] != null) byId[hit.id]!,
    ];
    setState(() {
      _bodyHits = hits;
      _bodyHitArticles = resolved;
      _displayedArticles = _getFilteredArticles();
    });
  }

  void _showSnackBar(
    String message, {
    String? actionLabel,
    VoidCallback? onAction,
    bool isError = false,
    Duration duration = const Duration(milliseconds: 2000),
  }) {
    showAppSnackBar(
      context,
      message,
      actionLabel: actionLabel,
      onAction: onAction,
      isError: isError,
      duration: duration,
    );
  }

  Future<void> _onMarkAllRead() async {
    if (!mounted || _unreadCount == 0) return;
    final result = await _articleRepository.markAllAsRead();
    if (!mounted) return;
    if (result.isFailure) {
      _showSnackBar(
        result.error ?? _l10n.markAllReadFailedSnack,
        isError: true,
      );
      return;
    }

    final snapshot = result.data ?? <String, bool>{};
    setState(() {
      _articles = _articles
          .map((a) => snapshot.containsKey(a.id) ? a.copyWith(isRead: true) : a)
          .toList();
      _displayedArticles = _getFilteredArticles();
    });

    final flipped = snapshot.length;
    _showSnackBar(
      _l10n.markedAsReadSnack(flipped),
      actionLabel: _l10n.undoAction,
      onAction: () => _undoMarkAllRead(snapshot),
      duration: const Duration(milliseconds: 4000),
    );
  }

  Future<void> _undoMarkAllRead(Map<String, bool> snapshot) async {
    final ids = snapshot.keys.toSet();
    if (ids.isEmpty) return;
    await _articleRepository.restoreReadState(snapshot);
    if (!mounted) return;
    setState(() {
      _articles = _articles
          .map((a) => ids.contains(a.id) ? a.copyWith(isRead: false) : a)
          .toList();
      _displayedArticles = _getFilteredArticles();
    });
    _showSnackBar(_l10n.restoredSnack);
  }

  Future<void> _refreshSavedArticles() async {
    // This is an explicit user "re-read storage" gesture, not a snapshot
    // reuse: force the repository to revalidate its local set so the
    // snapshot it holds afterwards matches what this read returned.
    final result = await _articleRepository.fetchSavedArticles(
      forceRefresh: true,
    );
    if (mounted) {
      setState(() {
        _savedArticles = result.data ?? <Article>[];
      });
    }
  }

  void _removeSavedArticle(int index) {
    if (index >= _savedArticles.length) return;
    final article = _savedArticles[index];
    setState(() {
      article.isSaved = false;
      _savedArticles = _savedArticles.where((a) => a.id != article.id).toList();
    });
    // Row-level persist: un-save deletes one saved row and clears the
    // feed-row flag so the article can reappear in triage.
    _articleRepository.syncFrom(_articles, _savedArticles);
    unawaited(_storage.removeSavedArticle(article.id));
    unawaited(_storage.saveArticle(article));
    _showSnackBar(
      _l10n.articleRemovedSnack,
      actionLabel: _l10n.undoAction,
      onAction: () {
        if (!mounted) return;
        setState(() {
          article.isSaved = true;
          if (!_savedArticles.any((a) => a.id == article.id)) {
            _savedArticles = [article, ..._savedArticles];
          }
        });
        _articleRepository.syncFrom(_articles, _savedArticles);
        unawaited(_storage.saveArticle(article));
        unawaited(_storage.saveSavedArticle(article));
      },
    );
  }

  void _onTapSavedArticle(int index) {
    if (index >= _savedArticles.length) return;
    final article = _savedArticles[index];
    AnalyticsService.logArticleOpen(
      articleId: article.id,
      title: article.title,
    );
    setState(() {
      article.isRead = true;
    });
    // Row-level persist: a read flag on the saved copy touches one row.
    _articleRepository.syncFrom(_articles, _savedArticles);
    unawaited(_storage.saveSavedArticle(article));

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => ExpandedArticleCard(
        article: article,
        onClose: () => Navigator.pop(context),
        onToggleSave: () {
          _onToggleSave(article);
        },
      ),
    );
  }
}
