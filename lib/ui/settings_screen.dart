import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/router_client.dart';
import '../state/providers.dart';
import 'login_screen.dart';
import 'profile_switcher.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  Future<void> _editHost(BuildContext context, WidgetRef ref) async {
    final current = ref.read(authProvider).active?.host ?? '';
    final host = await showDialog<String>(
      context: context,
      builder: (_) => _RouterHostDialog(initial: current),
    );
    if (host == null || host == current || !context.mounted) return;
    if (!await confirmLeaveHeldBlocks(context, ref)) return;
    if (!context.mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    await ref.read(authProvider.notifier).changeActiveHost(host);
  }

  Future<void> _logout(
    BuildContext context,
    WidgetRef ref, {
    required bool forget,
  }) async {
    if (!await confirmLeaveHeldBlocks(context, ref)) return;
    if (!context.mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    await ref.read(authProvider.notifier).logout(forget: forget);
  }

  Future<void> _delete(
    BuildContext context,
    WidgetRef ref,
    RouterProfile profile,
  ) async {
    if (!await confirmLeaveHeldBlocks(context, ref)) return;
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${profile.name}?'),
        content: const Text(
          'This forgets the saved login, watch list and block timers for '
          'this router. Nicknames are kept.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    await ref.read(authProvider.notifier).deleteProfile(profile.id);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profile = ref.watch(authProvider.select((s) => s.active));
    final targets = ref.watch(devicesProvider.select((s) => s.targets));
    final capabilities = ref.watch(routerCapabilitiesProvider);
    final appHoldsBlocks = !(capabilities?.routerExpiresBlocks ?? true);

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          if (profile != null) ...[
            ListTile(
              leading: const Icon(Icons.dns_outlined),
              title: Text(profile.name),
              subtitle: Text(profile.type.label),
            ),
            ListTile(
              leading: const Icon(Icons.router_outlined),
              title: const Text('Router IP'),
              subtitle: Text(profile.host),
              trailing: const Icon(Icons.edit_outlined),
              onTap: () => _editHost(context, ref),
            ),
          ],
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
            leading: const Icon(Icons.key_off_outlined),
            title: const Text('Sign out and forget saved login'),
            onTap: () => _logout(context, ref, forget: true),
          ),
          if (profile != null)
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Remove this router'),
              onTap: () => _delete(context, ref, profile),
            ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.info_outline),
            title: const Text('Good to know'),
            subtitle: Text(
              appHoldsBlocks
                  ? 'This router has no block timer: a block stays until '
                        'Naptime removes it, so keep the app open (a Windows '
                        'PC is the best host). Blocked devices stay on the '
                        'WiFi but lose internet access; mobile data still '
                        'works. The router allows one admin session, so '
                        'using its web page signs Naptime out and back.'
                  : 'Bans only block WiFi on this router, not mobile data. '
                        'Watch mode only runs while the app is open. '
                        'Bans are cleared when the router reboots.',
            ),
          ),
        ],
      ),
    );
  }
}

class _RouterHostDialog extends StatefulWidget {
  const _RouterHostDialog({required this.initial});

  final String initial;

  @override
  State<_RouterHostDialog> createState() => _RouterHostDialogState();
}

class _RouterHostDialogState extends State<_RouterHostDialog> {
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
