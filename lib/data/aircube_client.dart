import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'models.dart';
import 'router_client.dart';

export 'router_client.dart';

/// Self-signed certificates are accepted for the configured router only.
bool acceptBadCertificateFor(String configuredHost, String actualHost) =>
    configuredHost.isNotEmpty &&
    actualHost.toLowerCase() == configuredHost.toLowerCase();

/// Builds an HTTP client that tolerates the router's self-signed certificate
/// and nothing else.
http.Client createRouterHttpClient(String routerIp) {
  final inner = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..badCertificateCallback = (X509Certificate cert, String host, int port) =>
        acceptBadCertificateFor(routerIp, host);
  return IOClient(inner);
}

/// ubus JSON-RPC client for the Ubiquiti airCube.
///
/// Only read calls and the in-memory hostapd `del_client` ban are used. No
/// persistent router configuration is ever touched.
class AircubeClient implements RouterClient {
  AircubeClient({
    required String routerIp,
    http.Client? httpClient,
    this.hostapdObject = 'hostapd.wlan0',
    this.requestTimeout = const Duration(seconds: 10),
  }) : routerIp = routerIp.trim(),
       _http = httpClient ?? createRouterHttpClient(routerIp.trim());

  static const _nullSession = '00000000000000000000000000000000';
  static const _accessDeniedRpcCode = -32002;
  static const _permissionDeniedCode = 6;

  final String routerIp;
  final String hostapdObject;
  final Duration requestTimeout;
  final http.Client _http;

  String _sid = _nullSession;
  String? _username;
  String? _password;
  int _nextId = 1;

  Uri get _endpoint => Uri(scheme: 'https', host: routerIp, path: '/ubus');

  @override
  Future<void> login(String username, String password) async {
    final result = await _rawCall(_nullSession, 'session', 'login', {
      'username': username,
      'password': password,
    });
    if (result.sessionExpired) {
      throw const RouterAuthException('Wrong username or password.');
    }
    final sid = result.data?['ubus_rpc_session'];
    if (sid is! String || sid.isEmpty) {
      throw const RouterException('Router did not return a session.');
    }
    _sid = sid;
    _username = username;
    _password = password;
  }

  Future<List<DhcpLease>> fetchLeases() async {
    final data = await _call('ubnt', 'stats', const {});
    final results = data?['results'];
    final dhcp = results is Map ? results['dhcp'] : null;
    final leases = dhcp is Map ? dhcp['lease'] : null;
    if (leases is! List) return const [];
    return [for (final entry in leases) ?DhcpLease.fromJson(entry)];
  }

  Future<Set<String>> fetchOnlineMacs() async {
    final data = await _call(hostapdObject, 'get_clients', const {});
    return _parseMacs(data?['clients']);
  }

  Future<Set<String>> fetchBannedMacs() async {
    final data = await _call(hostapdObject, 'list_bans', const {});
    return _parseMacs(data?['clients']);
  }

  Future<void> banClient(String mac, Duration duration) async {
    final ms = duration.inMilliseconds < 1 ? 1 : duration.inMilliseconds;
    await _call(hostapdObject, 'del_client', {
      'addr': normalizeMac(mac),
      'reason': 5,
      'deauth': true,
      'ban_time': ms,
    });
  }

  /// A 1 ms ban replaces the running one and expires immediately.
  Future<void> unbanClient(String mac) =>
      banClient(mac, const Duration(milliseconds: 1));

  // -- RouterClient ---------------------------------------------------------

  /// hostapd expires the ban itself and kicks the client off the WiFi.
  @override
  RouterCapabilities get capabilities => const RouterCapabilities(
    routerExpiresBlocks: true,
    blocksWifiAssociation: true,
  );

  /// DHCP leases merged with the clients currently associated to the WiFi.
  @override
  Future<List<RouterDevice>> listDevices() async {
    final results = await Future.wait<Object>([
      fetchLeases(),
      fetchOnlineMacs(),
    ]);
    final leases = results[0] as List<DhcpLease>;
    final online = results[1] as Set<String>;
    final leased = {for (final l in leases) l.mac};
    return [
      for (final l in leases)
        RouterDevice(
          mac: l.mac,
          hostname: l.hostname,
          ip: l.ip,
          online: online.contains(l.mac),
        ),
      for (final mac in online)
        if (!leased.contains(mac)) RouterDevice(mac: mac, online: true),
    ];
  }

  @override
  Future<String?> block(String mac, {Duration? duration, String? label}) async {
    if (duration == null) throw ArgumentError.notNull('duration');
    await banClient(mac, duration);
    return null;
  }

  @override
  Future<void> unblock(String mac) => unbanClient(mac);

  @override
  Future<Set<String>> listBlocked() => fetchBannedMacs();

  @override
  void close() {
    _sid = _nullSession;
    _username = null;
    _password = null;
    _http.close();
  }

  /// Accepts a map keyed by MAC, a list of MAC strings, or a list of objects
  /// carrying the MAC in `addr` / `mac`.
  static Set<String> _parseMacs(Object? raw) {
    final macs = <String>{};
    if (raw is Map) {
      for (final key in raw.keys) {
        if (key is String) macs.add(normalizeMac(key));
      }
    } else if (raw is List) {
      for (final entry in raw) {
        if (entry is String) {
          macs.add(normalizeMac(entry));
        } else if (entry is Map) {
          final addr = entry['addr'] ?? entry['mac'];
          if (addr is String) macs.add(normalizeMac(addr));
        }
      }
    }
    return macs;
  }

  /// Authenticated call. On an expired session it logs in again once and
  /// retries.
  Future<Map<String, dynamic>?> _call(
    String object,
    String method,
    Map<String, dynamic> args,
  ) async {
    var result = await _rawCall(_sid, object, method, args);
    if (result.sessionExpired) {
      final username = _username;
      final password = _password;
      if (username == null || password == null) {
        throw const RouterAuthException('Not logged in.');
      }
      await login(username, password);
      result = await _rawCall(_sid, object, method, args);
      if (result.sessionExpired) {
        throw const RouterAuthException('Router denied access.');
      }
    }
    if (result.code != 0) {
      throw RouterException(
        'Router call $object.$method failed (code ${result.code}).',
      );
    }
    return result.data;
  }

  Future<_UbusResult> _rawCall(
    String sid,
    String object,
    String method,
    Map<String, dynamic> args,
  ) async {
    final body = jsonEncode({
      'jsonrpc': '2.0',
      'id': _nextId++,
      'method': 'call',
      'params': [sid, object, method, args],
    });

    final http.Response response;
    try {
      response = await _http
          .post(
            _endpoint,
            headers: const {'Content-Type': 'application/json'},
            body: body,
          )
          .timeout(requestTimeout);
    } on TimeoutException {
      throw const RouterException('Router did not respond in time.');
    } on HandshakeException {
      throw const RouterException('TLS handshake with the router failed.');
    } on SocketException {
      throw const RouterException('Cannot reach the router.');
    } on http.ClientException {
      throw const RouterException('Cannot reach the router.');
    }

    if (response.statusCode != 200) {
      throw RouterException('Router returned HTTP ${response.statusCode}.');
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const RouterException('Router returned an invalid response.');
    }
    if (decoded is! Map) {
      throw const RouterException('Router returned an invalid response.');
    }

    final error = decoded['error'];
    if (error is Map) {
      if (error['code'] == _accessDeniedRpcCode) {
        return const _UbusResult.expired();
      }
      throw RouterException('Router error (code ${error['code']}).');
    }

    final result = decoded['result'];
    if (result is! List || result.isEmpty || result.first is! int) {
      throw const RouterException('Router returned an invalid response.');
    }
    final code = result.first as int;
    if (code == _permissionDeniedCode) return const _UbusResult.expired();
    final data = result.length > 1 && result[1] is Map
        ? Map<String, dynamic>.from(result[1] as Map)
        : null;
    return _UbusResult(code, data);
  }
}

class _UbusResult {
  const _UbusResult(this.code, this.data) : sessionExpired = false;
  const _UbusResult.expired() : code = 6, data = null, sessionExpired = true;

  final int code;
  final Map<String, dynamic>? data;
  final bool sessionExpired;
}
