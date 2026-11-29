import 'dart:async';
import 'package:aves/bird_companion/core/diagnostics/phone_diagnostic_widgets.dart';
import 'package:aves/bird_companion/app/app_dependencies.dart';
import 'package:aves/bird_companion/app/app_router.dart';
import 'package:aves/bird_companion/app/theme/bird_ui.dart';
import 'package:aves/bird_companion/core/session/device_session.dart';
import 'package:aves/bird_companion/core/session/device_session_cubit.dart';
import 'package:aves/bird_companion/core/widgets/disconnected_banner.dart';
import 'package:aves/bird_companion/core/widgets/bird_feedback.dart';
import 'package:aves/bird_companion/core/widgets/lazy_indexed_stack.dart';
import 'package:aves/bird_companion/core/widgets/tab_back_dispatch.dart';
import 'package:aves/bird_companion/features/gallery/presentation/album_home_page.dart';
import 'package:aves/bird_companion/features/settings/presentation/settings_experience_root.dart';
import 'package:aves/bird_companion/features/tasks/presentation/task_experience_root.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

class BirdAppShell extends StatefulWidget {
  const BirdAppShell({super.key, this.initialIndex = 0, this.initialRoute, this.onGenerateRoute});
  final int initialIndex;
  final String? initialRoute;
  final RouteFactory? onGenerateRoute;

  @override
  State<BirdAppShell> createState() => _BirdAppShellState();
}

class _BirdAppShellState extends State<BirdAppShell> with WidgetsBindingObserver {
  bool _leftForeground = false;
  late int _selectedIndex;
  late final ValueNotifier<int> _selectedTab;
  late final ValueNotifier<AlbumFocusRequest?> _albumFocusRequest;
  int _albumFocusGeneration = 0;
  var _bottomNavigationVisible = true;
  final _navigatorKeys = List.generate(3, (_) => GlobalKey<NavigatorState>());

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _selectedIndex = widget.initialIndex.clamp(0, 2).toInt();
    _selectedTab = ValueNotifier(_selectedIndex);
    _albumFocusRequest = ValueNotifier<AlbumFocusRequest?>(null);
    final initialRoute = widget.initialRoute;
    if (initialRoute != null && initialRoute.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _navigatorKeys[_selectedIndex].currentState?.pushNamed(initialRoute);
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _albumFocusRequest.dispose();
    _selectedTab.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) _leftForeground = true;
    if (state == AppLifecycleState.resumed && _leftForeground) {
      _leftForeground = false;
      final dependencies = BirdCompanionScope.maybeOf(context);
      if (dependencies?.deviceSessionCubit.provisioningHandoffActive == false) unawaited(dependencies!.deviceSessionCubit.verifySavedSession(intent: 'foreground_resume'));
    }
  }

  static const _destinations = <NavigationDestination>[
    NavigationDestination(icon: Icon(Icons.photo_outlined), selectedIcon: Icon(Icons.photo), label: '相册'),
    NavigationDestination(icon: Icon(Icons.task_outlined), selectedIcon: Icon(Icons.task), label: '任务'),
    NavigationDestination(
      icon: Icon(Icons.devices_outlined),
      selectedIcon: Icon(Icons.devices_rounded),
      label: '设备',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    BirdCompanionScope.maybeOf(context)?.phoneDiagnostics.setActiveTab(_selectedIndex);
    return Scaffold(
      body: BirdShellNavigation(
        selectTab: _selectTab,
        openTabRoute: _openTabRoute,
        setBottomNavigationVisible: _setBottomNavigationVisible,
        // The task tab's connection banner sits above its nested Scaffold.
        // Consume the top inset here so both the banner and page stay below
        // the status bar without applying the inset twice inside the page.
        child: SafeArea(
          top: _selectedIndex == 1,
          bottom: false,
          left: false,
          right: false,
          child: Column(
            children: [
              if (_selectedIndex == 1)
                BlocBuilder<DeviceSessionCubit, DeviceSessionState>(
                  bloc: BirdCompanionScope.of(context).deviceSessionCubit,
                  builder: (context, state) => DisconnectedBanner(
                    isVerifying: state.isVerifying,
                    message: state.message,
                    isConnected: state.isConnected,
                    lastUpdatedAt: state.lastUpdatedAt,
                    onReconnect: () => openReconnectConnection(context),
                  ),
                ),
              Expanded(
                child: LazyIndexedStack(
                  index: _selectedIndex,
                  itemCount: _destinations.length,
                  itemBuilder: (_, index) => _TabNavigator(
                    index: index,
                    selectedTab: _selectedTab,
                    navigatorKey: _navigatorKeys[index],
                    onGenerateRoute: widget.onGenerateRoute,
                    onChildRouteChanged: _setBottomNavigationVisible,
                    root: switch (index) {
                      0 => AlbumHomePage(
                        focusRequest: _albumFocusRequest,
                      ),
                      1 => TaskExperienceRoot(
                        onOpenGallery: (args) => _openTabRoute(
                          0,
                          BirdRoutes.gallery,
                          args,
                        ),
                        onAnalysisCompleted: _openAlbumRoot,
                      ),
                      _ => const SettingsExperienceRoot(),
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      bottomNavigationBar: _bottomNavigationVisible
          ? BirdBottomNavigation(
              selectedIndex: _selectedIndex,
              destinations: _destinations,
              onDestinationSelected: _selectTab,
            )
          : null,
    );
  }

  void _selectTab(int index) {
    BirdFeedback.dismissAll();
    final next = index.clamp(0, 2).toInt();
    if (next == _selectedIndex) {
      _navigatorKeys[next].currentState?.popUntil((route) => route.isFirst);
      return;
    }
    setState(() => _selectedIndex = next);
    _selectedTab.value = next;
  }

  void _setBottomNavigationVisible(bool visible) {
    if (_bottomNavigationVisible == visible || !mounted) return;
    setState(() => _bottomNavigationVisible = visible);
  }

  void _openAlbumRoot(String projectId) {
    final normalized = projectId.trim();
    if (normalized.isEmpty) return;
    _albumFocusRequest.value = AlbumFocusRequest(
      projectId: normalized,
      generation: ++_albumFocusGeneration,
    );
    _selectTabAndPopToRoot(0);
  }

  void _selectTabAndPopToRoot(int index) {
    BirdFeedback.dismissAll();
    final next = index.clamp(0, 2).toInt();
    if (_selectedIndex != next) {
      setState(() => _selectedIndex = next);
      _selectedTab.value = next;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _navigatorKeys[next].currentState?.popUntil((route) => route.isFirst);
    });
  }

  void _openTabRoute(int index, String route, [Object? arguments]) {
    final next = index.clamp(0, 2).toInt();
    if (_selectedIndex != next) {
      setState(() => _selectedIndex = next);
      _selectedTab.value = next;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _navigatorKeys[next].currentState?.pushNamed(
        route,
        arguments: arguments,
      );
    });
  }
}

class _TabNavigator extends StatelessWidget {
  const _TabNavigator({
    required this.index,
    required this.selectedTab,
    required this.navigatorKey,
    required this.root,
    this.onGenerateRoute,
    this.onChildRouteChanged,
  });

  final int index;
  final ValueListenable<int> selectedTab;
  final GlobalKey<NavigatorState> navigatorKey;
  final Widget root;
  final RouteFactory? onGenerateRoute;
  final ValueChanged<bool>? onChildRouteChanged;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: selectedTab,
    builder: (context, selected, _) => NavigatorPopHandler<Object?>(
      enabled: selected == index,
      // 仅当内层 Navigator 有根路由之外的页面时才转发 pop；tab 根页面按返回
      // 若直接 pop 会弹掉唯一路由，导致 _history 为空、下次 build 断言红屏。
      onPopWithResult: (result) => dispatchTabBack(navigatorKey.currentState, result),
      child: TickerMode(
        enabled: selected == index,
        child: Navigator(
          key: navigatorKey,
          observers: [
            BirdFeedbackNavigatorObserver(),
            if (BirdCompanionScope.maybeOf(context) case final dependencies?) PhoneDiagnosticNavigationObserver(dependencies.phoneDiagnostics, surface: 'tab_$index'),
            if (onChildRouteChanged != null)
              _TabRouteVisibilityObserver(
                enabled: index == 2,
                onChanged: onChildRouteChanged!,
              ),
          ],
          onGenerateRoute: (settings) {
            if (settings.name == Navigator.defaultRouteName) {
              return MaterialPageRoute<void>(settings: settings, builder: (_) => root);
            }
            final route = onGenerateRoute?.call(settings);
            return route ??
                MaterialPageRoute<void>(
                  settings: settings,
                  builder: (_) => const Scaffold(body: Center(child: Text('页面暂不可用'))),
                );
          },
        ),
      ),
    ),
  );
}

class _TabRouteVisibilityObserver extends NavigatorObserver {
  _TabRouteVisibilityObserver({required this.enabled, required this.onChanged});

  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    if (enabled && previousRoute != null) onChanged(false);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    if (enabled && previousRoute?.isFirst == true) onChanged(true);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);
    if (enabled && (previousRoute == null || previousRoute.isFirst)) onChanged(true);
  }
}

class BirdShellNavigation extends InheritedWidget {
  const BirdShellNavigation({
    super.key,
    required this.selectTab,
    required this.openTabRoute,
    required this.setBottomNavigationVisible,
    required super.child,
  });
  final ValueChanged<int> selectTab;
  final void Function(int index, String route, [Object? arguments]) openTabRoute;
  final ValueChanged<bool> setBottomNavigationVisible;

  static BirdShellNavigation? maybeOf(BuildContext context) => context.dependOnInheritedWidgetOfExactType<BirdShellNavigation>();

  static BirdShellNavigation of(BuildContext context) {
    final navigation = maybeOf(context);
    assert(navigation != null, 'BirdShellNavigation is missing.');
    return navigation!;
  }

  @override
  bool updateShouldNotify(BirdShellNavigation oldWidget) => selectTab != oldWidget.selectTab || openTabRoute != oldWidget.openTabRoute || setBottomNavigationVisible != oldWidget.setBottomNavigationVisible;
}
