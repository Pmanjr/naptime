# Naptime

Temporarily kick a device off your home WiFi so you can nap in peace.

Naptime is a small Flutter app (Android + Windows). Pick a device, pick a
duration, and the router keeps it offline until the time is up.

Supported routers:

| Router                              | How it blocks                          | Who runs the timer |
| ----------------------------------- | -------------------------------------- | ------------------ |
| Ubiquiti airCube ISP                | kicks the device off the WiFi          | the router         |
| ZTE F1611A (fibre ONT, V1.0.10P2N21) | drops the device's traffic (MAC filter) | Naptime            |

## Features

- Device list merged from DHCP leases and currently connected WiFi clients:
  hostname, MAC, IP, online dot, and a `BANNED · 1h12m left` badge.
- Nap mode: 60 s / 2 m / 5 m / 30 m / 3 h / custom, plus Unban.
- Per-device nicknames (stored on your device only).
- Watch list: mark a device as a target by hostname + MAC. During a nap, if a
  target shows up again (same MAC, or a new randomised MAC with the same
  hostname), it is banned again for the remaining nap time.
- In-app notices when a ban expires or a re-ban fires.
- Several routers: save a profile per router (type, name, address, login)
  and switch between them from the app bar.
- Pull to refresh, auto refresh every 15 s, Material 3, dark mode.

## How it works: airCube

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

## How it works: ZTE F1611A

The ZTE web interface is plain HTTP with a cookie session. Naptime talks to
the same endpoints as the router's own pages.

**Login**

1. `GET /?_type=loginData&_tag=login_token` returns a one-time token.
2. `GET /` returns the login page, which carries a `_sessionTmpToken`
   (hex-escaped in the page source).
3. `POST /?_type=loginData&_tag=login_entry` with the username,
   `sha256(password + token)` and the session token. The password itself is
   never sent.

The session ends after about five minutes without requests. When the router
answers with its login page instead of data, Naptime logs in again once and
repeats the request.

**Reading**

| Purpose           | `_tag` (with `_type=menuData`)     |
| ----------------- | --------------------------------- |
| WiFi clients      | `wlan_homepage_lua.lua`           |
| Wired clients     | `accessdev_homepage_lua.lua`      |
| MAC filter switch | `firewall_filterglobal_lua.lua`   |
| MAC filter rules  | `firewall_macfilterv3_lua.lua`    |

**Blocking**

The router has no ban timer. A block is a MAC filter rule named
`naptime:<nickname or hostname>`:

```
POST /?_type=menuData&_tag=firewall_macfilterv3_lua.lua
IF_ACTION=Apply  _InstID=-1  SrcMacAddr=aa:bb:cc:dd:ee:01  Protocol=ALL
Name=naptime:test-phone  Type=Route  _sessionTOKEN=<fresh page token>
```

Every write needs a fresh `_sessionTmpToken`, fetched from the filter
settings page right before the POST. After adding a rule Naptime reads the
rule list back and only reports the block as active if the rule is there.
Unblocking sends the same form with `IF_ACTION=Delete` and the rule's id.

Because the router will not lift the block by itself, Naptime stores the end
time locally (per router profile: MAC, rule id, expiry) and deletes the rule
when the nap is over. On start and whenever the app comes back to the
foreground, every rule whose time has passed is removed. If the router cannot
be reached, the removal is retried every 30 seconds.

**Safety rules built into the client**

- The MAC filter is only ever used in **Black List** mode (`Discard`). If the
  router is in White List mode, or the mode cannot be read, Naptime refuses to
  add or delete anything and shows a warning: a white list can lock every
  device out, including the one you are using.
- If the MAC filter is switched off, Naptime turns it on (Black List), then
  reads the setting back. If the router did not take it, no rule is added and
  the block is reported as failed.
- Only rules whose name starts with `naptime:` are ever deleted. Rules you
  created in the router's own pages are never changed, and a device already
  covered by one of them is left alone.
- The device Naptime runs on is never blocked. It is recognised by matching
  this machine's IP addresses against the router's device list.

## Limitations

### airCube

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

### ZTE F1611A

- **Blocks internet, not the WiFi connection.** A blocked device stays
  associated to the WiFi and keeps its IP address; its traffic is dropped.
  It can still use mobile data.
- **The timer needs the app running.** The block stays until Naptime removes
  it. If the app is closed, asleep or off the network when the nap ends, the
  device stays blocked until Naptime is opened again on that router. A
  Windows PC that stays awake is the recommended host; Android may suspend
  the app in the background.
- **One admin session.** The router allows a single admin login. Signing in
  from Naptime ends a browser session on the router's web page and the other
  way round; Naptime logs in again on its next request.
- The login travels over plain HTTP, as it does in the router's own web
  page. Only use it on your own trusted LAN.
- Leaving a router (switching profile, signing out) while it holds blocks
  leaves them in place; the app asks before doing so.
- A `naptime:` rule that this installation has no timer for (created by
  Naptime on another device, or after app data was cleared) is shown as
  `BANNED` without a countdown and is only removed with **Unban**.
- Rules survive a router reboot, unlike airCube bans.
- Verified against firmware V1.0.10P2N21 with `tool/zte_smoke.ps1`. Other
  firmware may differ.
- The device list only contains devices that are connected right now.
- Rule names are limited to 32 ASCII characters; other characters in a
  nickname are replaced.
- Captured from firmware V1.0.10P2N21. The requests for adding and deleting
  rules were verified on a real router. Switching the MAC filter on was not,
  which is why Naptime reads the setting back instead of trusting the reply.

## Security notes

- The router uses a self-signed certificate. Naptime accepts an invalid
  certificate **only** for the router address you configured; every other
  host gets normal TLS validation. Use it on your own trusted LAN.
- With "Remember me" on, credentials are stored with
  `flutter_secure_storage` (Android Keystore / Windows Credential Locker).
  Otherwise they are kept in memory for the session only.
- Credentials are stored per router profile.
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
2. Pick the router type. The address is prefilled (`192.168.2.1` for the
   airCube, `192.168.1.1` for the ZTE F1611A); enter username and password.
3. Tap a device, choose a nap length.
4. Optional: enable **Watch target** on the device before napping it, and
   leave the app open.

The router IP can be changed later under Settings. To add another router,
open the router menu in the app bar and choose **Add router…**.

## Project layout

```
lib/
  data/router_client.dart    RouterClient interface, profiles, router types
  data/aircube_client.dart   airCube ubus client
  data/zte_f1611a_client.dart ZTE F1611A web interface client
  data/zte_integrity.dart    request signing the ZTE web interface expects
  data/local_store.dart      profiles, nicknames, watch lists, block timers,
                             credentials
  data/models.dart           leases, devices, watch targets
  logic/watch_logic.dart     pure re-ban and merge logic
  state/providers.dart       Riverpod state: profiles, auth, devices, watch
                             loop, block expiry
  ui/                        screens
test/                        clients (mock HTTP, fake XML/HTML), watch logic,
                             controllers, profiles, UI smoke tests
tool/zte_smoke.ps1           live check against a real ZTE F1611A
```

### Live check against a ZTE F1611A

`tool/zte_smoke.ps1` logs in to your own router, blocks one device for a
minute, removes the block and checks every step. It asks for the admin
password at a hidden prompt, keeps it in the process environment for the run
only, and prints MAC addresses masked. Run it without arguments to list the
devices and choose one; `-Probe` only reads and changes nothing.

```powershell
.\tool\zte_smoke.ps1
```

## License

MIT, see [LICENSE](LICENSE).
