import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// One request as the fake router saw it.
class ZteRequest {
  ZteRequest(this.method, this.query, this.form, this.cookie);

  final String method;
  final Map<String, String> query;
  final Map<String, String> form;
  final String? cookie;

  String get tag => query['_tag'] ?? '';
  bool get isPost => method == 'POST';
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

  http.Response _html(String body) =>
      http.Response(body, 200, headers: {'content-type': 'text/html'});

  http.Response _xml(String body) =>
      http.Response(body, 200, headers: {'content-type': 'text/xml'});

  bool _hasSession(ZteRequest r) =>
      loggedIn && (r.cookie?.contains('SID=$sid') ?? false);

  http.Response _handle(ZteRequest r) {
    final type = r.query['_type'];
    if (type == null) return _html(_freshPage('Login'));

    if (type == 'loginData' && r.tag == 'login_token') {
      return _xml(
        '<ajax_response_xml_root>$loginToken</ajax_response_xml_root>',
      );
    }
    if (type == 'loginData' && r.tag == 'login_entry') return _login(r);

    // Everything else needs a session; without one the login page comes back.
    if (!_hasSession(r)) return _html(_freshPage('Login'));

    if (type == 'menuView') return _html(_freshPage(r.tag));
    if (type != 'menuData') return _html(_freshPage('Login'));

    if (r.isPost) {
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

  http.Response _login(ZteRequest r) {
    logins++;
    http.Response json(Map<String, Object?> body) => http.Response(
      jsonEncode(body),
      200,
      headers: {'content-type': 'application/json'},
    );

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
        r.form['_sessionTOKEN'] == _pageToken;
    if (!ok) {
      return json({
        'login_need_refresh': false,
        'loginErrMsg': 'User information is error, please input again.',
        'lockingTime': 0,
      });
    }
    loggedIn = true;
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
