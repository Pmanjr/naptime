import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/aircube_client.dart';
import '../data/local_store.dart';
import '../data/models.dart';
import '../data/zte_f1611a_client.dart';
import '../logic/watch_logic.dart';

// ---------------------------------------------------------------------------
// Infrastructure providers (overridden in main() and in tests)
// ---------------------------------------------------------------------------

final localStoreProvider = Provider<LocalStore>(
  (ref) => throw UnimplementedError('localStoreProvider must be overridden'),
);

final credentialStoreProvider = Provider<CredentialStore>(
  (ref) => SecureCredentialStore(),
);

final clockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Disabled in tests so that ticks can be driven by hand.
final timersEnabledProvider = Provider<bool>((ref) => true);

/// IP addresses of the machine the app runs on, used to recognise it in the
/// device list so it is never blocked.
final localAddressesProvider = Provider<Future<Set<String>> Function()>(
  (ref) => systemLocalAddresses,
);

/// Builds the client that matches a profile's router model.
final routerClientFactoryProvider =
    Provider<RouterClient Function(RouterProfile profile)>(
      (ref) =>
          (profile) => switch (profile.type) {
            RouterType.aircube => AircubeClient(routerIp: profile.host),
            RouterType.zteF1611a => ZteF1611aClient(
              host: profile.host,
              localAddresses: ref.read(localAddressesProvider),
            ),
          },
    );

/// Emits once per second; used for countdown labels.
final tickerProvider = StreamProvider<DateTime>(
  (ref) => Stream.periodic(const Duration(seconds: 1), (_) => DateTime.now()),
);

// ---------------------------------------------------------------------------
// User-facing events (shown as snackbars)
// ---------------------------------------------------------------------------

enum NapEventKind { info, banExpired, reban, error }

class NapEvent {
  NapEvent(this.kind, this.message);
  final NapEventKind kind;
  final String message;
}

class NapEvents {
  final _controller = StreamController<NapEvent>.broadcast();
  Stream<NapEvent> get stream => _controller.stream;
  void add(NapEventKind kind, String message) {
    if (!_controller.isClosed) _controller.add(NapEvent(kind, message));
  }

  void dispose() => _controller.close();
}

final napEventsProvider = Provider<NapEvents>((ref) {
  final events = NapEvents();
  ref.onDispose(events.dispose);
  return events;
});

final napEventStreamProvider = StreamProvider<NapEvent>(
  (ref) => ref.watch(napEventsProvider).stream,
);

// ---------------------------------------------------------------------------
// Router profiles and authentication
// ---------------------------------------------------------------------------

class AuthState {
  const AuthState({
    this.profiles = const [],
    this.activeId,
    this.client,
    this.busy = false,
    this.error,
  });

  /// Saved routers.
  final List<RouterProfile> profiles;

  /// The profile the app is connected to, or will connect to next.
  final String? activeId;
  final RouterClient? client;
  final bool busy;
  final String? error;

  bool get loggedIn => client != null;

  RouterProfile? get active {
    for (final p in profiles) {
      if (p.id == activeId) return p;
    }
    return null;
  }
}

class AuthController extends Notifier<AuthState> {
  RouterClient? _client;

  LocalStore get _store => ref.read(localStoreProvider);
  CredentialStore get _credentials => ref.read(credentialStoreProvider);

  @override
  AuthState build() {
    ref.onDispose(() => _client?.close());
    final store = ref.read(localStoreProvider);
    final profiles = store.profiles;
    final activeId = profiles.any((p) => p.id == store.activeProfileId)
        ? store.activeProfileId
        : profiles.firstOrNull?.id;
    return AuthState(profiles: profiles, activeId: activeId);
  }

  /// Saved username for a profile, to prefill the login form.
  Future<String?> savedUsername(String profileId) async {
    try {
      return (await _credentials.read(profileId))?.username;
    } catch (_) {
      return null;
    }
  }

  /// Logs in to the active profile when its credentials were saved.
  Future<void> restore() async {
    final profile = state.active;
    if (profile == null) return;
    final Credentials? saved;
    try {
      saved = await _credentials.read(profile.id);
    } catch (_) {
      return;
    }
    if (saved == null) return;
    await _connect(profile, saved.username, saved.password, remember: true);
  }

  /// Logs in and saves the router as a profile. With [profileId] the existing
  /// profile is updated, otherwise a new one is created.
  Future<bool> login({
    String? profileId,
    required RouterType type,
    required String name,
    required String host,
    required String username,
    required String password,
    required bool remember,
  }) {
    final known = state.profiles.any((p) => p.id == profileId);
    final cleanName = name.trim();
    final profile = RouterProfile(
      id: known ? profileId! : _newProfileId(),
      type: type,
      name: cleanName.isEmpty ? type.label : cleanName,
      host: host.trim(),
    );
    return _connect(profile, username, password, remember: remember);
  }

  /// Makes another saved router the active one and logs in when possible.
  Future<void> switchProfile(String profileId) async {
    if (!state.profiles.any((p) => p.id == profileId)) return;
    await logout();
    await _store.setActiveProfileId(profileId);
    state = AuthState(profiles: state.profiles, activeId: profileId);
    await restore();
  }

  Future<void> logout({String? message, bool forget = false}) async {
    _client?.close();
    _client = null;
    final activeId = state.activeId;
    if (forget && activeId != null) {
      try {
        await _credentials.clear(activeId);
      } catch (_) {}
    }
    state = AuthState(
      profiles: state.profiles,
      activeId: activeId,
      error: message,
    );
  }

  /// Removes a saved router together with its credentials and local data.
  Future<void> deleteProfile(String profileId) async {
    final wasActive = state.activeId == profileId;
    if (wasActive) {
      _client?.close();
      _client = null;
    }
    final profiles = [
      for (final p in state.profiles)
        if (p.id != profileId) p,
    ];
    await _store.setProfiles(profiles);
    await _store.removeProfileData(profileId);
    try {
      await _credentials.clear(profileId);
    } catch (_) {}
    final activeId = wasActive ? profiles.firstOrNull?.id : state.activeId;
    await _store.setActiveProfileId(activeId);
    state = AuthState(
      profiles: profiles,
      activeId: activeId,
      client: wasActive ? null : state.client,
    );
  }

  /// Changing the router address always ends the current session.
  Future<void> changeActiveHost(String host) async {
    final active = state.active;
    if (active == null) return;
    final profiles = [
      for (final p in state.profiles)
        p.id == active.id ? p.copyWith(host: host.trim()) : p,
    ];
    await _store.setProfiles(profiles);
    _client?.close();
    _client = null;
    state = AuthState(profiles: profiles, activeId: active.id);
  }

  Future<bool> _connect(
    RouterProfile profile,
    String username,
    String password, {
    required bool remember,
  }) async {
    state = AuthState(
      profiles: state.profiles,
      activeId: state.activeId,
      busy: true,
    );
    final client = ref.read(routerClientFactoryProvider)(profile);
    String? error;
    try {
      await client.login(username, password);
    } on RouterAuthException catch (e) {
      error = e.message;
    } on RouterException catch (e) {
      error = e.message;
    } catch (_) {
      error = 'Could not connect to router.';
    }
    if (error != null) {
      client.close();
      state = AuthState(
        profiles: state.profiles,
        activeId: state.activeId,
        error: error,
      );
      return false;
    }

    final profiles = [
      for (final p in state.profiles) p.id == profile.id ? profile : p,
      if (!state.profiles.any((p) => p.id == profile.id)) profile,
    ];
    await _store.setProfiles(profiles);
    await _store.setActiveProfileId(profile.id);
    try {
      if (remember) {
        await _credentials.save(profile.id, username, password);
      } else {
        await _credentials.clear(profile.id);
      }
    } catch (_) {
      // Secure storage unavailable: stay logged in for this session only.
    }

    _client?.close();
    _client = client;
    state = AuthState(profiles: profiles, activeId: profile.id, client: client);
    return true;
  }

  String _newProfileId() {
    final taken = {for (final p in state.profiles) p.id};
    var stamp = DateTime.now().microsecondsSinceEpoch;
    while (taken.contains(stamp.toRadixString(36))) {
      stamp++;
    }
    return stamp.toRadixString(36);
  }
}

final authProvider = NotifierProvider<AuthController, AuthState>(
  AuthController.new,
);

/// Set when the user asked to add a router, so the login form opens empty
/// instead of prefilled with the active profile.
final newRouterRequestedProvider = StateProvider<bool>((ref) => false);

final routerClientProvider = Provider<RouterClient?>(
  (ref) => ref.watch(authProvider.select((s) => s.client)),
);

final activeProfileIdProvider = Provider<String?>(
  (ref) => ref.watch(authProvider.select((s) => s.activeId)),
);

final routerCapabilitiesProvider = Provider<RouterCapabilities?>(
  (ref) => ref.watch(routerClientProvider)?.capabilities,
);

// ---------------------------------------------------------------------------
// Devices, blocks and watch mode
// ---------------------------------------------------------------------------

class DevicesState {
  const DevicesState({
    this.devices = const [],
    this.targets = const [],
    this.loading = false,
    this.error,
    this.lastRefresh,
    this.heldBlocks = 0,
  });

  final List<Device> devices;
  final List<WatchTarget> targets;
  final bool loading;
  final String? error;
  final DateTime? lastRefresh;

  /// Blocks that stay on the router until this app removes them. Always 0 on
  /// routers that expire blocks themselves.
  final int heldBlocks;

  /// Targets whose nap is still running, i.e. watch mode is re-banning.
  List<WatchTarget> activeTargets(DateTime now) => [
    for (final t in targets)
      if (t.napActive(now)) t,
  ];
}

class DevicesController extends Notifier<DevicesState> {
  static const refreshInterval = Duration(seconds: 15);
  static const watchInterval = Duration(seconds: 30);

  /// Pause between attempts to remove a block the router refused to drop.
  static const removalRetryDelay = Duration(seconds: 30);

  RouterClient? _client;
  String _profileId = '';
  late LocalStore _store;
  late DateTime Function() _now;
  late NapEvents _events;
  late Future<Set<String>> Function() _localAddresses;

  List<RouterDevice> _routerDevices = const [];
  Set<String> _routerBans = {};
  Set<String> _localIps = const {};
  Map<String, BanRecord> _records = {};
  Map<String, String> _nicknames = {};
  List<WatchTarget> _targets = [];

  int _generation = 0;
  Future<void> _tail = Future.value();
  bool _removing = false;
  DateTime? _retryRemovalAt;

  @override
  DevicesState build() {
    _generation++;
    final profileId = ref.watch(activeProfileIdProvider);
    _client = profileId == null ? null : ref.watch(routerClientProvider);
    _profileId = profileId ?? '';
    _store = ref.watch(localStoreProvider);
    _now = ref.watch(clockProvider);
    _events = ref.watch(napEventsProvider);
    _localAddresses = ref.watch(localAddressesProvider);

    _routerDevices = const [];
    _routerBans = {};
    _localIps = const {};
    _records = profileId == null ? {} : _store.bans(profileId);
    _targets = profileId == null ? [] : _store.targets(profileId);
    _nicknames = Map.of(_store.nicknames);
    _tail = Future.value();
    _removing = false;
    _retryRemovalAt = null;

    final live = _client != null && ref.watch(timersEnabledProvider);
    if (live) {
      final timers = [
        Timer.periodic(const Duration(seconds: 1), (_) => expireTick()),
        Timer.periodic(refreshInterval, (_) => refresh()),
        Timer.periodic(watchInterval, (_) => watchTick()),
      ];
      ref.onDispose(() {
        for (final t in timers) {
          t.cancel();
        }
      });
      // Also cleans up blocks that expired while the app was closed.
      Future.microtask(resume);
    }
    return _compose(loading: live);
  }

  bool get _routerExpiresBlocks =>
      _client?.capabilities.routerExpiresBlocks ?? true;

  // -- public API -----------------------------------------------------------

  Future<void> refresh() => _locked(_refresh);

  /// Called on app start and whenever the app returns to the foreground:
  /// reloads the device list and removes every block whose time is up.
  Future<void> resume() async {
    await refresh();
    _retryRemovalAt = null;
    await expireTick();
  }

  /// Blocks [device] for [duration].
  Future<bool> nap(Device device, Duration duration) => _locked(() async {
    final client = _client;
    if (client == null) return false;
    if (device.isThisDevice) {
      _events.add(
        NapEventKind.error,
        'Naptime will not block the device it is running on.',
      );
      return false;
    }
    final target = _targetFor(device.mac, device.hostname);
    final until = _now().add(duration);
    String? instId;
    final ok = await _guard(() async {
      instId = await client.block(
        device.mac,
        duration: duration,
        label: device.nickname ?? device.hostname,
      );
    });
    if (!ok) return false;

    _recordBan(device.mac, until, target, instId);
    if (target != null) _setNap(target, until);
    _persist();
    state = _compose();
    return true;
  });

  /// Lifts the block on [device]. For a watch target this also ends the nap
  /// and lifts every block that watch mode issued for it.
  Future<bool> unban(Device device) => _locked(() async {
    final client = _client;
    if (client == null) return false;
    final target = _targetFor(device.mac, device.hostname);
    final macs = {
      device.mac,
      if (target != null)
        for (final e in _records.entries)
          if (e.value.targetMac == target.mac) e.key,
    };

    // End the nap first so a failing call cannot leave watch mode re-banning.
    if (target != null) _setNap(target, null);
    var allOk = true;
    for (final mac in macs) {
      final ok = await _guard(() => client.unblock(mac));
      if (ok) {
        _records.remove(mac);
        _routerBans.remove(mac);
      } else {
        allOk = false;
      }
    }
    _persist();
    state = _compose();
    return allOk;
  });

  /// Adds or removes [device] from the watch list.
  void toggleTarget(Device device) {
    final existing = _targetFor(device.mac, device.hostname);
    if (existing != null) {
      _targets = [
        for (final t in _targets)
          if (!t.matches(device.mac, device.hostname)) t,
      ];
    } else {
      final record = _records[device.mac];
      final running = record != null && record.until.isAfter(_now());
      final target = WatchTarget(
        mac: device.mac,
        hostname: device.hostname,
        napUntil: running ? record.until : null,
      );
      _targets = [..._targets, target];
      if (running) {
        _records[device.mac] = BanRecord(
          until: record.until,
          targetMac: target.mac,
          instId: record.instId,
        );
      }
    }
    _persist();
    state = _compose();
  }

  void setNickname(String mac, String? nickname) {
    final value = nickname?.trim() ?? '';
    if (value.isEmpty) {
      _nicknames.remove(mac);
    } else {
      _nicknames[mac] = value;
    }
    _store.setNicknames(_nicknames);
    state = _compose();
  }

  /// Watch loop body: re-blocks any online client that matches a target whose
  /// nap is still running. Returns the MACs that were blocked.
  Future<List<String>> watchTick() => _locked(() async {
    final client = _client;
    if (client == null) return const [];
    if (!_targets.any((t) => t.napActive(_now()))) return const [];
    final generation = _generation;
    if (!await _refresh() || generation != _generation) return const [];

    final now = _now();
    final actions = computeRebans(
      onlineMacs: {
        for (final d in _routerDevices)
          if (d.online) d.mac,
      },
      hostnameByMac: {for (final d in _routerDevices) d.mac: d.hostname},
      bannedMacs: _routerBans,
      targets: _targets,
      now: now,
    );

    final banned = <String>[];
    for (final action in actions) {
      if (_isThisDevice(action.mac)) continue;
      String? instId;
      final ok = await _guard(() async {
        instId = await client.block(
          action.mac,
          duration: action.remaining,
          label: _nicknames[action.mac] ?? action.hostname,
        );
      });
      if (!ok) continue;
      _recordBan(action.mac, now.add(action.remaining), action.target, instId);
      banned.add(action.mac);
      _events.add(
        NapEventKind.reban,
        'Watch mode: re-banned ${_nameOf(action.mac)} for '
        '${formatRemaining(action.remaining)}.',
      );
    }
    if (banned.isNotEmpty) {
      _persist();
      state = _compose();
    }
    return banned;
  });

  /// Ends naps and blocks whose time is up and announces them.
  ///
  /// On routers that expire blocks themselves only the local record is
  /// dropped. On the others the rule is deleted from the router; if that
  /// fails the record is kept and the removal is retried later. The returned
  /// future completes when any router work is done.
  Future<void> expireTick() {
    final now = _now();
    var changed = false;

    if (_targets.any((t) => t.napUntil != null && !t.napActive(now))) {
      _targets = [
        for (final t in _targets)
          t.napUntil != null && !t.napActive(now) ? t.withNap(null) : t,
      ];
      changed = true;
    }

    final expired = _expiredMacs(now);
    if (expired.isNotEmpty && _routerExpiresBlocks) {
      for (final mac in expired) {
        _dropExpired(mac);
      }
      changed = true;
    }

    if (changed) {
      _persist();
      state = _compose();
    }

    if (expired.isEmpty || _routerExpiresBlocks || _removing) {
      return Future.value();
    }
    final retryAt = _retryRemovalAt;
    if (retryAt != null && now.isBefore(retryAt)) return Future.value();

    _removing = true;
    final generation = _generation;
    return _locked(_removeExpired).whenComplete(() {
      if (generation == _generation) _removing = false;
    });
  }

  // -- internals ------------------------------------------------------------

  /// Runs router operations one at a time so that a refresh can never
  /// overwrite the result of a block that was issued while it was in flight.
  Future<T> _locked<T>(Future<T> Function() body) {
    final result = _tail.then((_) => body());
    _tail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<bool> _refresh() async {
    final client = _client;
    if (client == null) return false;
    final generation = _generation;
    try {
      final devices = await client.listDevices();
      final blocked = await client.listBlocked();
      Set<String> localIps;
      try {
        localIps = await _localAddresses();
      } catch (_) {
        localIps = const {};
      }
      if (generation != _generation) return false;

      _routerDevices = devices;
      _routerBans = Set.of(blocked);
      _localIps = localIps;

      // The router is the source of truth: a block it no longer lists is gone
      // (for example after a reboot), whatever the local record says.
      final stale = [
        for (final mac in _records.keys)
          if (!_routerBans.contains(mac)) mac,
      ];
      if (stale.isNotEmpty) {
        stale.forEach(_records.remove);
        _store.setBans(_profileId, _records);
      }

      state = _compose(lastRefresh: _now());
      return true;
    } on RouterAuthException catch (e) {
      if (generation == _generation) _sessionLost(e.message);
      return false;
    } on RouterException catch (e) {
      if (generation == _generation) state = _compose(error: e.message);
      return false;
    }
  }

  /// Deletes expired blocks from a router that does not expire them itself.
  Future<void> _removeExpired() async {
    final client = _client;
    if (client == null) return;
    final generation = _generation;
    var failed = false;
    for (final mac in _expiredMacs(_now())) {
      final ok = await _guard(() => client.unblock(mac));
      if (generation != _generation) return;
      if (ok) {
        _dropExpired(mac);
      } else {
        failed = true;
      }
    }
    _retryRemovalAt = failed ? _now().add(removalRetryDelay) : null;
    _persist();
    state = _compose();
  }

  List<String> _expiredMacs(DateTime now) => [
    for (final e in _records.entries)
      if (!e.value.until.isAfter(now)) e.key,
  ];

  void _dropExpired(String mac) {
    _records.remove(mac);
    _routerBans.remove(mac);
    _events.add(
      NapEventKind.banExpired,
      'Nap over: ${_nameOf(mac)} can reconnect.',
    );
  }

  /// Runs a router command, reporting failures as events.
  Future<bool> _guard(Future<void> Function() command) async {
    final generation = _generation;
    try {
      await command();
      return generation == _generation;
    } on RouterAuthException catch (e) {
      if (generation == _generation) _sessionLost(e.message);
      return false;
    } on RouterException catch (e) {
      _events.add(NapEventKind.error, e.message);
      return false;
    }
  }

  void _sessionLost(String message) {
    ref.read(authProvider.notifier).logout(message: message);
  }

  void _recordBan(
    String mac,
    DateTime until,
    WatchTarget? target,
    String? instId,
  ) {
    _records[mac] = BanRecord(
      until: until,
      targetMac: target?.mac,
      instId: instId,
    );
    _routerBans.add(mac);
  }

  void _setNap(WatchTarget target, DateTime? until) {
    _targets = [
      for (final t in _targets) t.mac == target.mac ? t.withNap(until) : t,
    ];
  }

  WatchTarget? _targetFor(String mac, String? hostname) {
    for (final t in _targets) {
      if (t.matches(mac, hostname)) return t;
    }
    return null;
  }

  bool _isThisDevice(String mac) {
    for (final d in _routerDevices) {
      if (d.mac != mac) continue;
      return d.isCurrentClient || (d.ip != null && _localIps.contains(d.ip));
    }
    return false;
  }

  String _nameOf(String mac) {
    final nickname = _nicknames[mac];
    if (nickname != null) return nickname;
    for (final device in _routerDevices) {
      if (device.mac == mac && device.hostname != null) {
        return device.hostname!;
      }
    }
    return mac;
  }

  void _persist() {
    if (_profileId.isEmpty) return;
    _store.setBans(_profileId, _records);
    _store.setTargets(_profileId, _targets);
  }

  DevicesState _compose({
    bool loading = false,
    String? error,
    DateTime? lastRefresh,
  }) {
    DateTime? previous;
    try {
      previous = state.lastRefresh;
    } catch (_) {
      // First build: there is no previous state yet.
    }
    return DevicesState(
      devices: mergeDevices(
        routerDevices: _routerDevices,
        bannedMacs: _routerBans,
        banRecords: _records,
        nicknames: _nicknames,
        targets: _targets,
        localAddresses: _localIps,
      ),
      targets: List.unmodifiable(_targets),
      loading: loading,
      error: error,
      lastRefresh: lastRefresh ?? previous,
      heldBlocks: _routerExpiresBlocks ? 0 : _records.length,
    );
  }
}

final devicesProvider = NotifierProvider<DevicesController, DevicesState>(
  DevicesController.new,
);
