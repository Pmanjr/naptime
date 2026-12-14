import 'package:naptime/data/models.dart';
import 'package:naptime/data/router_client.dart';

/// In-memory router. With [routerExpires] it behaves like the airCube (a ban
/// kicks the client off the WiFi); without, like the ZTE (the block is a rule
/// that stays until removed and the client stays connected).
class FakeRouter implements RouterClient {
  FakeRouter({this.routerExpires = true});

  final bool routerExpires;
  List<DhcpLease> leases = [];
  Set<String> online = {};
  Set<String> banned = {};
  Set<String> currentClients = {};
  final banCalls = <(String, Duration)>[];
  final labels = <String?>[];
  final unbanCalls = <String>[];
  Exception? failWith;
  Exception? failUnblockWith;

  void _check() {
    final error = failWith;
    if (error != null) throw error;
  }

  @override
  RouterCapabilities get capabilities => RouterCapabilities(
    routerExpiresBlocks: routerExpires,
    blocksWifiAssociation: routerExpires,
  );

  @override
  Future<void> login(String username, String password) async => _check();

  @override
  Future<List<RouterDevice>> listDevices() async {
    _check();
    final leased = {for (final l in leases) l.mac};
    return [
      for (final l in leases)
        RouterDevice(
          mac: l.mac,
          hostname: l.hostname,
          ip: l.ip,
          online: online.contains(l.mac),
          isCurrentClient: currentClients.contains(l.mac),
        ),
      for (final mac in online)
        if (!leased.contains(mac)) RouterDevice(mac: mac, online: true),
    ];
  }

  @override
  Future<Set<String>> listBlocked() async {
    _check();
    return Set.of(banned);
  }

  @override
  Future<String?> block(String mac, {Duration? duration, String? label}) async {
    _check();
    banCalls.add((mac, duration!));
    labels.add(label);
    banned.add(mac);
    if (routerExpires) online.remove(mac);
    return routerExpires ? null : 'RULE.${banned.length}';
  }

  @override
  Future<void> unblock(String mac) async {
    _check();
    final error = failUnblockWith;
    if (error != null) throw error;
    unbanCalls.add(mac);
    banned.remove(mac);
  }

  @override
  void close() {}
}
