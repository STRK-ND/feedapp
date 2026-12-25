import 'package:shared_preferences/shared_preferences.dart';

import '../models/article.dart';
import '../models/in_app_notification.dart';
import '../repositories/article_repository.dart';
import '../services/in_app_notification_manager.dart';
import '../services/notification_service.dart';
import '../services/settings_service.dart';

/// Periodic "new articles" announcer.
///
/// Used by the foreground 30-minute timer (in-app popup + local
/// notification) and by the background WorkManager job (local notification
/// only). A SharedPreferences watermark holds the pubDate of the newest
/// article already announced, so one batch of new articles is announced at
/// most once. The first run only establishes the baseline — it never
/// announces the entire existing backlog.
class NewArticleAnnouncer {
  NewArticleAnnouncer._();

  /// How often the app checks for new articles to announce.
  static const Duration interval = Duration(minutes: 30);

  static const String _watermarkKey = 'new_articles_announce_watermark_ms';

  /// Articles whose pubDate is newer than the watermark, updating the
  /// watermark to the newest of them. Empty when nothing is new (or on the
  /// very first call, which only sets the baseline).
  static Future<List<Article>> collectNew(ArticleRepository repository) async {
    final prefs = await SharedPreferences.getInstance();
    final cached = repository.cachedArticles;
    final articles =
        cached ??
        (await repository.fetchAllArticles()).data ??
        const <Article>[];
    if (articles.isEmpty) return const [];

    int newestOf(Iterable<Article> list) => list
        .map((a) => a.pubDate.millisecondsSinceEpoch)
        .reduce((a, b) => a > b ? a : b);

    final stored = prefs.getInt(_watermarkKey);
    if (stored == null) {
      await prefs.setInt(_watermarkKey, newestOf(articles));
      return const [];
    }

    final fresh = articles
        .where((a) => a.pubDate.millisecondsSinceEpoch > stored)
        .toList();
    if (fresh.isEmpty) return const [];
    await prefs.setInt(_watermarkKey, newestOf(fresh));
    return fresh;
  }

  /// Foreground check: refreshes the feed, then shows the in-app popup and
  /// a local notification when new articles arrived and the user has the
  /// relevant notification settings enabled. Returns the count announced.
  static Future<int> checkInApp({
    required ArticleRepository repository,
    required SettingsService settings,
  }) async {
    if (!await settings.getNotificationsEnabled()) return 0;
    if (!await settings.getNewArticleNotifications()) return 0;
    if (!await settings.getInAppNotificationsEnabled()) return 0;

    await repository.fetchNewArticles();
    final fresh = await collectNew(repository);
    if (fresh.isEmpty) return 0;

    final count = fresh.length;
    final body = count == 1
        ? '1 new article is ready to read'
        : '$count new articles are ready to read';
    InAppNotificationManager().showFirebaseNotification(
      title: 'New articles',
      body: body,
      type: NotificationType.newArticle,
    );
    try {
      await NotificationService().announceNewArticles(count);
    } catch (_) {
      // Local notification is additive; the in-app popup already showed.
    }
    return count;
  }
}
