import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:curatedfeeds/models/article.dart';
import 'package:curatedfeeds/providers/settings_notifier.dart';
import 'package:curatedfeeds/services/settings_service.dart';
import 'package:curatedfeeds/widgets/continuous_feed_list.dart';

Article _article(String id, DateTime pubDate) => Article(
  id: id,
  title: id,
  description: '',
  fullContent: '',
  link: 'https://example.com/$id',
  sourceId: 'verge',
  sourceName: 'The Verge',
  pubDate: pubDate,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SettingsNotifier notifier;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final service = SettingsService();
    await service.init();
    notifier = SettingsNotifier(service);
    await notifier.loadSettings();
  });

  Future<ContinuousFeedList> pumpList(
    WidgetTester tester,
    ContinuousFeedList list,
  ) async {
    // Row cards read SettingsNotifier (showImages/imageMaxWidth), so the
    // harness provides the same notifier tree the feed screen does.
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsNotifier>.value(
        value: notifier,
        child: MaterialApp(home: Scaffold(body: list)),
      ),
    );
    await tester.pump();
    return list;
  }

  group('ContinuousFeedList grouping memoization', () {
    testWidgets('rebuild with the same widget and list does not recompute', (
      tester,
    ) async {
      final articles = [
        _article('a', DateTime.now()),
        _article('b', DateTime.now().subtract(const Duration(days: 2))),
      ];
      await pumpList(
        tester,
        ContinuousFeedList(articles: articles, onTap: (_) {}),
      );
      final state = tester.state(find.byType(ContinuousFeedList)) as dynamic;
      final first = state.recomputes as int;
      expect(first, 1);

      // Mark the element dirty and pump: the widget and its list are the
      // same instances, so the grouping memo must hold.
      tester.element(find.byType(ContinuousFeedList)).markNeedsBuild();
      await tester.pump();

      expect(state.recomputes as int, first);
    });

    testWidgets('a changed list recomputes exactly once', (tester) async {
      final articles = [
        _article('a', DateTime.now()),
        _article('b', DateTime.now().subtract(const Duration(days: 2))),
      ];
      await pumpList(
        tester,
        ContinuousFeedList(articles: articles, onTap: (_) {}),
      );
      final state = tester.state(find.byType(ContinuousFeedList)) as dynamic;
      final first = state.recomputes as int;
      expect(first, 1);

      // Feed a changed list (new instance) at the same tree position: the
      // state is reused, and the grouping must recompute exactly once.
      final next = [...articles, _article('c', DateTime.now())];
      await tester.pumpWidget(
        ChangeNotifierProvider<SettingsNotifier>.value(
          value: notifier,
          child: MaterialApp(
            home: Scaffold(
              body: ContinuousFeedList(articles: next, onTap: (_) {}),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(state.recomputes as int, first + 1);
    });
  });
}
