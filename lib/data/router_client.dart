import 'models.dart';

/// Thrown when the router rejects the credentials or the session cannot be
/// re-established.
class RouterAuthException implements Exception {
  const RouterAuthException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Thrown for transport problems and unexpected router responses.
class RouterException implements Exception {
  const RouterException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Thrown when a request is refused because carrying it out could lock
/// devices out of the network or touch configuration Naptime does not own.
class RouterSafetyException extends RouterException {
  const RouterSafetyException(super.message);
}

/// Supported router models.
enum RouterType {
  aircube('aircube', 'airCube', '192.168.2.1'),
  zteF1611a('zte_f1611a', 'ZTE F1611A', '192.168.1.1');

  const RouterType(this.id, this.label, this.defaultHost);

  final String id;
  final String label;
  final String defaultHost;

  static RouterType fromId(Object? id) =>
      values.firstWhere((t) => t.id == id, orElse: () => aircube);
}

/// A saved router. Credentials are kept separately in secure storage.
class RouterProfile {
  const RouterProfile({
    required this.id,
    required this.type,
    required this.name,
    required this.host,
  });

  final String id;
  final RouterType type;
  final String name;
  final String host;

  RouterProfile copyWith({RouterType? type, String? name, String? host}) =>
      RouterProfile(
        id: id,
        type: type ?? this.type,
        name: name ?? this.name,
        host: host ?? this.host,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': type.id,
    'name': name,
    'host': host,
  };

  static RouterProfile? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final host = json['host'];
    if (id is! String || id.isEmpty || host is! String || host.isEmpty) {
      return null;
    }
    final type = RouterType.fromId(json['type']);
    final name = json['name'];
    return RouterProfile(
      id: id,
      type: type,
      name: name is String && name.isNotEmpty ? name : type.label,
      host: host,
    );
  }
}

/// How a router model behaves, so the app can adapt without knowing the model.
class RouterCapabilities {
  const RouterCapabilities({
    required this.routerExpiresBlocks,
    required this.blocksWifiAssociation,
  });

  /// True when the router lifts a block by itself after the given duration.
  /// False when the block stays until the app removes it.
  final bool routerExpiresBlocks;

  /// True when a blocked device is kicked off the WiFi. False when it stays
  /// connected to the WiFi but loses internet access.
  final bool blocksWifiAssociation;
}

/// A device as reported by the router.
class RouterDevice {
  const RouterDevice({
    required this.mac,
    this.hostname,
    this.ip,
    this.online = false,
    this.wired = false,
    this.port,
    this.isCurrentClient = false,
  });

  final String mac;
  final String? hostname;
  final String? ip;
  final bool online;
  final bool wired;

  /// LAN port label for wired devices, when the router reports one.
  final String? port;

  /// True when the router itself flags this as the device talking to it.
  final bool isCurrentClient;
}

/// Everything the app needs from a router. The UI and the watch logic only
/// depend on this interface, so they can be tested with a fake.
abstract interface class RouterClient {
  RouterCapabilities get capabilities;

  Future<void> login(String username, String password);

  /// Known devices, connected or not, without block state.
  Future<List<RouterDevice>> listDevices();

  /// Blocks [mac]. [duration] is required by routers that expire blocks
  /// themselves and ignored by the others. [label] names the block on routers
  /// that store one. Returns the router-side id of the block, if any.
  Future<String?> block(String mac, {Duration? duration, String? label});

  /// Lifts a block previously created by [block].
  Future<void> unblock(String mac);

  /// MAC addresses that are currently blocked and that [unblock] can lift.
  Future<Set<String>> listBlocked();

  void close();
}

final _macPattern = RegExp(r'^([0-9a-f]{2}:){5}[0-9a-f]{2}$');

/// True for a normalised `aa:bb:cc:dd:ee:ff` address.
bool isValidMac(String mac) => _macPattern.hasMatch(normalizeMac(mac));
