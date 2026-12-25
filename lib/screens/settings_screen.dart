import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart' show User;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../l10n/generated/app_localizations.dart';
import '../services/auth_service.dart';
import '../services/settings_service.dart';
import '../providers/settings_notifier.dart';
import '../services/storage_service.dart';
import '../services/in_app_notification_manager.dart';
import '../services/notification_service.dart';
import '../services/background_sync_service.dart';
import '../repositories/article_repository.dart';
import '../utils/app_snackbar.dart';
import '../utils/constants.dart';
import '../utils/design_tokens.dart';
import '../utils/mute_filter.dart';
import '../utils/reader_theme.dart';
import '../di/service_locator.dart';
import '../widgets/app_logo.dart';
import 'sources_screen.dart' show SourcesScreen;
import 'paywall_screen.dart';
import 'login_screen.dart';
import '../services/update_service.dart';
import '../widgets/update_dialog.dart';

part 'settings/settings_widgets.dart';

/// Settings screen with Stitch design system
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  AppLocalizations get _l10n => AppLocalizations.of(context);
  late StorageService _storageService;
  late SettingsService _settingsService;
  bool _isLoading = true;

  // Live prefs (theme, body font, edition, view mode, reader prefs)
  // are read from SettingsNotifier inside the body Consumer. These
  // mirror-fields only retain what SettingsNotifier does not own —
  // currently only the three notification toggles + the cached/saved
  // counts that surface from storage.
  bool _notificationsEnabled = true;
  bool _newArticleNotifs = true;
  bool _inAppNotifsEnabled = true;
  List<String> _notifCategories = const [];
  int _cachedArticles = 0;
  int _savedArticles = 0;

  @override
  void initState() {
    super.initState();
    _storageService = getIt<StorageService>();
    _settingsService = getIt<SettingsService>();
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    await _settingsService.initializeDefaults();

    // Batch all reads in parallel. Theme/reader/edition/body font/etc.
    // live in SettingsNotifier — we don't need to mirror them here.
    // The two counts come from the database's own row count: this screen
    // needs how many rows exist, not their contents, so decoding every
    // multi-KB payload here bought one integer per table.
    final results = await Future.wait([
      _storageService.countArticles(),
      _storageService.countSavedArticles(),
      _settingsService.getInAppNotificationsEnabled(),
      _settingsService.getNotificationsEnabled(),
      _settingsService.getNewArticleNotifications(),
      _settingsService.getNotificationCategories(),
    ]);

    if (mounted) {
      setState(() {
        _cachedArticles = results[0] as int;
        _savedArticles = results[1] as int;
        _inAppNotifsEnabled = results[2] as bool;
        _notificationsEnabled = results[3] as bool;
        _newArticleNotifs = results[4] as bool;
        _notifCategories = results[5] as List<String>;
        _isLoading = false;
      });
    }
  }

  Future<void> _clearCache() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(_l10n.clearCacheDialogTitle),
        content: Text(_l10n.clearCacheDialogBody(_cachedArticles)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(_l10n.dialogCancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            child: Text(_l10n.dialogClearAction),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      // Targeted clear: only the fetched feed cache goes. clearAll() would
      // also wipe savedArticles — user data — under a "cache" label.
      await _storageService.clearFeedCache();
      getIt<ArticleRepository>().clearCache();
      if (!mounted) return;
      setState(() {
        _cachedArticles = 0;
      });
      showAppSnackBar(context, _l10n.cacheClearedSnack);
    }
  }

  Future<void> _checkForUpdates() async {
    showAppSnackBar(
      context,
      '${_l10n.checkForUpdates}…',
      duration: const Duration(seconds: 1),
    );
    try {
      final updateInfo = await UpdateService.checkForUpdates(forceCheck: true);
      if (!mounted) return;
      if (updateInfo != null) {
        await showUpdateDialog(context: context, updateInfo: updateInfo);
      } else if (UpdateService.lastCheckRateLimited) {
        showAppSnackBar(
          context,
          'Update check rate-limited by GitHub. Try again later.',
          isError: true,
          duration: const Duration(seconds: 3),
        );
      } else if (!UpdateService.lastCheckSucceeded) {
        showAppSnackBar(
          context,
          'Could not reach update server. Check your connection.',
          isError: true,
          duration: const Duration(seconds: 3),
        );
      } else {
        showAppSnackBar(
          context,
          _l10n.upToDateMessage,
          duration: const Duration(seconds: 2),
        );
      }
    } catch (_) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        'Could not check for updates. Please try again later.',
        isError: true,
      );
    }
  }

  String _categorySubtitle() {
    final all = AppConfig.categories.where((c) => c != 'All').toList();
    if (_notifCategories.isEmpty || _notifCategories.length == all.length) {
      return _l10n.alertCategoriesAll;
    }
    return _notifCategories.join(', ');
  }

  /// Multi-select picker for which categories trigger new-article pushes.
  /// Saving re-POSTs /subscribe so the worker's stored row narrows future
  /// announcements for this device.
  Future<void> _editNotificationCategories() async {
    final all = AppConfig.categories.where((c) => c != 'All').toList();
    final selected = Set<String>.from(
      _notifCategories.isEmpty ? all : _notifCategories,
    );

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(_l10n.alertCategoriesTitle),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final cat in all)
                  CheckboxListTile(
                    value: selected.contains(cat),
                    onChanged: (v) => setDialogState(
                      () =>
                          v == true ? selected.add(cat) : selected.remove(cat),
                    ),
                    title: Text(cat),
                    contentPadding: EdgeInsets.zero,
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(_l10n.dialogCancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(_l10n.dialogSaveAction),
            ),
          ],
        ),
      ),
    );

    if (saved != true || !mounted) return;
    final next = selected.toList();
    await _settingsService.setNotificationCategories(next);
    if (!mounted) return;
    setState(() => _notifCategories = next);
    if (_notificationsEnabled && _newArticleNotifs) {
      try {
        await NotificationService.enablePushNotifications();
      } catch (_) {
        // Server sync failed silently; prefs apply on next app start.
      }
    }
  }

  Widget _buildIntervalSelector(SettingsNotifier settings) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(AppRadius.badge),
        ),
        child: Icon(
          Icons.timer_outlined,
          size: 20,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      title: Text(
        _l10n.refreshIntervalTitle,
        style: GoogleFonts.dmSans(
          fontSize: 16,
          fontWeight: FontWeight.w500,
          color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
        ),
      ),
      trailing: DropdownButton<int>(
        value: [15, 30, 60, 120].contains(settings.refreshInterval)
            ? settings.refreshInterval
            : 30,
        dropdownColor: colorScheme.surface,
        underline: const SizedBox.shrink(),
        icon: Icon(Icons.expand_more, color: colorScheme.onSurfaceVariant),
        items: [15, 30, 60, 120].map((interval) {
          return DropdownMenuItem(
            value: interval,
            child: Text(
              '$interval min',
              style: GoogleFonts.dmSans(
                color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
                fontSize: 14,
              ),
            ),
          );
        }).toList(),
        onChanged: (value) async {
          if (value != null) {
            await settings.setRefreshInterval(value);
            // Keep the OS-level periodic job's frequency in sync; the
            // cancel+register in scheduleBackgroundSync replaces the job.
            unawaited(scheduleBackgroundSync(_settingsService));
          }
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (_isLoading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    // The whole screen reacts to SettingsNotifier — theme picker hover,
    // Reading rows, Edition counter — so values reflect the moment,
    // not the moment the user landed on the screen.
    return Consumer<SettingsNotifier>(
      builder: (context, notifier, _) {
        final themeMode = notifier.themeMode;
        final edition = notifier.edition;
        final prefs = notifier.readingPrefs;
        final bodyFont = prefs.bodyFont;
        final lineHeight = prefs.lineHeight.toStringAsFixed(2);
        final fontSizePt = '${prefs.fontSize.round()} pt';
        final cachedArticles = _cachedArticles;
        final savedArticles = _savedArticles;
        final isPro = notifier.isPro;

        return Scaffold(
          backgroundColor: Theme.of(context).scaffoldBackgroundColor,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            title: Text(_l10n.settingsTitle, style: AppType.headlineSmall()),
            centerTitle: false,
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 120),
            children: [
              _buildSectionHeader(_l10n.sectionAccount),
              const _AccountCard(),
              const SizedBox(height: 24),
              _buildSectionHeader(_l10n.sectionAppearance),
              _buildSettingsCard([
                _buildThemeSelector(themeMode),
                _buildDivider(),
                _buildSwitchTile(
                  icon: Icons.image_outlined,
                  title: _l10n.showImagesTitle,
                  subtitle: _l10n.showImagesSubtitle,
                  value: notifier.showImages,
                  onChanged: notifier.setShowImages,
                ),
                _buildDivider(),
                _buildSwitchTile(
                  icon: Icons.data_saver_off_outlined,
                  title: _l10n.dataSaverTitle,
                  subtitle: _l10n.dataSaverSubtitle,
                  value: notifier.dataSaverMode,
                  onChanged: notifier.setDataSaverMode,
                ),
              ]),
              const SizedBox(height: 24),
              _buildSectionHeader(_l10n.sectionNotifications),
              _buildSettingsCard([
                _buildSwitchTile(
                  icon: Icons.notifications_outlined,
                  title: _l10n.pushNotificationsTitle,
                  subtitle: _l10n.pushNotificationsSubtitle,
                  value: _notificationsEnabled,
                  onChanged: (value) async {
                    final previous = _notificationsEnabled;
                    setState(() => _notificationsEnabled = value);
                    try {
                      if (value) {
                        await NotificationService.enablePushNotifications();
                      } else {
                        await NotificationService.disablePushNotifications();
                      }
                      await _settingsService.setNotificationsEnabled(value);
                    } catch (_) {
                      if (!context.mounted) return;
                      setState(() => _notificationsEnabled = previous);
                      showAppSnackBar(
                        context,
                        _l10n.pushServerFailSnack,
                        isError: true,
                      );
                    }
                  },
                ),
                if (_notificationsEnabled) ...[
                  _buildDivider(),
                  _buildSwitchTile(
                    icon: Icons.article_outlined,
                    title: _l10n.newArticlesTitle,
                    subtitle: _l10n.newArticlesSubtitle,
                    value: _newArticleNotifs,
                    onChanged: (value) async {
                      setState(() => _newArticleNotifs = value);
                      await _settingsService.setNewArticleNotifications(value);
                      // Re-POST prefs to the worker so the server-side row
                      // reflects the change without a manual toggle of master.
                      if (_notificationsEnabled) {
                        unawaited(
                          NotificationService.enablePushNotifications()
                              .catchError((Object _) {}),
                        );
                      }
                    },
                    indented: true,
                  ),
                  if (_newArticleNotifs) ...[
                    _buildDivider(),
                    _buildActionTile(
                      icon: Icons.filter_list_rounded,
                      title: _l10n.alertCategoriesTitle,
                      subtitle: _categorySubtitle(),
                      onTap: _editNotificationCategories,
                    ),
                  ],
                  _buildDivider(),
                  _buildSwitchTile(
                    icon: Icons.notifications_active_outlined,
                    title: _l10n.inAppNotifsTitle,
                    subtitle: _l10n.inAppNotifsSubtitle,
                    value: _inAppNotifsEnabled,
                    onChanged: (value) async {
                      setState(() => _inAppNotifsEnabled = value);
                      InAppNotificationManager().setEnabled(value);
                      await _settingsService.setInAppNotificationsEnabled(
                        value,
                      );
                    },
                    indented: true,
                  ),
                ],
              ]),
              const SizedBox(height: 24),
              _buildSectionHeader(_l10n.sectionFeedSettings),
              _buildSettingsCard([
                _buildSwitchTile(
                  icon: Icons.refresh_outlined,
                  title: _l10n.autoRefreshTitle,
                  subtitle: _l10n.autoRefreshSubtitle,
                  value: notifier.autoRefresh,
                  onChanged: (value) async {
                    await notifier.setAutoRefresh(value);
                    unawaited(scheduleBackgroundSync(_settingsService));
                  },
                ),
                if (notifier.autoRefresh) ...[
                  _buildDivider(),
                  _buildIntervalSelector(notifier),
                  _buildDivider(),
                  _buildMaxArticlesSelector(notifier),
                ],
                _buildDivider(),
                _buildViewModeSelector(notifier),
                _buildDivider(),
                _buildActionTile(
                  icon: Icons.do_not_disturb_on_outlined,
                  title: _l10n.mutedKeywordsTitle,
                  subtitle: _l10n.mutedKeywordsSubtitle,
                  onTap: _showMutedKeywordsDialog,
                ),
              ]),
              const SizedBox(height: 24),
              _buildSectionHeader(_l10n.sectionSources),
              _buildSettingsCard([
                _buildActionTile(
                  icon: Icons.rss_feed_outlined,
                  title: _l10n.manageSourcesTitle,
                  subtitle: _l10n.manageSourcesSubtitle,
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const SourcesScreen()),
                    );
                  },
                ),
              ]),
              const SizedBox(height: 24),
              _buildSectionHeader(_l10n.sectionReading),
              _buildSettingsCard([
                _buildReaderPrefsRow(),
                _buildDivider(),
                _buildInfoTile(
                  icon: Icons.text_fields_outlined,
                  title: _l10n.bodyFontTitle,
                  value: bodyFont == 'lora' ? 'Lora' : 'DM Sans',
                  onTap: _openReaderSheet,
                ),
                _buildDivider(),
                _buildInfoTile(
                  icon: Icons.format_line_spacing_outlined,
                  title: _l10n.lineHeightTitle,
                  value: lineHeight,
                  onTap: _openReaderSheet,
                ),
                _buildDivider(),
                _buildInfoTile(
                  icon: Icons.format_size_outlined,
                  title: _l10n.fontSizeTitle,
                  value: fontSizePt,
                  onTap: _openReaderSheet,
                ),
              ]),
              const SizedBox(height: 24),
              _buildSectionHeader(_l10n.sectionEdition),
              _buildSettingsCard([_buildEditionRow(edition)]),
              const SizedBox(height: 24),
              _buildSectionHeader(_l10n.sectionStorage),
              _buildSettingsCard([
                _buildInfoTile(
                  icon: Icons.cached_outlined,
                  title: _l10n.cachedArticlesTitle,
                  value: '$cachedArticles articles',
                ),
                _buildDivider(),
                _buildInfoTile(
                  icon: Icons.bookmark_outline_rounded,
                  title: _l10n.savedArticlesCountTitle,
                  value: '$savedArticles articles',
                ),
                _buildDivider(),
                _buildActionTile(
                  icon: Icons.delete_outline_rounded,
                  title: _l10n.clearCacheTitle,
                  subtitle: _l10n.clearCacheSubtitle,
                  iconColor: colorScheme.error,
                  onTap: _clearCache,
                ),
              ]),
              const SizedBox(height: 24),
              _buildSectionHeader(_l10n.sectionAbout),
              _buildSettingsCard([
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                  leading: const AppLogo(size: 40),
                  title: Text(
                    _l10n.appVersionTitle,
                    style: GoogleFonts.dmSans(
                      fontSize: 16,
                      fontWeight: FontWeight.w500,
                      color: colorScheme.onSurface,
                    ),
                  ),
                  subtitle: Text(
                    'Tap to check for updates',
                    style: GoogleFonts.dmSans(
                      fontSize: 12,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  trailing: FutureBuilder<String>(
                    future: AppConfig.getVersion(),
                    builder: (context, snapshot) => Text(
                      'v${snapshot.data ?? '...'}',
                      style: GoogleFonts.dmSans(
                        fontSize: 14,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  onTap: _checkForUpdates,
                ),
                _buildDivider(),
                _buildActionTile(
                  icon: Icons.code_outlined,
                  title: _l10n.openSourceLicensesTitle,
                  subtitle: _l10n.openSourceLicensesSubtitle,
                  onTap: () async {
                    final version = await AppConfig.getVersion();
                    if (context.mounted) {
                      showLicensePage(
                        context: context,
                        applicationName: 'Curated Feeds',
                        applicationVersion: version,
                      );
                    }
                  },
                ),
              ]),
              const SizedBox(height: 24),
              _buildSectionHeader(_l10n.sectionSupport),
              _buildSettingsCard([
                _buildActionTile(
                  icon: Icons.workspace_premium_outlined,
                  title: isPro ? _l10n.proBadge : _l10n.supportAppTitle,
                  subtitle: isPro
                      ? _l10n.thanksSupportSubtitle
                      : _l10n.supportOneTimeSubtitle,
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) =>
                            const PaywallScreen(entry: PaywallEntry.settings),
                      ),
                    );
                  },
                ),
                _buildDivider(),
                _buildActionTile(
                  icon: Icons.bug_report_outlined,
                  title: _l10n.reportBugTitle,
                  subtitle: AppConfig.supportEmail,
                  onTap: () async {
                    final uri = Uri(
                      scheme: 'mailto',
                      path: AppConfig.supportEmail,
                      queryParameters: {'subject': 'Curated Feeds — Feedback'},
                    );
                    if (await canLaunchUrl(uri)) {
                      await launchUrl(uri);
                    } else if (context.mounted) {
                      // No mail client — copy the address to the clipboard so
                      // the user can paste it anywhere.
                      await Clipboard.setData(
                        const ClipboardData(text: AppConfig.supportEmail),
                      );
                      if (!context.mounted) return;
                      showAppSnackBar(context, _l10n.emailCopiedSnack);
                    }
                  },
                ),
              ]),
              const SizedBox(height: 24),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSectionHeader(String title) {
    return Padding(
      padding: const EdgeInsets.only(left: 8, bottom: 12),
      child: Text(
        title.toUpperCase(),
        style: AppType.monoEyebrow(
          color: Theme.of(context).textTheme.bodyMedium?.color,
        ).copyWith(letterSpacing: 1.0),
      ),
    );
  }

  Widget _buildReaderPrefsRow() {
    final colorScheme = Theme.of(context).colorScheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(AppRadius.chip),
        ),
        child: Icon(
          Icons.menu_book_outlined,
          size: 20,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      title: Text(
        _l10n.readerPrefsTitle,
        style: AppType.titleMedium(color: colorScheme.onSurface),
      ),
      subtitle: Text(
        _l10n.readerPrefsSubtitle,
        style: AppType.bodyMedium(color: colorScheme.onSurfaceVariant),
      ),
      trailing: Icon(Icons.chevron_right, color: colorScheme.onSurfaceVariant),
      onTap: () => _openReaderSheet(),
    );
  }

  Future<void> _openReaderSheet() async {
    final notifier = context.read<SettingsNotifier>();
    final initial = notifier.readingPrefs;
    final updated = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) =>
          _SettingsReaderSheet(initial: initial, notifier: notifier),
    );
    // The Consumer wrapping this screen rebuilds on every notify; no
    // manual setState required.
    if (updated == true) {
      /* no-op: Consumer rebuild already updated */
    }
  }

  Widget _buildEditionRow(int edition) {
    final colorScheme = Theme.of(context).colorScheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 40,
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(AppRadius.chip),
        ),
        child: Text(
          edition > 99 ? '$edition' : edition.toString().padLeft(2, '0'),
          textAlign: TextAlign.center,
          style: AppType.folioTop(
            color: colorScheme.onSurface,
          ).copyWith(fontSize: 11, fontWeight: FontWeight.w600),
        ),
      ),
      title: Text(
        _l10n.editionNumberLabel(edition.toString().padLeft(4, '0')),
        style: AppType.titleMedium(color: colorScheme.onSurface),
      ),
      subtitle: Text(
        _l10n.editionBumpsHint,
        style: AppType.bodyMedium(color: colorScheme.onSurfaceVariant),
      ),
    );
  }

  Widget _buildSettingsCard(List<Widget> children) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withAlpha(77),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colorScheme.outline),
      ),
      // The card's own fill sits between its tiles and the screen-level
      // Material. ListTile paints its ink splash on the nearest Material
      // ancestor, which is then *below* this translucent fill — so every
      // interactive row answered the tap but showed the user nothing
      // (Flutter: "ListTile background color or ink splashes may be
      // invisible"). A transparent Material inside the card becomes that
      // nearest ancestor, so the splash paints above the fill and inside the
      // rounded card. Reader controls use the same shape for the same reason.
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: _divideTiles(children),
        ),
      ),
    );
  }

  List<Widget> _divideTiles(List<Widget> tiles) {
    final result = <Widget>[];
    final colorScheme = Theme.of(context).colorScheme;
    for (var i = 0; i < tiles.length; i++) {
      final tile = tiles[i];
      if (tile is Divider) {
        result.add(tile);
        continue;
      }
      result.add(tile);
      if (i < tiles.length - 1 && tiles[i + 1] is! Divider) {
        result.add(Divider(height: 1, indent: 72, color: colorScheme.outline));
      }
    }
    return result;
  }

  Widget _buildDivider() {
    final colorScheme = Theme.of(context).colorScheme;
    return Divider(height: 1, indent: 72, color: colorScheme.outline);
  }

  Widget _buildSwitchTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
    bool indented = false,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(AppRadius.badge),
        ),
        child: Icon(icon, size: 20, color: colorScheme.onSurfaceVariant),
      ),
      title: Text(
        title,
        style: GoogleFonts.dmSans(
          fontSize: 16,
          fontWeight: FontWeight.w500,
          color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
        ),
      ),
      subtitle: Text(
        subtitle,
        style: GoogleFonts.dmSans(
          fontSize: 12,
          color: textTheme.bodyMedium?.color,
        ),
      ),
      trailing: Switch(
        value: value,
        activeThumbColor: colorScheme.primary,
        onChanged: (newValue) {
          HapticFeedback.selectionClick();
          onChanged(newValue);
        },
      ),
    );
  }

  Widget _buildInfoTile({
    required IconData icon,
    required String title,
    required String value,
    VoidCallback? onTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ListTile(
      onTap: onTap,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(AppRadius.badge),
        ),
        child: Icon(icon, size: 20, color: colorScheme.onSurfaceVariant),
      ),
      title: Text(
        title,
        style: GoogleFonts.dmSans(
          fontSize: 16,
          fontWeight: FontWeight.w500,
          color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
        ),
      ),
      trailing: Text(
        value,
        style: GoogleFonts.dmSans(
          fontSize: 14,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _buildActionTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Color? iconColor,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      onTap: onTap,
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: iconColor != null
              ? iconColor.withAlpha(38)
              : colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(AppRadius.badge),
        ),
        child: Icon(
          icon,
          size: 20,
          color: iconColor ?? colorScheme.onSurfaceVariant,
        ),
      ),
      title: Text(
        title,
        style: GoogleFonts.dmSans(
          fontSize: 16,
          fontWeight: FontWeight.w500,
          color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
        ),
      ),
      subtitle: Text(
        subtitle,
        style: GoogleFonts.dmSans(
          fontSize: 12,
          color: textTheme.bodyMedium?.color,
        ),
      ),
      trailing: Icon(
        Icons.chevron_right,
        color: textTheme.bodyMedium?.color?.withAlpha(153),
      ),
    );
  }

  Widget _buildThemeSelector(ThemeMode themeMode) {
    final colorScheme = Theme.of(context).colorScheme;
    final notifier = context.read<SettingsNotifier>();
    Widget tile({
      required ThemeMode mode,
      required String label,
      required Color ground,
      required Color ink,
    }) {
      final selected = themeMode == mode;
      return Expanded(
        child: GestureDetector(
          onTap: () {
            HapticFeedback.selectionClick();
            notifier.setThemeMode(mode);
          },
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: AppMotion.fast,
            padding: const EdgeInsets.all(AppSpacing.s3),
            decoration: BoxDecoration(
              color: ground,
              borderRadius: BorderRadius.circular(AppRadius.button),
              border: Border.all(
                color: selected ? colorScheme.primary : colorScheme.outline,
                width: selected ? 2 : 1,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: AppType.folioTop(color: ink)),
                const SizedBox(height: AppSpacing.s2),
                Row(
                  children: [
                    Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: ink,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s2),
                    Expanded(
                      child: Container(
                        height: 4,
                        decoration: BoxDecoration(
                          color: ink.withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s4,
        vertical: AppSpacing.s2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(
              left: AppSpacing.s2,
              top: AppSpacing.s2,
              bottom: AppSpacing.s3,
            ),
            child: Text(_l10n.themeRowLabel, style: AppType.titleMedium()),
          ),
          Row(
            children: [
              tile(
                mode: ThemeMode.light,
                label: _l10n.roomPaperLabel,
                ground: AppColors.paperRaised,
                ink: AppColors.ink,
              ),
              const SizedBox(width: AppSpacing.s2),
              tile(
                mode: ThemeMode.dark,
                label: _l10n.roomLamplightLabel,
                ground: AppColors.ground,
                ink: AppColors.paperOnGround,
              ),
              const SizedBox(width: AppSpacing.s2),
              tile(
                mode: ThemeMode.system,
                label: _l10n.themeAutoLabel,
                ground: colorScheme.surfaceContainerHighest,
                ink: colorScheme.onSurface,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMaxArticlesSelector(SettingsNotifier settings) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(AppRadius.badge),
        ),
        child: Icon(
          Icons.format_list_numbered,
          size: 20,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      title: Text(
        _l10n.maxArticlesLabel,
        style: GoogleFonts.dmSans(
          fontSize: 16,
          fontWeight: FontWeight.w500,
          color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
        ),
      ),
      // F-6: 2000 was offered here but the storage cap
      // (AppConfig.maxCachedArticles = 1000) made it a silent no-op — the
      // dropdown advertised a value the cache could never hold. Re-add
      // 2000 only together with raising that ceiling.
      trailing: DropdownButton<int>(
        value: [100, 250, 500, 1000].contains(settings.maxArticles)
            ? settings.maxArticles
            : 500,
        dropdownColor: colorScheme.surface,
        underline: const SizedBox.shrink(),
        icon: Icon(Icons.expand_more, color: colorScheme.onSurfaceVariant),
        items: [100, 250, 500, 1000].map((max) {
          return DropdownMenuItem(
            value: max,
            child: Text(
              '$max',
              style: GoogleFonts.dmSans(
                color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
                fontSize: 14,
              ),
            ),
          );
        }).toList(),
        onChanged: (value) async {
          if (value != null) {
            await settings.setMaxArticles(value);
          }
        },
      ),
    );
  }

  /// Muted keywords management: add/remove terms; the feed tab hides
  /// matching articles immediately (SettingsNotifier notifies), and the
  /// push subscription row is re-POSTed so the worker's fan-out honours
  /// the same list without waiting for the next app launch.
  Future<void> _showMutedKeywordsDialog() async {
    final notifier = context.read<SettingsNotifier>();
    final pageContext = context;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final controller = TextEditingController();

        return StatefulBuilder(
          builder: (context, setDialogState) {
            var terms = notifier.mutedTerms;
            String? errorText;

            Future<void> addTerm() async {
              final value = controller.text.trim();
              if (value.isEmpty) {
                setDialogState(() => errorText = _l10n.mutedKeywordEmptyError);
                return;
              }
              if (terms.any((t) => t.toLowerCase() == value.toLowerCase())) {
                setDialogState(
                  () => errorText = _l10n.mutedKeywordDuplicateError,
                );
                return;
              }
              if (terms.length >= maxMutedTerms) {
                setDialogState(
                  () => errorText = _l10n.mutedKeywordsCapSnack(maxMutedTerms),
                );
                return;
              }
              final added = await notifier.muteTerm(value);
              if (!added) {
                setDialogState(
                  () => errorText = _l10n.mutedKeywordDuplicateError,
                );
                return;
              }
              controller.clear();
              setDialogState(() {
                errorText = null;
                terms = notifier.mutedTerms;
              });
              // Server-side row mirrors the new list (best effort).
              unawaited(
                NotificationService.enablePushNotifications().catchError(
                  (Object _) {},
                ),
              );
              if (pageContext.mounted) {
                showAppSnackBar(pageContext, _l10n.mutedKeywordAddedSnack);
              }
            }

            Future<void> removeTerm(String term) async {
              await notifier.unmuteTerm(term);
              if (dialogContext.mounted) {
                setDialogState(() => terms = notifier.mutedTerms);
              }
              unawaited(
                NotificationService.enablePushNotifications().catchError(
                  (Object _) {},
                ),
              );
              if (!pageContext.mounted) return;
              showAppSnackBar(
                pageContext,
                _l10n.mutedKeywordRemovedSnack,
                actionLabel: _l10n.undoAction,
                onAction: () async {
                  final restored = await notifier.muteTerm(term);
                  if (!restored) return;
                  unawaited(
                    NotificationService.enablePushNotifications().catchError(
                      (Object _) {},
                    ),
                  );
                  if (dialogContext.mounted) {
                    setDialogState(() => terms = notifier.mutedTerms);
                  }
                },
              );
            }

            return AlertDialog(
              title: Text(_l10n.mutedKeywordsTitle),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: controller,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => addTerm(),
                    onChanged: (_) {
                      if (errorText != null) {
                        setDialogState(() => errorText = null);
                      }
                    },
                    decoration: InputDecoration(
                      hintText: _l10n.mutedKeywordsAddLabel,
                      errorText: errorText,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Flexible(
                    child: terms.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            child: Text(
                              _l10n.mutedKeywordsEmpty,
                              style: GoogleFonts.dmSans(
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurfaceVariant,
                              ),
                            ),
                          )
                        : ListView.builder(
                            shrinkWrap: true,
                            itemCount: terms.length,
                            itemBuilder: (context, index) {
                              final term = terms[index];
                              return ListTile(
                                dense: true,
                                title: Text(term),
                                trailing: IconButton(
                                  icon: const Icon(Icons.close),
                                  tooltip: _l10n.mutedKeywordsRemoveLabel,
                                  onPressed: () => removeTerm(term),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: Text(_l10n.dialogDone),
                ),
              ],
            );
          },
        );
      },
    );
  }

  /// View mode (card stack vs continuous list). Moved here from the feed
  /// app bar: it is a persisted preference, not a per-session action, and
  /// as an unexplained `view_agenda` glyph it was one of five icon-only
  /// controls competing for attention in the app bar.
  Widget _buildViewModeSelector(SettingsNotifier settings) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(AppRadius.badge),
        ),
        child: Icon(
          Icons.view_agenda_outlined,
          size: 20,
          color: colorScheme.onSurfaceVariant,
        ),
      ),
      title: Text(
        _l10n.viewModeLabel,
        style: GoogleFonts.dmSans(
          fontSize: 16,
          fontWeight: FontWeight.w500,
          color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
        ),
      ),
      trailing: DropdownButton<String>(
        value: settings.viewMode == 'continuous' ? 'continuous' : 'stack',
        dropdownColor: colorScheme.surface,
        underline: const SizedBox.shrink(),
        icon: Icon(Icons.expand_more, color: colorScheme.onSurfaceVariant),
        items: [
          DropdownMenuItem(
            value: 'stack',
            child: Text(
              _l10n.cardStackModeLabel,
              style: GoogleFonts.dmSans(
                color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
                fontSize: 14,
              ),
            ),
          ),
          DropdownMenuItem(
            value: 'continuous',
            child: Text(
              _l10n.continuousModeLabel,
              style: GoogleFonts.dmSans(
                color: textTheme.bodyLarge?.color ?? colorScheme.onSurface,
                fontSize: 14,
              ),
            ),
          ),
        ],
        onChanged: (value) async {
          if (value != null) {
            await settings.setViewMode(value);
          }
        },
      ),
    );
  }
}

/// Bottom sheet for editing reading preferences from Settings.
///
/// Mirrors the shape of the article reader's Aa panel — the same three
/// sliders (font size, line height, body font), without the theme
/// swatches. Writes go through the provided [SettingsNotifier] so any
/// open reader surface updates immediately. Returns `true` to the
/// caller so the parent can re-render its summary rows.

/// Account section — sign-in entry point when signed out; avatar, name,
/// email and sign-out when signed in. Listens to authStateChanges so it
/// updates the moment sign-in/out completes anywhere in the app.
