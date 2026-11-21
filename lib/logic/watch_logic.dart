import '../data/local_store.dart';
import '../data/models.dart';

/// A ban the watch loop should issue.
class RebanAction {
  const RebanAction({
    required this.mac,
    required this.hostname,
    required this.target,
    required this.remaining,
  });

  final String mac;
  final String? hostname;
  final WatchTarget target;
  final Duration remaining;
}

/// Decides which online clients must be banned again.
///
/// A client is re-banned when it is online, not currently banned, and matches
/// a target (by MAC or case-insensitive hostname) whose nap is still running.
/// The ban lasts for whatever is left of that nap.
List<RebanAction> computeRebans({
  required Set<String> onlineMacs,
  required Map<String, String?> hostnameByMac,
  required Set<String> bannedMacs,
  required List<WatchTarget> targets,
  required DateTime now,
}) {
  final active = [
    for (final t in targets)
      if (t.napActive(now)) t,
  ];
  if (active.isEmpty) return const [];

  final actions = <RebanAction>[];
  for (final mac in onlineMacs) {
    if (bannedMacs.contains(mac)) continue;
    final hostname = hostnameByMac[mac];
    for (final target in active) {
      if (target.matches(mac, hostname)) {
        actions.add(
          RebanAction(
            mac: mac,
            hostname: hostname,
            target: target,
            remaining: target.napUntil!.difference(now),
          ),
        );
        break;
      }
    }
  }
  return actions;
}

/// Merges DHCP leases, online clients and bans into one sorted device list.
List<Device> mergeDevices({
  required List<DhcpLease> leases,
  required Set<String> onlineMacs,
  required Set<String> bannedMacs,
  required Map<String, BanRecord> banRecords,
  required Map<String, String> nicknames,
  required List<WatchTarget> targets,
}) {
  final leaseByMac = {for (final l in leases) l.mac: l};
  final macs = {...leaseByMac.keys, ...onlineMacs, ...bannedMacs};

  final devices = [
    for (final mac in macs)
      Device(
        mac: mac,
        hostname: leaseByMac[mac]?.hostname,
        ip: leaseByMac[mac]?.ip,
        nickname: nicknames[mac],
        online: onlineMacs.contains(mac) && !bannedMacs.contains(mac),
        banned: bannedMacs.contains(mac),
        bannedUntil: bannedMacs.contains(mac) ? banRecords[mac]?.until : null,
        isTarget: targets.any((t) => t.matches(mac, leaseByMac[mac]?.hostname)),
      ),
  ];

  int rank(Device d) => d.banned ? 0 : (d.online ? 1 : 2);
  devices.sort((a, b) {
    final byRank = rank(a).compareTo(rank(b));
    if (byRank != 0) return byRank;
    final byName = a.displayName.toLowerCase().compareTo(
      b.displayName.toLowerCase(),
    );
    return byName != 0 ? byName : a.mac.compareTo(b.mac);
  });
  return devices;
}
