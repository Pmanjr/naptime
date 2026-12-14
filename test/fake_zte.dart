import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:naptime/data/zte_integrity.dart';

/// One request as the fake router saw it.
class ZteRequest {
  ZteRequest(
    this.method,
    this.query,
    this.form,
    this.cookie, {
    this.body = '',
    this.check,
  });

  final String method;
  final Map<String, String> query;
  final Map<String, String> form;
  final String? cookie;

  /// Raw request body and the `Check` integrity header, if any.
  final String body;
  final String? check;

  String get tag => query['_tag'] ?? '';
  bool get isPost => method == 'POST';
}

/// A throwaway RSA key generated for these tests only. It protects nothing.
const fakeZtePublicKeyPem = '''-----BEGIN PUBLIC KEY-----
MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAjSdR51DIWV5S51tjc94V
GhGxCUXYPMPeZXz41ZTqBeZOemS9VE2nKf/Vb8JzEE67WJ6cGhyt6nNV9zttQ7u3
uzXvXSIRHBTrbIFSSHv4w6J2oXzfa4ZKyfu2hNzc6bdqfo2aS+FS1ksm5xaQVOaX
QihPWo/5ecyiDUssRDRwl5a5MBXkgFZWg+XrRQUxJr93FfOwb3VKWO0+tcLBy/KL
FHvFlfCQ1WYoPpQ+yvKK9ppofj62ITSXYADZmRmWB0PigMgISoLqPYaI4nOdNckA
Q3KVBDZ5CNmVAC5jecFFAEHrKz5Yt3i6G+mVF89xmPRGa6fOKmH8anbQ8JcHagfo
vwIDAQAB
-----END PUBLIC KEY-----''';

/// Private exponent of the throwaway test key above.
final fakeZtePrivateExponent = BigInt.parse(
  '0301f7439852b5524f8fdf5ec2c6a41cb48b5f252fd37bd4dd26814be82648e5'
  'a8b5b75cb6441509785fdc6621f1dc5e478989172cae5d0efdc0a2162102f1a8'
  'a5c503b8473ae91258c252ace13e0a0c8e19902df6138cc845eb5770b2335007'
  'f09f4c6ca23544967d67d6d2691c5536b7c98081f561b0ce70fa990eb43b1053'
  'fed27446909f3c7201caaeeca876714f64503a566debe633e883ed79055859c4'
  'c9cabeb9f81398e46af235e1120d53c8bd65305b8941862a63a2ae840f791e3c'
  '07885c1f30dbd6436b227161aedb1ccc46aed62b14ea583d75a7d01f14bd3c0c'
  '50f7c46ba8ff48257af04af09070316a80baba006564e17325d5b4f95562a61d',
  radix: 16,
);

/// Undoes RSAES-PKCS1-v1_5 with the test key. Returns null when [cipher] is
/// not a valid encryption.
String? fakeZteDecrypt(String cipher) {
  final key = ZteRsaPublicKey.tryParsePem(fakeZtePublicKeyPem)!;
  final List<int> bytes;
  try {
    bytes = base64.decode(cipher);
  } on FormatException {
    return null;
  }
  var value = BigInt.zero;
  for (final b in bytes) {
    value = (value << 8) | BigInt.from(b);
  }
  final plain = value.modPow(fakeZtePrivateExponent, key.modulus);
  final hex = plain.toRadixString(16).padLeft(key.size * 2, '0');
  final block = [
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ];
  if (block[0] != 0 || block[1] != 2) return null;
  final separator = block.indexOf(0, 2);
  if (separator < 10) return null;
  return utf8.decode(block.sublist(separator + 1));
}

/// Encodes a string the way the router embeds `_sessionTmpToken` in a page.
String hexEscape(String value) => value.codeUnits
    .map((c) => '\\x${c.toRadixString(16).padLeft(2, '0')}')
    .join();

String zteInstance(Map<String, String> fields) => [
  '<Instance>',
  for (final e in fields.entries)
    '<ParaName>${e.key}</ParaName><ParaValue>${e.value}</ParaValue>',
  '</Instance>',
].join();

String zteXml({
  String error = 'SUCC',
  Map<String, List<Map<String, String>>> objects = const {},
  String extra = '',
}) => [
  '<ajax_response_xml_root>',
  '<IF_ERRORPARAM>SUCC</IF_ERRORPARAM>',
  '<IF_ERRORTYPE>SUCC</IF_ERRORTYPE>',
  '<IF_ERRORSTR>$error</IF_ERRORSTR>',
  '<IF_ERRORID>0</IF_ERRORID>',
  extra,
  for (final e in objects.entries)
    '<${e.key}>${e.value.map(zteInstance).join()}</${e.key}>',
  '</ajax_response_xml_root>',
].join();

/// A scripted stand-in for the ZTE F1611A web interface. All data is fake.
class FakeZte {
  static const username = 'test-admin';
  static const password = 'test-pass';
  static const loginToken = '12345678';
  static const sid = 'fake-session-id';

  final requests = <ZteRequest>[];

  bool loggedIn = false;
  int logins = 0;
  int lockingTime = 0;

  String macFilterEnable = '1';
  String macFilterTarget = 'Discard';
  String urlFilterEnable = '0';
  String urlFilterTarget = 'Discard';

  /// When set, the router accepts the "enable filter" POST but ignores it.
  bool ignoreEnable = false;

  /// When set, the router accepts "add rule" POSTs but stores nothing.
  bool ignoreAdd = false;

  final rules = <Map<String, String>>[];
  int _nextRule = 1;

  List<Map<String, String>> wifi = [
    {
      'HostName': 'test-phone',
      'IPAddress': '192.0.2.50',
      'MACAddress': 'AA:BB:CC:DD:EE:01',
    },
    {
      'HostName': 'test-tablet',
      'IPAddress': '192.0.2.51',
      'MACAddress': 'aa:bb:cc:dd:ee:02',
    },
  ];
  List<Map<String, String>> wired = [
    {
      'HostName': 'test-desktop',
      'IPAddress': '192.0.2.10',
      'MACAddress': 'aa:bb:cc:dd:ee:03',
      'AliasName': 'LAN1',
    },
  ];

  int _tokenCounter = 0;
  String _pageToken = 'tok0';

  /// The menu page served last; data requests must belong to it.
  String? _openPage;

  static const _pageOf = {
    'wlan_homepage_lua.lua': 'homePage',
    'accessdev_homepage_lua.lua': 'homePage',
    'firewall_filterglobal_lua.lua': 'filterCriteria',
    'firewall_macfilterv3_lua.lua': 'filterCriteria',
  };

  /// Simulates the ~5 minute idle timeout or a competing admin login.
  void expireSession() => loggedIn = false;

  void addRule(String name, String mac) => rules.add({
    '_InstID': 'DEV.FW.CHAIN1.MACF${_nextRule++}',
    'Name': name,
    'SrcMacAddr': mac,
    'Type': 'Route',
    'Protocol': 'ALL',
  });

  List<ZteRequest> get posts => [
    for (final r in requests)
      if (r.isPost) r,
  ];

  List<ZteRequest> postsTo(String tag) => [
    for (final r in posts)
      if (r.tag == tag) r,
  ];

  /// Like the real firmware: the login page carries an empty page token and
  /// the form asks the login endpoint for one. Set to false to imitate pages
  /// that embed the token directly.
  bool loginTokenFromEndpoint = true;

  /// The router's `IntegCheck` option: writes must carry a valid `Check`
  /// header.
  bool integCheck = true;

  /// Writes that arrived without a valid `Check` header.
  int rejectedWrites = 0;

  int _loginTokenCounter = 0;
  String _loginSessionToken = 'unset';

  /// Called with every request before it is handled.
  void Function(http.Request request)? before;

  /// May replace the response the fake would have sent.
  http.Response? Function(http.Request request)? override;

  http.Client get client => MockClient((request) async {
    before?.call(request);
    final recorded = ZteRequest(
      request.method,
      request.url.queryParameters,
      request.method == 'POST' ? request.bodyFields : const {},
      request.headers['Cookie'],
      body: request.body,
      check: request.headers['Check'],
    );
    requests.add(recorded);
    final response = _handle(recorded);
    return override?.call(request) ?? response;
  });

  String _freshPage(String title) {
    _pageToken = 'tok${++_tokenCounter}';
    return '<html><head><title>$title</title></head><body><script>'
        'var _sessionTmpToken = "${hexEscape(_pageToken)}";'
        '</script></body></html>';
  }

  /// The login page: public key, configuration and (on this firmware) an
  /// empty page token.
  String _loginPage() {
    final token = loginTokenFromEndpoint ? '' : hexEscape(_newLoginToken());
    final pem = fakeZtePublicKeyPem.replaceAll('\n', r'\n');
    return '<html><head><title>Login</title></head><body><script>'
        'var _sessionTmpToken = "$token";'
        'function asyEncode(srcStr){var pubKey = "$pem";}'
        "commConf = JSON.parse('{\"ValidateCode\":false,"
        "\"IntegCheck\":$integCheck}');"
        '</script></body></html>';
  }

  String _newLoginToken() =>
      _loginSessionToken = 'login-tok${++_loginTokenCounter}';

  http.Response _html(String body) =>
      http.Response(body, 200, headers: {'content-type': 'text/html'});

  http.Response _xml(String body) =>
      http.Response(body, 200, headers: {'content-type': 'text/xml'});

  bool _hasSession(ZteRequest r) =>
      loggedIn && (r.cookie?.contains('SID=$sid') ?? false);

  http.Response _handle(ZteRequest r) {
    final type = r.query['_type'];
    if (type == null) return _html(_loginPage());

    if (type == 'loginData' && r.tag == 'login_token') {
      return _xml(
        '<ajax_response_xml_root>$loginToken</ajax_response_xml_root>',
      );
    }
    if (type == 'loginData' && r.tag == 'login_entry') {
      return r.isPost ? _login(r) : _loginState();
    }

    // Everything else needs a session; without one the login page comes back.
    if (!_hasSession(r)) return _html(_freshPage('Login'));

    if (type == 'menuView') {
      _openPage = r.tag;
      return _html(_freshPage(r.tag));
    }
    if (type != 'menuData') return _html(_freshPage('Login'));
    // Like the real router: data of a page that is not open is refused with
    // a misleading error.
    if (_pageOf[r.tag] != _openPage) {
      return _xml(zteXml(error: 'SessionTimeout'));
    }

    if (r.isPost) {
      if (integCheck) {
        final digest = sha256.convert(utf8.encode(r.body)).toString();
        final check = r.check;
        if (check == null || fakeZteDecrypt(check) != digest) {
          rejectedWrites++;
          return _xml(zteXml(error: 'IntegCheckFail'));
        }
      }
      if (r.form['_sessionTOKEN'] != _pageToken) {
        return _xml(zteXml(error: 'SessionTimeout'));
      }
      // A token is good for one POST only.
      _pageToken = 'used';
    }

    switch (r.tag) {
      case 'wlan_homepage_lua.lua':
        return _xml(
          zteXml(
            objects: {
              'OBJ_WLANSETTING_ID': [
                {'_InstID': 'DEV.WIFI.RD1', 'Band': '2.4GHz'},
              ],
              'OBJ_WLAN_AD_ID': wifi,
            },
          ),
        );
      case 'accessdev_homepage_lua.lua':
        return _xml(zteXml(objects: {'OBJ_ACCESSDEV_ID': wired}));
      case 'firewall_filterglobal_lua.lua':
        if (r.isPost && !ignoreEnable) {
          macFilterEnable = r.form['MacFilterEnable']!;
          macFilterTarget = r.form['MacFilterTarget']!;
          urlFilterEnable = r.form['UrlFilterEnable']!;
          urlFilterTarget = r.form['UrlFilterTarget']!;
        }
        return _xml(
          zteXml(
            objects: {
              'OBJ_FWFILTERGLOBAL_ID': [
                {
                  '_InstID': 'IGD',
                  'MacFilterEnable': macFilterEnable,
                  'MacFilterTarget': macFilterTarget,
                  'UrlFilterEnable': urlFilterEnable,
                  'UrlFilterTarget': urlFilterTarget,
                },
              ],
            },
          ),
        );
      case 'firewall_macfilterv3_lua.lua':
        var extra = '';
        if (r.isPost && r.form['IF_ACTION'] == 'Apply' && !ignoreAdd) {
          addRule(r.form['Name']!, r.form['SrcMacAddr']!);
          extra = '<_InstID>${rules.last['_InstID']}</_InstID>';
        } else if (r.isPost && r.form['IF_ACTION'] == 'Delete') {
          rules.removeWhere((rule) => rule['_InstID'] == r.form['_InstID']);
        }
        return _xml(zteXml(objects: {'OBJ_MACFILTER_ID': rules}, extra: extra));
    }
    return _xml(zteXml(error: 'UnknownTag'));
  }

  http.Response json(Map<String, Object?> body) => http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json'},
  );

  /// What the login form fetches on load: lockout state and a session token.
  http.Response _loginState() => json({
    'lockingTime': lockingTime,
    'loginErrMsg': '',
    'promptMsg': lockingTime > 0 ? 'Too many attempts' : '',
    'sess_token': loginTokenFromEndpoint ? _newLoginToken() : '',
  });

  http.Response _login(ZteRequest r) {
    logins++;

    if (lockingTime > 0) {
      return json({
        'login_need_refresh': false,
        'loginErrMsg': '',
        'promptMsg': 'Too many attempts',
        'lockingTime': lockingTime,
      });
    }
    final expected = sha256
        .convert(utf8.encode('$password$loginToken'))
        .toString();
    final ok =
        r.form['action'] == 'login' &&
        r.form['Username'] == username &&
        r.form['Password'] == expected &&
        r.form['_sessionTOKEN'] == _loginSessionToken;
    if (!ok) {
      return json({
        'login_need_refresh': false,
        'loginErrMsg': 'User information is error, please input again.',
        'lockingTime': 0,
      });
    }
    loggedIn = true;
    _openPage = null;
    return http.Response(
      jsonEncode({'login_need_refresh': true, 'sess_token': 'fake'}),
      200,
      headers: {
        'content-type': 'application/json',
        'set-cookie': 'SID=$sid; PATH=/; HttpOnly',
      },
    );
  }
}
