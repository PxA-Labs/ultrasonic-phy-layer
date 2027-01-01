// Soundwave App — main entry point.
// Initializes state management and renders the material app.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import 'onboarding/onboarding_screen.dart';
import 'state/app_state.dart';
import 'state/settings_store.dart';
import 'state/ui_preferences.dart';
import 'screens/dashboard.dart';
import 'screens/monitor.dart';
import 'screens/settings.dart';
import 'services/mic_permission.dart';
import 'theme/soundwave_theme.dart';
import 'widgets/mic_permission_gate.dart';
import 'widgets/transfer_notice_listener.dart';

void main() {
  runApp(const SoundwaveApp());
}

class SoundwaveApp extends StatelessWidget {
  final AppState? appState;
  final UiPreferences? uiPreferences;
  const SoundwaveApp({super.key, this.appState, this.uiPreferences});

  static AppState _defaultAppState() {
    final state = AppState(store: SharedPreferencesSettingsStore());
    state.restoreSettings();
    return state;
  }

  static UiPreferences _defaultUiPreferences() {
    final store =
        SharedPreferencesSettingsStore(prefix: UiPreferences.storePrefix);
    return UiPreferences(store: store)..restore();
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(
          create: (_) => appState ?? _defaultAppState(),
        ),
        ChangeNotifierProvider(
          create: (_) => uiPreferences ?? _defaultUiPreferences(),
        ),
      ],
      child: Consumer<UiPreferences>(
        builder: (context, prefs, _) => MaterialApp(
          title: 'Soundwave',
          theme: SoundwaveTheme.light,
          darkTheme: SoundwaveTheme.dark,
          themeMode: prefs.themeMode,
          home: const AppRoot(),
        ),
      ),
    );
  }
}

/// Shows the onboarding tutorial on first launch, then the main shell.
///
/// Microphone permission has one flow: on first launch the onboarding
/// microphone page explains and requests it, so the launch-time
/// [MicPermissionGate] stays quiet for the rest of that session. On later
/// launches the gate explains and asks again only if access is still missing
/// (and starting capture asks via MicPermission.ensureGranted as before).
class AppRoot extends StatefulWidget {
  /// Overrides platform detection for the gate and the onboarding
  /// permission button (tests).
  final bool? micGateEnabled;
  final Future<bool> Function() checkMicGranted;
  final Future<bool> Function() requestMic;

  const AppRoot({
    super.key,
    this.micGateEnabled,
    this.checkMicGranted = MicPermission.isGranted,
    this.requestMic = MicPermission.request,
  });

  @override
  State<AppRoot> createState() => _AppRootState();
}

class _AppRootState extends State<AppRoot> {
  bool _onboardedThisSession = false;

  void _finishOnboarding(UiPreferences prefs) {
    setState(() => _onboardedThisSession = true);
    prefs.completeOnboarding();
  }

  @override
  Widget build(BuildContext context) {
    final prefs = context.watch<UiPreferences>();
    if (!prefs.isLoaded) {
      // Preferences load in a frame or two; avoid flashing the wrong screen.
      return const Scaffold();
    }
    if (!prefs.onboardingComplete) {
      return OnboardingScreen(
        onFinished: () => _finishOnboarding(prefs),
        requestMicPermission: widget.requestMic,
        // Same platform switch as the gate: no button where there is no
        // runtime permission to ask for.
        showMicPermissionButton: widget.micGateEnabled,
      );
    }
    if (_onboardedThisSession) return const MainShell();
    return MicPermissionGate(
      enabled: widget.micGateEnabled,
      checkGranted: widget.checkMicGranted,
      requestPermission: widget.requestMic,
      child: const MainShell(),
    );
  }
}

class MainShell extends StatefulWidget {
  const MainShell({super.key});
  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  int _currentIndex = 0;
  final FocusNode _shellFocus = FocusNode(debugLabel: 'MainShell');
  final List<Widget> _screens = const [
    DashboardScreen(),
    MonitorScreen(),
    SettingsScreen(),
  ];

  /// Ctrl+1..3 (Cmd+1..3 on macOS) switch tabs (#93).
  static const List<LogicalKeyboardKey> _tabKeys = [
    LogicalKeyboardKey.digit1,
    LogicalKeyboardKey.digit2,
    LogicalKeyboardKey.digit3,
  ];

  void _select(int i) {
    if (i == _currentIndex) return;
    setState(() => _currentIndex = i);
    // Tab then starts from the top of the newly shown screen.
    _shellFocus.requestFocus();
  }

  @override
  void dispose() {
    _shellFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        for (var i = 0; i < _tabKeys.length; i++) ...{
          SingleActivator(_tabKeys[i], control: true): () => _select(i),
          SingleActivator(_tabKeys[i], meta: true): () => _select(i),
        },
      },
      child: Focus(
        focusNode: _shellFocus,
        autofocus: true,
        skipTraversal: true,
        // Keyboard order: the visible screen's controls first (in reading
        // order), then the navigation bar. Screens hidden by the
        // IndexedStack are excluded so Tab never lands on an invisible
        // control.
        child: FocusTraversalGroup(
          policy: OrderedTraversalPolicy(),
          child: Scaffold(
            body: TransferNoticeListener(
              child: IndexedStack(
                index: _currentIndex,
                children: [
                  for (var i = 0; i < _screens.length; i++)
                    ExcludeFocus(
                      excluding: i != _currentIndex,
                      child: FocusTraversalOrder(
                        order: const NumericFocusOrder(1),
                        child: FocusTraversalGroup(child: _screens[i]),
                      ),
                    ),
                ],
              ),
            ),
            bottomNavigationBar: FocusTraversalOrder(
              order: const NumericFocusOrder(2),
              child: NavigationBar(
                selectedIndex: _currentIndex,
                onDestinationSelected: _select,
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.dashboard),
                    label: 'Dashboard',
                    tooltip: 'Dashboard (Ctrl+1)',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.show_chart),
                    label: 'Monitor',
                    tooltip: 'Monitor (Ctrl+2)',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.settings),
                    label: 'Settings',
                    tooltip: 'Settings (Ctrl+3)',
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
