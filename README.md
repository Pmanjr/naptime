# Naptime

Temporarily kick a device off your home WiFi so you can nap in peace.

Naptime is a small Flutter app (Android + Windows) for the **Ubiquiti airCube
ISP** router. Pick a device, pick a duration, and the router refuses to let it
back on the WiFi until the time is up.

## Features

- Device list merged from DHCP leases and currently connected WiFi clients:
  hostname, MAC, IP, online dot, and a `BANNED · 1h12m left` badge.
- Nap mode: 30 m / 1 h / 2 h / 3 h / custom, plus Unban.
- Per-device nicknames (stored on your device only).
- Watch list: mark a device as a target by hostname + MAC. During a nap, if a
  target shows up again (same MAC, or a new randomised MAC with the same
  hostname), it is banned again for the remaining nap time.
- In-app notices when a ban expires or a re-ban fires.
- Pull to refresh, auto refresh every 15 s, Material 3, dark mode.

## How it works

The airCube runs OpenWrt and exposes its `ubus` bus as JSON-RPC 2.0 over HTTPS
at `https://<router-ip>/ubus`. Naptime logs in with your router credentials
and uses these calls:

| Purpose        | ubus object     | Method        |
| -------------- | --------------- | ------------- |
| Login          | `session`       | `login`       |
| DHCP leases    | `ubnt`          | `stats`       |
| Online clients | `hostapd.wlan0` | `get_clients` |
| Ban            | `hostapd.wlan0` | `del_client`  |
| Active bans    | `hostapd.wlan0` | `list_bans`   |

A ban is a single hostapd call:

```json
{"addr": "aa:bb:cc:dd:ee:01", "reason": 5, "deauth": true, "ban_time": 3600000}
```

`del_client` deauthenticates the client and makes the access point ignore it
for `ban_time` milliseconds. Unban is the same call with `ban_time: 1`, which
replaces the running ban with one that expires immediately.

The ban lives in the router's memory only. Naptime never writes router
configuration: no `uci`, no `config`, no `rpc-sys` calls.

The router does not report how long a ban has left, so Naptime remembers the
end time of bans it issued itself. Bans created elsewhere show as `BANNED`
without a countdown.

## Limitations

- **WiFi only.** The device can still use mobile data or another network.
- **Watch mode only runs while the app is open.** Nothing runs in the
  background; if you close the app, a phone that rejoins with a new random MAC
  will not be re-banned. The original ban itself keeps running on the router.
- **Bans clear when the router reboots.** With the app open, watch mode
  re-bans targets after the reboot; other devices stay unbanned.
- Only the `wlan0` radio is managed.
- Hostname matching relies on the name the device sends via DHCP. A device
  that hides or changes its hostname *and* randomises its MAC cannot be
  recognised.
- Tested against one airCube ISP firmware; other models/firmware may differ.

## Security notes

- The router uses a self-signed certificate. Naptime accepts an invalid
  certificate **only** for the router address you configured; every other
  host gets normal TLS validation. Use it on your own trusted LAN.
- With "Remember me" on, credentials are stored with
  `flutter_secure_storage` (Android Keystore / Windows Credential Locker).
  Otherwise they are kept in memory for the session only.
- The password and session id are never logged.
- Only use this on a network you own or administer.

## Setup

Requirements: Flutter 3.41+ (Dart 3.11+). For Windows builds, Visual Studio
with the "Desktop development with C++" workload plus the "C++ ATL" component
(needed by `flutter_secure_storage`). For Android, the Android
SDK.

```sh
flutter pub get
flutter test
flutter run -d windows        # or: flutter run -d <android-device>
```

Release builds:

```sh
flutter build windows
flutter build apk
```

First run:

1. Connect to your home network.
2. Enter the router IP (default `192.168.2.1`), username and password.
3. Tap a device, choose a nap length.
4. Optional: enable **Watch target** on the device before napping it, and
   leave the app open.

The router IP can be changed later under Settings.

## Project layout

```
lib/
  data/aircube_client.dart   RouterClient interface + airCube ubus client
  data/local_store.dart      settings, nicknames, watch list, credentials
  data/models.dart           leases, devices, watch targets
  logic/watch_logic.dart     pure re-ban and merge logic
  state/providers.dart       Riverpod state: auth, devices, watch loop
  ui/                        screens
test/                        client (mock HTTP), watch logic, controller
```

## License

MIT, see [LICENSE](LICENSE).
