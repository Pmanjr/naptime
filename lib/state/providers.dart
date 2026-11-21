import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/aircube_client.dart';
import '../data/local_store.dart';
import '../data/models.dart';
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

final routerClientFactoryProvider = Provider<RouterClient Function(String ip)>(
  (ref) =>
      (ip) => AircubeClient(routerIp: ip),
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
// Authentication
// ---------------------------------------------------------------------------

class AuthState {
  const AuthState({
    required this.routerIp,
    this.client,
    this.busy = false,
    this.error,
  });

  final String routerIp;
  final RouterClient? client;
  final bool busy;
  final String? error;

  bool get loggedIn => client != null;
}

class AuthController extends Notifier<AuthState> {
  RouterClient? _client;

  LocalStore get _store => ref.read(localStoreProvider);
  CredentialStore get _credentials => ref.read(credentialStoreProvider);

  @override
  AuthState build() {
    ref.onDispose(() => _client?.close());
    return AuthState(routerIp: ref.read(localStoreProvider).routerIp);
  }

  /// Logs in with the saved credentials when "Remember me" is on.
  Future<void> restore() async {
    if (!_store.rememberMe) return;
    final Credentials? saved;
    try {
      saved = await _credentials.read();
    } catch (_) {
      return;
    }
    if (saved == null) return;
    await login(
      routerIp: _store.routerIp,
      username: saved.username,
      password: saved.password,
      remember: true,
    );
  }

  Future<bool> login({
    required String routerIp,
    required String username,
    required String password,
    required bool remember,
  }) async {
    final ip = routerIp.trim();
    state = AuthState(routerIp: ip, busy: true);
    final client = ref.read(routerClientFactoryProvider)(ip);
    try {
      await client.login(username, password);
    } on RouterAuthException catch (e) {
      client.close();
      state = AuthState(routerIp: ip, error: e.message);
      return false;
    } on RouterException catch (e) {
      client.close();
      state = AuthState(routerIp: ip, error: e.message);
      return false;
    } catch (_) {
      client.close();
      state = AuthState(routerIp: ip, error: 'Could not connect to router.');
      return false;
    }

    await _store.setRouterIp(ip);
    await _store.setRememberMe(remember);
    try {
      if (remember) {
        await _credentials.save(username, password);
      } else {
        await _credentials.clear();
      }
    } catch (_) {
      // Secure storage unavailable: stay logged in for this session only.
    }

    _client?.close();
    _client = client;
    state = AuthState(routerIp: ip, client: client);
    return true;
  }

  Future<void> logout({String? message, bool forget = false}) async {
    _client?.close();
    _client = null;
    if (forget) {
      await _store.setRememberMe(false);
      try {
        await _credentials.clear();
      } catch (_) {}
    }
    state = AuthState(routerIp: _store.routerIp, error: message);
  }

  /// Changing the router address always ends the current session.
  Future<void> changeRouterIp(String ip) async {
    await _store.setRouterIp(ip.trim());
    await logout();
  }
}

final authProvider = NotifierProvider<AuthController, AuthState>(
  AuthController.new,
);

final routerClientProvider = Provider<RouterClient?>(
  (ref) => ref.watch(authProvider.select((s) => s.client)),
);

// ---------------------------------------------------------------------------
// Devices, bans and watch mode
// ---------------------------------------------------------------------------

class DevicesState {
  const DevicesState({
    this.devices = const [],
    this.targets = const [],
    this.loading = false,
    this.error,
    this.lastRefresh,
  });

  final List<Device> devices;
  final List<WatchTarget> targets;
  final bool loading;
  final String? error;
  final DateTime? lastRefresh;

  /// Targets whose nap is still running, i.e. watch mode is re-banning.
  List<WatchTarget> activeTargets(DateTime now) => [
    for (final t in targets)
      if (t.napActive(now)) t,
  ];
}

class DevicesController extends Notifier<DevicesState> {
  static const refreshInterval = Duration(seconds: 15);
  static const watchInterval = Duration(seconds: 30);

  RouterClient? _client;
  late LocalStore _store;
  late DateTime Function() _now;
  late NapEvents _events;

  List<DhcpLease> _leases = const [];
  Set<String> _online = {};
  Set<String> _routerBans = {};
  Map<String, BanRecord> _records = {};
  Map<String, String> _nicknames = {};
  List<WatchTarget> _targets = [];

  int _generation = 0;
  Future<void> _tail = Future.value();

  @override
  DevicesState build() {
    _generation++;
    _client = ref.watch(routerClientProvider);
    _store = ref.watch(localStoreProvider);
    _now = ref.watch(clockProvider);
    _events = ref.watch(napEventsProvider);

    _leases = const [];
    _online = {};
    _routerBans = {};
    _records = Map.of(_store.bans);
    _nicknames = Map.of(_store.nicknames);
    _targets = List.of(_store.targets);
    _tail = Future.value();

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
      Future.microtask(refresh);
    }
    return _compose(loading: live);
  }

  // -- public API -----------------------------------------------------------

  Future<void> refresh() => _locked(_refresh);

  /// Kicks [device] off WiFi and blocks it for [duration].
  Future<bool> nap(Device device, Duration duration) => _locked(() async {
    final client = _client;
    if (client == null) return false;
    final target = _targetFor(device.mac, device.hostname);
    final until = _now().add(duration);
    final ok = await _guard(() => client.banClient(device.mac, duration));
    if (!ok) return false;

    _recordBan(device.mac, until, target);
    if (target != null) _setNap(target, until);
    _persist();
    state = _compose();
    return true;
  });

  /// Lifts the ban on [device]. For a watch target this also ends the nap and
  /// lifts every ban that watch mode issued for it.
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
      final ok = await _guard(() => client.unbanClient(mac));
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

  /// Watch loop body: re-bans any online client that matches a target whose
  /// nap is still running. Returns the MACs that were banned.
  Future<List<String>> watchTick() => _locked(() async {
    final client = _client;
    if (client == null) return const [];
    if (!_targets.any((t) => t.napActive(_now()))) return const [];
    final generation = _generation;
    if (!await _refresh() || generation != _generation) return const [];

    final now = _now();
    final actions = computeRebans(
      onlineMacs: _online,
      hostnameByMac: {for (final l in _leases) l.mac: l.hostname},
      bannedMacs: _routerBans,
      targets: _targets,
      now: now,
    );

    final banned = <String>[];
    for (final action in actions) {
      final ok = await _guard(
        () => client.banClient(action.mac, action.remaining),
      );
      if (!ok) continue;
      _recordBan(action.mac, now.add(action.remaining), action.target);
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

  /// Drops bans and naps whose time is up and announces them.
  void expireTick() {
    final now = _now();
    var changed = false;

    final expired = [
      for (final e in _records.entries)
        if (!e.value.until.isAfter(now)) e.key,
    ];
    for (final mac in expired) {
      _records.remove(mac);
      _routerBans.remove(mac);
      changed = true;
      _events.add(
        NapEventKind.banExpired,
        'Nap over: ${_nameOf(mac)} can reconnect.',
      );
    }

    if (_targets.any((t) => t.napUntil != null && !t.napActive(now))) {
      _targets = [
        for (final t in _targets)
          t.napUntil != null && !t.napActive(now) ? t.withNap(null) : t,
      ];
      changed = true;
    }

    if (changed) {
      _persist();
      state = _compose();
    }
  }

  // -- internals ------------------------------------------------------------

  /// Runs router operations one at a time so that a refresh can never
  /// overwrite the result of a ban that was issued while it was in flight.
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
      final results = await Future.wait<Object>([
        client.fetchLeases(),
        client.fetchOnlineMacs(),
        client.fetchBannedMacs(),
      ]);
      if (generation != _generation) return false;

      _leases = results[0] as List<DhcpLease>;
      _online = Set.of(results[1] as Set<String>);
      _routerBans = Set.of(results[2] as Set<String>);

      // The router is the source of truth: a ban it no longer lists is gone
      // (for example after a reboot), whatever the local record says.
      final stale = [
        for (final mac in _records.keys)
          if (!_routerBans.contains(mac)) mac,
      ];
      if (stale.isNotEmpty) {
        stale.forEach(_records.remove);
        _store.setBans(_records);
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

  void _recordBan(String mac, DateTime until, WatchTarget? target) {
    _records[mac] = BanRecord(until: until, targetMac: target?.mac);
    _routerBans.add(mac);
    _online.remove(mac);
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

  String _nameOf(String mac) {
    final nickname = _nicknames[mac];
    if (nickname != null) return nickname;
    for (final lease in _leases) {
      if (lease.mac == mac && lease.hostname != null) return lease.hostname!;
    }
    return mac;
  }

  void _persist() {
    _store.setBans(_records);
    _store.setTargets(_targets);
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
        leases: _leases,
        onlineMacs: _online,
        bannedMacs: _routerBans,
        banRecords: _records,
        nicknames: _nicknames,
        targets: _targets,
      ),
      targets: List.unmodifiable(_targets),
      loading: loading,
      error: error,
      lastRefresh: lastRefresh ?? previous,
    );
  }
}

final devicesProvider = NotifierProvider<DevicesController, DevicesState>(
  DevicesController.new,
);
