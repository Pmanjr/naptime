/// Normalises a MAC address to lower-case, colon separated form.
String normalizeMac(String mac) =>
    mac.trim().toLowerCase().replaceAll('-', ':');

/// Returns a usable hostname, or null when the router reports it as unknown.
String? cleanHostname(Object? raw) {
  if (raw is! String) return null;
  final value = raw.trim();
  if (value.isEmpty || value == '*') return null;
  return value;
}

/// One DHCP lease as reported by the router.
class DhcpLease {
  const DhcpLease({required this.mac, this.hostname, this.ip, this.timeout});

  final String mac;
  final String? hostname;
  final String? ip;
  final int? timeout;

  static DhcpLease? fromJson(Object? json) {
    if (json is! Map) return null;
    final mac = json['mac'];
    if (mac is! String || mac.trim().isEmpty) return null;
    final ip = json['ip'];
    final timeout = json['timeout'];
    return DhcpLease(
      mac: normalizeMac(mac),
      hostname: cleanHostname(json['hostname']),
      ip: ip is String && ip.isNotEmpty ? ip : null,
      timeout: timeout is num ? timeout.toInt() : int.tryParse('$timeout'),
    );
  }
}

/// A device marked for watch mode. It is matched by MAC *or* by hostname so
/// that phones using randomised MAC addresses are still recognised.
class WatchTarget {
  const WatchTarget({required this.mac, this.hostname, this.napUntil});

  final String mac;
  final String? hostname;

  /// End of the current nap. Null (or in the past) means no nap is running.
  final DateTime? napUntil;

  bool matches(String otherMac, String? otherHostname) {
    if (normalizeMac(otherMac) == mac) return true;
    final mine = hostname?.toLowerCase();
    final theirs = otherHostname?.toLowerCase();
    return mine != null && mine.isNotEmpty && mine == theirs;
  }

  bool napActive(DateTime now) => napUntil != null && napUntil!.isAfter(now);

  WatchTarget withNap(DateTime? until) =>
      WatchTarget(mac: mac, hostname: hostname, napUntil: until);

  Map<String, dynamic> toJson() => {
    'mac': mac,
    'hostname': hostname,
    'napUntil': napUntil?.millisecondsSinceEpoch,
  };

  static WatchTarget? fromJson(Object? json) {
    if (json is! Map) return null;
    final mac = json['mac'];
    if (mac is! String) return null;
    final until = json['napUntil'];
    return WatchTarget(
      mac: normalizeMac(mac),
      hostname: cleanHostname(json['hostname']),
      napUntil: until is int
          ? DateTime.fromMillisecondsSinceEpoch(until)
          : null,
    );
  }
}

/// A merged view of everything known about one MAC address.
class Device {
  const Device({
    required this.mac,
    this.hostname,
    this.ip,
    this.nickname,
    this.online = false,
    this.banned = false,
    this.bannedUntil,
    this.isTarget = false,
    this.wired = false,
    this.port,
    this.isThisDevice = false,
  });

  final String mac;
  final String? hostname;
  final String? ip;
  final String? nickname;
  final bool online;
  final bool banned;

  /// Known only for bans issued by this app; the router does not report it.
  final DateTime? bannedUntil;
  final bool isTarget;

  /// Connected by cable rather than WiFi, with its LAN port when known.
  final bool wired;
  final String? port;

  /// The device Naptime is running on. It is never blocked.
  final bool isThisDevice;

  String get displayName => nickname ?? hostname ?? 'Unknown device';
}

/// Formats a remaining duration like `1h12m`, `12m` or `45s`.
String formatRemaining(Duration d) {
  if (d.isNegative) d = Duration.zero;
  final hours = d.inHours;
  final minutes = d.inMinutes.remainder(60);
  if (hours > 0) return '${hours}h${minutes.toString().padLeft(2, '0')}m';
  if (d.inMinutes > 0) return '${minutes}m';
  return '${d.inSeconds}s';
}
