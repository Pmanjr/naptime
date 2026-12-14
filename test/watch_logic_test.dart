import 'package:flutter_test/flutter_test.dart';
import 'package:naptime/data/local_store.dart';
import 'package:naptime/data/models.dart';
import 'package:naptime/data/router_client.dart';
import 'package:naptime/logic/watch_logic.dart';

const _phone = 'aa:bb:cc:dd:ee:01';
const _phoneRandom = 'aa:bb:cc:dd:ee:91';
const _laptop = 'aa:bb:cc:dd:ee:02';

void main() {
  final now = DateTime(2030, 1, 1, 14);
  final napUntil = now.add(const Duration(minutes: 72));

  group('computeRebans', () {
    List<RebanAction> run({
      required Set<String> online,
      Map<String, String?> hostnames = const {},
      Set<String> banned = const {},
      required List<WatchTarget> targets,
    }) => computeRebans(
      onlineMacs: online,
      hostnameByMac: hostnames,
      bannedMacs: banned,
      targets: targets,
      now: now,
    );

    test('re-bans a target that is back online by MAC', () {
      final actions = run(
        online: {_phone, _laptop},
        targets: [WatchTarget(mac: _phone, napUntil: napUntil)],
      );

      expect(actions, hasLength(1));
      expect(actions.single.mac, _phone);
      expect(actions.single.remaining, const Duration(minutes: 72));
    });

    test('re-bans a new MAC with a matching hostname, ignoring case', () {
      final actions = run(
        online: {_phoneRandom},
        hostnames: {_phoneRandom: 'TEST-Phone'},
        targets: [
          WatchTarget(mac: _phone, hostname: 'test-phone', napUntil: napUntil),
        ],
      );

      expect(actions.single.mac, _phoneRandom);
      expect(actions.single.target.mac, _phone);
    });

    test('skips clients that are already banned', () {
      final actions = run(
        online: {_phone},
        banned: {_phone},
        targets: [WatchTarget(mac: _phone, napUntil: napUntil)],
      );
      expect(actions, isEmpty);
    });

    test('does nothing when no nap is running', () {
      expect(
        run(
          online: {_phone},
          targets: const [WatchTarget(mac: _phone)],
        ),
        isEmpty,
      );
      expect(
        run(
          online: {_phone},
          targets: [
            WatchTarget(
              mac: _phone,
              napUntil: now.subtract(const Duration(seconds: 1)),
            ),
          ],
        ),
        isEmpty,
      );
    });

    test('unknown hostnames never match each other', () {
      final actions = run(
        online: {_laptop},
        hostnames: {_laptop: null},
        targets: [WatchTarget(mac: _phone, napUntil: napUntil)],
      );
      expect(actions, isEmpty);
    });

    test('leaves non-target devices alone', () {
      final actions = run(
        online: {_laptop},
        hostnames: {_laptop: 'test-laptop'},
        targets: [
          WatchTarget(mac: _phone, hostname: 'test-phone', napUntil: napUntil),
        ],
      );
      expect(actions, isEmpty);
    });
  });

  group('mergeDevices', () {
    test('merges leases, online clients, bans, nicknames and targets', () {
      final devices = mergeDevices(
        routerDevices: const [
          RouterDevice(mac: _phone, hostname: 'test-phone', ip: '192.0.2.50'),
          RouterDevice(
            mac: _laptop,
            hostname: 'test-laptop',
            ip: '192.0.2.51',
            online: true,
          ),
          RouterDevice(mac: 'aa:bb:cc:dd:ee:03', online: true),
        ],
        bannedMacs: {_phone},
        banRecords: {_phone: BanRecord(until: napUntil)},
        nicknames: {_laptop: 'Work laptop'},
        targets: const [WatchTarget(mac: _phone, hostname: 'test-phone')],
      );

      expect(devices.map((d) => d.mac), [
        _phone, // banned first
        'aa:bb:cc:dd:ee:03', // online, "Unknown device"
        _laptop, // online, "Work laptop"
      ]);

      final phone = devices[0];
      expect(phone.banned, isTrue);
      expect(phone.online, isFalse);
      expect(phone.bannedUntil, napUntil);
      expect(phone.isTarget, isTrue);

      final unknown = devices[1];
      expect(unknown.hostname, isNull);
      expect(unknown.ip, isNull);
      expect(unknown.online, isTrue);

      final laptop = devices[2];
      expect(laptop.displayName, 'Work laptop');
      expect(laptop.isTarget, isFalse);
    });
  });

  group('formatRemaining', () {
    test('formats hours, minutes and seconds', () {
      expect(formatRemaining(const Duration(hours: 1, minutes: 12)), '1h12m');
      expect(formatRemaining(const Duration(hours: 2, minutes: 5)), '2h05m');
      expect(formatRemaining(const Duration(minutes: 30)), '30m');
      expect(formatRemaining(const Duration(seconds: 45)), '45s');
      expect(formatRemaining(const Duration(seconds: -5)), '0s');
    });
  });
}
