import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:xml/xml.dart';

import 'models.dart';
import 'router_client.dart';
import 'zte_integrity.dart';

// ---------------------------------------------------------------------------
// Pure helpers (unit tested on their own)
// ---------------------------------------------------------------------------

/// Password as the login form expects it: `sha256_hex(password + token)`.
String zteHashPassword(String password, String loginToken) =>
    sha256.convert(utf8.encode(password + loginToken)).toString();

final _hexEscape = RegExp(r'\\x([0-9a-fA-F]{2})');
final _sessionTokenAssignment = RegExp(
  r'''_sessionTmpToken\s*=\s*["']((?:\\x[0-9a-fA-F]{2})+)["']''',
);

/// Turns `\x57\x5a` into `WZ`.
String zteDecodeHexEscapes(String escaped) => escaped.replaceAllMapped(
  _hexEscape,
  (m) => String.fromCharCode(int.parse(m[1]!, radix: 16)),
);

/// Finds `_sessionTmpToken = "\x..\x.."` in a page and decodes it. Returns
/// null when the page carries no token.
String? zteExtractSessionToken(String html) {
  final match = _sessionTokenAssignment.firstMatch(html);
  return match == null ? null : zteDecodeHexEscapes(match[1]!);
}

/// The login token is the text of the first child of the XML root.
String? zteParseLoginToken(String body) {
  try {
    final root = XmlDocument.parse(body).rootElement;
    for (final child in root.children) {
      final text = (child is XmlElement ? child.innerText : child.value ?? '')
          .trim();
      if (text.isNotEmpty) return text;
    }
  } on XmlException {
    return null;
  }
  return null;
}

/// A parsed `ajax_response_xml_root` document.
class ZteXml {
  const ZteXml({
    required this.status,
    required this.objects,
    required this.values,
  });

  /// `IF_*` elements, for example `IF_ERRORSTR`.
  final Map<String, String> status;

  /// One entry per `OBJ_*` element: its `Instance` blocks as name/value maps.
  final Map<String, List<Map<String, String>>> objects;

  /// Any other direct child element, for example `_InstID`.
  final Map<String, String> values;

  String get errorStr => status['IF_ERRORSTR'] ?? '';
  bool get ok => errorStr == 'SUCC';

  /// Every instance of every object, in document order.
  Iterable<Map<String, String>> get allInstances =>
      objects.values.expand((instances) => instances);

  /// Returns null when [body] is not such a document (for example when the
  /// router answered with its login page instead).
  static ZteXml? tryParse(String body) {
    if (!body.trimLeft().startsWith('<')) return null;
    final XmlElement root;
    try {
      root = XmlDocument.parse(body).rootElement;
    } on XmlException {
      return null;
    }
    if (root.name.local != 'ajax_response_xml_root') return null;

    final status = <String, String>{};
    final objects = <String, List<Map<String, String>>>{};
    final values = <String, String>{};
    for (final element in root.childElements) {
      final name = element.name.local;
      if (name.startsWith('OBJ_')) {
        objects[name] = [
          for (final instance in element.childElements)
            if (instance.name.local == 'Instance') _parseInstance(instance),
        ];
      } else if (name.startsWith('IF_')) {
        status[name] = element.innerText.trim();
      } else {
        values[name] = element.innerText.trim();
      }
    }
    return ZteXml(status: status, objects: objects, values: values);
  }

  /// `<ParaName>X</ParaName><ParaValue>Y</ParaValue>` pairs -> `{X: Y}`.
  static Map<String, String> _parseInstance(XmlElement instance) {
    final map = <String, String>{};
    String? pending;
    for (final element in instance.childElements) {
      switch (element.name.local) {
        case 'ParaName':
          pending = element.innerText.trim();
        case 'ParaValue':
          if (pending != null) map[pending] = element.innerText.trim();
          pending = null;
      }
    }
    return map;
  }
}

/// One MAC filter rule on the router.
class ZteMacRule {
  const ZteMacRule({
    required this.instId,
    required this.name,
    required this.mac,
    required this.type,
    required this.protocol,
  });

  final String instId;
  final String name;
  final String mac;
  final String type;
  final String protocol;

  /// Only rules created by Naptime may ever be deleted.
  bool get isNaptime => name.startsWith(ZteF1611aClient.rulePrefix);

  static ZteMacRule? fromInstance(Map<String, String> instance) {
    final mac = instance['SrcMacAddr'];
    final instId = instance['_InstID'];
    if (mac == null || instId == null || instId.isEmpty || !isValidMac(mac)) {
      return null;
    }
    return ZteMacRule(
      instId: instId,
      name: instance['Name'] ?? '',
      mac: normalizeMac(mac),
      type: instance['Type'] ?? 'Route',
      protocol: instance['Protocol'] ?? 'ALL',
    );
  }
}

/// Global filter switches.
class ZteFilterState {
  const ZteFilterState({
    required this.macFilterEnable,
    required this.macFilterTarget,
    this.urlFilterEnable,
    this.urlFilterTarget,
  });

  final String macFilterEnable;
  final String macFilterTarget;
  final String? urlFilterEnable;
  final String? urlFilterTarget;

  bool get enabled => macFilterEnable == '1';

  /// Black List mode: listed MACs are dropped, everything else passes.
  bool get isBlacklist => macFilterTarget == ZteF1611aClient.blacklistTarget;
}

/// Builds `naptime:<label>`: ASCII only, no spaces, at most
/// [ZteF1611aClient.maxRuleNameLength] characters.
String zteRuleName(String? label, String mac) {
  final cleaned = (label ?? '')
      .replaceAll(RegExp(r'[^A-Za-z0-9_.-]+'), '_')
      .replaceAll(RegExp(r'^_+|_+$'), '');
  final base = cleaned.isEmpty
      ? normalizeMac(mac).replaceAll(':', '')
      : cleaned;
  const max =
      ZteF1611aClient.maxRuleNameLength - ZteF1611aClient.rulePrefix.length;
  final short = base.length > max ? base.substring(0, max) : base;
  return '${ZteF1611aClient.rulePrefix}$short';
}

class _SessionExpired implements Exception {
  const _SessionExpired();
}

// ---------------------------------------------------------------------------
// Client
// ---------------------------------------------------------------------------

/// Client for the ZTE F1611A ONT web interface.
///
/// The router has no timed bans. A block is a MAC filter rule that drops the
/// device's traffic until the rule is deleted again, so the app has to remove
/// it when the nap is over.
///
/// Safety rules enforced here, not in the UI:
/// - the MAC filter is only ever used in Black List mode (`Discard`); a
///   router found in any other mode is left untouched;
/// - only rules whose name starts with `naptime:` are deleted;
/// - the device running the app is never blocked.
class ZteF1611aClient implements RouterClient {
  ZteF1611aClient({
    required String host,
    http.Client? httpClient,
    Future<Set<String>> Function()? localAddresses,
    this.requestTimeout = const Duration(seconds: 10),
  }) : host = host.trim(),
       _http = httpClient ?? _defaultHttpClient(),
       _localAddresses = localAddresses ?? systemLocalAddresses;

  static const rulePrefix = 'naptime:';

  /// Conservative limit for the rule name field.
  static const maxRuleNameLength = 32;

  /// The only MAC filter mode this client ever sends or accepts.
  static const blacklistTarget = 'Discard';

  static const _wifiClientsTag = 'wlan_homepage_lua.lua';
  static const _wiredClientsTag = 'accessdev_homepage_lua.lua';
  static const _filterGlobalTag = 'firewall_filterglobal_lua.lua';
  static const _macFilterTag = 'firewall_macfilterv3_lua.lua';
  static const _filterPage = 'filterCriteria';
  static const _homePage = 'homePage';

  final String host;
  final Duration requestTimeout;
  final http.Client _http;
  final Future<Set<String>> Function() _localAddresses;

  final _cookies = <String, String>{};
  String? _username;
  String? _password;

  /// The menu page the router last served. It only answers data requests
  /// that belong to that page; anything else gets `SessionTimeout`.
  String? _currentPage;

  /// Set at login when the router wants writes signed (`IntegCheck`).
  ZteRsaPublicKey? _checkKey;

  static http.Client _defaultHttpClient() =>
      IOClient(HttpClient()..connectionTimeout = const Duration(seconds: 6));

  @override
  RouterCapabilities get capabilities => const RouterCapabilities(
    routerExpiresBlocks: false,
    blocksWifiAssociation: false,
  );

  // -- session --------------------------------------------------------------

  @override
  Future<void> login(String username, String password) async {
    _cookies
      ..clear()
      ..['_TESTCOOKIESUPPORT'] = '1';
    _currentPage = null;

    _checkKey = null;

    // The login page tells us whether writes have to be signed, and with
    // which public key. Older pages also carry the session token inline.
    final page = await _get(const {});
    if (zteExtractIntegCheck(page) ?? false) {
      _checkKey = zteExtractPublicKey(page);
    }
    final sessionToken =
        zteExtractSessionToken(page) ?? await _fetchLoginSessionToken();

    final tokenBody = await _get({'_type': 'loginData', '_tag': 'login_token'});
    final loginToken = zteParseLoginToken(tokenBody);
    if (loginToken == null) {
      throw const RouterException('Router did not return a login token.');
    }

    final body = await _post(
      {'_type': 'loginData', '_tag': 'login_entry'},
      {
        // Same field order as the router's own login form.
        'action': 'login',
        'Password': zteHashPassword(password, loginToken),
        'Username': username,
        '_sessionTOKEN': sessionToken,
      },
    );

    final json = _loginJson(body);
    _throwIfLocked(json);
    final error = _plainText(json['loginErrMsg']);
    if (error.isNotEmpty) throw RouterAuthException(error);
    if (json['login_need_refresh'] == false) {
      throw const RouterAuthException('Wrong username or password.');
    }

    _username = username;
    _password = password;
  }

  /// The login form's session token: the page asks for it with a GET on the
  /// login endpoint, which also reports a running lockout.
  Future<String> _fetchLoginSessionToken() async {
    final json = _loginJson(
      await _get({'_type': 'loginData', '_tag': 'login_entry'}),
    );
    _throwIfLocked(json);
    final token = json['sess_token'];
    if (token is! String || token.isEmpty) {
      throw const RouterException('Router did not return a session token.');
    }
    return token;
  }

  static Map<Object?, Object?> _loginJson(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map) return json;
    } on FormatException {
      // Fall through.
    }
    throw const RouterException('Unexpected login response from the router.');
  }

  static void _throwIfLocked(Map<Object?, Object?> json) {
    final locked = num.tryParse('${json['lockingTime'] ?? ''}') ?? 0;
    if (locked > 0) {
      throw RouterAuthException('Locked, retry in ${locked.ceil()}s');
    }
  }

  @override
  void close() {
    _checkKey = null;
    _cookies.clear();
    _username = null;
    _password = null;
    _http.close();
  }

  // -- reads ----------------------------------------------------------------

  /// WiFi and wired clients currently known to the router.
  @override
  Future<List<RouterDevice>> listDevices() async {
    final wifi = await _data(_wifiClientsTag, page: _homePage);
    final wired = await _data(_wiredClientsTag, page: _homePage);
    Set<String> localIps;
    try {
      localIps = await _localAddresses();
    } catch (_) {
      localIps = const {};
    }

    final devices = <String, RouterDevice>{};
    void add(Map<String, String> instance, {required bool isWired}) {
      final rawMac = instance['MACAddress'];
      if (rawMac == null || !isValidMac(rawMac)) return;
      final mac = normalizeMac(rawMac);
      final ip = instance['IPAddress'];
      final port = instance['AliasName'];
      devices[mac] = RouterDevice(
        mac: mac,
        hostname: cleanHostname(instance['HostName']),
        ip: ip == null || ip.isEmpty ? null : ip,
        online: true,
        wired: isWired,
        port: isWired && port != null && port.isNotEmpty ? port : null,
        isCurrentClient:
            (ip != null && localIps.contains(ip)) || _flaggedCurrent(instance),
      );
    }

    for (final instance in wifi.allInstances) {
      add(instance, isWired: false);
    }
    for (final instance in wired.allInstances) {
      add(instance, isWired: true);
    }
    return devices.values.toList();
  }

  /// MACs blocked by rules that Naptime created.
  @override
  Future<Set<String>> listBlocked() async => {
    for (final rule in await readRules())
      if (rule.isNaptime) rule.mac,
  };

  Future<List<ZteMacRule>> readRules() async {
    final xml = await _data(_macFilterTag, page: _filterPage);
    return [
      for (final instance in xml.allInstances)
        ?ZteMacRule.fromInstance(instance),
    ];
  }

  Future<ZteFilterState> readFilterState() async {
    final xml = await _data(_filterGlobalTag, page: _filterPage);
    for (final instance in xml.allInstances) {
      final enable = instance['MacFilterEnable'];
      final target = instance['MacFilterTarget'];
      if (enable != null && target != null) {
        return ZteFilterState(
          macFilterEnable: enable,
          macFilterTarget: target,
          urlFilterEnable: instance['UrlFilterEnable'],
          urlFilterTarget: instance['UrlFilterTarget'],
        );
      }
    }
    throw const RouterException('Could not read the MAC filter settings.');
  }

  // -- writes ---------------------------------------------------------------

  /// Adds a `naptime:` MAC filter rule for [mac]. [duration] is ignored: the
  /// rule stays until [unblock] removes it.
  @override
  Future<String?> block(String mac, {Duration? duration, String? label}) async {
    final target = normalizeMac(mac);
    if (!isValidMac(target)) {
      throw const RouterException('Not a valid MAC address.');
    }

    for (final device in await listDevices()) {
      if (device.mac == target && device.isCurrentClient) {
        throw const RouterSafetyException(
          'Refusing to block the device Naptime is running on.',
        );
      }
    }

    final state = await _requireBlacklist();

    final rules = await readRules();
    for (final rule in rules) {
      if (rule.mac != target) continue;
      if (!rule.isNaptime) {
        throw const RouterSafetyException(
          'This device is already blocked by a rule that Naptime did not '
          'create. Naptime will not touch it.',
        );
      }
      if (!state.enabled) await _enableFilter(state);
      return rule.instId;
    }

    // Enable first: if that cannot be confirmed, no rule is left behind.
    if (!state.enabled) await _enableFilter(state);

    final name = zteRuleName(label, target);
    await _write(_macFilterTag, {
      'IF_ACTION': 'Apply',
      '_InstID': '-1',
      'SrcMacAddr': target,
      'Protocol': 'ALL',
      'Name': name,
      'Type': 'Route',
      'select_protocol': 'ALL',
      'Btn_apply_MACFilter': '',
      'Btn_cancel_MACFilter': '',
    });

    for (final rule in await readRules()) {
      if (rule.mac == target && rule.isNaptime) return rule.instId;
    }
    throw const RouterException(
      'The router did not keep the block rule. The device is not blocked.',
    );
  }

  /// Deletes every `naptime:` rule for [mac]. Rules with any other name are
  /// never touched.
  @override
  Future<void> unblock(String mac) async {
    final target = normalizeMac(mac);
    await _requireBlacklist();

    // Instance ids can shift after a delete, so re-read every time.
    for (var attempt = 0; attempt < 5; attempt++) {
      final rule = (await readRules())
          .where((r) => r.mac == target && r.isNaptime)
          .firstOrNull;
      if (rule == null) return;
      await _deleteRule(rule);
    }
    throw const RouterException(
      'The router did not remove the block rule. The device may still be '
      'blocked.',
    );
  }

  Future<void> _deleteRule(ZteMacRule rule) async {
    if (!rule.isNaptime) {
      throw const RouterSafetyException(
        'Refusing to delete a rule that Naptime did not create.',
      );
    }
    await _write(_macFilterTag, {
      'IF_ACTION': 'Delete',
      '_InstID': rule.instId,
      'SrcMacAddr': rule.mac,
      'Protocol': rule.protocol,
      'Name': rule.name,
      'Type': rule.type,
      'select_protocol': rule.protocol,
      'Btn_apply_MACFilter': '',
      'Btn_cancel_MACFilter': '',
    });
  }

  Future<ZteFilterState> _requireBlacklist() async {
    final state = await readFilterState();
    if (!state.isBlacklist) {
      throw const RouterSafetyException(
        'The router MAC filter is not in Black List mode. Naptime will not '
        'change it: White List mode can lock every device out, including '
        'this one. Switch the filter to Black List in the router settings '
        'first.',
      );
    }
    return state;
  }

  /// Turns the MAC filter on in Black List mode and confirms it by reading
  /// the setting back.
  Future<void> _enableFilter(ZteFilterState current) async {
    final urlEnable = current.urlFilterEnable;
    final urlTarget = current.urlFilterTarget;
    if (urlEnable == null || urlTarget == null) {
      throw const RouterException(
        'Could not read the current URL filter settings, so the MAC filter '
        'was not enabled. Enable it in the router settings (Black List).',
      );
    }
    await _write(_filterGlobalTag, {
      'IF_ACTION': 'Apply',
      '_InstID': 'IGD',
      'MacFilterEnable': '1',
      'MacFilterTarget': blacklistTarget,
      'UrlFilterEnable': urlEnable,
      'UrlFilterTarget': urlTarget,
    });

    final after = await readFilterState();
    if (!after.enabled || !after.isBlacklist) {
      throw const RouterException(
        'The router did not enable the MAC filter. The device is not '
        'blocked. Enable the filter in the router settings (Black List).',
      );
    }
  }

  // -- transport ------------------------------------------------------------

  /// Runs [operation]; when the session turns out to be expired, logs in
  /// again once and retries.
  Future<T> _withSession<T>(Future<T> Function() operation) async {
    try {
      return await operation();
    } on _SessionExpired {
      final username = _username;
      final password = _password;
      if (username == null || password == null) {
        throw const RouterAuthException('Not logged in.');
      }
      await login(username, password);
      try {
        return await operation();
      } on _SessionExpired {
        throw const RouterException(
          'The router session was lost. Another admin session may be open.',
        );
      }
    }
  }

  Future<ZteXml> _data(String tag, {required String page}) =>
      _withSession(() async {
        if (_currentPage != page) await _openPage(page);
        return _parse(await _get({'_type': 'menuData', '_tag': tag}));
      });

  /// POSTs [fields] with a session token fetched immediately before.
  Future<ZteXml> _write(String tag, Map<String, String> fields) {
    final target = fields['MacFilterTarget'];
    if (target != null && target != blacklistTarget) {
      throw StateError('MacFilterTarget must always be $blacklistTarget');
    }
    return _withSession(() async {
      final token = zteExtractSessionToken(await _openPage(_filterPage));
      if (token == null) throw const _SessionExpired();
      final body = await _post(
        {'_type': 'menuData', '_tag': tag},
        {...fields, '_sessionTOKEN': token},
        signed: true,
      );
      return _parse(body);
    });
  }

  Future<String> _openPage(String page) async {
    _currentPage = null;
    final body = await _get({
      '_type': 'menuView',
      '_tag': page,
      'Menu3Location': '0',
    });
    _currentPage = page;
    return body;
  }

  ZteXml _parse(String body) {
    final xml = ZteXml.tryParse(body);
    if (xml == null) throw const _SessionExpired();
    if (!xml.ok) {
      final error = xml.errorStr.toLowerCase();
      if (error.contains('session') || error.contains('timeout')) {
        throw const _SessionExpired();
      }
      throw RouterException(
        'Router rejected the request (${_plainText(xml.errorStr)}).',
      );
    }
    return xml;
  }

  Uri _uri(Map<String, String> query) => Uri(
    scheme: 'http',
    host: host,
    path: '/',
    queryParameters: query.isEmpty ? null : query,
  );

  Map<String, String> get _headers => {
    'Referer': 'http://$host/',
    'X-Requested-With': 'XMLHttpRequest',
    if (_cookies.isNotEmpty)
      'Cookie': _cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
  };

  Future<String> _get(Map<String, String> query) =>
      _send(() => _http.get(_uri(query), headers: _headers));

  /// POSTs [form]. With [signed] the body gets the router's integrity header
  /// when the router asked for it at login.
  Future<String> _post(
    Map<String, String> query,
    Map<String, String> form, {
    bool signed = false,
  }) {
    final body = zteEncodeForm(form);
    final key = signed ? _checkKey : null;
    final headers = {
      ..._headers,
      'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
      if (key != null) 'Check': zteCheckHeader(key, body),
    };
    return _send(() => _http.post(_uri(query), headers: headers, body: body));
  }

  Future<String> _send(Future<http.Response> Function() request) async {
    final http.Response response;
    try {
      response = await request().timeout(requestTimeout);
    } on TimeoutException {
      throw const RouterException('Router did not respond in time.');
    } on SocketException {
      throw const RouterException('Cannot reach the router.');
    } on http.ClientException {
      throw const RouterException('Cannot reach the router.');
    }
    _storeCookies(response);
    if (response.statusCode != 200) {
      throw RouterException('Router returned HTTP ${response.statusCode}.');
    }
    return response.body;
  }

  void _storeCookies(http.Response response) {
    for (final header
        in response.headersSplitValues['set-cookie'] ?? const []) {
      final pair = header.split(';').first;
      final eq = pair.indexOf('=');
      if (eq <= 0) continue;
      _cookies[pair.substring(0, eq).trim()] = pair.substring(eq + 1).trim();
    }
  }

  static bool _flaggedCurrent(Map<String, String> instance) {
    for (final entry in instance.entries) {
      if (!entry.key.toLowerCase().contains('current')) continue;
      final value = entry.value.toLowerCase();
      if (value == '1' || value == 'true' || value == 'yes') return true;
    }
    return false;
  }

  /// Router-supplied text, stripped of markup and kept short.
  static String _plainText(Object? raw) {
    if (raw is! String) return '';
    final text = raw.replaceAll(RegExp(r'<[^>]*>'), '').trim();
    return text.length > 120 ? '${text.substring(0, 120)}…' : text;
  }
}

/// IPv4/IPv6 addresses of this machine, used to recognise it in the router's
/// device list.
Future<Set<String>> systemLocalAddresses() async {
  final interfaces = await NetworkInterface.list(includeLoopback: false);
  return {
    for (final interface in interfaces)
      for (final address in interface.addresses) address.address,
  };
}
