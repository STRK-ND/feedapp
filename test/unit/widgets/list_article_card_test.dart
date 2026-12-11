// Data-saver contract (specs/data-saver): the list row's image decode budget
// must come from the settings source, not a hardcoded width.
import 'package:cached_network_image/cached_network_image.dart';
import 'package:curatedfeeds/models/article.dart';
import 'package:curatedfeeds/providers/settings_notifier.dart';
import 'package:curatedfeeds/services/settings_service.dart';
import 'package:curatedfeeds/widgets/list_article_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Article _article(String id) => Article(
  id: id,
  title: 'Title $id',
  description: 'Body',
  fullContent: '',
  link: 'https://example.com/$id',
  sourceId: 'verge',
  sourceName: 'The Verge',
  pubDate: DateTime.utc(2026, 1, 1),
  imageUrl: 'https://example.com/$id.jpg',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpRow(WidgetTester tester, SettingsNotifier notifier) async {
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsNotifier>.value(
        value: notifier,
        child: MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                ListArticleCard(
                  article: _article('a1'),
                  index: 0,
                  onTap: () {},
                  measure: 720,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('data saver off decodes list images at the standard budget', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final service = SettingsService();
    await service.init();
    final notifier = SettingsNotifier(service);
    await notifier.loadSettings();
    expect(notifier.dataSaverMode, isFalse);

    await pumpRow(tester, notifier);

    final image = tester.widget<CachedNetworkImage>(
      find.byType(CachedNetworkImage),
    );
    expect(image.memCacheWidth, 800);
  });

  testWidgets('data saver on narrows list image decode to the reduced budget', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final service = SettingsService();
    await service.init();
    final notifier = SettingsNotifier(service);
    await notifier.loadSettings();
    await notifier.setDataSaverMode(true);

    await pumpRow(tester, notifier);

    final image = tester.widget<CachedNetworkImage>(
      find.byType(CachedNetworkImage),
    );
    expect(image.memCacheWidth, 400);
  });
  group('rebuild scoping (_RowImage)', () {
    setUp(() {
      ListArticleCard.debugBuilds = 0;
    });

    int builds(WidgetTester tester) => ListArticleCard.debugBuilds;

    testWidgets('an unrelated settings change does not rebuild the image', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final service = SettingsService();
      await service.init();
      final notifier = SettingsNotifier(service);
      await notifier.loadSettings();

      await pumpRow(tester, notifier);
      final baseline = builds(tester);
      expect(baseline, greaterThan(0));

      // Unrelated field: the row's selects do not include autoRefresh.
      await notifier.setAutoRefresh(!notifier.autoRefresh);
      await tester.pump();

      expect(builds(tester), baseline);
    });

    testWidgets('a consumed settings change rebuilds the image exactly once', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final service = SettingsService();
      await service.init();
      final notifier = SettingsNotifier(service);
      await notifier.loadSettings();

      await pumpRow(tester, notifier);
      final baseline = builds(tester);

      // Consumed field: imageMaxWidth derives from data-saver.
      await notifier.setDataSaverMode(!notifier.dataSaverMode);
      await tester.pump();

      expect(builds(tester), baseline + 1);
    });
  });
}
