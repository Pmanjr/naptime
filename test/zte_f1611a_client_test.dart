import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:naptime/data/router_client.dart';
import 'package:naptime/data/zte_f1611a_client.dart';

import 'fake_zte.dart';

const _host = '192.168.1.1';
const _phone = 'aa:bb:cc:dd:ee:01';
const _tablet = 'aa:bb:cc:dd:ee:02';
const _desktop = 'aa:bb:cc:dd:ee:03';
const _macFilter = 'firewall_macfilterv3_lua.lua';
const _filterGlobal = 'firewall_filterglobal_lua.lua';

void main() {
  group('helpers', () {
    test('zteHashPassword is sha256_hex(password + token)', () {
      // sha256("abc")
      expect(
        zteHashPassword('a', 'bc'),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(zteHashPassword('ab', 'c'), zteHashPassword('a', 'bc'));
      expect(zteHashPassword('a', 'bd'), isNot(zteHashPassword('a', 'bc')));
    });

    test('zteDecodeHexEscapes turns \\xHH into characters', () {
      expect(zteDecodeHexEscapes(r'\x57\x5a\x7a'), 'WZz');
      expect(zteDecodeHexEscapes(r'\x30\x31\x41\x62'), '01Ab');
      expect(zteDecodeHexEscapes(''), '');
    });

    test('zteExtractSessionToken finds and decodes the page token', () {
      const page =
          '<html><script>\n'
          'var other = "\\x41";\n'
          '  _sessionTmpToken = "\\x46\\x61\\x6b\\x65\\x54\\x6f\\x6b";\n'
          '</script></html>';
      expect(zteExtractSessionToken(page), 'FakeTok');
      expect(zteExtractSessionToken(hexEscape('x')), isNull);
      expect(zteExtractSessionToken('<html>no token</html>'), isNull);
      expect(
        zteExtractSessionToken('_sessionTmpToken="${hexEscape('round-trip')}"'),
        'round-trip',
      );
    });

    test('zteParseLoginToken reads the first child of the root', () {
      expect(
        zteParseLoginToken(
          '<ajax_response_xml_root>87654321</ajax_response_xml_root>',
        ),
        '87654321',
      );
      expect(
        zteParseLoginToken(
          '<?xml version="1.0"?>\n<ajax_response_xml_root>\n'
          '  <token>abcd</token><other>zz</other>\n'
          '</ajax_response_xml_root>',
        ),
        'abcd',
      );
      expect(zteParseLoginToken('<html><body>login'), isNull);
      expect(zteParseLoginToken('not xml'), isNull);
    });

    test('zteRuleName is prefixed, ASCII only and length limited', () {
      expect(zteRuleName('test-phone', _phone), 'naptime:test-phone');
      expect(zteRuleName('Kid\'s phone ☎', _phone), 'naptime:Kid_s_phone');
      expect(zteRuleName(null, _phone), 'naptime:aabbccddee01');
      expect(zteRuleName('  ', _phone), 'naptime:aabbccddee01');
      expect(zteRuleName('ñøß', _phone), 'naptime:aabbccddee01');

      final long = zteRuleName('x' * 80, _phone);
      expect(long.length, ZteF1611aClient.maxRuleNameLength);
      expect(long, startsWith('naptime:'));
      for (final name in [long, zteRuleName('Kid\'s phone ☎', _phone)]) {
        expect(name.codeUnits.every((c) => c > 0x20 && c < 0x7f), isTrue);
      }
    });
  });

  group('ZteXml', () {
    test('parses status, objects and instance pairs', () {
      final xml = ZteXml.tryParse(
        zteXml(
          objects: {
            'OBJ_A_ID': [
              {'_InstID': 'A1', 'HostName': 'test-phone'},
              {'_InstID': 'A2', 'HostName': 'test-tablet'},
            ],
            'OBJ_B_ID': [
              {'Name': 'x'},
            ],
            'OBJ_EMPTY_ID': [],
          },
          extra: '<_InstID>DEV.FW.CHAIN1.MACF1</_InstID>',
        ),
      )!;

      expect(xml.ok, isTrue);
      expect(xml.errorStr, 'SUCC');
      expect(xml.values['_InstID'], 'DEV.FW.CHAIN1.MACF1');
      expect(xml.objects.keys, ['OBJ_A_ID', 'OBJ_B_ID', 'OBJ_EMPTY_ID']);
      expect(xml.objects['OBJ_A_ID'], [
        {'_InstID': 'A1', 'HostName': 'test-phone'},
        {'_InstID': 'A2', 'HostName': 'test-tablet'},
      ]);
      expect(xml.objects['OBJ_EMPTY_ID'], isEmpty);
      expect(xml.allInstances, hasLength(3));
    });

    test('keeps empty values and decodes entities', () {
      final xml = ZteXml.tryParse(
        '<ajax_response_xml_root><IF_ERRORSTR>SUCC</IF_ERRORSTR>'
        '<OBJ_X_ID><Instance>'
        '<ParaName>HostName</ParaName><ParaValue>a &amp; b</ParaValue>'
        '<ParaName>IPAddress</ParaName><ParaValue></ParaValue>'
        '<ParaName>Alias</ParaName><ParaValue/>'
        '</Instance></OBJ_X_ID></ajax_response_xml_root>',
      )!;
      expect(xml.objects['OBJ_X_ID']!.single, {
        'HostName': 'a & b',
        'IPAddress': '',
        'Alias': '',
      });
    });

    test('reports router errors', () {
      final xml = ZteXml.tryParse(zteXml(error: 'SomeError'))!;
      expect(xml.ok, isFalse);
      expect(xml.errorStr, 'SomeError');
    });

    test('returns null for anything that is not the expected document', () {
      expect(ZteXml.tryParse('<html><body>Login</body></html>'), isNull);
      expect(ZteXml.tryParse('{"json": true}'), isNull);
      expect(ZteXml.tryParse(''), isNull);
      expect(ZteXml.tryParse('<ajax_response_xml_root><broken>'), isNull);
    });
  });

  group('client', () {
    late FakeZte zte;
    late ZteF1611aClient client;
    var localIps = <String>{};

    setUp(() {
      zte = FakeZte();
      localIps = {};
      client = ZteF1611aClient(
        host: _host,
        httpClient: zte.client,
        localAddresses: () async => localIps,
      );
    });

    Future<void> login() => client.login(FakeZte.username, FakeZte.password);

    group('login', () {
      test('page, session token, login token, then the hash', () async {
        await login();

        expect(zte.requests.map((r) => '${r.method} ${r.tag}'), [
          'GET ',
          'GET login_entry',
          'GET login_token',
          'POST login_entry',
        ]);
        expect(zte.requests[0].query, isEmpty);
        expect(zte.requests[1].query, {
          '_type': 'loginData',
          '_tag': 'login_entry',
        });
        expect(zte.requests[2].query, {
          '_type': 'loginData',
          '_tag': 'login_token',
        });

        final post = zte.requests[3];
        expect(post.query, {'_type': 'loginData', '_tag': 'login_entry'});
        expect(post.form, {
          'action': 'login',
          'Username': FakeZte.username,
          'Password': zteHashPassword(FakeZte.password, FakeZte.loginToken),
          '_sessionTOKEN': 'login-tok1',
        });
        expect(post.form.values, isNot(contains(FakeZte.password)));
        expect(post.check, isNull, reason: 'the login form is not signed');
      });

      test(
        'uses the token embedded in the login page when there is one',
        () async {
          zte.loginTokenFromEndpoint = false;

          await login();

          expect(zte.requests.map((r) => '${r.method} ${r.tag}'), [
            'GET ',
            'GET login_token',
            'POST login_entry',
          ]);
          expect(zte.requests.last.form['_sessionTOKEN'], 'login-tok1');
        },
      );

      test('a lockout is reported before any password hash is sent', () async {
        zte.lockingTime = 30;
        await expectLater(login(), throwsA(isA<RouterAuthException>()));
        expect(zte.posts, isEmpty);
      });

      test('uses plain HTTP on the configured host', () async {
        final uris = <Uri>[];
        zte.before = (request) => uris.add(request.url);
        await login();

        expect(uris, isNotEmpty);
        for (final uri in uris) {
          expect(uri.scheme, 'http');
          expect(uri.host, _host);
          expect(uri.path, '/');
        }
      });

      test('sends the session cookie on later requests', () async {
        await login();
        await client.listDevices();

        expect(zte.requests.last.cookie, contains('SID=${FakeZte.sid}'));
      });

      test('wrong password throws RouterAuthException', () async {
        await expectLater(
          client.login(FakeZte.username, 'wrong'),
          throwsA(
            isA<RouterAuthException>().having(
              (e) => e.message,
              'message',
              contains('User information is error'),
            ),
          ),
        );
        expect(zte.logins, 1);
      });

      test('a lockout is surfaced with the remaining seconds', () async {
        zte.lockingTime = 57;
        await expectLater(
          login(),
          throwsA(
            isA<RouterAuthException>().having(
              (e) => e.message,
              'message',
              'Locked, retry in 57s',
            ),
          ),
        );
      });

      test('an unexpected login response throws RouterException', () async {
        client = ZteF1611aClient(
          host: _host,
          httpClient: MockClient((_) async => http.Response('nope', 200)),
        );
        await expectLater(login(), throwsA(isA<RouterException>()));
      });
    });

    group('reads', () {
      setUp(login);

      test('listDevices merges WiFi and wired clients', () async {
        final devices = await client.listDevices();

        expect(devices.map((d) => d.mac), [_phone, _tablet, _desktop]);
        final phone = devices[0];
        expect(phone.hostname, 'test-phone');
        expect(phone.ip, '192.0.2.50');
        expect(phone.online, isTrue);
        expect(phone.wired, isFalse);
        expect(phone.port, isNull);

        final desktop = devices[2];
        expect(desktop.wired, isTrue);
        expect(desktop.port, 'LAN1');
        expect(devices.any((d) => d.isCurrentClient), isFalse);

        final tags = zte.requests.skip(4).map((r) => r.tag);
        expect(tags, [
          'homePage',
          'wlan_homepage_lua.lua',
          'accessdev_homepage_lua.lua',
        ]);
      });

      test(
        'opens the page a read belongs to, once, and switches back',
        () async {
          // The router refuses data of a page that is not the one open.
          await client.listDevices();
          await client.listDevices();
          await client.listBlocked();
          await client.readFilterState();
          await client.listDevices();

          final pages = zte.requests
              .where((r) => r.query['_type'] == 'menuView')
              .map((r) => r.tag);
          expect(pages, ['homePage', 'filterCriteria', 'homePage']);
          expect(zte.logins, 1, reason: 'no re-login was needed');
        },
      );

      test(
        'reads devices again after a write left the filter page open',
        () async {
          await client.block(_phone, label: 'test-phone');
          final devices = await client.listDevices();
          expect(devices, isNotEmpty);
          expect(zte.logins, 1);
        },
      );

      test('listDevices flags the device the app runs on by IP', () async {
        localIps = {'192.0.2.10'};
        final devices = await client.listDevices();
        expect(devices.singleWhere((d) => d.isCurrentClient).mac, _desktop);
      });

      test('listBlocked only reports rules created by Naptime', () async {
        zte.addRule('printer-block', 'aa:bb:cc:dd:ee:77');
        zte.addRule('naptime:test-phone', 'AA:BB:CC:DD:EE:01');

        expect(await client.listBlocked(), {_phone});
      });

      test('an expired session triggers one re-login and a retry', () async {
        zte.expireSession();

        final devices = await client.listDevices();

        expect(devices, hasLength(3));
        expect(zte.logins, 2);
      });

      test('gives up when the session cannot be kept', () async {
        // Another admin keeps taking the session: every data read comes back
        // as the login page even right after a successful login.
        zte.override = (request) {
          if (request.url.queryParameters['_type'] != 'menuData') return null;
          zte.expireSession();
          return http.Response('<html>Login</html>', 200);
        };
        final before = zte.logins;

        await expectLater(
          client.listDevices(),
          throwsA(
            isA<RouterException>().having(
              (e) => e.message,
              'message',
              contains('session was lost'),
            ),
          ),
        );
        expect(zte.logins, before + 1, reason: 're-login happens only once');
      });

      test('a router error string becomes a RouterException', () async {
        zte.override = (request) =>
            request.url.queryParameters['_type'] == 'menuData'
            ? http.Response(zteXml(error: 'InternalError'), 200)
            : null;
        await expectLater(
          client.listDevices(),
          throwsA(
            isA<RouterException>().having(
              (e) => e.message,
              'message',
              contains('InternalError'),
            ),
          ),
        );
      });
    });

    group('block', () {
      setUp(login);

      test('posts the verified add-rule payload with a fresh token', () async {
        final instId = await client.block(_phone, label: 'test-phone');

        expect(instId, 'DEV.FW.CHAIN1.MACF1');
        final post = zte.postsTo(_macFilter).single;
        expect(post.query, {'_type': 'menuData', '_tag': _macFilter});
        expect(post.form.keys.toList(), [
          'IF_ACTION',
          '_InstID',
          'SrcMacAddr',
          'Protocol',
          'Name',
          'Type',
          'select_protocol',
          'Btn_apply_MACFilter',
          'Btn_cancel_MACFilter',
          '_sessionTOKEN',
        ]);
        expect(post.form, {
          'IF_ACTION': 'Apply',
          '_InstID': '-1',
          'SrcMacAddr': _phone,
          'Protocol': 'ALL',
          'Name': 'naptime:test-phone',
          'Type': 'Route',
          'select_protocol': 'ALL',
          'Btn_apply_MACFilter': '',
          'Btn_cancel_MACFilter': '',
          '_sessionTOKEN': post.form['_sessionTOKEN'],
        });

        // The token comes from the filter page requested right before.
        final index = zte.requests.indexOf(post);
        final page = zte.requests[index - 1];
        expect(page.method, 'GET');
        expect(page.query, {
          '_type': 'menuView',
          '_tag': 'filterCriteria',
          'Menu3Location': '0',
        });
        expect(zte.rules.single['Name'], 'naptime:test-phone');
      });

      test('never sends a filter mode when the filter is already on', () async {
        await client.block(_phone, label: 'test-phone');
        expect(zte.postsTo(_filterGlobal), isEmpty);
      });

      test('normalises the MAC and names the rule after it', () async {
        await client.block('AA-BB-CC-DD-EE-02');
        final form = zte.postsTo(_macFilter).single.form;
        expect(form['SrcMacAddr'], _tablet);
        expect(form['Name'], 'naptime:aabbccddee02');
      });

      test('does not add a second rule for an already blocked MAC', () async {
        await client.block(_phone, label: 'test-phone');
        final again = await client.block(_phone, label: 'other');

        expect(again, 'DEV.FW.CHAIN1.MACF1');
        expect(zte.postsTo(_macFilter), hasLength(1));
        expect(zte.rules, hasLength(1));
      });

      test('leaves a MAC alone that a user-created rule covers', () async {
        zte.addRule('parental', _phone);

        await expectLater(
          client.block(_phone, label: 'test-phone'),
          throwsA(isA<RouterSafetyException>()),
        );
        expect(zte.posts.where((r) => r.tag != 'login_entry'), isEmpty);
        expect(zte.rules.single['Name'], 'parental');
      });

      test('fails when the router does not keep the rule', () async {
        zte.ignoreAdd = true;
        await expectLater(
          client.block(_phone, label: 'test-phone'),
          throwsA(
            isA<RouterException>().having(
              (e) => e.message,
              'message',
              contains('not blocked'),
            ),
          ),
        );
      });

      test('rejects an invalid MAC without any request', () async {
        final before = zte.requests.length;
        await expectLater(
          client.block('not-a-mac'),
          throwsA(isA<RouterException>()),
        );
        expect(zte.requests.length, before);
      });

      test('recovers from a session that expired before the POST', () async {
        // The session dies right after the rule list was read.
        zte.before = (request) {
          if (request.method == 'POST' &&
              request.url.queryParameters['_tag'] == _macFilter &&
              zte.logins == 1) {
            zte.expireSession();
          }
        };

        final instId = await client.block(_phone, label: 'test-phone');

        expect(instId, isNotNull);
        expect(zte.logins, 2);
        expect(zte.rules, hasLength(1));
      });
    });

    group('integrity check', () {
      setUp(login);

      test('writes carry a Check header matching the exact body', () async {
        await client.block(_phone, label: 'test phone');
        await client.unblock(_phone);

        final writes = zte.postsTo(_macFilter);
        expect(writes, hasLength(2));
        for (final write in writes) {
          expect(
            fakeZteDecrypt(write.check!),
            sha256.convert(utf8.encode(write.body)).toString(),
          );
        }
        expect(zte.rejectedWrites, 0);
        // Encoded like the web interface does: %3A, never '+' for a space.
        expect(
          writes.first.body,
          contains('SrcMacAddr=aa%3Abb%3Acc%3Add%3Aee%3A01'),
        );
        expect(writes.first.body, contains('Name=naptime%3Atest_phone'));
        expect(writes.first.body, isNot(contains('+')));
      });

      test('the header differs per request', () async {
        await client.block(_phone, label: 'a');
        await client.block(_tablet, label: 'b');
        final checks = zte.postsTo(_macFilter).map((r) => r.check).toSet();
        expect(checks, hasLength(2));
      });

      test('no header when the router does not ask for it', () async {
        zte.integCheck = false;
        await login();

        await client.block(_phone, label: 'test-phone');

        expect(zte.postsTo(_macFilter).single.check, isNull);
        expect(zte.rules, hasLength(1));
      });

      test('the enable-filter write is signed too', () async {
        zte.macFilterEnable = '0';
        await client.block(_phone, label: 'test-phone');
        expect(zte.postsTo(_filterGlobal).single.check, isNotNull);
        expect(zte.rejectedWrites, 0);
      });
    });

    group('enabling the filter', () {
      setUp(() async {
        await login();
        zte.macFilterEnable = '0';
        zte.urlFilterEnable = '1';
        zte.urlFilterTarget = 'Accept';
      });

      test('turns it on in Black List mode and keeps URL settings', () async {
        await client.block(_phone, label: 'test-phone');

        final post = zte.postsTo(_filterGlobal).single;
        expect(post.form, {
          'IF_ACTION': 'Apply',
          '_InstID': 'IGD',
          'MacFilterEnable': '1',
          'MacFilterTarget': 'Discard',
          'UrlFilterEnable': '1',
          'UrlFilterTarget': 'Accept',
          '_sessionTOKEN': post.form['_sessionTOKEN'],
        });
        expect(zte.macFilterEnable, '1');

        // The filter is enabled and confirmed before the rule is added.
        final enableAt = zte.requests.indexOf(post);
        final ruleAt = zte.requests.indexOf(zte.postsTo(_macFilter).single);
        expect(enableAt, lessThan(ruleAt));
        final confirm = zte.requests
            .sublist(enableAt + 1, ruleAt)
            .where((r) => !r.isPost && r.tag == _filterGlobal);
        expect(confirm, isNotEmpty, reason: 'setting is read back');
      });

      test('reports failure and adds no rule when it does not stick', () async {
        zte.ignoreEnable = true;

        await expectLater(
          client.block(_phone, label: 'test-phone'),
          throwsA(
            isA<RouterException>().having(
              (e) => e.message,
              'message',
              contains('did not enable the MAC filter'),
            ),
          ),
        );
        expect(zte.postsTo(_macFilter), isEmpty);
        expect(zte.rules, isEmpty);
      });
    });

    group('White List mode', () {
      setUp(() async {
        await login();
        zte.macFilterTarget = 'Accept';
      });

      test('block refuses and sends no POST', () async {
        await expectLater(
          client.block(_phone, label: 'test-phone'),
          throwsA(
            isA<RouterSafetyException>().having(
              (e) => e.message,
              'message',
              contains('Black List'),
            ),
          ),
        );
        expect(zte.posts.where((r) => r.tag != 'login_entry'), isEmpty);
        expect(zte.macFilterTarget, 'Accept');
      });

      test('block refuses even when the filter is switched off', () async {
        zte.macFilterEnable = '0';
        await expectLater(
          client.block(_phone),
          throwsA(isA<RouterSafetyException>()),
        );
        expect(zte.posts.where((r) => r.tag != 'login_entry'), isEmpty);
        expect(zte.macFilterEnable, '0');
      });

      test('unblock refuses and deletes nothing', () async {
        zte.addRule('naptime:test-phone', _phone);
        await expectLater(
          client.unblock(_phone),
          throwsA(isA<RouterSafetyException>()),
        );
        expect(zte.posts.where((r) => r.tag != 'login_entry'), isEmpty);
        expect(zte.rules, hasLength(1));
      });

      test('an unknown mode is treated the same way', () async {
        zte.macFilterTarget = '';
        await expectLater(
          client.block(_phone),
          throwsA(isA<RouterSafetyException>()),
        );
      });
    });

    test('no request ever carries a filter mode other than Discard', () async {
      await login();
      zte.macFilterEnable = '0';
      await client.block(_phone, label: 'test-phone');
      await client.block(_tablet, label: 'test-tablet');
      await client.unblock(_phone);
      await client.listBlocked();

      final modes = zte.posts
          .map((r) => r.form['MacFilterTarget'])
          .nonNulls
          .toSet();
      expect(modes, {'Discard'});
    });

    group('unblock', () {
      setUp(login);

      test('posts the verified delete payload for the rule', () async {
        zte.addRule('parental', 'aa:bb:cc:dd:ee:77');
        await client.block(_phone, label: 'test-phone');

        await client.unblock(_phone);

        final delete = zte.postsTo(_macFilter).last;
        expect(delete.form, {
          'IF_ACTION': 'Delete',
          '_InstID': 'DEV.FW.CHAIN1.MACF2',
          'SrcMacAddr': _phone,
          'Protocol': 'ALL',
          'Name': 'naptime:test-phone',
          'Type': 'Route',
          'select_protocol': 'ALL',
          'Btn_apply_MACFilter': '',
          'Btn_cancel_MACFilter': '',
          '_sessionTOKEN': delete.form['_sessionTOKEN'],
        });
        expect(zte.rules.single['Name'], 'parental');
      });

      test('never deletes a rule without the naptime: prefix', () async {
        zte.addRule('parental', _phone);
        zte.addRule('Naptime:upper', _phone);
        zte.addRule('my naptime:rule', _phone);

        await client.unblock(_phone);

        expect(zte.postsTo(_macFilter), isEmpty);
        expect(zte.rules, hasLength(3));
      });

      test('deletes only the naptime rule when both kinds exist', () async {
        zte.addRule('parental', _phone);
        zte.addRule('naptime:test-phone', _phone);
        zte.addRule('naptime:test-tablet', _tablet);

        await client.unblock(_phone);

        expect(zte.rules.map((r) => r['Name']), [
          'parental',
          'naptime:test-tablet',
        ]);
        final deletes = zte.postsTo(_macFilter);
        expect(deletes.single.form['Name'], 'naptime:test-phone');
      });

      test('removes duplicate naptime rules for the same MAC', () async {
        zte.addRule('naptime:a', _phone);
        zte.addRule('naptime:b', _phone);

        await client.unblock(_phone);

        expect(zte.rules, isEmpty);
        expect(zte.postsTo(_macFilter), hasLength(2));
      });

      test('is a no-op when nothing is blocked', () async {
        await client.unblock(_phone);
        expect(zte.posts.where((r) => r.tag != 'login_entry'), isEmpty);
      });
    });

    group('own device', () {
      setUp(login);

      test('refuses to block the device the app runs on', () async {
        localIps = {'192.0.2.50'};

        await expectLater(
          client.block(_phone, label: 'test-phone'),
          throwsA(isA<RouterSafetyException>()),
        );
        expect(zte.posts.where((r) => r.tag != 'login_entry'), isEmpty);
      });

      test('refuses to block a LAN device marked as current client', () async {
        zte.wired = [
          {...zte.wired.single, 'IsCurrentClient': '1'},
        ];

        await expectLater(
          client.block(_desktop, label: 'test-desktop'),
          throwsA(isA<RouterSafetyException>()),
        );
        expect(zte.rules, isEmpty);
      });

      test('other devices can still be blocked', () async {
        localIps = {'192.0.2.50'};
        await client.block(_tablet, label: 'test-tablet');
        expect(zte.rules.single['SrcMacAddr'], _tablet);
      });
    });

    test('capabilities: the app has to remove blocks itself', () {
      expect(client.capabilities.routerExpiresBlocks, isFalse);
      expect(client.capabilities.blocksWifiAssociation, isFalse);
    });

    test('error messages never contain the password or cookie', () async {
      final messages = <String>[];
      try {
        await client.login(FakeZte.username, 'wrong-secret');
      } catch (e) {
        messages.add('$e');
      }
      await login();
      zte.macFilterTarget = 'Accept';
      try {
        await client.block(_phone);
      } catch (e) {
        messages.add('$e');
      }

      expect(messages, hasLength(2));
      for (final m in messages) {
        expect(m, isNot(contains('wrong-secret')));
        expect(m, isNot(contains(FakeZte.password)));
        expect(m, isNot(contains(FakeZte.sid)));
      }
    });
  });
}
