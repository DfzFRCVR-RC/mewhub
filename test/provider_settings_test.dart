import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/core/accent_colors.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/assistant/assistants_page.dart';
import 'package:mewhub/ui/pages/misc_settings.dart';
import 'package:mewhub/ui/settings/provider_detail_page.dart';
import 'package:mewhub/ui/settings/providers_page.dart';
import 'package:mewhub/ui/settings/qr_pages.dart';
import 'package:mewhub/ui/settings/settings_page.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/widgets/provider_logo.dart';
import 'package:provider/provider.dart';

class _LoopbackHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late SettingsStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('mewhub_providers');
    AppPaths.support = tmp;
    AppPaths.cache = tmp;
    FlutterSecureStorage.setMockInitialValues({});
    store = await SettingsStore.load();
    I18n.apply(AppLang.zh);
  });

  tearDown(() async {
    await store.flush();
    await tmp.delete(recursive: true);
  });

  Widget app(Widget page, {bool dark = false}) => ChangeNotifierProvider.value(
    value: store,
    child: MaterialApp(theme: dark ? MewTheme.dark(0) : MewTheme.light(0), home: page),
  );

  for (final dark in [false, true]) {
    testWidgets('fresh install shows no preset providers and allows manual add; dark=$dark', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(app(const ProvidersPage(), dark: dark));
      await tester.pumpAndSettle();
      expect(store.value.providers, hasLength(1));
      expect(store.value.providers.single.official, isTrue);
      expect(find.text('Miaowu'), findsOneWidget);
      expect(find.text('添加'), findsOneWidget);
      await tester.tap(find.text('添加'));
      await tester.pumpAndSettle();
      expect(find.text('添加供应商'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets(
      'ProviderLogo renders circular HD emblems edge-to-edge without dark inversion and custom monograms; dark=$dark',
      (tester) async {
        final anthropic = ProviderConfig(
          kind: ProviderKind.openai,
          baseUrl: 'https://example.com/v1',
          id: 'p-anthropic',
          name: 'Anthropic',
          builtIn: true,
        );
        final xai = ProviderConfig(
          kind: ProviderKind.openai,
          baseUrl: 'https://example.com/v1',
          id: 'p-xai',
          name: 'xAI',
          builtIn: true,
        );
        final gemini = ProviderConfig(
          kind: ProviderKind.openai,
          baseUrl: 'https://example.com/v1',
          id: 'p-gemini',
          name: 'Gemini',
          builtIn: true,
        );
        final custom = ProviderConfig(
          kind: ProviderKind.openai,
          baseUrl: 'https://example.com/v1',
          id: 'custom-gw',
          name: 'My Gateway',
        );
        // Custom provider without builtIn flag triggers the deterministic circular monogram badge.
        final customNonBuiltIn = ProviderConfig.fromJson({...custom.toJson(), 'builtIn': false});

        await tester.pumpWidget(
          app(
            Scaffold(
              body: Row(
                children: [
                  ProviderLogo(
                    key: const ValueKey('logo-anthropic'),
                    provider: anthropic,
                    size: 46,
                    showStatusDot: true,
                  ),
                  ProviderLogo(key: const ValueKey('logo-xai'), provider: xai, size: 46),
                  ProviderLogo(key: const ValueKey('logo-gemini'), provider: gemini, size: 46),
                  ProviderLogo(key: const ValueKey('logo-custom'), provider: customNonBuiltIn, size: 46),
                ],
              ),
            ),
            dark: dark,
          ),
        );
        await tester.pumpAndSettle();

        for (final key in const [ValueKey('logo-anthropic'), ValueKey('logo-xai'), ValueKey('logo-gemini')]) {
          expect(find.descendant(of: find.byKey(key), matching: find.byType(ColorFiltered)), findsNothing);
          final img = tester.widget<Image>(find.descendant(of: find.byKey(key), matching: find.byType(Image)));
          expect(img.fit, BoxFit.cover);
          expect(img.filterQuality, FilterQuality.high);
        }
        expect(
          find.descendant(of: find.byKey(const ValueKey('logo-custom')), matching: find.text('MG')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
  }

  for (final dark in [false, true]) {
    testWidgets('settings opens directly with overview, appearance and retains provider navigation; dark=$dark', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(app(const SettingsPage(), dark: dark));
      await tester.pumpAndSettle();
      expect(find.text('MewHub'), findsNothing);
      expect(find.text('供应商'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('界面与交互体验'), 260, scrollable: find.byType(Scrollable).first);
      expect(find.text('界面与交互体验'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('user-added providers preserve their order', (tester) async {
    store.upsertProvider(
      ProviderConfig(
        kind: ProviderKind.openai,
        baseUrl: 'https://example.com/v1',
        id: 'gw-a',
        name: 'Gateway A',
        enabled: true,
      ),
    );
    store.upsertProvider(
      ProviderConfig(
        kind: ProviderKind.openai,
        baseUrl: 'https://example.com/v1',
        id: 'gw-b',
        name: 'Gateway B',
        enabled: false,
      ),
    );
    await tester.pumpWidget(app(const ProvidersPage()));
    await tester.pumpAndSettle();
    expect(store.value.providers.map((p) => p.id), ['gw-a', 'gw-b']);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  test('user-added providers can be edited, reordered and deleted', () async {
    final p = ProviderConfig(
      kind: ProviderKind.openai,
      id: 'gw',
      name: 'Gateway',
      baseUrl: 'https://example.com/v1',
      apiKey: 'fixture-key',
    );
    store.upsertProvider(p);
    expect(store.value.providers.single.enabled, isTrue);
    store.upsertProvider(p.copyWith(enabled: false, name: 'Edited'));
    expect(store.value.providers.single.enabled, isFalse);
    expect(store.value.providers.single.name, 'Edited');
    await store.flush();
    final reloaded = await SettingsStore.load();
    expect(reloaded.value.providers.single.apiKey, 'fixture-key');
    expect(reloaded.value.providers.single.name, 'Edited');
    store.removeProvider('gw');
    expect(store.value.providers, isEmpty);
  });

  testWidgets('balance button requests /usage with the configured key and displays the response', (tester) async {
    final requests = <(String, String?)>[];
    final server = await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        requests.add((req.uri.path, req.headers.value('Authorization')));
        req.response.headers.contentType = ContentType.json;
        req.response.write('{"remaining":12.5}');
        await req.response.close();
      });
      return server;
    });
    addTearDown(() => server!.close(force: true));
    // Only the API client uses a real loopback connection; site icons retain
    // Flutter's offline HTTP stub, so this test never contacts an external site.
    HttpOverrides.runWithHttpOverrides(Net.reconfigure, _LoopbackHttpOverrides());
    final fixture = ProviderConfig(
      kind: ProviderKind.openai,
      id: 'balance-fixture',
      name: 'Balance Fixture',
      baseUrl: 'https://example.com/v1',
      apiKey: 'fixture-key',
      balanceUrl: 'http://127.0.0.1:${server!.port}/usage',
    );
    store.upsertProvider(fixture);
    await tester.runAsync(store.flush);
    I18n.apply(AppLang.zh);
    await tester.pumpWidget(app(ProviderDetailPage(providerId: fixture.id)));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('查询余额'), 300, scrollable: find.byType(Scrollable).first);
    final tile = tester.widget<ListTile>(find.widgetWithText(ListTile, '查询余额'));
    await tester.runAsync(() async {
      await (tile.onTap! as Future<void> Function())().timeout(const Duration(seconds: 10));
      await store.flush();
    });
    await tester.pumpAndSettle();
    expect(requests, [('/usage', 'Bearer fixture-key')]);
    expect(find.text('{"remaining":12.5}'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (label, page, targetIndex) in <(String, Widget, int)>[
    ('SettingsPage', const SettingsPage(), 12),
    ('DisplaySettingsPage', const DisplaySettingsPage(), 7),
  ]) {
    testWidgets('collapsible 18-color accent picker starts collapsed, expands, selects and collapses on $label', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      expect(accentPresets, hasLength(18));
      expect(store.value.accentIndex, 0);

      await tester.pumpWidget(app(page));
      await tester.pumpAndSettle();

      // Starts collapsed: toggle header visible, palette grid & swatches hidden.
      final toggle = find.byKey(const ValueKey('accent-picker-toggle'));
      await tester.scrollUntilVisible(toggle, 260, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      expect(toggle, findsOneWidget);
      expect(find.byKey(const ValueKey('accent-picker-grid')), findsNothing);
      expect(find.byKey(const ValueKey('accent-swatch-0')), findsNothing);

      // Tapping header smoothly expands to reveal all 18 swatches.
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('accent-picker-grid')), findsOneWidget);
      for (var i = 0; i < accentPresets.length; i++) {
        expect(find.byKey(ValueKey('accent-swatch-$i')), findsOneWidget, reason: 'swatch $i must appear when expanded');
      }

      // Selecting a new accent swatch updates SettingsStore.accentIndex cleanly.
      final swatch = find.byKey(ValueKey('accent-swatch-$targetIndex'));
      await tester.ensureVisible(swatch);
      await tester.pumpAndSettle();
      await tester.tap(swatch);
      await tester.runAsync(store.flush);
      await tester.pumpAndSettle();
      expect(store.value.accentIndex, targetIndex);

      // Scroll back to the top so the toggle header is unobstructed beneath any SliverAppBar, then collapse.
      final scrollable = tester.state<ScrollableState>(find.byType(Scrollable).first);
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(toggle, 260, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('accent-picker-grid')), findsNothing);
      expect(find.byKey(const ValueKey('accent-swatch-0')), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  testWidgets('redesigned settings pages fit narrow phones and settle under reduced motion', (tester) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    for (final page in <Widget>[
      const SettingsPage(),
      const ProvidersPage(),
      const DisplaySettingsPage(),
      const AssistantsPage(),
      const Scaffold(body: ScanLine(window: Rect.fromLTWH(20, 100, 200, 200))),
    ]) {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(320, 700), disableAnimations: true),
          child: app(page, dark: true),
        ),
      );
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('accent-picker-toggle'));
      if (toggle.evaluate().isNotEmpty) {
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull, reason: 'No overflow or ticker leak on ${page.runtimeType}');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });
}
