import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';

const defaultRouterIp = '192.168.2.1';

/// A ban issued by this app. The router only reports *which* MACs are banned,
/// so the end time is remembered locally.
class BanRecord {
  const BanRecord({required this.until, this.targetMac});

  final DateTime until;

  /// MAC of the watch target this ban belongs to, if any.
  final String? targetMac;

  Map<String, dynamic> toJson() => {
    'until': until.millisecondsSinceEpoch,
    'targetMac': targetMac,
  };

  static BanRecord? fromJson(Object? json) {
    if (json is! Map) return null;
    final until = json['until'];
    if (until is! int) return null;
    final target = json['targetMac'];
    return BanRecord(
      until: DateTime.fromMillisecondsSinceEpoch(until),
      targetMac: target is String ? target : null,
    );
  }
}

/// Non-secret local settings.
abstract interface class LocalStore {
  String get routerIp;
  Future<void> setRouterIp(String ip);

  bool get rememberMe;
  Future<void> setRememberMe(bool value);

  Map<String, String> get nicknames;
  Future<void> setNicknames(Map<String, String> value);

  List<WatchTarget> get targets;
  Future<void> setTargets(List<WatchTarget> value);

  Map<String, BanRecord> get bans;
  Future<void> setBans(Map<String, BanRecord> value);
}

class InMemoryLocalStore implements LocalStore {
  @override
  String routerIp = defaultRouterIp;
  @override
  bool rememberMe = false;
  @override
  Map<String, String> nicknames = {};
  @override
  List<WatchTarget> targets = [];
  @override
  Map<String, BanRecord> bans = {};

  @override
  Future<void> setRouterIp(String ip) async => routerIp = ip;
  @override
  Future<void> setRememberMe(bool value) async => rememberMe = value;
  @override
  Future<void> setNicknames(Map<String, String> value) async =>
      nicknames = Map.of(value);
  @override
  Future<void> setTargets(List<WatchTarget> value) async =>
      targets = List.of(value);
  @override
  Future<void> setBans(Map<String, BanRecord> value) async =>
      bans = Map.of(value);
}

class SharedPrefsLocalStore implements LocalStore {
  SharedPrefsLocalStore(this._prefs);

  static const _kRouterIp = 'router_ip';
  static const _kRemember = 'remember_me';
  static const _kNicknames = 'nicknames';
  static const _kTargets = 'targets';
  static const _kBans = 'bans';

  final SharedPreferences _prefs;

  Object? _decode(String key) {
    final raw = _prefs.getString(key);
    if (raw == null) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }

  @override
  String get routerIp => _prefs.getString(_kRouterIp) ?? defaultRouterIp;
  @override
  Future<void> setRouterIp(String ip) => _prefs.setString(_kRouterIp, ip);

  @override
  bool get rememberMe => _prefs.getBool(_kRemember) ?? false;
  @override
  Future<void> setRememberMe(bool value) => _prefs.setBool(_kRemember, value);

  @override
  Map<String, String> get nicknames {
    final json = _decode(_kNicknames);
    if (json is! Map) return {};
    return {
      for (final e in json.entries)
        if (e.key is String && e.value is String)
          e.key as String: e.value as String,
    };
  }

  @override
  Future<void> setNicknames(Map<String, String> value) =>
      _prefs.setString(_kNicknames, jsonEncode(value));

  @override
  List<WatchTarget> get targets {
    final json = _decode(_kTargets);
    if (json is! List) return [];
    return [for (final e in json) ?WatchTarget.fromJson(e)];
  }

  @override
  Future<void> setTargets(List<WatchTarget> value) => _prefs.setString(
    _kTargets,
    jsonEncode([for (final t in value) t.toJson()]),
  );

  @override
  Map<String, BanRecord> get bans {
    final json = _decode(_kBans);
    if (json is! Map) return {};
    return {
      for (final e in json.entries)
        if (e.key is String) e.key as String: ?BanRecord.fromJson(e.value),
    };
  }

  @override
  Future<void> setBans(Map<String, BanRecord> value) => _prefs.setString(
    _kBans,
    jsonEncode({for (final e in value.entries) e.key: e.value.toJson()}),
  );
}

typedef Credentials = ({String username, String password});

/// Secret storage for the router login.
abstract interface class CredentialStore {
  Future<Credentials?> read();
  Future<void> save(String username, String password);
  Future<void> clear();
}

class InMemoryCredentialStore implements CredentialStore {
  Credentials? _value;

  @override
  Future<Credentials?> read() async => _value;
  @override
  Future<void> save(String username, String password) async =>
      _value = (username: username, password: password);
  @override
  Future<void> clear() async => _value = null;
}

class SecureCredentialStore implements CredentialStore {
  SecureCredentialStore([this._storage = const FlutterSecureStorage()]);

  static const _kUser = 'router_username';
  static const _kPass = 'router_password';

  final FlutterSecureStorage _storage;

  @override
  Future<Credentials?> read() async {
    final username = await _storage.read(key: _kUser);
    final password = await _storage.read(key: _kPass);
    if (username == null || password == null) return null;
    return (username: username, password: password);
  }

  @override
  Future<void> save(String username, String password) async {
    await _storage.write(key: _kUser, value: username);
    await _storage.write(key: _kPass, value: password);
  }

  @override
  Future<void> clear() async {
    await _storage.delete(key: _kUser);
    await _storage.delete(key: _kPass);
  }
}
