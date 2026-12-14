import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';
import 'router_client.dart';

/// Id of the profile created from pre-profile app data.
const legacyProfileId = 'default';

/// A block issued by this app.
///
/// On routers that expire blocks themselves it only remembers the end time,
/// because the router reports *which* MACs are blocked but not for how long.
/// On routers that do not, it is what tells the app when to remove the block.
class BanRecord {
  const BanRecord({required this.until, this.targetMac, this.instId});

  /// When the block ends (`expiresAt`).
  final DateTime until;

  /// MAC of the watch target this block belongs to, if any.
  final String? targetMac;

  /// Router-side id of the rule, for routers that have one.
  final String? instId;

  Map<String, dynamic> toJson() => {
    'until': until.millisecondsSinceEpoch,
    'targetMac': targetMac,
    'instId': instId,
  };

  static BanRecord? fromJson(Object? json) {
    if (json is! Map) return null;
    final until = json['until'];
    if (until is! int) return null;
    final target = json['targetMac'];
    final instId = json['instId'];
    return BanRecord(
      until: DateTime.fromMillisecondsSinceEpoch(until),
      targetMac: target is String ? target : null,
      instId: instId is String ? instId : null,
    );
  }
}

/// Non-secret local settings. Watch targets and blocks are kept per router
/// profile; nicknames belong to a MAC address and are shared.
abstract interface class LocalStore {
  List<RouterProfile> get profiles;
  Future<void> setProfiles(List<RouterProfile> value);

  String? get activeProfileId;
  Future<void> setActiveProfileId(String? id);

  Map<String, String> get nicknames;
  Future<void> setNicknames(Map<String, String> value);

  List<WatchTarget> targets(String profileId);
  Future<void> setTargets(String profileId, List<WatchTarget> value);

  Map<String, BanRecord> bans(String profileId);
  Future<void> setBans(String profileId, Map<String, BanRecord> value);

  /// Forgets everything stored for one profile.
  Future<void> removeProfileData(String profileId);
}

class InMemoryLocalStore implements LocalStore {
  @override
  List<RouterProfile> profiles = [];
  @override
  String? activeProfileId;
  @override
  Map<String, String> nicknames = {};

  final _targets = <String, List<WatchTarget>>{};
  final _bans = <String, Map<String, BanRecord>>{};

  @override
  Future<void> setProfiles(List<RouterProfile> value) async =>
      profiles = List.of(value);
  @override
  Future<void> setActiveProfileId(String? id) async => activeProfileId = id;
  @override
  Future<void> setNicknames(Map<String, String> value) async =>
      nicknames = Map.of(value);

  @override
  List<WatchTarget> targets(String profileId) =>
      List.of(_targets[profileId] ?? const []);
  @override
  Future<void> setTargets(String profileId, List<WatchTarget> value) async =>
      _targets[profileId] = List.of(value);

  @override
  Map<String, BanRecord> bans(String profileId) =>
      Map.of(_bans[profileId] ?? const {});
  @override
  Future<void> setBans(String profileId, Map<String, BanRecord> value) async =>
      _bans[profileId] = Map.of(value);

  @override
  Future<void> removeProfileData(String profileId) async {
    _targets.remove(profileId);
    _bans.remove(profileId);
  }
}

class SharedPrefsLocalStore implements LocalStore {
  SharedPrefsLocalStore._(this._prefs);

  static const _kProfiles = 'profiles';
  static const _kActiveProfile = 'active_profile';
  static const _kNicknames = 'nicknames';
  static const _kTargetsPrefix = 'targets_';
  static const _kBansPrefix = 'bans_';

  // Keys used before router profiles existed.
  static const _kLegacyRouterIp = 'router_ip';
  static const _kLegacyRemember = 'remember_me';
  static const _kLegacyTargets = 'targets';
  static const _kLegacyBans = 'bans';

  final SharedPreferences _prefs;

  /// Opens the store, converting single-router data from older versions into
  /// an airCube profile on first use.
  static Future<SharedPrefsLocalStore> open(SharedPreferences prefs) async {
    final store = SharedPrefsLocalStore._(prefs);
    await store._migrateLegacy();
    return store;
  }

  Future<void> _migrateLegacy() async {
    if (_prefs.containsKey(_kProfiles)) return;
    final hadData = [
      _kLegacyRouterIp,
      _kLegacyRemember,
      _kLegacyTargets,
      _kLegacyBans,
    ].any(_prefs.containsKey);
    if (!hadData) return;

    final profile = RouterProfile(
      id: legacyProfileId,
      type: RouterType.aircube,
      name: RouterType.aircube.label,
      host:
          _prefs.getString(_kLegacyRouterIp) ?? RouterType.aircube.defaultHost,
    );
    final targets = _prefs.getString(_kLegacyTargets);
    final bans = _prefs.getString(_kLegacyBans);
    if (targets != null) {
      await _prefs.setString('$_kTargetsPrefix${profile.id}', targets);
    }
    if (bans != null) {
      await _prefs.setString('$_kBansPrefix${profile.id}', bans);
    }
    await setProfiles([profile]);
    await setActiveProfileId(profile.id);
    for (final key in [_kLegacyRouterIp, _kLegacyTargets, _kLegacyBans]) {
      await _prefs.remove(key);
    }
  }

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
  List<RouterProfile> get profiles {
    final json = _decode(_kProfiles);
    if (json is! List) return [];
    return [for (final e in json) ?RouterProfile.fromJson(e)];
  }

  @override
  Future<void> setProfiles(List<RouterProfile> value) => _prefs.setString(
    _kProfiles,
    jsonEncode([for (final p in value) p.toJson()]),
  );

  @override
  String? get activeProfileId => _prefs.getString(_kActiveProfile);

  @override
  Future<void> setActiveProfileId(String? id) => id == null
      ? _prefs.remove(_kActiveProfile)
      : _prefs.setString(_kActiveProfile, id);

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
  List<WatchTarget> targets(String profileId) {
    final json = _decode('$_kTargetsPrefix$profileId');
    if (json is! List) return [];
    return [for (final e in json) ?WatchTarget.fromJson(e)];
  }

  @override
  Future<void> setTargets(String profileId, List<WatchTarget> value) =>
      _prefs.setString(
        '$_kTargetsPrefix$profileId',
        jsonEncode([for (final t in value) t.toJson()]),
      );

  @override
  Map<String, BanRecord> bans(String profileId) {
    final json = _decode('$_kBansPrefix$profileId');
    if (json is! Map) return {};
    return {
      for (final e in json.entries)
        if (e.key is String) e.key as String: ?BanRecord.fromJson(e.value),
    };
  }

  @override
  Future<void> setBans(String profileId, Map<String, BanRecord> value) =>
      _prefs.setString(
        '$_kBansPrefix$profileId',
        jsonEncode({for (final e in value.entries) e.key: e.value.toJson()}),
      );

  @override
  Future<void> removeProfileData(String profileId) async {
    await _prefs.remove('$_kTargetsPrefix$profileId');
    await _prefs.remove('$_kBansPrefix$profileId');
  }
}

typedef Credentials = ({String username, String password});

/// Secret storage for router logins, one entry per profile.
abstract interface class CredentialStore {
  Future<Credentials?> read(String profileId);
  Future<void> save(String profileId, String username, String password);
  Future<void> clear(String profileId);
}

class InMemoryCredentialStore implements CredentialStore {
  final _values = <String, Credentials>{};

  @override
  Future<Credentials?> read(String profileId) async => _values[profileId];
  @override
  Future<void> save(String profileId, String username, String password) async =>
      _values[profileId] = (username: username, password: password);
  @override
  Future<void> clear(String profileId) async => _values.remove(profileId);
}

class SecureCredentialStore implements CredentialStore {
  SecureCredentialStore([this._storage = const FlutterSecureStorage()]);

  // Keys used before router profiles existed; they belong to the legacy
  // profile.
  static const _kLegacyUser = 'router_username';
  static const _kLegacyPass = 'router_password';

  final FlutterSecureStorage _storage;

  String _userKey(String profileId) => profileId == legacyProfileId
      ? _kLegacyUser
      : 'profile_${profileId}_username';
  String _passKey(String profileId) => profileId == legacyProfileId
      ? _kLegacyPass
      : 'profile_${profileId}_password';

  @override
  Future<Credentials?> read(String profileId) async {
    final username = await _storage.read(key: _userKey(profileId));
    final password = await _storage.read(key: _passKey(profileId));
    if (username == null || password == null) return null;
    return (username: username, password: password);
  }

  @override
  Future<void> save(String profileId, String username, String password) async {
    await _storage.write(key: _userKey(profileId), value: username);
    await _storage.write(key: _passKey(profileId), value: password);
  }

  @override
  Future<void> clear(String profileId) async {
    await _storage.delete(key: _userKey(profileId));
    await _storage.delete(key: _passKey(profileId));
  }
}
