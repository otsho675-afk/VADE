import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vadesi/state/app_store.dart';
import 'package:vadesi/ui/app_theme.dart';
import 'package:vadesi/ui/screens/home_shell.dart';
import 'package:vadesi/ui/screens/calendar_page.dart';
import 'package:vadesi/ui/widgets/common.dart';
import 'package:vadesi/models/payment.dart';
import 'package:vadesi/ui/screens/payment_detail_page.dart';

void main() {
  for (final dark in [false, true]) {
    testWidgets('Partial payment card and sheet fit small screens (dark=$dark)', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final now = DateTime.now();
      final plan = PaymentPlan(id: 1, title: 'Uzun ödeme başlığı', party: 'Kurum',
        iban: '', note: '', kind: PaymentKind.single, direction: PaymentDirection.outgoing,
        category: InvoiceCategory.other, amountCents: 800000, count: 1,
        anchorDay: 14, startDate: now, createdAt: now);
      final item = DueItem(id: 1, planId: 1, sequence: 1, dueDate: now,
        amountCents: 800000, paidAt: null, plan: plan,
        partialPayments: [PartialPayment(100000, now, '')]);
      final store = AppStore()..loading = false;
      await tester.pumpWidget(MaterialApp(theme: dark ? AppTheme.dark() : AppTheme.light(),
        home: Scaffold(body: Builder(builder: (context) => SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: PaymentRowCard(due: item, onTap: () {}, onPaid: () {},
            onPartial: () => showPartialPaymentDialog(context, store, item)))))));
      await tester.pumpAndSettle();
      expect(find.text('Kalan borç'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Ara ödeme'));
      await tester.pumpAndSettle();
      expect(find.text('İşlem sonrası kalan'), findsOneWidget);
      await tester.enterText(find.byType(TextFormField).first, '2000');
      await tester.pumpAndSettle();
      expect(find.text(formatMoney(500000)), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      store.dispose();
    });
  }

  for (final width in [320.0, 390.0, 1440.0]) {
    testWidgets('Home and settings render at width $width', (tester) async {
      tester.view.physicalSize = Size(width, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final store = AppStore()..loading = false;
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('tr', 'TR'),
        supportedLocales: const [Locale('tr', 'TR')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: AppTheme.light(),
        home: HomeShell(store: store),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Finansın kontrol altında'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Ayarlar').last);
      await tester.pumpAndSettle();
      expect(find.text('Görünüm'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      store.dispose();
    });
  }

  testWidgets('Advanced filters and six-month report render on a narrow phone', (tester) async {
    tester.view.physicalSize = const Size(360, 840);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = AppStore()..loading = false;
    await tester.pumpWidget(MaterialApp(theme: AppTheme.light(), home: HomeShell(store: store)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Ödemeler').last);
    await tester.pumpAndSettle();
    expect(find.text('Sırala:'), findsOneWidget);
    expect(find.text('En yakın vade'), findsOneWidget);
    expect(find.text('Bugün'), findsOneWidget);
    await tester.tap(find.text('Bugün'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Raporlar').last);
    await tester.pumpAndSettle();
    expect(find.text('Önümüzdeki 6 ay · Nakit akışı'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    store.dispose();
  });

  testWidgets('notification consent is shown once and dismissed without a system request', (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

    SharedPreferences.setMockInitialValues({});
    final store = AppStore()
      ..loading = false
      ..notificationIntroReady = true;
    await tester.pumpWidget(MaterialApp(theme: AppTheme.light(), home: HomeShell(store: store)));
    await tester.pumpAndSettle();
    expect(find.text('Vadelerini birlikte hatırlayalım'), findsOneWidget);
    expect(find.text('Bildirimleri aç'), findsOneWidget);
    await tester.tap(find.text('Şimdi değil'));
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('notification_intro_seen'), isTrue);
    expect(prefs.getBool('notifications_enabled'), isNull);
    expect(store.notificationsEnabled, isFalse);

    // Navigation and widget reconstruction cannot re-open the permission sheet.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(MaterialApp(theme: AppTheme.light(), home: HomeShell(store: store)));
    await tester.pumpAndSettle();
    expect(find.text('Vadelerini birlikte hatırlayalım'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = null;
    store.dispose();
  });

  testWidgets('Calendar permits month navigation and returns to today', (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = AppStore()..loading = false;
    await tester.pumpWidget(MaterialApp(theme: AppTheme.light(), home: CalendarPage(store: store)));
    await tester.pumpAndSettle();
    final today = DateTime.now();
    expect(find.text('${today.month} / ${today.year}'), findsOneWidget);
    expect(find.text('Aylık borç'), findsOneWidget);
    await tester.tap(find.byTooltip('Sonraki ay').first);
    await tester.pumpAndSettle();
    final next = DateTime(today.year, today.month + 1);
    expect(find.text('${next.month} / ${next.year}'), findsOneWidget);
    await tester.tap(find.text('Bugün'));
    await tester.pumpAndSettle();
    expect(find.text('${today.month} / ${today.year}'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    store.dispose();
  });
}
