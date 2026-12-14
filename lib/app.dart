import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'state/providers.dart';
import 'ui/devices_screen.dart';
import 'ui/login_screen.dart';

const _seed = Color(0xFF6C63FF);

class NaptimeApp extends ConsumerStatefulWidget {
  const NaptimeApp({super.key});

  @override
  ConsumerState<NaptimeApp> createState() => _NaptimeAppState();
}

class _NaptimeAppState extends ConsumerState<NaptimeApp>
    with WidgetsBindingObserver {
  final _messengerKey = GlobalKey<ScaffoldMessengerState>();
  final _navigatorKey = GlobalKey<NavigatorState>();
  bool _restoring = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Future.microtask(() async {
      await ref.read(authProvider.notifier).restore();
      if (mounted) setState(() => _restoring = false);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Timers do not run while the app is suspended, so catch up on resume:
  /// blocks that expired in the meantime are removed right away.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (!ref.read(authProvider).loggedIn) return;
    ref.read(devicesProvider.notifier).resume();
  }

  void _showEvent(NapEvent event) {
    final messenger = _messengerKey.currentState;
    if (messenger == null) return;
    final scheme = Theme.of(messenger.context).colorScheme;
    final (icon, color) = switch (event.kind) {
      NapEventKind.error => (Icons.error_outline, scheme.error),
      NapEventKind.reban => (Icons.shield_moon_outlined, scheme.tertiary),
      NapEventKind.banExpired => (Icons.alarm_on_outlined, scheme.primary),
      NapEventKind.info => (Icons.info_outline, scheme.primary),
    };
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: event.kind == NapEventKind.error ? 8 : 4),
        content: Row(
          children: [
            Icon(icon, color: color),
            const SizedBox(width: 12),
            Expanded(child: Text(event.message)),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(napEventStreamProvider, (_, next) {
      final event = next.valueOrNull;
      if (event != null) _showEvent(event);
    });
    // Close settings / sheets when the session ends, whatever the reason.
    ref.listen(authProvider.select((s) => s.loggedIn), (_, loggedIn) {
      if (!loggedIn) {
        _navigatorKey.currentState?.popUntil((route) => route.isFirst);
      }
    });
    final loggedIn = ref.watch(authProvider.select((s) => s.loggedIn));

    return MaterialApp(
      title: 'Naptime',
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: _messengerKey,
      navigatorKey: _navigatorKey,
      themeMode: ThemeMode.system,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: _seed),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: _seed,
          brightness: Brightness.dark,
        ),
      ),
      home: _restoring
          ? const Scaffold(body: Center(child: CircularProgressIndicator()))
          : loggedIn
          ? const DevicesScreen()
          : const LoginScreen(),
    );
  }
}
