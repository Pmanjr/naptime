import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';

const _addRouter = '\u0000add-router';

/// Asks before leaving a router that still holds blocks only this app can
/// remove. Returns true when it is fine to go on.
Future<bool> confirmLeaveHeldBlocks(BuildContext context, WidgetRef ref) async {
  final held = ref.read(devicesProvider).heldBlocks;
  if (held == 0) return true;
  final answer = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      icon: const Icon(Icons.warning_amber_outlined),
      title: const Text('Blocks still active'),
      content: Text(
        '${held == 1 ? '1 device is' : '$held devices are'} blocked on this '
        'router and only Naptime removes the block. If you leave now, '
        '${held == 1 ? 'it stays' : 'they stay'} blocked until you sign in '
        'to this router again or unban first.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Stay'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Leave anyway'),
        ),
      ],
    ),
  );
  return answer ?? false;
}

/// App bar title that shows the active router and switches between saved
/// ones.
class ProfileSwitcher extends ConsumerWidget {
  const ProfileSwitcher({super.key});

  Future<void> _onSelected(
    BuildContext context,
    WidgetRef ref,
    String value,
  ) async {
    final auth = ref.read(authProvider);
    if (value == auth.activeId) return;
    if (!await confirmLeaveHeldBlocks(context, ref)) return;
    final controller = ref.read(authProvider.notifier);
    if (value == _addRouter) {
      ref.read(newRouterRequestedProvider.notifier).state = true;
      await controller.logout();
    } else {
      await controller.switchProfile(value);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final auth = ref.watch(authProvider);
    final active = auth.active;
    final theme = Theme.of(context);

    return PopupMenuButton<String>(
      tooltip: 'Switch router',
      position: PopupMenuPosition.under,
      onSelected: (value) => _onSelected(context, ref, value),
      itemBuilder: (context) => [
        for (final profile in auth.profiles)
          PopupMenuItem(
            value: profile.id,
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                profile.id == auth.activeId
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
              ),
              title: Text(profile.name, overflow: TextOverflow.ellipsis),
              subtitle: Text('${profile.type.label} · ${profile.host}'),
            ),
          ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: _addRouter,
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.add),
            title: Text('Add router…'),
          ),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    active?.name ?? 'Naptime',
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium,
                  ),
                  if (active != null)
                    Text(
                      '${active.type.label} · ${active.host}',
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
            const Icon(Icons.arrow_drop_down),
          ],
        ),
      ),
    );
  }
}
