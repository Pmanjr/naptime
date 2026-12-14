import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:naptime/data/local_store.dart';
import 'package:naptime/data/models.dart';
import 'package:naptime/data/router_client.dart';
import 'package:naptime/state/providers.dart';

import 'fake_router.dart';

const _profile = 'zte-profile';
const _phone = 'aa:bb:cc:dd:ee:01';
const _phoneRandom = 'aa:bb:cc:dd:ee:91';
const _laptop = 'aa:bb:cc:dd:ee:02';

/// Behaviour on routers without a ban timer (ZTE): the block is a rule that
/// stays until the app deletes it.
void main() {
  late FakeRouter router;
  late InMemoryLocalStore store;
  late ProviderContainer container;
  late DateTime now;
  late List<NapEvent> events;
  var localIps = <String>{};

  DevicesController controller() => container.read(devicesProvider.notifier);
  DevicesState state() => container.read(devicesProvider);
  Device device(String mac) => state().devices.firstWhere((d) => d.mac == mac);
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  ProviderContainer open() {
    final c = ProviderContainer(
      overrides: [
        localStoreProvider.overrideWithValue(store),
        credentialStoreProvider.overrideWithValue(InMemoryCredentialStore()),
        routerClientProvider.overrideWithValue(router),
        activeProfileIdProvider.overrideWithValue(_profile),
        localAddressesProvider.overrideWithValue(() async => localIps),
        clockProvider.overrideWithValue(() => now),
        timersEnabledProvider.overrideWithValue(false),
      ],
    );
    c.read(napEventsProvider).stream.listen(events.add);
    c.listen(devicesProvider, (_, _) {});
    return c;
  }

  setUp(() {
    now = DateTime(2030, 1, 1, 14);
    localIps = {};
    events = [];
    router = FakeRouter(routerExpires: false)
      ..leases = const [
        DhcpLease(mac: _phone, hostname: 'test-phone', ip: '192.0.2.50'),
        DhcpLease(mac: _laptop, hostname: 'test-laptop', ip: '192.0.2.51'),
      ]
      ..online = {_phone, _laptop};
    store = InMemoryLocalStore();
    container = open();
  });

  tearDown(() => container.dispose());

  test('nap stores mac, rule id and expiry under the profile', () async {
    await controller().refresh();
    controller().setNickname(_phone, 'Noisy phone');

    await controller().nap(device(_phone), const Duration(minutes: 30));

    final record = store.bans(_profile)[_phone]!;
    expect(record.until, now.add(const Duration(minutes: 30)));
    expect(record.instId, 'RULE.1');
    expect(store.bans('another-profile'), isEmpty);
    expect(router.labels, ['Noisy phone']);
    expect(state().heldBlocks, 1);
    expect(device(_phone).banned, isTrue);
    expect(device(_phone).bannedUntil, record.until);
  });

  test('the rule is removed from the router when the nap is over', () async {
    await controller().refresh();
    await controller().nap(device(_phone), const Duration(minutes: 30));

    now = now.add(const Duration(minutes: 29));
    await controller().expireTick();
    expect(router.unbanCalls, isEmpty);
    expect(router.banned, {_phone});

    now = now.add(const Duration(minutes: 1));
    await controller().expireTick();
    await settle();

    expect(router.unbanCalls, [_phone]);
    expect(router.banned, isEmpty);
    expect(store.bans(_profile), isEmpty);
    expect(device(_phone).banned, isFalse);
    expect(state().heldBlocks, 0);
    expect(
      events.where((e) => e.kind == NapEventKind.banExpired),
      hasLength(1),
    );
  });

  test('a failed removal keeps the record and is retried later', () async {
    await controller().refresh();
    await controller().nap(device(_phone), const Duration(minutes: 30));
    now = now.add(const Duration(minutes: 31));
    router.failUnblockWith = const RouterException('Cannot reach the router.');

    await controller().expireTick();
    await settle();

    expect(router.banned, {_phone});
    expect(store.bans(_profile).keys, [_phone], reason: 'not forgotten');
    expect(device(_phone).banned, isTrue);
    expect(events.where((e) => e.kind == NapEventKind.banExpired), isEmpty);
    expect(events.where((e) => e.kind == NapEventKind.error), hasLength(1));

    // Ticks inside the back-off window do not hammer the router.
    router.failUnblockWith = null;
    now = now.add(const Duration(seconds: 5));
    await controller().expireTick();
    expect(router.unbanCalls, isEmpty);

    now = now.add(DevicesController.removalRetryDelay);
    await controller().expireTick();
    await settle();

    expect(router.unbanCalls, [_phone]);
    expect(store.bans(_profile), isEmpty);
    expect(
      events.where((e) => e.kind == NapEventKind.banExpired),
      hasLength(1),
    );
  });

  test('overlapping ticks remove a rule only once', () async {
    await controller().refresh();
    await controller().nap(device(_phone), const Duration(minutes: 30));
    now = now.add(const Duration(minutes: 31));

    final first = controller().expireTick();
    final second = controller().expireTick();
    await Future.wait([first, second]);

    expect(router.unbanCalls, [_phone]);
  });

  test('app start removes rules that expired while it was closed', () async {
    await controller().refresh();
    await controller().nap(device(_phone), const Duration(minutes: 30));
    await controller().nap(device(_laptop), const Duration(hours: 3));
    container.dispose();

    // The app was closed for an hour; the router still holds both rules.
    now = now.add(const Duration(hours: 1));
    expect(router.banned, {_phone, _laptop});
    container = open();

    await controller().resume();
    await settle();

    expect(router.unbanCalls, [_phone]);
    expect(router.banned, {_laptop});
    expect(store.bans(_profile).keys, [_laptop]);
    expect(device(_laptop).bannedUntil, isNotNull);
    expect(state().heldBlocks, 1);
  });

  test('resume retries at once, even inside the back-off window', () async {
    await controller().refresh();
    await controller().nap(device(_phone), const Duration(minutes: 30));
    now = now.add(const Duration(minutes: 31));
    router.failUnblockWith = const RouterException('Cannot reach the router.');
    await controller().expireTick();
    router.failUnblockWith = null;

    await controller().resume();

    expect(router.unbanCalls, [_phone]);
    expect(router.banned, isEmpty);
  });

  test('rules of unknown age are shown but never removed on a timer', () async {
    // A naptime rule exists on the router without a local record, for
    // example one created by Naptime on another device.
    router.banned = {_laptop};

    await controller().resume();
    now = now.add(const Duration(days: 2));
    await controller().expireTick();

    expect(router.unbanCalls, isEmpty);
    expect(device(_laptop).banned, isTrue);
    expect(device(_laptop).bannedUntil, isNull);

    // It can still be lifted by hand.
    await controller().unban(device(_laptop));
    expect(router.unbanCalls, [_laptop]);
  });

  test('unban removes the rule and the timer', () async {
    await controller().refresh();
    await controller().nap(device(_phone), const Duration(hours: 1));

    await controller().unban(device(_phone));

    expect(router.banned, isEmpty);
    expect(store.bans(_profile), isEmpty);
    now = now.add(const Duration(hours: 2));
    await controller().expireTick();
    expect(router.unbanCalls, [_phone], reason: 'nothing left to remove');
  });

  group('own device', () {
    test('is flagged by IP and cannot be napped', () async {
      localIps = {'192.0.2.51'};
      await controller().refresh();
      expect(device(_laptop).isThisDevice, isTrue);
      expect(device(_phone).isThisDevice, isFalse);

      final ok = await controller().nap(
        device(_laptop),
        const Duration(hours: 1),
      );
      await settle();

      expect(ok, isFalse);
      expect(router.banCalls, isEmpty);
      expect(events.single.kind, NapEventKind.error);
    });

    test('is flagged when the router marks the current client', () async {
      router.currentClients = {_laptop};
      await controller().refresh();

      expect(device(_laptop).isThisDevice, isTrue);
      expect(
        await controller().nap(device(_laptop), const Duration(hours: 1)),
        isFalse,
      );
      expect(router.banCalls, isEmpty);
    });

    test('is skipped by watch mode too', () async {
      await controller().refresh();
      controller().toggleTarget(device(_phone));
      await controller().nap(device(_phone), const Duration(hours: 1));
      router.banCalls.clear();

      // This machine shows up with the target's hostname.
      router.leases = [
        ...router.leases,
        const DhcpLease(
          mac: _phoneRandom,
          hostname: 'test-phone',
          ip: '192.0.2.60',
        ),
      ];
      router.online = {_phone, _laptop, _phoneRandom};
      localIps = {'192.0.2.60'};

      expect(await controller().watchTick(), isEmpty);
      expect(router.banCalls, isEmpty);
    });
  });

  group('watch mode', () {
    setUp(() async {
      await controller().refresh();
      controller().toggleTarget(device(_phone));
      await controller().nap(device(_phone), const Duration(hours: 2));
      router.banCalls.clear();
      router.labels.clear();
    });

    test(
      'a blocked device that stays on the WiFi is not blocked again',
      () async {
        // On this router the blocked phone is still associated.
        expect(router.online, contains(_phone));

        expect(await controller().watchTick(), isEmpty);
        expect(router.banCalls, isEmpty);
      },
    );

    test('adds a rule for a new MAC with the target hostname', () async {
      now = now.add(const Duration(minutes: 48));
      router.leases = [
        ...router.leases,
        const DhcpLease(mac: _phoneRandom, hostname: 'Test-Phone'),
      ];
      router.online = {_phone, _laptop, _phoneRandom};

      expect(await controller().watchTick(), [_phoneRandom]);

      expect(router.banned, {_phone, _phoneRandom});
      expect(router.labels, ['Test-Phone']);
      final record = store.bans(_profile)[_phoneRandom]!;
      expect(record.until, now.add(const Duration(minutes: 72)));
      expect(record.targetMac, _phone);
      expect(record.instId, isNotNull);
      expect(state().heldBlocks, 2);
    });

    test('both rules are removed when the nap ends', () async {
      router.leases = [
        ...router.leases,
        const DhcpLease(mac: _phoneRandom, hostname: 'test-phone'),
      ];
      router.online = {_phone, _laptop, _phoneRandom};
      await controller().watchTick();

      now = now.add(const Duration(hours: 2, seconds: 1));
      await controller().expireTick();
      await settle();

      expect(router.unbanCalls.toSet(), {_phone, _phoneRandom});
      expect(router.banned, isEmpty);
      expect(store.bans(_profile), isEmpty);
      expect(state().activeTargets(now), isEmpty);

      // Watch mode is over: the phone is left alone from now on.
      router.banCalls.clear();
      expect(await controller().watchTick(), isEmpty);
      expect(router.banCalls, isEmpty);
    });
  });
}
