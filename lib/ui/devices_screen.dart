import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../state/providers.dart';
import 'device_sheet.dart';
import 'profile_switcher.dart';
import 'settings_screen.dart';

class DevicesScreen extends ConsumerWidget {
  const DevicesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(devicesProvider);
    final now = ref.watch(tickerProvider).valueOrNull ?? DateTime.now();
    final active = state.activeTargets(now);
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const ProfileSwitcher(),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh),
            onPressed: () => ref.read(devicesProvider.notifier).refresh(),
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const SettingsScreen()),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          if (active.isNotEmpty) _WatchBanner(targets: active, now: now),
          if (state.heldBlocks > 0) _HeldBlocksBanner(count: state.heldBlocks),
          if (state.error != null)
            MaterialBanner(
              content: Text(state.error!),
              leading: Icon(
                Icons.wifi_off_outlined,
                color: theme.colorScheme.error,
              ),
              actions: [
                TextButton(
                  onPressed: () => ref.read(devicesProvider.notifier).refresh(),
                  child: const Text('Retry'),
                ),
              ],
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () => ref.read(devicesProvider.notifier).refresh(),
              child: state.devices.isEmpty
                  ? _EmptyList(loading: state.loading)
                  : ListView.builder(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: state.devices.length,
                      itemBuilder: (context, i) =>
                          _DeviceTile(device: state.devices[i], now: now),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _WatchBanner extends StatelessWidget {
  const _WatchBanner({required this.targets, required this.now});

  final List<WatchTarget> targets;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final latest = targets
        .map((t) => t.napUntil!)
        .reduce((a, b) => a.isAfter(b) ? a : b);
    final count = targets.length == 1
        ? '1 target'
        : '${targets.length} targets';

    return Material(
      color: scheme.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Icon(Icons.shield_moon, color: scheme.onTertiaryContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Watch mode active',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: scheme.onTertiaryContainer,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Text(
                    '$count · ${formatRemaining(latest.difference(now))} left '
                    '· keep the app open',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: scheme.onTertiaryContainer,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyList extends StatelessWidget {
  const _EmptyList({required this.loading});

  final bool loading;

  @override
  Widget build(BuildContext context) {
    // A scrollable child keeps pull-to-refresh working on an empty list.
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: SizedBox(
          height: constraints.maxHeight,
          child: Center(
            child: loading
                ? const CircularProgressIndicator()
                : const Text('No devices found. Pull to refresh.'),
          ),
        ),
      ),
    );
  }
}

class _DeviceTile extends StatelessWidget {
  const _DeviceTile({required this.device, required this.now});

  final Device device;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dotColor = device.banned
        ? scheme.error
        : device.online
        ? Colors.green
        : scheme.outlineVariant;
    final details = [
      device.mac,
      if (device.ip != null) device.ip!,
      if (device.wired) device.port ?? 'Wired',
      if (device.isThisDevice) 'This device',
    ].join(' · ');

    return ListTile(
      leading: Tooltip(
        message: device.banned
            ? 'Banned'
            : device.online
            ? 'Online'
            : 'Offline',
        child: Icon(Icons.circle, size: 14, color: dotColor),
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(device.displayName, overflow: TextOverflow.ellipsis),
          ),
          if (device.isTarget) ...[
            const SizedBox(width: 6),
            Tooltip(
              message: 'Watch target',
              child: Icon(Icons.gps_fixed, size: 16, color: scheme.tertiary),
            ),
          ],
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (device.nickname != null && device.hostname != null)
            Text(device.hostname!, overflow: TextOverflow.ellipsis),
          Text(details, overflow: TextOverflow.ellipsis),
        ],
      ),
      trailing: device.banned ? BanBadge(device: device, now: now) : null,
      onTap: () => showDeviceSheet(context, device.mac),
    );
  }
}

/// Shown while the router holds blocks that only this app removes.
class _HeldBlocksBanner extends StatelessWidget {
  const _HeldBlocksBanner({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Icon(Icons.hourglass_top, color: scheme.onSecondaryContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                '${count == 1 ? '1 block stays' : '$count blocks stay'} until '
                'Naptime removes ${count == 1 ? 'it' : 'them'}. Keep the app '
                'open.',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: scheme.onSecondaryContainer,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// "BANNED · 1h12m left" badge. The time is only known for bans issued by
/// this app.
class BanBadge extends StatelessWidget {
  const BanBadge({super.key, required this.device, required this.now});

  final Device device;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final until = device.bannedUntil;
    final label = until == null
        ? 'BANNED'
        : 'BANNED · ${formatRemaining(until.difference(now))} left';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: scheme.onErrorContainer,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }
}
