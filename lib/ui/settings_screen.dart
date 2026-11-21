import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';
import 'login_screen.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  Future<void> _editRouterIp(BuildContext context, WidgetRef ref) async {
    final current = ref.read(authProvider).routerIp;
    final ip = await showDialog<String>(
      context: context,
      builder: (_) => _RouterIpDialog(initial: current),
    );
    if (ip == null || ip == current || !context.mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    await ref.read(authProvider.notifier).changeRouterIp(ip);
  }

  Future<void> _logout(
    BuildContext context,
    WidgetRef ref, {
    required bool forget,
  }) async {
    Navigator.of(context).popUntil((route) => route.isFirst);
    await ref.read(authProvider.notifier).logout(forget: forget);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final routerIp = ref.watch(authProvider.select((s) => s.routerIp));
    final targets = ref.watch(devicesProvider.select((s) => s.targets));

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(Icons.router_outlined),
            title: const Text('Router IP'),
            subtitle: Text(routerIp),
            trailing: const Icon(Icons.edit_outlined),
            onTap: () => _editRouterIp(context, ref),
          ),
          ListTile(
            leading: const Icon(Icons.gps_fixed),
            title: const Text('Watch list'),
            subtitle: Text(
              targets.isEmpty
                  ? 'No targets. Tap a device and enable "Watch target".'
                  : targets.map((t) => t.hostname ?? t.mac).join(', '),
            ),
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.logout),
            title: const Text('Sign out'),
            onTap: () => _logout(context, ref, forget: false),
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: const Text('Sign out and forget saved login'),
            onTap: () => _logout(context, ref, forget: true),
          ),
          const Divider(),
          const ListTile(
            leading: Icon(Icons.info_outline),
            title: Text('Good to know'),
            subtitle: Text(
              'Bans only block WiFi on this router, not mobile data. '
              'Watch mode only runs while the app is open. '
              'Bans are cleared when the router reboots.',
            ),
          ),
        ],
      ),
    );
  }
}

class _RouterIpDialog extends StatefulWidget {
  const _RouterIpDialog({required this.initial});

  final String initial;

  @override
  State<_RouterIpDialog> createState() => _RouterIpDialogState();
}

class _RouterIpDialogState extends State<_RouterIpDialog> {
  final _formKey = GlobalKey<FormState>();
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    Navigator.of(context).pop(_controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Router IP'),
      content: Form(
        key: _formKey,
        child: TextFormField(
          controller: _controller,
          autofocus: true,
          autocorrect: false,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
            helperText: 'Changing this signs you out',
            border: OutlineInputBorder(),
          ),
          validator: validateRouterHost,
          onFieldSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Save')),
      ],
    );
  }
}
