import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:naptime/data/aircube_client.dart';
import 'package:naptime/data/local_store.dart';
import 'package:naptime/data/models.dart';
import 'package:naptime/data/zte_f1611a_client.dart';
import 'package:naptime/state/providers.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_router.dart';

const _user = 'test-user';
const _pass = 'test-pass';

void main() {
  group('router types', () {
    test('defaults', () {
      expect(RouterType.aircube.defaultHost, '192.168.2.1');
      expect(RouterType.zteF1611a.defaultHost, '192.168.1.1');
      expect(RouterType.zteF1611a.label, 'ZTE F1611A');
      expect(RouterType.fromId('zte_f1611a'), RouterType.zteF1611a);
      expect(RouterType.fromId('unknown'), RouterType.aircube);
    });

    test('the default factory builds the client for the profile type', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final factory = container.read(routerClientFactoryProvider);

      final aircube = factory(
        const RouterProfile(
          id: 'a',
          type: RouterType.aircube,
          name: 'Home',
          host: '192.168.2.1',
        ),
      );
      final zte = factory(
        const RouterProfile(
          id: 'b',
          type: RouterType.zteF1611a,
          name: 'Fibre',
          host: '192.168.1.1',
        ),
      );
      addTearDown(aircube.close);
      addTearDown(zte.close);

      expect(aircube, isA<AircubeClient>());
      expect(aircube.capabilities.routerExpiresBlocks, isTrue);
      expect(zte, isA<ZteF1611aClient>());
      expect((zte as ZteF1611aClient).host, '192.168.1.1');
    });

    test('profiles survive a JSON round trip', () {
      const profile = RouterProfile(
        id: 'p1',
        type: RouterType.zteF1611a,
        name: 'Fibre',
        host: '192.168.1.1',
      );
      final copy = RouterProfile.fromJson(
        jsonDecode(jsonEncode(profile.toJson())),
      )!;
      expect(copy.id, 'p1');
      expect(copy.type, RouterType.zteF1611a);
      expect(copy.name, 'Fibre');
      expect(copy.host, '192.168.1.1');
      expect(RouterProfile.fromJson({'id': 'x'}), isNull);
    });
  });

  group('AuthController', () {
    late InMemoryLocalStore store;
    late InMemoryCredentialStore credentials;
    late ProviderContainer container;
    late List<RouterProfile> built;
    Exception? loginError;

    AuthController auth() => container.read(authProvider.notifier);
    AuthState state() => container.read(authProvider);

    setUp(() {
      store = InMemoryLocalStore();
      credentials = InMemoryCredentialStore();
      built = [];
      loginError = null;
      container = ProviderContainer(
        overrides: [
          localStoreProvider.overrideWithValue(store),
          credentialStoreProvider.overrideWithValue(credentials),
          timersEnabledProvider.overrideWithValue(false),
          routerClientFactoryProvider.overrideWithValue((profile) {
            built.add(profile);
            return FakeRouter(routerExpires: profile.type == RouterType.aircube)
              ..failWith = loginError;
          }),
        ],
      );
      container.listen(authProvider, (_, _) {});
    });

    tearDown(() => container.dispose());

    Future<bool> addAircube({bool remember = true}) => auth().login(
      type: RouterType.aircube,
      name: 'Home',
      host: '192.168.2.1',
      username: _user,
      password: _pass,
      remember: remember,
    );

    Future<bool> addZte() => auth().login(
      type: RouterType.zteF1611a,
      name: '',
      host: ' 192.168.1.1 ',
      username: 'zte-user',
      password: 'zte-pass',
      remember: true,
    );

    test('login saves a profile and its credentials', () async {
      expect(await addAircube(), isTrue);

      final profile = state().active!;
      expect(state().loggedIn, isTrue);
      expect(profile.type, RouterType.aircube);
      expect(profile.name, 'Home');
      expect(store.profiles.single.id, profile.id);
      expect(store.activeProfileId, profile.id);
      expect(await credentials.read(profile.id), (
        username: _user,
        password: _pass,
      ));
    });

    test('a second router gets its own profile and credentials', () async {
      await addAircube();
      final first = state().active!;
      await addZte();
      final second = state().active!;

      expect(second.id, isNot(first.id));
      expect(second.type, RouterType.zteF1611a);
      expect(second.name, 'ZTE F1611A', reason: 'empty name uses the model');
      expect(second.host, '192.168.1.1');
      expect(state().profiles, hasLength(2));
      expect((await credentials.read(first.id))!.username, _user);
      expect((await credentials.read(second.id))!.username, 'zte-user');
      expect(state().client!.capabilities.routerExpiresBlocks, isFalse);
    });

    test('a failed login saves nothing', () async {
      loginError = const RouterAuthException('Wrong username or password.');

      expect(await addAircube(), isFalse);

      expect(state().loggedIn, isFalse);
      expect(state().error, 'Wrong username or password.');
      expect(state().profiles, isEmpty);
      expect(store.profiles, isEmpty);
    });

    test(
      'without "remember me" the profile is kept, the login is not',
      () async {
        await addAircube(remember: false);
        final profile = state().active!;

        expect(store.profiles, hasLength(1));
        expect(await credentials.read(profile.id), isNull);
      },
    );

    test('signing in to a saved profile updates it in place', () async {
      await addAircube();
      final id = state().active!.id;
      await auth().logout();

      await auth().login(
        profileId: id,
        type: RouterType.aircube,
        name: 'Renamed',
        host: '192.168.2.1',
        username: _user,
        password: _pass,
        remember: true,
      );

      expect(state().profiles.single.id, id);
      expect(state().profiles.single.name, 'Renamed');
    });

    test('switchProfile logs in with that profile and its login', () async {
      await addAircube();
      final first = state().active!;
      await addZte();
      built.clear();

      await auth().switchProfile(first.id);

      expect(state().activeId, first.id);
      expect(state().loggedIn, isTrue);
      expect(built.single.id, first.id);
      expect(store.activeProfileId, first.id);
      expect(state().client!.capabilities.routerExpiresBlocks, isTrue);
    });

    test('switching to a profile without saved login shows the form', () async {
      await addAircube(remember: false);
      final first = state().active!;
      await addZte();

      await auth().switchProfile(first.id);

      expect(state().activeId, first.id);
      expect(state().loggedIn, isFalse);
      expect(state().error, isNull);
    });

    test('restore logs in to the active profile on start', () async {
      await addAircube();
      await addZte();
      final zteId = state().active!.id;
      container.dispose();

      container = ProviderContainer(
        overrides: [
          localStoreProvider.overrideWithValue(store),
          credentialStoreProvider.overrideWithValue(credentials),
          timersEnabledProvider.overrideWithValue(false),
          routerClientFactoryProvider.overrideWithValue(
            (profile) => FakeRouter(routerExpires: false),
          ),
        ],
      );
      container.listen(authProvider, (_, _) {});
      expect(state().loggedIn, isFalse);
      expect(state().activeId, zteId);

      await auth().restore();

      expect(state().loggedIn, isTrue);
      expect(state().activeId, zteId);
    });

    test('logout with forget clears only that profile login', () async {
      await addAircube();
      final first = state().active!;
      await addZte();
      final second = state().active!;

      await auth().logout(forget: true);

      expect(state().loggedIn, isFalse);
      expect(await credentials.read(second.id), isNull);
      expect(await credentials.read(first.id), isNotNull);
      expect(state().profiles, hasLength(2));
    });

    test('deleteProfile removes profile, login and local data', () async {
      await addAircube();
      final first = state().active!;
      await addZte();
      final second = state().active!;
      await store.setBans(second.id, {
        'aa:bb:cc:dd:ee:01': BanRecord(until: DateTime(2030)),
      });
      await store.setTargets(second.id, const [
        WatchTarget(mac: 'aa:bb:cc:dd:ee:01'),
      ]);

      await auth().deleteProfile(second.id);

      expect(state().profiles.single.id, first.id);
      expect(state().activeId, first.id);
      expect(state().loggedIn, isFalse);
      expect(await credentials.read(second.id), isNull);
      expect(store.bans(second.id), isEmpty);
      expect(store.targets(second.id), isEmpty);
    });

    test('changeActiveHost updates the profile and signs out', () async {
      await addZte();

      await auth().changeActiveHost('192.168.1.1');

      expect(state().loggedIn, isFalse);
      expect(state().active!.host, '192.168.1.1');
      expect(store.profiles.single.type, RouterType.zteF1611a);
    });

    test('blocks and watch lists are kept apart per profile', () async {
      await addAircube();
      final first = state().active!.id;
      container.listen(devicesProvider, (_, _) {});
      final devices = container.read(devicesProvider.notifier);
      final router = state().client! as FakeRouter
        ..leases = const [
          DhcpLease(mac: 'aa:bb:cc:dd:ee:01', hostname: 'test-phone'),
        ]
        ..online = {'aa:bb:cc:dd:ee:01'};
      await devices.refresh();
      final phone = container.read(devicesProvider).devices.single;
      devices.toggleTarget(phone);
      await devices.nap(phone, const Duration(hours: 1));
      expect(router.banned, isNotEmpty);

      await addZte();
      final second = state().active!.id;

      expect(store.bans(first).keys, ['aa:bb:cc:dd:ee:01']);
      expect(store.targets(first), hasLength(1));
      expect(store.bans(second), isEmpty);
      expect(container.read(devicesProvider).targets, isEmpty);
      expect(container.read(devicesProvider).devices, isEmpty);
    });
  });

  group('SharedPrefsLocalStore', () {
    test('starts empty on a fresh install', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SharedPrefsLocalStore.open(
        await SharedPreferences.getInstance(),
      );
      expect(store.profiles, isEmpty);
      expect(store.activeProfileId, isNull);
    });

    test('turns single-router data into an airCube profile', () async {
      SharedPreferences.setMockInitialValues({
        'router_ip': '192.168.2.1',
        'remember_me': true,
        'nicknames': jsonEncode({'aa:bb:cc:dd:ee:01': 'Noisy phone'}),
        'targets': jsonEncode([
          {'mac': 'aa:bb:cc:dd:ee:01', 'hostname': 'test-phone'},
        ]),
        'bans': jsonEncode({
          'aa:bb:cc:dd:ee:01': {'until': 1893456000000, 'targetMac': null},
        }),
      });
      final prefs = await SharedPreferences.getInstance();

      final store = await SharedPrefsLocalStore.open(prefs);

      final profile = store.profiles.single;
      expect(profile.id, legacyProfileId);
      expect(profile.type, RouterType.aircube);
      expect(profile.host, '192.168.2.1');
      expect(store.activeProfileId, legacyProfileId);
      expect(store.targets(legacyProfileId).single.hostname, 'test-phone');
      expect(store.bans(legacyProfileId).keys, ['aa:bb:cc:dd:ee:01']);
      expect(store.nicknames, {'aa:bb:cc:dd:ee:01': 'Noisy phone'});
      expect(prefs.containsKey('router_ip'), isFalse);

      // Opening again changes nothing.
      final again = await SharedPrefsLocalStore.open(prefs);
      expect(again.profiles, hasLength(1));
    });

    test('stores profiles, blocks and targets per profile', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = await SharedPrefsLocalStore.open(prefs);
      await store.setProfiles(const [
        RouterProfile(
          id: 'p1',
          type: RouterType.zteF1611a,
          name: 'Fibre',
          host: '192.168.1.1',
        ),
      ]);
      await store.setActiveProfileId('p1');
      await store.setBans('p1', {
        'aa:bb:cc:dd:ee:01': BanRecord(
          until: DateTime.fromMillisecondsSinceEpoch(1893456000000),
          instId: 'DEV.FW.CHAIN1.MACF1',
          targetMac: 'aa:bb:cc:dd:ee:02',
        ),
      });

      final reopened = await SharedPrefsLocalStore.open(prefs);
      final record = reopened.bans('p1')['aa:bb:cc:dd:ee:01']!;
      expect(reopened.profiles.single.type, RouterType.zteF1611a);
      expect(reopened.activeProfileId, 'p1');
      expect(record.instId, 'DEV.FW.CHAIN1.MACF1');
      expect(record.targetMac, 'aa:bb:cc:dd:ee:02');
      expect(record.until.millisecondsSinceEpoch, 1893456000000);
      expect(reopened.bans('p2'), isEmpty);

      await reopened.removeProfileData('p1');
      expect(reopened.bans('p1'), isEmpty);
    });
  });
}
