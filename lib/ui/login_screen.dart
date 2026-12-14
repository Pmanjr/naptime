import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/router_client.dart';
import '../state/providers.dart';

final _hostPattern = RegExp(r'^[A-Za-z0-9]([A-Za-z0-9.\-]*[A-Za-z0-9])?$');

/// Validates a router address (IPv4 address or host name, no scheme or path).
String? validateRouterHost(String? value) {
  final host = value?.trim() ?? '';
  if (host.isEmpty) return 'Enter the router address';
  if (!_hostPattern.hasMatch(host)) return 'Enter an IP address or host name';
  return null;
}

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _host = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();

  /// The saved profile being signed in to, or null for a new router.
  String? _profileId;
  RouterType _type = RouterType.aircube;
  bool _remember = true;
  bool _obscure = true;

  @override
  void initState() {
    super.initState();
    final wantsNew = ref.read(newRouterRequestedProvider);
    _select(wantsNew ? null : ref.read(authProvider).active);
    if (wantsNew) {
      Future.microtask(
        () => ref.read(newRouterRequestedProvider.notifier).state = false,
      );
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _host.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  /// Fills the form from a saved profile, or resets it for a new router.
  void _select(RouterProfile? profile) {
    _profileId = profile?.id;
    _type = profile?.type ?? RouterType.aircube;
    _name.text = profile?.name ?? '';
    _host.text = profile?.host ?? _type.defaultHost;
    _username.clear();
    _password.clear();
    if (profile == null) return;
    ref.read(authProvider.notifier).savedUsername(profile.id).then((username) {
      if (username != null &&
          mounted &&
          _profileId == profile.id &&
          _username.text.isEmpty) {
        _username.text = username;
      }
    });
  }

  void _setType(RouterType type) {
    setState(() {
      // Follow the model's default address unless the user typed their own.
      if (_host.text.trim().isEmpty || _host.text.trim() == _type.defaultHost) {
        _host.text = type.defaultHost;
      }
      _type = type;
    });
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    await ref
        .read(authProvider.notifier)
        .login(
          profileId: _profileId,
          type: _type,
          name: _name.text,
          host: _host.text,
          username: _username.text.trim(),
          password: _password.text,
          remember: _remember,
        );
  }

  @override
  Widget build(BuildContext context) {
    final auth = ref.watch(authProvider);
    final theme = Theme.of(context);
    final profiles = auth.profiles;
    // The profile may have been deleted while this screen was open.
    final selectedId = profiles.any((p) => p.id == _profileId)
        ? _profileId
        : null;

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Form(
                key: _formKey,
                child: AutofillGroup(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Icon(
                        Icons.bedtime_outlined,
                        size: 64,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'Naptime',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.headlineMedium,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Sign in to your router',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 32),
                      if (profiles.isNotEmpty) ...[
                        DropdownButtonFormField<String?>(
                          key: ValueKey('profile-$selectedId'),
                          initialValue: selectedId,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            labelText: 'Saved router',
                            prefixIcon: Icon(Icons.bookmark_outline),
                            border: OutlineInputBorder(),
                          ),
                          items: [
                            for (final p in profiles)
                              DropdownMenuItem(
                                value: p.id,
                                child: Text(
                                  '${p.name} · ${p.host}',
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            const DropdownMenuItem(
                              value: null,
                              child: Text('New router…'),
                            ),
                          ],
                          onChanged: auth.busy
                              ? null
                              : (id) => setState(
                                  () => _select(
                                    profiles
                                        .where((p) => p.id == id)
                                        .firstOrNull,
                                  ),
                                ),
                        ),
                        const SizedBox(height: 16),
                      ],
                      SegmentedButton<RouterType>(
                        segments: [
                          for (final type in RouterType.values)
                            ButtonSegment(value: type, label: Text(type.label)),
                        ],
                        selected: {_type},
                        onSelectionChanged: auth.busy
                            ? null
                            : (selection) => _setType(selection.first),
                      ),
                      const SizedBox(height: 16),
                      TextFormField(
                        controller: _name,
                        enabled: !auth.busy,
                        maxLength: 30,
                        decoration: InputDecoration(
                          labelText: 'Name (optional)',
                          hintText: _type.label,
                          counterText: '',
                          prefixIcon: const Icon(Icons.label_outline),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 16),
                      TextFormField(
                        controller: _host,
                        enabled: !auth.busy,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        decoration: const InputDecoration(
                          labelText: 'Router IP',
                          prefixIcon: Icon(Icons.router_outlined),
                          border: OutlineInputBorder(),
                        ),
                        validator: validateRouterHost,
                      ),
                      const SizedBox(height: 16),
                      TextFormField(
                        controller: _username,
                        enabled: !auth.busy,
                        autocorrect: false,
                        autofillHints: const [AutofillHints.username],
                        textInputAction: TextInputAction.next,
                        decoration: const InputDecoration(
                          labelText: 'Username',
                          prefixIcon: Icon(Icons.person_outline),
                          border: OutlineInputBorder(),
                        ),
                        validator: (v) => (v == null || v.trim().isEmpty)
                            ? 'Enter the username'
                            : null,
                      ),
                      const SizedBox(height: 16),
                      TextFormField(
                        controller: _password,
                        enabled: !auth.busy,
                        obscureText: _obscure,
                        autocorrect: false,
                        enableSuggestions: false,
                        autofillHints: const [AutofillHints.password],
                        onFieldSubmitted: (_) => _submit(),
                        decoration: InputDecoration(
                          labelText: 'Password',
                          prefixIcon: const Icon(Icons.lock_outline),
                          border: const OutlineInputBorder(),
                          suffixIcon: IconButton(
                            tooltip: _obscure ? 'Show' : 'Hide',
                            icon: Icon(
                              _obscure
                                  ? Icons.visibility_outlined
                                  : Icons.visibility_off_outlined,
                            ),
                            onPressed: () =>
                                setState(() => _obscure = !_obscure),
                          ),
                        ),
                        validator: (v) => (v == null || v.isEmpty)
                            ? 'Enter the password'
                            : null,
                      ),
                      if (_type == RouterType.zteF1611a) ...[
                        const SizedBox(height: 12),
                        Text(
                          'This router allows one admin session at a time: '
                          'signing in here signs the browser out, and the '
                          'other way round.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      CheckboxListTile(
                        value: _remember,
                        onChanged: auth.busy
                            ? null
                            : (v) => setState(() => _remember = v ?? false),
                        title: const Text('Remember me'),
                        controlAffinity: ListTileControlAffinity.leading,
                        contentPadding: EdgeInsets.zero,
                      ),
                      if (auth.error != null) ...[
                        const SizedBox(height: 8),
                        Text(
                          auth.error!,
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                      ],
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: auth.busy ? null : _submit,
                        icon: auth.busy
                            ? const SizedBox.square(
                                dimension: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.login),
                        label: Text(auth.busy ? 'Signing in…' : 'Sign in'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
