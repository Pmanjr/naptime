import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:naptime/data/aircube_client.dart';
import 'package:naptime/data/local_store.dart';
import 'package:naptime/data/models.dart';
import 'package:naptime/state/providers.dart';

const _phone = 'aa:bb:cc:dd:ee:01';
const _phoneRandom = 'aa:bb:cc:dd:ee:91';
const _laptop = 'aa:bb:cc:dd:ee:02';

/// In-memory router: bans kick the client and block it until lifted.
class FakeRouter implements RouterClient {
  List<DhcpLease> leases = [];
  Set<String> online = {};
  Set<String> banned = {};
  final banCalls = <(String, Duration)>[];
  final unbanCalls = <String>[];
  Exception? failWith;

  void _check() {
    final error = failWith;
    if (error != null) throw error;
  }

  @override
  Future<void> login(String username, String password) async => _check();

  @override
  Future<List<DhcpLease>> fetchLeases() async {
    _check();
    return List.of(leases);
  }

  @override
  Future<Set<String>> fetchOnlineMacs() async {
    _check();
    return Set.of(online);
  }

  @override
  Future<Set<String>> fetchBannedMacs() async {
    _check();
    return Set.of(banned);
  }

  @override
  Future<void> banClient(String mac, Duration duration) async {
    _check();
    banCalls.add((mac, duration));
    banned.add(mac);
    online.remove(mac);
  }

  @override
  Future<void> unbanClient(String mac) async {
    _check();
    unbanCalls.add(mac);
    banned.remove(mac);
  }

  @override
  void close() {}
}

void main() {
  late FakeRouter router;
  late InMemoryLocalStore store;
  late ProviderContainer container;
  late DateTime now;
  late List<NapEvent> events;

  DevicesController controller() => container.read(devicesProvider.notifier);
  DevicesState state() => container.read(devicesProvider);
  Device device(String mac) => state().devices.firstWhere((d) => d.mac == mac);

  setUp(() {
    now = DateTime(2030, 1, 1, 14);
    router = FakeRouter()
      ..leases = const [
        DhcpLease(mac: _phone, hostname: 'test-phone', ip: '192.0.2.50'),
        DhcpLease(mac: _laptop, hostname: 'test-laptop', ip: '192.0.2.51'),
      ]
      ..online = {_phone, _laptop};
    store = InMemoryLocalStore();
    container = ProviderContainer(
      overrides: [
        localStoreProvider.overrideWithValue(store),
        credentialStoreProvider.overrideWithValue(InMemoryCredentialStore()),
        routerClientProvider.overrideWithValue(router),
        clockProvider.overrideWithValue(() => now),
        timersEnabledProvider.overrideWithValue(false),
      ],
    );
    events = [];
    container.read(napEventsProvider).stream.listen(events.add);
    // Keep the provider alive for the whole test.
    container.listen(devicesProvider, (_, _) {});
  });

  tearDown(() => container.dispose());

  test('refresh merges router data into the device list', () async {
    await controller().refresh();

    expect(state().devices, hasLength(2));
    expect(device(_phone).online, isTrue);
    expect(device(_phone).hostname, 'test-phone');
    expect(state().error, isNull);
    expect(state().lastRefresh, now);
  });

  test('nap bans the device and remembers the end time', () async {
    await controller().refresh();

    final ok = await controller().nap(
      device(_phone),
      const Duration(minutes: 72),
    );

    expect(ok, isTrue);
    expect(router.banCalls, [(_phone, const Duration(minutes: 72))]);
    expect(device(_phone).banned, isTrue);
    expect(device(_phone).online, isFalse);
    expect(device(_phone).bannedUntil, now.add(const Duration(minutes: 72)));
    expect(store.bans.keys, [_phone]);
  });

  test('unban lifts the ban and forgets the record', () async {
    await controller().refresh();
    await controller().nap(device(_phone), const Duration(hours: 1));

    final ok = await controller().unban(device(_phone));

    expect(ok, isTrue);
    expect(router.unbanCalls, [_phone]);
    expect(device(_phone).banned, isFalse);
    expect(store.bans, isEmpty);
  });

  test('nicknames are stored locally and shown', () async {
    await controller().refresh();

    controller().setNickname(_phone, '  Noisy phone ');
    expect(device(_phone).displayName, 'Noisy phone');
    expect(store.nicknames, {_phone: 'Noisy phone'});

    controller().setNickname(_phone, '');
    expect(device(_phone).displayName, 'test-phone');
    expect(store.nicknames, isEmpty);
  });

  group('watch mode', () {
    setUp(() async {
      await controller().refresh();
      controller().toggleTarget(device(_phone));
    });

    test('toggleTarget stores hostname and MAC', () {
      expect(device(_phone).isTarget, isTrue);
      expect(store.targets.single.mac, _phone);
      expect(store.targets.single.hostname, 'test-phone');

      controller().toggleTarget(device(_phone));
      expect(device(_phone).isTarget, isFalse);
      expect(store.targets, isEmpty);
    });

    test('is idle until a target is napped', () async {
      expect(state().activeTargets(now), isEmpty);
      expect(await controller().watchTick(), isEmpty);
      expect(router.banCalls, isEmpty);
    });

    test('napping a target activates watch mode', () async {
      await controller().nap(device(_phone), const Duration(hours: 2));

      expect(state().activeTargets(now), hasLength(1));
      expect(store.targets.single.napUntil, now.add(const Duration(hours: 2)));
    });

    test('re-bans a random-MAC reconnect for the remaining nap time', () async {
      await controller().nap(device(_phone), const Duration(hours: 2));
      router.banCalls.clear();

      // 48 minutes later the phone rejoins with a new MAC, same hostname.
      now = now.add(const Duration(minutes: 48));
      router.leases = [
        ...router.leases,
        const DhcpLease(mac: _phoneRandom, hostname: 'Test-Phone'),
      ];
      router.online = {_laptop, _phoneRandom};

      final rebanned = await controller().watchTick();

      expect(rebanned, [_phoneRandom]);
      expect(router.banCalls, [(_phoneRandom, const Duration(minutes: 72))]);
      expect(device(_phoneRandom).banned, isTrue);
      expect(
        device(_phoneRandom).bannedUntil,
        now.add(const Duration(minutes: 72)),
      );
      expect(device(_laptop).banned, isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(
        events.where((e) => e.kind == NapEventKind.reban).single.message,
        contains('1h12m'),
      );

      // Next tick: everything is banned, nothing more to do.
      router.banCalls.clear();
      expect(await controller().watchTick(), isEmpty);
      expect(router.banCalls, isEmpty);
    });

    test('re-bans the same MAC after a router reboot cleared bans', () async {
      await controller().nap(device(_phone), const Duration(hours: 1));
      router.banCalls.clear();

      now = now.add(const Duration(minutes: 10));
      router.banned = {};
      router.online = {_phone, _laptop};

      expect(await controller().watchTick(), [_phone]);
      expect(router.banCalls, [(_phone, const Duration(minutes: 50))]);
    });

    test('stops re-banning once the nap is over', () async {
      await controller().nap(device(_phone), const Duration(hours: 1));
      router.banCalls.clear();

      now = now.add(const Duration(hours: 1, seconds: 1));
      router.banned = {};
      router.online = {_phone, _laptop};

      expect(await controller().watchTick(), isEmpty);
      expect(router.banCalls, isEmpty);
    });

    test(
      'unban on a target ends the nap and lifts every related ban',
      () async {
        await controller().nap(device(_phone), const Duration(hours: 2));
        router.leases = [
          ...router.leases,
          const DhcpLease(mac: _phoneRandom, hostname: 'test-phone'),
        ];
        router.online = {_laptop, _phoneRandom};
        await controller().watchTick();

        await controller().unban(device(_phone));

        expect(router.unbanCalls.toSet(), {_phone, _phoneRandom});
        expect(state().activeTargets(now), isEmpty);
        expect(store.bans, isEmpty);

        // The device may reconnect now without being kicked again.
        router.banCalls.clear();
        router.online = {_phone, _laptop};
        expect(await controller().watchTick(), isEmpty);
        expect(router.banCalls, isEmpty);
      },
    );

    test('a non-target device is never re-banned', () async {
      await controller().nap(device(_laptop), const Duration(hours: 1));
      router.banCalls.clear();
      router.banned = {};
      router.online = {_phone, _laptop};

      expect(await controller().watchTick(), isEmpty);
      expect(router.banCalls, isEmpty);
    });
  });

  group('expiry', () {
    test('expireTick announces the end of a ban once', () async {
      await controller().refresh();
      await controller().nap(device(_phone), const Duration(minutes: 30));

      now = now.add(const Duration(minutes: 29));
      controller().expireTick();
      expect(events.where((e) => e.kind == NapEventKind.banExpired), isEmpty);
      expect(device(_phone).banned, isTrue);

      now = now.add(const Duration(minutes: 1));
      controller().expireTick();
      controller().expireTick();
      await Future<void>.delayed(Duration.zero);

      final expired = events.where((e) => e.kind == NapEventKind.banExpired);
      expect(expired, hasLength(1));
      expect(expired.single.message, contains('test-phone'));
      expect(device(_phone).banned, isFalse);
      expect(store.bans, isEmpty);
    });

    test('expireTick clears a finished nap on the target', () async {
      await controller().refresh();
      controller().toggleTarget(device(_phone));
      await controller().nap(device(_phone), const Duration(minutes: 30));

      now = now.add(const Duration(minutes: 31));
      controller().expireTick();

      expect(store.targets.single.napUntil, isNull);
      expect(state().activeTargets(now), isEmpty);
    });

    test('refresh drops records for bans the router no longer lists', () async {
      await controller().refresh();
      await controller().nap(device(_phone), const Duration(hours: 1));

      router.banned = {}; // e.g. router rebooted
      await controller().refresh();

      expect(device(_phone).banned, isFalse);
      expect(store.bans, isEmpty);
    });
  });

  group('failures', () {
    test('a router error is surfaced and leaves state untouched', () async {
      await controller().refresh();
      router.failWith = const RouterException('Cannot reach the router.');

      final ok = await controller().nap(
        device(_phone),
        const Duration(hours: 1),
      );
      await Future<void>.delayed(Duration.zero);

      expect(ok, isFalse);
      expect(device(_phone).banned, isFalse);
      expect(store.bans, isEmpty);
      expect(events.single.kind, NapEventKind.error);

      await controller().refresh();
      expect(state().error, 'Cannot reach the router.');
    });
  });
}
