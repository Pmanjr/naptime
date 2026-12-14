// Live smoke test of ZteF1611aClient against a real ZTE F1611A.
//
// It blocks ONE device for a short time and removes the block again, so only
// run it on your own router. Everything comes from environment variables;
// nothing is written to disk and no secret is ever printed.
//
//   NAPTIME_HOST       router address          (default 192.168.1.1)
//   NAPTIME_USER       admin user name         (default admin)
//   NAPTIME_PASS       admin password          (required)
//   NAPTIME_TARGET     part of the hostname of the device to block (required)
//   NAPTIME_SECONDS    how long to block       (default 60)
//   NAPTIME_LIST_ONLY  set to 1 to log in, list devices and stop (read-only)
//   NAPTIME_PROBE      set to 1 to log in and report how the router answers
//                      a few read-only requests (for diagnosing firmware
//                      differences); nothing is changed
//
// Run with:  dart run tool/zte_smoke.dart   (or tool/zte_smoke.ps1)
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:naptime/data/router_client.dart';
import 'package:naptime/data/zte_f1611a_client.dart';

const _label = 'smoketest';
const _ruleName = '${ZteF1611aClient.rulePrefix}$_label';
const _pollInterval = Duration(seconds: 10);

/// Passes requests through untouched and takes notes: how often we logged in,
/// how many writes were sent, and which FIELD NAMES the router uses. Values
/// are never kept, apart from a few harmless status fields.
class _Probe extends http.BaseClient {
  final http.Client _inner = IOClient(
    HttpClient()..connectionTimeout = const Duration(seconds: 6),
  );

  int logins = 0;
  int writes = 0;

  /// Every cookie the router has set so far, so that [fetch] runs inside the
  /// client's session. Never printed.
  final _jar = <String, String>{'_TESTCOOKIESUPPORT': '1'};

  /// Cookie names set by the last login response, and whether the session
  /// cookie got a new value there.
  List<String> loginCookieNames = [];
  bool loginChangedSid = false;

  static final _setCookie = RegExp(r'(?:^|,)\s*([A-Za-z0-9_]+)=([^;,]*)');

  List<String> _storeCookies(Map<String, String> headers) {
    final names = <String>[];
    for (final m in _setCookie.allMatches(headers['set-cookie'] ?? '')) {
      _jar[m[1]!] = m[2]!;
      names.add(m[1]!);
    }
    return names;
  }

  /// Key -> value type of the last login response.
  Map<String, String> loginShape = {};

  /// `_tag` -> OBJ name -> (instances, field names).
  final shapes = <String, Map<String, (int, Set<String>)>>{};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final query = request.url.queryParameters;
    final tag = query['_tag'] ?? '';
    final isLogin = tag == 'login_entry' && request.method == 'POST';
    if (request.method == 'POST' && !isLogin) writes++;

    final response = await _inner.send(request);
    final bytes = await response.stream.toBytes();
    final body = utf8.decode(bytes, allowMalformed: true);
    final sidBefore = _jar['SID'];
    final cookieNames = _storeCookies(response.headers);

    if (isLogin) {
      logins++;
      loginCookieNames = cookieNames;
      loginChangedSid = _jar['SID'] != sidBefore;
      loginShape = _jsonShape(body);
    } else if (query['_type'] == 'menuData') {
      final xml = ZteXml.tryParse(body);
      if (xml != null) {
        shapes[tag] = {
          for (final e in xml.objects.entries)
            e.key: (e.value.length, {for (final i in e.value) ...i.keys}),
        };
      }
    }

    return http.StreamedResponse(
      Stream.value(bytes),
      response.statusCode,
      contentLength: bytes.length,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      reasonPhrase: response.reasonPhrase,
    );
  }

  /// Describes a JSON object by key and value type. Only values that cannot
  /// be secret (booleans, small numbers) are shown.
  static Map<String, String> _jsonShape(String body) {
    final Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException {
      return {'<not JSON>': '${body.length} chars'};
    }
    if (json is! Map) return {'<not an object>': json.runtimeType.toString()};
    return {
      for (final e in json.entries)
        '${e.key}': switch (e.value) {
          final bool b => 'bool = $b',
          final num n => 'number = $n',
          final String s => s.isEmpty ? 'string, empty' : 'string, non-empty',
          null => 'null',
          final List<Object?> l => 'list of ${l.length}',
          _ => 'object',
        },
    };
  }

  /// A read-only GET inside the client's session, described without showing
  /// any value: what kind of document came back and how it is structured.
  Future<String> fetch(String host, Map<String, String> query) async {
    final uri = Uri(
      scheme: 'http',
      host: host,
      path: '/',
      queryParameters: query.isEmpty ? null : query,
    );
    final http.Response response;
    try {
      response = await _inner
          .get(
            uri,
            headers: {
              'Referer': 'http://$host/',
              'X-Requested-With': 'XMLHttpRequest',
              'Cookie': _jar.entries
                  .map((e) => '${e.key}=${e.value}')
                  .join('; '),
            },
          )
          .timeout(const Duration(seconds: 10));
    } catch (e) {
      return 'request failed (${e.runtimeType})';
    }
    _storeCookies(response.headers);
    var validUtf8 = true;
    try {
      utf8.decode(response.bodyBytes);
    } on FormatException {
      validUtf8 = false;
    }
    final body = utf8.decode(response.bodyBytes, allowMalformed: true);
    lastBody = body;
    if (!validUtf8) {
      return 'HTTP ${response.statusCode}  NOT VALID UTF-8  '
          '${body.length} chars  login page: '
          '${body.contains('Frm_Password') ? 'yes' : 'no'}  page token: '
          '${_hasToken(body)}';
    }
    final xml = ZteXml.tryParse(body);
    if (xml != null) {
      final objects = [
        for (final e in xml.objects.entries) '${e.key} x${e.value.length}',
      ];
      return 'XML  IF_ERRORSTR=${xml.errorStr}  '
          'objects: ${objects.isEmpty ? 'none' : objects.join(', ')}';
    }
    final kind = body.contains('Frm_Password')
        ? 'login page'
        : body.trimLeft().startsWith('<')
        ? 'HTML/other markup'
        : 'other';
    return 'HTTP ${response.statusCode}  $kind  ${body.length} chars  '
        'page token: ${_hasToken(body)}';
  }

  static String _hasToken(String body) {
    try {
      return zteExtractSessionToken(body) == null ? 'no' : 'yes';
    } on FormatException {
      return 'unreadable';
    }
  }

  /// Body of the last [fetch]; only inspected for names, never printed.
  String lastBody = '';

  @override
  void close() => _inner.close();
}

class _Abort implements Exception {
  const _Abort();
}

final _results = <(String, bool, String)>[];

void _step(String id, bool pass, String detail) {
  _results.add((id, pass, detail));
  stdout.writeln('[${pass ? 'PASS' : 'FAIL'}] $id  $detail');
}

void _info(String line) => stdout.writeln('       $line');

/// `aa:bb:cc:dd:ee:ff` -> `aa:bb:cc:xx:xx:xx`.
String _mask(String mac) {
  final parts = mac.split(':');
  if (parts.length != 6) return 'xx:xx:xx:xx:xx:xx';
  return [...parts.take(3), 'xx', 'xx', 'xx'].join(':');
}

/// Messages of our own exception types are written to be safe to show;
/// anything else is reduced to its type.
String _describe(Object error) => switch (error) {
  RouterAuthException(:final message) => 'auth: $message',
  RouterException(:final message) => message,
  _ => error.runtimeType.toString(),
};

String _filterLine(ZteFilterState s) =>
    'MacFilterEnable=${s.macFilterEnable} '
    'MacFilterTarget=${s.macFilterTarget} '
    'UrlFilterEnable=${s.urlFilterEnable ?? '<missing>'} '
    'UrlFilterTarget=${s.urlFilterTarget ?? '<missing>'}';

void _printShapes(_Probe probe, String tag) {
  final objects = probe.shapes[tag];
  if (objects == null) {
    _info('$tag: no XML seen');
    return;
  }
  for (final e in objects.entries) {
    final (count, keys) = e.value;
    _info(
      '$tag  ${e.key}  x$count  fields: ${(keys.toList()..sort()).join(', ')}',
    );
  }
}

/// Read-only diagnostics: which requests the router answers, and in which
/// order they have to be made.
Future<void> _probeReads(_Probe probe, String host) async {
  const dataTags = [
    'wlan_homepage_lua.lua',
    'accessdev_homepage_lua.lua',
    'firewall_filterglobal_lua.lua',
    'firewall_macfilterv3_lua.lua',
  ];
  Future<void> show(String label, Map<String, String> query) async =>
      _info('${label.padRight(46)} ${await probe.fetch(host, query)}');
  Future<void> data(String note) async {
    for (final tag in dataTags) {
      await show('$note menuData $tag', {'_type': 'menuData', '_tag': tag});
    }
  }

  stdout.writeln('Probe (read-only)');
  _info(
    'login response set cookies: '
    '${probe.loginCookieNames.isEmpty ? 'none' : probe.loginCookieNames.join(', ')}'
    '  (session cookie changed: ${probe.loginChangedSid ? 'yes' : 'no'})',
  );
  await data('before main page');
  await show('main page', const {});
  final main = probe.lastBody;
  final tags = {
    for (final m in RegExp(
      r'_type=([A-Za-z]+)&(?:amp;)?_tag=([A-Za-z0-9_.]+)',
    ).allMatches(main))
      '${m[1]}:${m[2]}',
  };
  _info('requests named in the main page: ${tags.join('  ')}');
  final menuIds = {
    for (final m in RegExp(
      r'''(?:id|menuPage|page|tag)\s*[=:]\s*["']([A-Za-z0-9_]{3,40})["']''',
    ).allMatches(main))
      if (RegExp(
        'home|wlan|wifi|lan|access|filter|firewall|secur|internet|local|'
        'topo|client|status|mac',
        caseSensitive: false,
      ).hasMatch(m[1]!))
        m[1]!,
  };
  _info('menu-like ids: ${menuIds.take(120).join('  ')}');

  await data('after main page');
  for (final page in const [
    'homePage',
    'statusMgr',
    'lanMgrIpv4',
    'localNetStatus',
    'wlanBasic',
    'filterCriteria',
  ]) {
    await show('menuView $page', {
      '_type': 'menuView',
      '_tag': page,
      'Menu3Location': '0',
    });
    await data('  after ');
  }
}

Future<void> main() async {
  final env = Platform.environment;
  final host = env['NAPTIME_HOST']?.trim().isNotEmpty == true
      ? env['NAPTIME_HOST']!.trim()
      : RouterType.zteF1611a.defaultHost;
  final user = env['NAPTIME_USER']?.isNotEmpty == true
      ? env['NAPTIME_USER']!
      : 'admin';
  final pass = env['NAPTIME_PASS'] ?? '';
  final targetName = (env['NAPTIME_TARGET'] ?? '').trim();
  final seconds = int.tryParse(env['NAPTIME_SECONDS'] ?? '') ?? 60;
  final listOnly = env['NAPTIME_LIST_ONLY'] == '1';
  final probeOnly = env['NAPTIME_PROBE'] == '1';

  if (pass.isEmpty) {
    stderr.writeln('NAPTIME_PASS is required.');
    exitCode = 64;
    return;
  }
  if (!listOnly && !probeOnly && targetName.isEmpty) {
    stderr.writeln('NAPTIME_TARGET is required (or set NAPTIME_LIST_ONLY=1).');
    exitCode = 64;
    return;
  }
  if (seconds < 10 || seconds > 3600) {
    stderr.writeln('NAPTIME_SECONDS must be between 10 and 3600.');
    exitCode = 64;
    return;
  }

  final probe = _Probe();
  final client = ZteF1611aClient(host: host, httpClient: probe);
  var loggedIn = false;
  var reLogins = 0;

  stdout.writeln('ZTE F1611A smoke test against $host');
  try {
    // -- a. login -----------------------------------------------------------
    try {
      await client.login(user, pass);
      loggedIn = true;
      _step('a login', true, 'logged in');
    } catch (e) {
      _step('a login', false, _describe(e));
    }
    _info('login response keys:');
    for (final e in probe.loginShape.entries) {
      _info('  ${e.key}: ${e.value}');
    }
    if (!loggedIn) throw const _Abort();
    if (probeOnly) {
      await _probeReads(probe, host);
      return;
    }

    // -- b. devices ---------------------------------------------------------
    final List<RouterDevice> devices;
    try {
      devices = await client.listDevices();
    } catch (e) {
      _step('b devices', false, _describe(e));
      throw const _Abort();
    }
    for (final d in devices) {
      _info(
        '${(d.hostname ?? '<no name>').padRight(28)} '
        '${(d.ip ?? '-').padRight(16)} ${_mask(d.mac)}  '
        '${d.wired ? 'wired ${d.port ?? ''}' : 'wifi'}'
        '${d.isCurrentClient ? '  <- this PC' : ''}',
      );
    }
    _printShapes(probe, 'wlan_homepage_lua.lua');
    _printShapes(probe, 'accessdev_homepage_lua.lua');
    final currentFields = {
      for (final objects in probe.shapes.values)
        for (final (_, keys) in objects.values)
          for (final key in keys)
            if (key.toLowerCase().contains('current')) key,
    };
    _info(
      'fields that look like a current-client flag: '
      '${currentFields.isEmpty ? 'none' : currentFields.join(', ')}',
    );
    _info(
      'own device recognised: '
      '${devices.any((d) => d.isCurrentClient) ? 'yes' : 'no'}',
    );

    if (listOnly) {
      _step('b devices', true, '${devices.length} devices listed (list only)');
      try {
        _info(_filterLine(await client.readFilterState()));
        _printShapes(probe, 'firewall_filterglobal_lua.lua');
      } catch (e) {
        _info('filter state: ${_describe(e)}');
      }
      return;
    }

    final matches = [
      for (final d in devices)
        if ((d.hostname ?? '').toLowerCase().contains(targetName.toLowerCase()))
          d,
    ];
    if (matches.length != 1) {
      _step(
        'b devices',
        false,
        '${matches.length} devices match the target name, need exactly 1',
      );
      throw const _Abort();
    }
    final target = matches.single;
    _step(
      'b devices',
      true,
      '${devices.length} devices, target ${target.hostname} ${_mask(target.mac)}',
    );

    // -- c. guards, d. filter state ------------------------------------------
    final ZteFilterState before;
    try {
      before = await client.readFilterState();
    } catch (e) {
      _step('d filter state', false, _describe(e));
      throw const _Abort();
    }
    _step('d filter state', true, _filterLine(before));
    _printShapes(probe, 'firewall_filterglobal_lua.lua');

    if (target.isCurrentClient) {
      _step('c guards', false, 'target is this PC, refusing');
      throw const _Abort();
    }
    if (!before.isBlacklist) {
      _step('c guards', false, 'MacFilterTarget is not Discard, refusing');
      throw const _Abort();
    }
    if (probe.writes != 0) {
      _step('c guards', false, '${probe.writes} writes sent before the block');
      throw const _Abort();
    }
    _step('c guards', true, 'not this PC, Black List mode, no writes so far');

    // -- e. block -----------------------------------------------------------
    final rulesBefore = await client.readRules();
    final idsBefore = {for (final r in rulesBefore) r.instId};
    _info(
      'rules before: ${rulesBefore.length} '
      '(${rulesBefore.where((r) => r.isNaptime).length} naptime)',
    );

    String? instId;
    try {
      instId = await client.block(
        target.mac,
        duration: Duration(seconds: seconds),
        label: _label,
      );
    } catch (e) {
      _step('e block', false, _describe(e));
      throw const _Abort();
    }
    final rulesAfter = await client.readRules();
    _printShapes(probe, 'firewall_macfilterv3_lua.lua');
    final ours = [
      for (final r in rulesAfter)
        if (r.name == _ruleName && r.mac == target.mac) r,
    ];
    final fresh = ours.where((r) => !idsBefore.contains(r.instId)).toList();
    final blocked = await client.listBlocked();
    _step(
      'e block',
      ours.length == 1 && fresh.length == 1 && blocked.contains(target.mac),
      '${ours.length} rule(s) named $_ruleName for the target, '
          '${fresh.length} new, id ${instId ?? '<none>'}, '
          'type ${ours.firstOrNull?.type}, protocol ${ours.firstOrNull?.protocol}',
    );

    final after = await client.readFilterState();
    _step(
      'e filter on',
      after.enabled && after.isBlacklist,
      '${_filterLine(after)}'
          '${before.enabled ? '' : '  (was off, Naptime switched it on)'}',
    );
    if (after.urlFilterEnable != before.urlFilterEnable ||
        after.urlFilterTarget != before.urlFilterTarget) {
      _step('e url filter', false, 'URL filter settings changed');
    }

    // -- f. wait ------------------------------------------------------------
    stdout.writeln('\n>>> Phone should have NO internet now ($seconds s)\n');
    final loginsBeforeWait = probe.logins;
    final end = DateTime.now().add(Duration(seconds: seconds));
    var polls = 0;
    var seen = 0;
    var pollErrors = 0;
    while (true) {
      final left = end.difference(DateTime.now());
      if (left <= Duration.zero) break;
      await Future<void>.delayed(left < _pollInterval ? left : _pollInterval);
      polls++;
      try {
        final present = (await client.listBlocked()).contains(target.mac);
        if (present) seen++;
        _info(
          'poll $polls: rule ${present ? 'present' : 'MISSING'}, '
          '${end.difference(DateTime.now()).inSeconds.clamp(0, seconds)} s left',
        );
      } catch (e) {
        pollErrors++;
        _info('poll $polls: ${_describe(e)}');
      }
    }
    reLogins = probe.logins - loginsBeforeWait;
    _step(
      'f wait',
      polls > 0 && seen == polls,
      'rule present in $seen of $polls polls, $pollErrors errors, '
          '$reLogins re-login(s)',
    );

    // -- g. expiry cleanup --------------------------------------------------
    // The app's start/resume cleanup ends in exactly this call for every
    // block whose time is up.
    try {
      await client.unblock(target.mac);
      final left = (await client.readRules())
          .where((r) => r.mac == target.mac && r.isNaptime)
          .length;
      _step(
        'g cleanup',
        left == 0,
        '$left naptime rule(s) left for the target',
      );
    } catch (e) {
      _step('g cleanup', false, _describe(e));
    }
    stdout.writeln('\n>>> Phone should have internet again\n');
  } on _Abort {
    stdout.writeln('Stopped early.');
  } catch (e) {
    _step('unexpected', false, _describe(e));
  } finally {
    // -- h. always remove the smoke test rule --------------------------------
    if (loggedIn && !listOnly && !probeOnly) {
      try {
        final leftovers = [
          for (final r in await client.readRules())
            if (r.name == _ruleName) r,
        ];
        for (final rule in leftovers) {
          await client.unblock(rule.mac);
        }
        final remaining = (await client.readRules())
            .where((r) => r.name == _ruleName)
            .length;
        final state = await client.readFilterState();
        _step(
          'h final cleanup',
          remaining == 0,
          '${leftovers.length} leftover rule(s) removed, $remaining remain; '
              '${_filterLine(state)}',
        );
      } catch (e) {
        _step('h final cleanup', false, _describe(e));
      }
    }
    client.close();
  }

  stdout.writeln('\nSummary');
  for (final (id, pass, _) in _results) {
    stdout.writeln('  ${pass ? 'PASS' : 'FAIL'}  $id');
  }
  stdout.writeln(
    '  logins: ${probe.logins} (re-logins during the wait: $reLogins), '
    'writes: ${probe.writes}',
  );
  exitCode = _results.every((r) => r.$2) ? 0 : 1;
}
