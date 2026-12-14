import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:naptime/data/aircube_client.dart';

const _routerIp = '192.168.2.1';
const _nullSid = '00000000000000000000000000000000';
const _user = 'test-user';
const _pass = 'test-pass';

/// A scripted ubus endpoint that records every decoded request.
class FakeUbus {
  final requests = <Map<String, dynamic>>[];
  final uris = <Uri>[];
  int logins = 0;
  String sid = 'sid-1';

  /// Handles non-login calls. Returns the JSON-RPC response body.
  Map<String, dynamic> Function(
    String sid,
    String object,
    String method,
    Map<String, dynamic> args,
  )?
  onCall;

  http.Client get client => MockClient((request) async {
    uris.add(request.url);
    final body = jsonDecode(request.body) as Map<String, dynamic>;
    requests.add(body);
    final params = body['params'] as List;
    final sid = params[0] as String;
    final object = params[1] as String;
    final method = params[2] as String;
    final args = Map<String, dynamic>.from(params[3] as Map);

    Map<String, dynamic> response;
    if (object == 'session' && method == 'login') {
      logins++;
      response = args['username'] == _user && args['password'] == _pass
          ? ok({'ubus_rpc_session': this.sid})
          : {
              'jsonrpc': '2.0',
              'id': body['id'],
              'result': [6],
            };
    } else {
      response = onCall!(sid, object, method, args);
    }
    return http.Response(jsonEncode(response), 200);
  });

  static Map<String, dynamic> ok([Map<String, dynamic>? data]) => {
    'jsonrpc': '2.0',
    'id': 1,
    'result': [0, ?data],
  };

  static Map<String, dynamic> accessDenied() => {
    'jsonrpc': '2.0',
    'id': 1,
    'error': {'code': -32002, 'message': 'Access denied'},
  };

  List<dynamic> paramsAt(int index) => requests[index]['params'] as List;
}

void main() {
  late FakeUbus ubus;
  late AircubeClient client;

  setUp(() {
    ubus = FakeUbus();
    client = AircubeClient(routerIp: _routerIp, httpClient: ubus.client);
  });

  group('login', () {
    test('posts to /ubus with the null session and stores the sid', () async {
      ubus.onCall = (sid, object, method, args) {
        expect(sid, 'sid-1');
        return FakeUbus.ok({'clients': <String, dynamic>{}});
      };

      await client.login(_user, _pass);
      await client.fetchOnlineMacs();

      expect(ubus.uris.first, Uri.parse('https://$_routerIp/ubus'));
      final login = ubus.requests.first;
      expect(login['jsonrpc'], '2.0');
      expect(login['method'], 'call');
      expect(login['params'], [
        _nullSid,
        'session',
        'login',
        {'username': _user, 'password': _pass},
      ]);
    });

    test('wrong credentials throw RouterAuthException', () async {
      await expectLater(
        client.login(_user, 'wrong'),
        throwsA(isA<RouterAuthException>()),
      );
      expect(ubus.logins, 1, reason: 'login must not be retried');
    });

    test('request ids increase', () async {
      ubus.onCall = (_, _, _, _) => FakeUbus.ok({'clients': {}});
      await client.login(_user, _pass);
      await client.fetchOnlineMacs();
      await client.fetchOnlineMacs();
      final ids = ubus.requests.map((r) => r['id'] as int).toList();
      expect(ids, [1, 2, 3]);
    });
  });

  group('reads', () {
    setUp(() => client.login(_user, _pass));

    test('fetchLeases parses leases and treats "*" as unknown', () async {
      ubus.onCall = (sid, object, method, args) {
        expect([object, method, args], ['ubnt', 'stats', <String, dynamic>{}]);
        return FakeUbus.ok({
          'results': {
            'dhcp': {
              'lease': [
                {
                  'mac': 'AA:BB:CC:DD:EE:01',
                  'hostname': 'test-phone',
                  'ip': '192.0.2.50',
                  'timeout': 3600,
                },
                {
                  'mac': 'aa:bb:cc:dd:ee:02',
                  'hostname': '*',
                  'ip': '192.0.2.51',
                  'timeout': '120',
                },
                {'hostname': 'no-mac'},
              ],
            },
          },
        });
      };

      final leases = await client.fetchLeases();

      expect(leases, hasLength(2));
      expect(leases[0].mac, 'aa:bb:cc:dd:ee:01');
      expect(leases[0].hostname, 'test-phone');
      expect(leases[0].ip, '192.0.2.50');
      expect(leases[0].timeout, 3600);
      expect(leases[1].hostname, isNull);
      expect(leases[1].timeout, 120);
    });

    test('fetchLeases tolerates a missing dhcp section', () async {
      ubus.onCall = (_, _, _, _) => FakeUbus.ok({'results': {}});
      expect(await client.fetchLeases(), isEmpty);
    });

    test('fetchOnlineMacs reads the keys of the clients map', () async {
      ubus.onCall = (sid, object, method, args) {
        expect([object, method], ['hostapd.wlan0', 'get_clients']);
        return FakeUbus.ok({
          'freq': 2437,
          'clients': {
            'AA:BB:CC:DD:EE:01': {'auth': true},
            'aa:bb:cc:dd:ee:02': {'auth': true},
          },
        });
      };

      expect(await client.fetchOnlineMacs(), {
        'aa:bb:cc:dd:ee:01',
        'aa:bb:cc:dd:ee:02',
      });
    });

    test('fetchBannedMacs accepts a list of MAC strings', () async {
      ubus.onCall = (sid, object, method, args) {
        expect([object, method], ['hostapd.wlan0', 'list_bans']);
        return FakeUbus.ok({
          'clients': ['AA:BB:CC:DD:EE:03'],
        });
      };

      expect(await client.fetchBannedMacs(), {'aa:bb:cc:dd:ee:03'});
    });

    test('fetchBannedMacs is empty when nothing is banned', () async {
      ubus.onCall = (_, _, _, _) => FakeUbus.ok({'clients': []});
      expect(await client.fetchBannedMacs(), isEmpty);
    });
  });

  group('ban / unban', () {
    setUp(() => client.login(_user, _pass));

    test('banClient sends del_client with deauth and ban_time in ms', () async {
      ubus.onCall = (_, _, _, _) => FakeUbus.ok();

      await client.banClient('AA:BB:CC:DD:EE:01', const Duration(minutes: 30));

      expect(ubus.paramsAt(1), [
        'sid-1',
        'hostapd.wlan0',
        'del_client',
        {
          'addr': 'aa:bb:cc:dd:ee:01',
          'reason': 5,
          'deauth': true,
          'ban_time': 1800000,
        },
      ]);
    });

    test('unbanClient re-bans for 1 ms', () async {
      ubus.onCall = (_, _, _, _) => FakeUbus.ok();

      await client.unbanClient('aa:bb:cc:dd:ee:01');

      final args = ubus.paramsAt(1)[3] as Map;
      expect(ubus.paramsAt(1)[2], 'del_client');
      expect(args['ban_time'], 1);
      expect(args['addr'], 'aa:bb:cc:dd:ee:01');
    });

    test('only allow-listed ubus objects are ever called', () async {
      ubus.onCall = (_, object, _, _) => object == 'ubnt'
          ? FakeUbus.ok({'results': {}})
          : FakeUbus.ok({'clients': {}});

      await client.fetchLeases();
      await client.fetchOnlineMacs();
      await client.fetchBannedMacs();
      await client.banClient('aa:bb:cc:dd:ee:01', const Duration(hours: 1));
      await client.unbanClient('aa:bb:cc:dd:ee:01');

      final objects = ubus.requests
          .map((r) => (r['params'] as List)[1])
          .toSet();
      expect(objects, {'session', 'ubnt', 'hostapd.wlan0'});
    });
  });

  group('session expiry', () {
    setUp(() => client.login(_user, _pass));

    test('-32002 triggers one re-login and a retry with the new sid', () async {
      final sids = <String>[];
      ubus.onCall = (sid, _, _, _) {
        sids.add(sid);
        return sid == 'sid-1'
            ? FakeUbus.accessDenied()
            : FakeUbus.ok({'clients': {}});
      };
      ubus.sid = 'sid-2';

      await client.fetchOnlineMacs();

      expect(sids, ['sid-1', 'sid-2']);
      expect(ubus.logins, 2);
    });

    test('result code 6 also triggers a re-login', () async {
      var calls = 0;
      ubus.onCall = (_, _, _, _) => ++calls == 1
          ? {
              'jsonrpc': '2.0',
              'id': 1,
              'result': [6],
            }
          : FakeUbus.ok();

      await client.banClient('aa:bb:cc:dd:ee:01', const Duration(hours: 1));

      expect(calls, 2);
      expect(ubus.logins, 2);
    });

    test('gives up after a single retry', () async {
      var calls = 0;
      ubus.onCall = (_, _, _, _) {
        calls++;
        return FakeUbus.accessDenied();
      };

      await expectLater(
        client.fetchOnlineMacs(),
        throwsA(isA<RouterAuthException>()),
      );
      expect(calls, 2);
      expect(ubus.logins, 2);
    });

    test('calls before login fail without touching credentials', () async {
      final fresh = AircubeClient(routerIp: _routerIp, httpClient: ubus.client);
      ubus.onCall = (_, _, _, _) => FakeUbus.accessDenied();
      await expectLater(
        fresh.fetchLeases(),
        throwsA(isA<RouterAuthException>()),
      );
    });
  });

  group('errors', () {
    test('non-zero result code throws RouterException', () async {
      ubus.onCall = (_, _, _, _) => {
        'jsonrpc': '2.0',
        'id': 1,
        'result': [2],
      };
      await client.login(_user, _pass);
      await expectLater(client.fetchLeases(), throwsA(isA<RouterException>()));
    });

    test('HTTP errors and invalid JSON throw RouterException', () async {
      final http500 = AircubeClient(
        routerIp: _routerIp,
        httpClient: MockClient((_) async => http.Response('nope', 500)),
      );
      await expectLater(
        http500.login(_user, _pass),
        throwsA(isA<RouterException>()),
      );

      final garbage = AircubeClient(
        routerIp: _routerIp,
        httpClient: MockClient((_) async => http.Response('<html>', 200)),
      );
      await expectLater(
        garbage.login(_user, _pass),
        throwsA(isA<RouterException>()),
      );
    });

    test('transport failures throw RouterException', () async {
      final offline = AircubeClient(
        routerIp: _routerIp,
        httpClient: MockClient(
          (_) async => throw http.ClientException('connection failed'),
        ),
      );
      await expectLater(
        offline.login(_user, _pass),
        throwsA(isA<RouterException>()),
      );
    });

    test('error messages never contain the password or the sid', () async {
      ubus.sid = 'secret-session-id';
      ubus.onCall = (_, _, _, _) => {
        'jsonrpc': '2.0',
        'id': 1,
        'result': [2],
      };
      await client.login(_user, _pass);

      final messages = <String>[];
      try {
        await client.fetchLeases();
      } catch (e) {
        messages.add('$e');
      }
      try {
        await client.login(_user, 'wrong-secret');
      } catch (e) {
        messages.add('$e');
      }

      expect(messages, hasLength(2));
      for (final m in messages) {
        expect(m, isNot(contains('secret-session-id')));
        expect(m, isNot(contains('wrong-secret')));
        expect(m, isNot(contains(_pass)));
      }
    });
  });

  group('RouterClient interface', () {
    setUp(() => client.login(_user, _pass));

    test('listDevices merges leases with online WiFi clients', () async {
      ubus.onCall = (_, object, method, _) => object == 'ubnt'
          ? FakeUbus.ok({
              'results': {
                'dhcp': {
                  'lease': [
                    {
                      'mac': 'aa:bb:cc:dd:ee:01',
                      'hostname': 'test-phone',
                      'ip': '192.0.2.50',
                    },
                    {'mac': 'aa:bb:cc:dd:ee:02', 'hostname': '*'},
                  ],
                },
              },
            })
          : FakeUbus.ok({
              'clients': {
                'aa:bb:cc:dd:ee:01': {'auth': true},
                'aa:bb:cc:dd:ee:03': {'auth': true},
              },
            });

      final devices = await client.listDevices();

      expect(devices.map((d) => (d.mac, d.online)), [
        ('aa:bb:cc:dd:ee:01', true),
        ('aa:bb:cc:dd:ee:02', false),
        ('aa:bb:cc:dd:ee:03', true),
      ]);
      expect(devices[0].hostname, 'test-phone');
      expect(devices[0].ip, '192.0.2.50');
      expect(devices[1].hostname, isNull);
      expect(devices.any((d) => d.wired || d.isCurrentClient), isFalse);
    });

    test('block, unblock and listBlocked map to the hostapd calls', () async {
      ubus.onCall = (_, _, method, _) => method == 'list_bans'
          ? FakeUbus.ok({
              'clients': ['aa:bb:cc:dd:ee:01'],
            })
          : FakeUbus.ok();

      final id = await client.block(
        'aa:bb:cc:dd:ee:01',
        duration: const Duration(hours: 1),
        label: 'ignored',
      );
      await client.unblock('aa:bb:cc:dd:ee:01');
      final blocked = await client.listBlocked();

      expect(id, isNull);
      expect(blocked, {'aa:bb:cc:dd:ee:01'});
      final ban = ubus.paramsAt(1);
      expect(ban[2], 'del_client');
      expect(ban[3], {
        'addr': 'aa:bb:cc:dd:ee:01',
        'reason': 5,
        'deauth': true,
        'ban_time': 3600000,
      });
      expect((ubus.paramsAt(2)[3] as Map)['ban_time'], 1);
      expect(ubus.paramsAt(3)[2], 'list_bans');
    });

    test('block needs a duration: the router runs the timer', () async {
      await expectLater(client.block('aa:bb:cc:dd:ee:01'), throwsArgumentError);
      expect(client.capabilities.routerExpiresBlocks, isTrue);
      expect(client.capabilities.blocksWifiAssociation, isTrue);
    });
  });

  group('acceptBadCertificateFor', () {
    test('accepts only the configured router host', () {
      expect(acceptBadCertificateFor(_routerIp, _routerIp), isTrue);
      expect(acceptBadCertificateFor(_routerIp, '192.0.2.2'), isFalse);
      expect(acceptBadCertificateFor(_routerIp, 'example.com'), isFalse);
      expect(acceptBadCertificateFor('', ''), isFalse);
    });
  });
}
