import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:curatedfeeds/utils/app_snackbar.dart';

void main() {
  testWidgets('shows a floating SnackBar with message and action', (
    tester,
  ) async {
    var actionCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => showAppSnackBar(
                  context,
                  'Saved',
                  actionLabel: 'Undo',
                  onAction: () => actionCalls++,
                ),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Saved'), findsOneWidget);
    final snack = tester.widget<SnackBar>(find.byType(SnackBar));
    expect(snack.behavior, SnackBarBehavior.floating);
    expect(find.text('Undo'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pump();
    expect(actionCalls, 1);
  });

  testWidgets('a new message replaces the visible one', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            ctx = context;
            return const Scaffold(body: SizedBox());
          },
        ),
      ),
    );
    showAppSnackBar(ctx, 'First');
    await tester.pump();
    showAppSnackBar(ctx, 'Second');
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('First'), findsNothing);
    expect(find.text('Second'), findsOneWidget);
  });

  testWidgets('error messages use the error container styling', (
    tester,
  ) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            ctx = context;
            return const Scaffold(body: SizedBox());
          },
        ),
      ),
    );
    showAppSnackBar(ctx, 'Something failed', isError: true);
    await tester.pump();
    final snack = tester.widget<SnackBar>(find.byType(SnackBar));
    final scheme = Theme.of(ctx).colorScheme;
    expect(snack.backgroundColor, scheme.errorContainer);
  });
}
