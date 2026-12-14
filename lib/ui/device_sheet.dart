import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../state/providers.dart';
import 'devices_screen.dart';

const _presets = <(String, Duration)>[
  ('60s', Duration(seconds: 60)),
  ('2m', Duration(minutes: 2)),
  ('5m', Duration(minutes: 5)),
  ('30m', Duration(minutes: 30)),
  ('3h', Duration(hours: 3)),
];

Future<void> showDeviceSheet(BuildContext context, String mac) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => _DeviceSheet(mac: mac),
  );
}

class _DeviceSheet extends ConsumerStatefulWidget {
  const _DeviceSheet({required this.mac});

  final String mac;

  @override
  ConsumerState<_DeviceSheet> createState() => _DeviceSheetState();
}

class _DeviceSheetState extends ConsumerState<_DeviceSheet> {
  bool _busy = false;

  Future<void> _run(Future<bool> Function() action) async {
    setState(() => _busy = true);
    final ok = await action();
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) Navigator.of(context).pop();
  }

  Future<void> _custom(Device device) async {
    final duration = await showDialog<Duration>(
      context: context,
      builder: (_) => const _CustomDurationDialog(),
    );
    if (duration == null || !mounted) return;
    await _run(() => ref.read(devicesProvider.notifier).nap(device, duration));
  }

  Future<void> _rename(Device device) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _NicknameDialog(initial: device.nickname ?? ''),
    );
    if (name == null) return;
    ref.read(devicesProvider.notifier).setNickname(device.mac, name);
  }

  @override
  Widget build(BuildContext context) {
    final devices = ref.watch(devicesProvider.select((s) => s.devices));
    final now = ref.watch(tickerProvider).valueOrNull ?? DateTime.now();
    final device = devices.where((d) => d.mac == widget.mac).firstOrNull;
    final theme = Theme.of(context);

    if (device == null) {
      return const Padding(
        padding: EdgeInsets.all(32),
        child: Text('This device is no longer listed.'),
      );
    }

    final controller = ref.read(devicesProvider.notifier);
    final capabilities = ref.watch(routerCapabilitiesProvider);
    final appHoldsBlock = !(capabilities?.routerExpiresBlocks ?? true);
    final keepsWifi = !(capabilities?.blocksWifiAssociation ?? true);
    final canNap = !_busy && !device.isThisDevice;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          24,
          0,
          24,
          24 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    device.displayName,
                    style: theme.textTheme.titleLarge,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  tooltip: 'Set nickname',
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: () => _rename(device),
                ),
              ],
            ),
            Text(
              [
                if (device.nickname != null && device.hostname != null)
                  device.hostname!,
                device.mac,
                if (device.ip != null) device.ip!,
              ].join(' · '),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (device.banned) ...[
              const SizedBox(height: 12),
              BanBadge(device: device, now: now),
            ],
            const SizedBox(height: 20),
            Text('Nap mode', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            if (device.isThisDevice)
              const _Note(
                icon: Icons.phonelink_lock_outlined,
                text:
                    'This is the device Naptime is running on. It cannot be '
                    'blocked.',
              ),
            if (appHoldsBlock && !device.isThisDevice)
              _Note(
                icon: Icons.hourglass_top,
                text:
                    'Block stays until Naptime removes it. Keep the app open'
                    '${keepsWifi ? '. The device stays on the WiFi but loses '
                              'internet access.' : '.'}',
              ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (label, duration) in _presets)
                  FilledButton.tonal(
                    onPressed: canNap
                        ? () => _run(() => controller.nap(device, duration))
                        : null,
                    child: Text(label),
                  ),
                OutlinedButton(
                  onPressed: canNap ? () => _custom(device) : null,
                  child: const Text('Custom'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              secondary: const Icon(Icons.gps_fixed),
              title: const Text('Watch target'),
              subtitle: const Text(
                'Re-ban during a nap if it reconnects, even with a new MAC',
              ),
              value: device.isTarget,
              onChanged: _busy ? null : (_) => controller.toggleTarget(device),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _busy || !device.banned
                    ? null
                    : () => _run(() => controller.unban(device)),
                icon: const Icon(Icons.lock_open_outlined),
                label: const Text('Unban'),
              ),
            ),
            if (_busy) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
          ],
        ),
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}

class _CustomDurationDialog extends StatefulWidget {
  const _CustomDurationDialog();

  @override
  State<_CustomDurationDialog> createState() => _CustomDurationDialogState();
}

class _CustomDurationDialogState extends State<_CustomDurationDialog> {
  final _hours = TextEditingController(text: '0');
  final _minutes = TextEditingController(text: '45');
  String? _error;

  @override
  void dispose() {
    _hours.dispose();
    _minutes.dispose();
    super.dispose();
  }

  void _submit() {
    final hours = int.tryParse(_hours.text.trim().isEmpty ? '0' : _hours.text);
    final minutes = int.tryParse(
      _minutes.text.trim().isEmpty ? '0' : _minutes.text,
    );
    if (hours == null || minutes == null) {
      setState(() => _error = 'Enter whole numbers');
      return;
    }
    final duration = Duration(hours: hours, minutes: minutes);
    if (duration < const Duration(minutes: 1) ||
        duration > const Duration(hours: 24)) {
      setState(() => _error = 'Pick between 1 minute and 24 hours');
      return;
    }
    Navigator.of(context).pop(duration);
  }

  @override
  Widget build(BuildContext context) {
    Widget field(TextEditingController c, String label) => Expanded(
      child: TextField(
        controller: c,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(3),
        ],
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        ),
        onSubmitted: (_) => _submit(),
      ),
    );

    return AlertDialog(
      title: const Text('Custom nap'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              field(_hours, 'Hours'),
              const SizedBox(width: 12),
              field(_minutes, 'Minutes'),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Start nap')),
      ],
    );
  }
}

class _NicknameDialog extends StatefulWidget {
  const _NicknameDialog({required this.initial});

  final String initial;

  @override
  State<_NicknameDialog> createState() => _NicknameDialogState();
}

class _NicknameDialogState extends State<_NicknameDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Nickname'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 40,
        decoration: const InputDecoration(
          hintText: 'Leave empty to clear',
          border: OutlineInputBorder(),
        ),
        onSubmitted: (v) => Navigator.of(context).pop(v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: const Text('Save'),
        ),
      ],
    );
  }
}
