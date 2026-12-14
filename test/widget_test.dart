import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:naptime/app.dart';
import 'package:naptime/data/local_store.dart';
import 'package:naptime/data/models.dart';
import 'package:naptime/data/router_client.dart';
import 'package:naptime/state/providers.dart';

import 'fake_router.dart';

const _phone = 'aa:bb:cc:dd:ee:01';

void main() {
  late InMemoryLocalStore store;
  late InMemoryCredentialStore credentials;
  late Map<String, FakeRouter> routers;

  setUp(() {
    store = InMemoryLocalStore();
    credentials = InMemoryCredentialStore();
    routers = {};
  });

  Future<ProviderContainer> pumpApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localStoreProvider.overrideWithValue(store),
          credentialStoreProvider.overrideWithValue(credentials),
          timersEnabledProvider.overrideWithValue(false),
          localAddressesProvider.overrideWithValue(() async => {}),
          tickerProvider.overrideWith((ref) => const Stream.empty()),
          routerClientFactoryProvider.overrideWithValue(
            (profile) => routers[profile.id] =
                FakeRouter(routerExpires: profile.type == RouterType.aircube)
                  ..leases = const [
                    DhcpLease(
                      mac: _phone,
                      hostname: 'test-phone',
                      ip: '192.0.2.50',
                    ),
                  ]
                  ..online = {_phone},
          ),
        ],
        child: const NaptimeApp(),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(tester.element(find.byType(NaptimeApp)));
  }

  Future<void> signIn(WidgetTester tester, ProviderContainer container) async {
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Username'),
      'test-user',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Password'),
      'test-pass',
    );
    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();
    await container.read(devicesProvider.notifier).refresh();
    await tester.pumpAndSettle();
  }

  String hostField(WidgetTester tester) => tester
      .widget<TextFormField>(find.widgetWithText(TextFormField, 'Router IP'))
      .controller!
      .text;

  testWidgets('login form: router type picker sets the default host', (
    tester,
  ) async {
    await pumpApp(tester);

    expect(find.text('Sign in to your router'), findsOneWidget);
    expect(find.text('Saved router'), findsNothing);
    expect(hostField(tester), '192.168.2.1');

    await tester.tap(find.text('ZTE F1611A'));
    await tester.pumpAndSettle();
    expect(hostField(tester), '192.168.1.1');
    expect(find.textContaining('one admin session'), findsOneWidget);

    await tester.tap(find.text('airCube'));
    await tester.pumpAndSettle();
    expect(hostField(tester), '192.168.2.1');
    expect(find.textContaining('one admin session'), findsNothing);
  });

  testWidgets('ZTE: nap sheet warns that the app has to stay open', (
    tester,
  ) async {
    final container = await pumpApp(tester);
    await tester.tap(find.text('ZTE F1611A'));
    await tester.pumpAndSettle();
    await signIn(tester, container);

    final profile = container.read(authProvider).active!;
    expect(profile.type, RouterType.zteF1611a);
    expect(profile.host, '192.168.1.1');
    expect(find.text('ZTE F1611A · 192.168.1.1'), findsOneWidget);

    await tester.tap(find.text('test-phone'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        'Block stays until Naptime removes it. Keep the app open',
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('60s'));
    await tester.pumpAndSettle();
    expect(routers[profile.id]!.banned, {_phone});
    expect(find.textContaining('1 block stays until'), findsOneWidget);
    expect(find.textContaining('BANNED · '), findsOneWidget);
  });

  testWidgets('airCube: no keep-open warning on the nap sheet', (tester) async {
    final container = await pumpApp(tester);
    await signIn(tester, container);

    await tester.tap(find.text('test-phone'));
    await tester.pumpAndSettle();

    expect(find.text('Nap mode'), findsOneWidget);
    expect(find.textContaining('Block stays until'), findsNothing);
  });

  testWidgets('profile switcher lists saved routers and adds a new one', (
    tester,
  ) async {
    final container = await pumpApp(tester);
    await signIn(tester, container);
    final first = container.read(authProvider).active!;

    await tester.tap(find.byTooltip('Switch router'));
    await tester.pumpAndSettle();
    expect(find.text('Add router…'), findsOneWidget);

    await tester.tap(find.text('Add router…'));
    await tester.pumpAndSettle();

    // Back on the login form, empty and ready for a new router.
    expect(find.text('Sign in to your router'), findsOneWidget);
    expect(find.text('Saved router'), findsOneWidget);
    expect(find.text('New router…'), findsOneWidget);

    await tester.tap(find.text('ZTE F1611A'));
    await tester.pumpAndSettle();
    await signIn(tester, container);

    final auth = container.read(authProvider);
    expect(auth.profiles, hasLength(2));
    expect(auth.active!.id, isNot(first.id));
    expect(auth.active!.type, RouterType.zteF1611a);

    // Switch back: logs in with the saved credentials of the first router.
    await tester.tap(find.byTooltip('Switch router'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('airCube · 192.168.2.1').last);
    await tester.pumpAndSettle();

    expect(container.read(authProvider).activeId, first.id);
    expect(container.read(authProvider).loggedIn, isTrue);
  });

  testWidgets('leaving a router with held blocks asks first', (tester) async {
    final container = await pumpApp(tester);
    await tester.tap(find.text('ZTE F1611A'));
    await tester.pumpAndSettle();
    await signIn(tester, container);
    final devices = container.read(devicesProvider.notifier);
    await devices.nap(
      container.read(devicesProvider).devices.single,
      const Duration(hours: 1),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Switch router'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add router…'));
    await tester.pumpAndSettle();

    expect(find.text('Blocks still active'), findsOneWidget);
    await tester.tap(find.text('Stay'));
    await tester.pumpAndSettle();
    expect(container.read(authProvider).loggedIn, isTrue);
  });
}
