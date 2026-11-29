import 'package:aves/bird_companion/features/connection/domain/ble_pairing_progress.dart';
import 'dart:async';
import 'package:aves/bird_companion/features/connection/presentation/direct_ap_handoff_cubit.dart';
import 'package:aves/bird_companion/features/connection/presentation/pages/direct_ap_handoff_panel.dart';

import 'package:aves/bird_companion/app/app_dependencies.dart';
import 'package:aves/bird_companion/app/app_router.dart';
import 'package:aves/bird_companion/app/bird_route_args.dart';
import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:aves/bird_companion/app/theme/app_spacing.dart';
import 'package:aves/bird_companion/app/theme/app_theme.dart';
import 'package:aves/bird_companion/app/theme/bird_ui.dart';
import 'package:aves/bird_companion/core/errors/user_message_mapper.dart';
import 'package:aves/bird_companion/core/models/device_models.dart';
import 'package:aves/bird_companion/core/session/device_session.dart';
import 'package:aves/bird_companion/core/widgets/bird_feedback.dart';
import 'package:aves/bird_companion/core/widgets/error_notice.dart';
import 'package:aves/bird_companion/features/connection/presentation/connection_cubit.dart';
import 'package:aves/bird_companion/features/connection/presentation/pages/connection_method_page.dart';
import 'package:aves/bird_companion/features/connection/presentation/pages/network_provisioning_page.dart';
import 'package:aves/bird_companion/features/connection/presentation/network_provisioning_cubit.dart';
import 'package:aves/bird_companion/features/connection/presentation/provisioning_cubit.dart';
import 'package:aves/bird_companion/features/connection/presentation/qr_connection_scanner_page.dart';
import 'package:aves/bird_companion/features/connection/presentation/qr_connection_uri.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/connection_background.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/connection_empty_view.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/connection_failure_view.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/connection_progress_view.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/connection_success_view.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/discovered_device_card.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/k7_device_artwork.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/manual_address_form.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/pairing_code_form.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_error.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_repository.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/ble_diagnostic_export_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:aves/bird_companion/core/widgets/navigation_guard.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:permission_handler/permission_handler.dart';

class ConnectionPage extends StatelessWidget {
  const ConnectionPage({
    super.key,
    this.entryMode = ConnectionEntryMode.initialSetup,
    this.provisioningRepository,
    this.onProvisioningMethodSelected,
    this.onProvisioningCompleted,
    this.titlePrefix,
  });

  final ConnectionEntryMode entryMode;
  final ProvisioningRepository? provisioningRepository;
  final ValueChanged<ConnectionMethod>? onProvisioningMethodSelected;
  final ProvisioningCompletionHandler? onProvisioningCompleted;
  final String? titlePrefix;

  @override
  Widget build(BuildContext context) {
    final provisioning = provisioningRepository;
    if (provisioning != null) {
      return _BleConnectionHost(
        repository: provisioning,
        entryMode: entryMode,
        onMethodSelected: onProvisioningMethodSelected,
        onProvisioningCompleted: onProvisioningCompleted,
        titlePrefix: titlePrefix,
      );
    }
    return Theme(
      data: AppTheme.light(),
      child: BlocProvider(
        create: (_) => ConnectionCubit(
          BirdCompanionScope.of(context).connectionRepository,
          BirdCompanionScope.of(context).deviceSessionCubit,
          preserveExistingSession: entryMode == ConnectionEntryMode.addOrSwitch,
        )..load(),
        child: _ConnectionView(entryMode: entryMode),
      ),
    );
  }
}

class _BleConnectionHost extends StatefulWidget {
  const _BleConnectionHost({
    required this.repository,
    required this.entryMode,
    this.onMethodSelected,
    this.onProvisioningCompleted,
    this.titlePrefix,
  });

  final ProvisioningRepository repository;
  final ConnectionEntryMode entryMode;
  final ValueChanged<ConnectionMethod>? onMethodSelected;
  final ProvisioningCompletionHandler? onProvisioningCompleted;
  final String? titlePrefix;

  @override
  State<_BleConnectionHost> createState() => _BleConnectionHostState();
}

class _BleConnectionHostState extends State<_BleConnectionHost> with WidgetsBindingObserver {
  var _completing = false;
  late final ProvisioningCubit _provisioningCubit;
  late final NetworkProvisioningCubit _networkCubit;
  DirectApHandoffCubit? _handoff;
  StreamSubscription<DirectApHandoffState>? _handoffSubscription;
  StreamSubscription<void>? _networkSubscription;
  StreamSubscription<ProvisioningState>? _provisioningTrace;
  StreamSubscription<DeviceSessionState>? _businessSubscription;
  bool _checkingExisting = false;
  bool _entered = false;
  bool _initialized = false;
  bool _starting = true;
  String? _bleIntentId;
  BirdCompanionDependencies? _dependencies;
  ProvisioningPhase? _previousProvisioningPhase;

  @override
  void initState() {
    super.initState();
    _provisioningCubit = ProvisioningCubit(widget.repository, permissionSettingsOpener: openAppSettings, diagnostic: (event) => _dependencies?.connectionAttempts.record(event));
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final dependencies = BirdCompanionScope.maybeOf(context);
    _dependencies = dependencies;
    _businessSubscription = dependencies?.deviceSessionCubit.stream.listen((_) {
      if (mounted) setState(() {});
    });
    _handoff = dependencies?.createDirectApHandoff();
    _networkCubit = NetworkProvisioningCubit(
      widget.repository,
      directApHandoff: _handoff,
      resolveStaEndpoint: dependencies?.resolveStaEndpoint,
      diagnostic: dependencies?.connectionAttempts.record,
      onIntentStarted: dependencies?.deviceSessionCubit.beginNetworkIntent,
      onIntentEnded: dependencies?.deviceSessionCubit.endNetworkIntent,
    );
    _provisioningTrace = _provisioningCubit.stream.listen((state) {
      if (state.phase == ProvisioningPhase.connecting && _previousProvisioningPhase != ProvisioningPhase.connecting) {
        final id = dependencies?.connectionAttempts.begin('ble_connect', scanId: state.latestScanDiagnostic?.scanSessionId);
        _bleIntentId = id;
        if (id != null) dependencies?.deviceSessionCubit.beginNetworkIntent(id);
      }
      _previousProvisioningPhase = state.phase;
      dependencies?.connectionAttempts.record({
        'event': 'provisioning_page_state',
        'phase': state.phase.name,
        'device_id': state.deviceInfo?.deviceId,
        'scan_session_id': state.latestScanDiagnostic?.scanSessionId,
        if (state.error != null) 'error_class': state.error.runtimeType.toString(),
        if (state.error != null) 'error_code': directApErrorKind(state.error!),
      });
      if ((state.phase == ProvisioningPhase.trusted || state.phase == ProvisioningPhase.methodSelection) && dependencies != null) unawaited(_resumeExistingEndpoint(dependencies, state.deviceInfo!));
    });
    _handoffSubscription = _handoff?.stream.listen((state) {
      if (!mounted) return;
      setState(() {});
      if (state.phase == DirectApHandoffPhase.directApConnected && dependencies?.deviceSessionCubit.activeAttemptId == state.pending?.attemptId && dependencies?.deviceSessionCubit.state.device?.id == state.pending?.deviceId) {
        _enterConnectedShell();
      }
    });
    _networkSubscription = dependencies?.connectivityMonitor.onTransportChanged.listen((_) => _handoff?.networkChanged());
    unawaited(_start());
  }

  Future<void> _start() async {
    final restored = await _handoff?.restore() ?? false;
    if (!mounted) return;
    if (!restored && widget.entryMode == ConnectionEntryMode.initialSetup) {
      final dependencies = BirdCompanionScope.maybeOf(context);
      if (await dependencies?.deviceSessionCubit.verifySavedSession() == true) {
        if (mounted) _enterConnectedShell();
        return;
      }
    }
    if (!mounted) return;
    setState(() => _starting = false);
    if (!restored) unawaited(_provisioningCubit.discover());
  }

  void _enterConnectedShell() {
    if (_entered || !mounted) return;
    _entered = true;
    BirdCompanionScope.maybeOf(context)?.connectionAttempts.record({'event': 'route_changed', 'route': BirdRoutes.shell});
    _provisioningCubit.retainSession = true;
    unawaited(Navigator.of(context, rootNavigator: true).pushNamedAndRemoveUntil(BirdRoutes.shell, (_) => false, arguments: ShellArgs(initialIndex: automaticConnectionDestination(widget.entryMode) ?? 0)));
  }

  Future<void> _resumeExistingEndpoint(BirdCompanionDependencies dependencies, ProvisioningDeviceInfo info) async {
    if (!mounted || _checkingExisting || _entered || _handoff?.state.active == true) return;
    final pending = dependencies.pendingVerifiedBleEndpoint(info);
    if (pending == null) return;
    final initialPhase = _provisioningCubit.state.phase;
    setState(() => _checkingExisting = true);
    try {
      // A verified BLE identity and an existing Wi-Fi endpoint do not authorize
      // this phone. Keep the pairing screen unless local credentials are ready.
      if (initialPhase == ProvisioningPhase.trusted) {
        final repository = widget.repository;
        final authorized = repository is ProvisioningHttpAuthorizationReadiness && await (repository as ProvisioningHttpAuthorizationReadiness).hasHttpAuthorization(info.deviceId);
        if (!authorized && _provisioningCubit.state.phase != ProvisioningPhase.methodSelection) return;
      }
      if (!mounted || _entered || !identical(_provisioningCubit.state.deviceInfo, info) || !{ProvisioningPhase.trusted, ProvisioningPhase.methodSelection}.contains(_provisioningCubit.state.phase)) return;
      dependencies.deviceSessionCubit.beginNetworkIntent(pending.attemptId!);
      await _handoff?.begin(pending);
    } catch (error) {
      dependencies.connectionAttempts.record({'event': 'existing_endpoint_not_resumed', 'device_id': info.deviceId, 'error_class': error.runtimeType.toString(), 'error_code': directApErrorKind(error)});
      // Being authorized does not imply WLAN is reachable. Keep normal choices.
    } finally {
      if (mounted) setState(() => _checkingExisting = false);
      // Authorization may finish while the read above is pending. Do not lose
      // that state transition, and never resume a subsequently selected device.
      if (mounted && initialPhase != ProvisioningPhase.methodSelection && _provisioningCubit.state.phase == ProvisioningPhase.methodSelection && identical(_provisioningCubit.state.deviceInfo, info) && _handoff?.state.active != true) {
        unawaited(_resumeExistingEndpoint(dependencies, info));
      }
    }
  }

  Future<void> _leaveDirectAp() async {
    await _handoff?.cancel();
    if (!mounted) return;
    _networkCubit.backToMethodSelection();
    if (_provisioningCubit.state.phase != ProvisioningPhase.methodSelection) unawaited(_provisioningCubit.returnToDiscovery());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_handoff?.state.active == true) {
      _handoff!.lifecycleChanged(resumed: state == AppLifecycleState.resumed);
      return;
    }
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached) {
      unawaited(_provisioningCubit.onAppBackgrounded());
    } else if (state == AppLifecycleState.resumed) {
      unawaited(_provisioningCubit.onAppResumed());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_handoffSubscription?.cancel());
    unawaited(_networkSubscription?.cancel());
    unawaited(_provisioningTrace?.cancel());
    unawaited(_businessSubscription?.cancel());
    final id = _bleIntentId;
    if (id != null) _dependencies?.deviceSessionCubit.endNetworkIntent(id);
    unawaited(_handoff?.close());
    unawaited(_provisioningCubit.close());
    unawaited(_networkCubit.close());
    super.dispose();
  }

  Future<void> _complete(
    NetworkProvisioningState state,
    Uri baseUri,
  ) async {
    final handler = widget.onProvisioningCompleted;
    final deviceId = state.trustedDeviceId;
    final networkMode = state.confirmedMode;
    if (_completing || handler == null || deviceId == null || networkMode == null) {
      return;
    }

    setState(() => _completing = true);
    try {
      await handler(
        ProvisioningCompletion(
          deviceId: deviceId,
          baseUri: baseUri,
          networkMode: networkMode,
        ),
      );
      if (!mounted) return;
      _provisioningCubit.retainSession = true;
      unawaited(
        Navigator.of(context, rootNavigator: true).pushNamedAndRemoveUntil(
          BirdRoutes.shell,
          (_) => false,
          arguments: ShellArgs(
            initialIndex: automaticConnectionDestination(widget.entryMode) ?? 0,
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _completing = false);
      if (error is ProvisioningException || error is ProvisioningCredentialSaveException) {
        _networkCubit.completionFailed(error);
      }
      final message = UserMessageMapper.fromError(error);
      BirdFeedback.error(context, message.message);
    }
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: AppTheme.light(),
    child: _starting || _checkingExisting
        ? const Scaffold(body: Center(child: CircularProgressIndicator()))
        : _handoff?.state.active == true
        ? Scaffold(
            backgroundColor: AppColors.paper,
            appBar: AppBar(
              title: Text(_handoff!.state.pending!.isSta ? '确认 Wi-Fi 连接' : '连接盒子热点'),
              leading: IconButton(icon: const Icon(Icons.arrow_back), onPressed: () => unawaited(_leaveDirectAp())),
            ),
            body: ConnectionBackground(
              child: SafeArea(
                child: DirectApHandoffPanel(cubit: _handoff!, onBack: () => unawaited(_leaveDirectAp())),
              ),
            ),
          )
        : MultiBlocProvider(
            providers: [
              BlocProvider.value(value: _provisioningCubit),
              BlocProvider.value(value: _networkCubit),
            ],
            child: _BleConnectionView(
              onMethodSelected: widget.onMethodSelected,
              onProvisioningCompleted: _complete,
              completing: _completing,
              titlePrefix: widget.titlePrefix,
              onOpenCurrent: _enterConnectedShell,
            ),
          ),
  );
}

typedef _NetworkProvisioningCompletion =
    Future<void> Function(
      NetworkProvisioningState state,
      Uri baseUri,
    );

class _BleConnectionView extends StatelessWidget {
  const _BleConnectionView({
    this.onMethodSelected,
    this.onProvisioningCompleted,
    this.completing = false,
    this.titlePrefix,
    this.onOpenCurrent,
  });

  final ValueChanged<ConnectionMethod>? onMethodSelected;
  final _NetworkProvisioningCompletion? onProvisioningCompleted;
  final bool completing;
  final String? titlePrefix;
  final VoidCallback? onOpenCurrent;

  @override
  Widget build(BuildContext context) => BlocBuilder<NetworkProvisioningCubit, NetworkProvisioningState>(
    builder: (context, networkState) {
      if (networkState.phase != NetworkProvisioningPhase.idle) {
        final networkCubit = context.read<NetworkProvisioningCubit>();
        return _scaffold(
          context,
          title: '${titlePrefix ?? ''}${_networkTitle(networkState.phase)}',
          onBack: networkCubit.backToMethodSelection,
          content: NetworkProvisioningPage(
            onExportDiagnostic: () => unawaited(_copyBleDiagnostic(context, networkCubit.attemptId ?? BirdCompanionScope.maybeOf(context)?.connectionAttempts.activeId ?? 'network-connection')),
            onBack: networkCubit.backToMethodSelection,
            onReauthorize: () {
              networkCubit.backToMethodSelection();
              unawaited(context.read<ProvisioningCubit>().openPairing());
            },
            completing: completing,
            onCompleted: onProvisioningCompleted == null
                ? null
                : (baseUri) => unawaited(
                    onProvisioningCompleted!(networkState, baseUri),
                  ),
          ),
        );
      }
      return BlocBuilder<ProvisioningCubit, ProvisioningState>(
        builder: (context, state) {
          final cubit = context.read<ProvisioningCubit>();
          final mappedError = state.error == null ? null : UserMessageMapper.fromError(state.error!);
          final error = state.linkStatus == BleLinkStatus.releaseFailed && mappedError != null ? UserMessage(title: mappedError.title, message: mappedError.message, actionLabel: '重试断开') : mappedError;
          final developerDiagnostic = _developerBleDiagnostic(
            state.error,
            state.latestScanDiagnostic?.scanSessionId,
          );
          final title = switch (state.phase) {
            ProvisioningPhase.trusted => '验证设备',
            ProvisioningPhase.pairingCode || ProvisioningPhase.authorizing => '设备配对',
            ProvisioningPhase.methodSelection => '连接方式',
            ProvisioningPhase.disconnecting => '正在断开连接',
            ProvisioningPhase.failure => '连接遇到问题',
            _ => '查找盒子',
          };
          final content = switch (state.phase) {
            ProvisioningPhase.trusted => _TrustedDeviceView(
              deviceName: state.deviceInfo!.deviceName,
              onStartPairing: cubit.openPairing,
            ),
            ProvisioningPhase.pairingCode => PairingCodeForm(
              deviceName: state.deviceInfo!.deviceName,
              codeMode: state.deviceInfo!.pairingCodeMode,
              codeLength: state.deviceInfo!.pairingCodeLength,
              displayAvailable: state.deviceInfo!.displayAvailable,
              onSubmit: cubit.authorizePairing,
              onCancel: cubit.reset,
              onCopyDiagnostic: _diagnosticCopyAction(context, state),
            ),
            ProvisioningPhase.methodSelection => _methodSelection(
              context,
              state.deviceInfo!,
              networkState,
              onCopyDiagnostic: _diagnosticCopyAction(context, state),
            ),
            ProvisioningPhase.connecting => state.pairingProgress == null ? const _BleLoadingView() : _BlePairingProgressView(progress: state.pairingProgress, onCancel: cubit.reset),
            ProvisioningPhase.authorizing => _BlePairingProgressView(progress: state.pairingProgress, onCancel: cubit.reset),
            ProvisioningPhase.disconnecting => const _BleDisconnectingView(),
            _ => _BleDiscoveryView(
              devices: state.devices,
              searching: state.phase == ProvisioningPhase.discovering,
              error: error,
              diagnosticId: state.latestScanDiagnostic?.scanSessionId,
              developerDiagnostic: developerDiagnostic,
              onDiscover: cubit.discover,
              onSelectDevice: cubit.selectDevice,
              connectionEnabled: !state.releaseBlocked,
              currentBleInfo: state.linkStatus == BleLinkStatus.connected ? state.deviceInfo : null,
              onUseCurrentBle: cubit.useCurrentDevice,
              onOpenCurrent: onOpenCurrent,
              onRecoverCurrentBle: () => _openCurrentNetwork(context, recover: true),
              onChangeCurrentNetwork: () => _openCurrentNetwork(context, recover: false),
              currentBusiness: BirdCompanionScope.maybeOf(context)?.deviceSessionCubit.state.isConnected == true ? BirdCompanionScope.maybeOf(context)?.deviceSessionCubit.state.device : null,
              onRetry: state.releaseBlocked
                  ? cubit.returnToDiscovery
                  : switch (state.error) {
                      ProvisioningException(code: ProvisioningErrorCode.locationServicesDisabled) => cubit.openLocationSettings,
                      ProvisioningException(code: ProvisioningErrorCode.bluetoothPermissionDenied) => cubit.openPermissionSettings,
                      _ => cubit.retry,
                    },
              onCopyDiagnostic: state.latestScanDiagnostic == null
                  ? null
                  : () => _copyBleDiagnostic(
                      context,
                      state.latestScanDiagnostic!.scanSessionId,
                    ),
            ),
          };
          final inDiscovery = const {ProvisioningPhase.idle, ProvisioningPhase.discovering, ProvisioningPhase.discovered}.contains(state.phase);
          return PopScope(
            canPop: inDiscovery,
            onPopInvokedWithResult: (didPop, result) {
              if (!didPop && state.phase != ProvisioningPhase.disconnecting) unawaited(cubit.returnToDiscovery());
            },
            child: _scaffold(
              context,
              title: '${titlePrefix ?? ''}$title',
              content: content,
              onBack: inDiscovery ? null : () => unawaited(cubit.returnToDiscovery()),
              backEnabled: state.phase != ProvisioningPhase.disconnecting,
              linkStatus: state.linkStatus,
            ),
          );
        },
      );
    },
  );

  Future<void> _openCurrentNetwork(BuildContext context, {required bool recover}) async {
    try {
      await guardBirdNavigation<void>(context, () async {
        final dependencies = BirdCompanionScope.maybeOf(context);
        final device = dependencies?.deviceSessionCubit.state.device;
        if (device == null) return;
        dependencies?.connectionAttempts.record({'event': 'ble_control_entry_requested', 'device_id': device.id, 'intent': recover ? 'recover_ble_control' : 'network_settings'});
        final cubit = context.read<ProvisioningCubit>();
        await cubit.pauseForControlSettings();
        if (!context.mounted || dependencies?.deviceSessionCubit.state.device?.id != device.id) return;
        dependencies?.connectionAttempts.record({'event': 'network_settings_route_opened', 'device_id': device.id, 'route': BirdRoutes.settingsNetwork, 'entry_point': 'discovery_current'});
        await Navigator.of(context).pushNamed(
          BirdRoutes.settingsNetwork,
          arguments: NetworkSettingsArgs(deviceId: device.id, recoverBleOnOpen: recover),
        );
        if (context.mounted) await cubit.resumeFromControlSettings(device.id);
      });
    } catch (error) {
      if (context.mounted) BirdFeedback.error(context, error is TimeoutException ? '打开网络设置暂未完成，请重试。当前业务连接保持原状。' : UserMessageMapper.fromError(error).message);
    }
  }

  Widget _methodSelection(
    BuildContext context,
    ProvisioningDeviceInfo info,
    NetworkProvisioningState networkState, {
    VoidCallback? onCopyDiagnostic,
  }) {
    final networkCubit = context.read<NetworkProvisioningCubit>();
    if (networkCubit.networkStatusResumeRequired && networkState.trustedDeviceId != info.deviceId) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!networkCubit.isClosed) {
          unawaited(networkCubit.resumeAfterBleReconnect(info));
        }
      });
      return const _BleLoadingView();
    }
    return ConnectionMethodPage(
      deviceName: info.deviceName,
      capabilities: info.capabilities,
      onCopyDiagnostic: onCopyDiagnostic,
      onBackToDiscovery: () => unawaited(context.read<ProvisioningCubit>().returnToDiscovery()),
      onSelected: (method) {
        final state = context.read<ProvisioningCubit>().state;
        if (state.phase != ProvisioningPhase.methodSelection || state.linkStatus != BleLinkStatus.connected) return;
        onMethodSelected?.call(method);
        switch (method) {
          case ConnectionMethod.directAp:
            unawaited(networkCubit.startDirectAp(info));
            break;
          case ConnectionMethod.existingWifi:
            networkCubit.openWifiProvisioning(info);
            break;
        }
      },
    );
  }

  Widget _scaffold(
    BuildContext context, {
    required String title,
    required Widget content,
    VoidCallback? onBack,
    bool backEnabled = true,
    BleLinkStatus? linkStatus,
  }) => Scaffold(
    backgroundColor: AppColors.paper,
    body: ConnectionBackground(
      child: SafeArea(
        child: Column(
          children: [
            _ConnectionTopBar(
              title: title,
              onHelp: () => _showBleHelp(context),
              onBack: onBack,
              backEnabled: backEnabled,
            ),
            if (linkStatus != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageHorizontal, vertical: AppSpacing.xs),
                child: Text(switch (linkStatus) {
                  BleLinkStatus.disconnected => '蓝牙未连接',
                  BleLinkStatus.connecting => '正在连接蓝牙',
                  BleLinkStatus.connected => '蓝牙已连接',
                  BleLinkStatus.disconnecting => '正在断开蓝牙，请稍候',
                  BleLinkStatus.releaseFailed => '蓝牙断开未完成，请重试断开；若持续失败，请关闭手机蓝牙后重试。',
                }, key: const Key('ble-link-status')),
              ),
            Expanded(child: content),
          ],
        ),
      ),
    ),
  );

  String _networkTitle(NetworkProvisioningPhase phase) => switch (phase) {
    NetworkProvisioningPhase.choosingWifiMethod ||
    NetworkProvisioningPhase.scanningWifi ||
    NetworkProvisioningPhase.choosingWifiNetwork ||
    NetworkProvisioningPhase.enteringWifiManually ||
    NetworkProvisioningPhase.configuringSta ||
    NetworkProvisioningPhase.preparingDpp => 'Wi-Fi 配网',
    NetworkProvisioningPhase.success => '网络已连接',
    NetworkProvisioningPhase.stopped => '直连已停止',
    NetworkProvisioningPhase.failure => '配网遇到问题',
    _ => '盒子网络设置',
  };

  void _showBleHelp(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      builder: (_) => const SafeArea(
        child: Padding(
          padding: EdgeInsets.all(AppSpacing.pageHorizontal),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              BirdSectionTitle(text: '连接帮助'),
              BirdListItem(
                leading: Icon(Icons.bluetooth_searching_rounded),
                title: '靠近盒子',
                subtitle: '请保持手机蓝牙开启，并靠近已开机的盒子。',
              ),
              BirdListItem(
                leading: Icon(Icons.verified_user_outlined),
                title: '完成设备验证',
                subtitle: '仅完成设备信息读取后才会继续配网。',
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _copyBleDiagnostic(
    BuildContext context,
    String traceId,
  ) async {
    final dependencies = BirdCompanionScope.maybeOf(context);
    if (dependencies == null) {
      BirdFeedback.error(context, '当前环境无法读取诊断记录');
      return;
    }
    try {
      final export = await dependencies.bleDiagnosticSnapshotService.capture(traceId, includeRetainedHistory: true);
      if (!context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (_) => BleDiagnosticExportDialog(export: export, files: dependencies.bleDiagnosticFilePlatform),
      );
    } catch (_) {
      if (context.mounted) BirdFeedback.error(context, '诊断快照读取失败，请重试');
    }
  }

  VoidCallback? _diagnosticCopyAction(
    BuildContext context,
    ProvisioningState state,
  ) {
    final traceId = state.latestScanDiagnostic?.scanSessionId;
    if (traceId == null) return null;
    return () => unawaited(_copyBleDiagnostic(context, traceId));
  }
}

class _CurrentNetworkActions extends StatefulWidget {
  const _CurrentNetworkActions({super.key, required this.enabled, required this.showRecovery, this.onRecover, this.onChange});
  final bool enabled, showRecovery;
  final Future<void> Function()? onRecover, onChange;
  @override
  State<_CurrentNetworkActions> createState() => _CurrentNetworkActionsState();
}

class _CurrentNetworkActionsState extends State<_CurrentNetworkActions> {
  bool _opening = false;
  Future<void> _open(Future<void> Function()? action) async {
    if (_opening || !widget.enabled || action == null) return;
    setState(() => _opening = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Wrap(
        spacing: 8,
        children: [
          if (widget.showRecovery) TextButton(key: const Key('current-business-recover-ble'), onPressed: widget.enabled && !_opening ? () => unawaited(_open(widget.onRecover)) : null, child: const Text('恢复蓝牙控制')),
          TextButton(key: const Key('current-business-change-network'), onPressed: widget.enabled && !_opening ? () => unawaited(_open(widget.onChange)) : null, child: const Text('更改网络')),
        ],
      ),
      if (_opening) const Text('正在打开网络设置…'),
    ],
  );
}

class _BleDiscoveryView extends StatelessWidget {
  const _BleDiscoveryView({
    required this.devices,
    required this.searching,
    required this.error,
    required this.diagnosticId,
    required this.developerDiagnostic,
    required this.onDiscover,
    required this.onSelectDevice,
    required this.onRetry,
    this.onCopyDiagnostic,
    this.connectionEnabled = true,
    this.currentBleInfo,
    this.currentBusiness,
    this.onUseCurrentBle,
    this.onOpenCurrent,
    this.onRecoverCurrentBle,
    this.onChangeCurrentNetwork,
  });

  final List<ProvisioningDevice> devices;
  final bool searching;
  final UserMessage? error;
  final String? diagnosticId;
  final String? developerDiagnostic;
  final Future<void> Function() onDiscover;
  final Future<void> Function(ProvisioningDevice) onSelectDevice;
  final Future<void> Function() onRetry;
  final Future<void> Function()? onCopyDiagnostic;
  final bool connectionEnabled;
  final ProvisioningDeviceInfo? currentBleInfo;
  final DeviceConnection? currentBusiness;
  final VoidCallback? onUseCurrentBle, onOpenCurrent;
  final Future<void> Function()? onRecoverCurrentBle, onChangeCurrentNetwork;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.fromLTRB(
      AppSpacing.pageHorizontal,
      AppSpacing.sm,
      AppSpacing.pageHorizontal,
      AppSpacing.xxl,
    ),
    children: [
      if (currentBusiness != null) ...[
        Text('当前已连接盒子', key: const Key('current-business-device'), style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: AppSpacing.sm),
        DiscoveredDeviceCard(device: currentBusiness!, isConnected: true, onConnect: onOpenCurrent ?? () {}),
        Text(currentBleInfo?.deviceId == currentBusiness!.id ? '当前盒子蓝牙控制已连接' : '业务连接有效，蓝牙控制未连接'),
        _CurrentNetworkActions(
          key: ValueKey(currentBusiness!.id),
          enabled: connectionEnabled,
          showRecovery: currentBleInfo?.deviceId != currentBusiness!.id,
          onRecover: onRecoverCurrentBle,
          onChange: onChangeCurrentNetwork,
        ),
        const SizedBox(height: AppSpacing.md),
      ],
      if (currentBleInfo != null && currentBleInfo!.deviceId != currentBusiness?.id) ...[
        BirdCard(
          key: const Key('current-ble-device'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('当前蓝牙盒子', style: Theme.of(context).textTheme.titleMedium),
              Text(currentBleInfo!.deviceName, style: Theme.of(context).textTheme.titleLarge),
              const Text('蓝牙控制已连接，业务连接状态需另行验证。'),
              BirdButton(label: '继续设置此盒子', onPressed: onUseCurrentBle),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.md),
      ],
      const SizedBox(height: AppSpacing.md),
      const Icon(
        Icons.bluetooth_searching_rounded,
        size: 64,
        color: AppColors.brand,
      ),
      const SizedBox(height: AppSpacing.md),
      Text(
        '附近的盒子',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: AppSpacing.xs),
      Text(
        searching ? '正在通过蓝牙查找附近已开机的盒子…' : '请选择要验证的盒子。名称和信号仅用于帮助识别。',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodyLarge?.copyWith(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
      if (error != null) ...[
        const SizedBox(height: AppSpacing.sm),
        ErrorNotice(
          title: error!.title,
          message: error!.message,
          actionLabel: error!.actionLabel ?? '重试',
          onRetry: onRetry,
        ),
      ],
      if (!searching && diagnosticId != null) ...[
        const SizedBox(height: AppSpacing.xs),
        Text(
          '本次扫描诊断编号：$diagnosticId',
          key: const Key('ble-scan-diagnostic-id'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: AppColors.inkMuted,
          ),
        ),
      ],
      if (developerDiagnostic != null) ...[
        const SizedBox(height: AppSpacing.xs),
        SelectableText(
          developerDiagnostic!,
          key: const Key('ble-developer-diagnostic'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: AppColors.danger,
          ),
        ),
      ],
      if (!searching && diagnosticId != null && onCopyDiagnostic != null) ...[
        const SizedBox(height: AppSpacing.sm),
        BirdButton(
          key: const Key('ble-copy-diagnostic-json'),
          label: '导出完整诊断',
          onPressed: onCopyDiagnostic,
          icon: const Icon(Icons.copy_all_outlined),
          variant: BirdButtonVariant.outlined,
        ),
      ],
      const SizedBox(height: AppSpacing.xl),
      if (devices.isEmpty && !searching && error == null && currentBusiness == null && currentBleInfo == null)
        BirdCard(
          child: Column(
            children: [
              const Icon(
                Icons.bluetooth_disabled_rounded,
                size: 38,
                color: AppColors.inkMuted,
              ),
              const SizedBox(height: AppSpacing.sm),
              Text('暂未发现盒子', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: AppSpacing.xs),
              const Text('请确认盒子已开机且手机蓝牙权限已允许。', textAlign: TextAlign.center),
              const SizedBox(height: AppSpacing.md),
              BirdButton(
                label: '重新搜索',
                onPressed: onDiscover,
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
        ),
      for (final device in devices) ...[
        BirdCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.memory_rounded, color: AppColors.brand),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Text(
                      device.advertisement.localName,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  Text(
                    '${device.advertisement.rssi} dBm',
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                '发现信号，连接后将验证设备信息。',
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(color: AppColors.inkMuted),
              ),
              const SizedBox(height: AppSpacing.md),
              BirdButton(
                label: '连接此盒子',
                onPressed: connectionEnabled ? () => onSelectDevice(device) : null,
                icon: const Icon(Icons.arrow_forward_rounded),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
      ],
      if (devices.isNotEmpty || currentBusiness != null || currentBleInfo != null)
        BirdButton(
          key: const Key('ble-search-again'),
          label: '重新搜索',
          onPressed: searching ? null : onDiscover,
          icon: const Icon(Icons.refresh_rounded),
          variant: BirdButtonVariant.outlined,
        ),
      const SizedBox(height: AppSpacing.lg),
      const _PrivacyNote(),
    ],
  );
}

String? _developerBleDiagnostic(Object? error, String? scanSessionId) {
  if (!kDebugMode || error == null) return null;
  final diagnostic = error is ProvisioningException ? error.diagnosticMessage ?? error.code.wireValue : error.runtimeType.toString();
  final scan = scanSessionId == null ? '' : '；scanSession=$scanSessionId';
  return '联调诊断：$diagnostic$scan';
}

class _TrustedDeviceView extends StatelessWidget {
  const _TrustedDeviceView({
    required this.deviceName,
    required this.onStartPairing,
  });

  final String deviceName;
  final Future<void> Function() onStartPairing;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
    children: [
      const SizedBox(height: AppSpacing.xl),
      const Icon(
        Icons.verified_user_rounded,
        size: 72,
        color: AppColors.success,
      ),
      const SizedBox(height: AppSpacing.lg),
      Text(
        '设备验证完成',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: AppSpacing.sm),
      Text(
        '已读取 $deviceName 的设备信息。现在可以安全开始配对。',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodyLarge,
      ),
      const SizedBox(height: AppSpacing.xl),
      BirdButton(
        label: '开始配对',
        onPressed: onStartPairing,
        icon: const Icon(Icons.lock_open_rounded),
      ),
    ],
  );
}

class _BlePairingProgressView extends StatelessWidget {
  const _BlePairingProgressView({required this.progress, required this.onCancel});
  final BlePairingProgress? progress;
  final VoidCallback onCancel;
  @override
  Widget build(BuildContext context) {
    final message = switch (progress?.stage) {
      BlePairingStage.preflightPending => '等待配对准备，正在检查并修复历史蓝牙配对记录，请保持盒子在附近且不要重复点击',
      BlePairingStage.resetConfirming => '正在确认修复历史蓝牙配对记录',
      BlePairingStage.resetPending => '正在等待盒子清理历史配对记录',
      BlePairingStage.waitingFreshAdvertisement => '正在等待盒子重新广播',
      BlePairingStage.freshGattReconnecting => '正在重新连接盒子并检查配对准备',
      BlePairingStage.systemBond => '正在完成系统蓝牙配对，请确认手机的系统提示',
      BlePairingStage.reconnecting => '系统绑定已完成，正在重新连接盒子',
      BlePairingStage.restoringNotifications => '正在恢复盒子通知',
      BlePairingStage.writing => '正在安全发送配对请求',
      BlePairingStage.retrying => '正在重试加密请求',
      BlePairingStage.waitingResponse => '正在等待盒子确认',
      _ => '正在准备安全连接',
    };
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: AppSpacing.lg),
            Text(message, key: const Key('ble-pairing-stage'), textAlign: TextAlign.center),
            const SizedBox(height: AppSpacing.md),
            Text(
              const {
                    BlePairingStage.preparing,
                    BlePairingStage.preflightPending,
                    BlePairingStage.resetConfirming,
                    BlePairingStage.resetPending,
                    BlePairingStage.waitingFreshAdvertisement,
                    BlePairingStage.freshGattReconnecting,
                  }.contains(progress?.stage)
                  ? '配对准备完成后才能开始系统蓝牙配对。若仍失败，请导出完整诊断。'
                  : '系统蓝牙配对与盒子的 App 配对码是两个步骤。请按系统提示操作，随后再输入盒子配对码。',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: AppSpacing.lg),
            BirdButton(label: '取消配对', onPressed: onCancel, variant: BirdButtonVariant.outlined),
          ],
        ),
      ),
    );
  }
}

class _BleLoadingView extends StatelessWidget {
  const _BleLoadingView();

  @override
  Widget build(BuildContext context) => const Center(
    child: SizedBox.square(dimension: 40, child: CircularProgressIndicator()),
  );
}

class _BleDisconnectingView extends StatelessWidget {
  const _BleDisconnectingView();
  @override
  Widget build(BuildContext context) => const Center(
    child: Padding(
      padding: EdgeInsets.all(AppSpacing.pageHorizontal),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircularProgressIndicator(),
          SizedBox(height: AppSpacing.lg),
          Text('正在结束本次蓝牙连接，完成后才能连接其他盒子。', textAlign: TextAlign.center),
        ],
      ),
    ),
  );
}

class _ConnectionView extends StatefulWidget {
  const _ConnectionView({required this.entryMode});

  final ConnectionEntryMode entryMode;

  @override
  State<_ConnectionView> createState() => _ConnectionViewState();
}

class _ConnectionViewState extends State<_ConnectionView> {
  var _showManualAddress = false;
  var _completedAutomatically = false;
  DeviceConnection? _selectedDevice;

  @override
  Widget build(
    BuildContext context,
  ) => BlocBuilder<ConnectionCubit, DeviceConnectionState>(
    builder: (context, state) {
      final session = BirdCompanionScope.of(context).deviceSessionCubit.state;
      final searching = state.phase == ConnectionPhase.loading;
      final connecting = state.phase == ConnectionPhase.connecting;
      final error = state.phase == ConnectionPhase.failure && state.error != null ? UserMessageMapper.fromError(state.error!) : null;
      final available = state.discoveredDevices;
      final recent = state.recentDevices;
      final showEmpty = !searching && available.isEmpty;
      final activeDevice = _selectedDevice ?? available.firstOrNull ?? recent.firstOrNull ?? session.device;
      final deviceName = activeDevice?.name ?? '拍鸟伴侣 K7';

      if (connecting) {
        return _stateScaffold(
          title: '正在连接$deviceName',
          showBack: false,
          child: ConnectionProgressView(
            deviceName: deviceName,
            onCancel: context.read<ConnectionCubit>().cancelConnection,
          ),
        );
      }

      if (state.phase == ConnectionPhase.pairing && state.status != null) {
        return _stateScaffold(
          title: '设备配对',
          child: PairingCodeForm(
            deviceName: state.status!.connection.name,
            onSubmit: context.read<ConnectionCubit>().pair,
            onCancel: context.read<ConnectionCubit>().resetPairing,
          ),
        );
      }

      if (state.connectionAttemptFailed && error != null) {
        return _stateScaffold(
          title: '连接失败',
          child: ConnectionFailureView(
            deviceName: deviceName,
            message: error,
            onRetry: context.read<ConnectionCubit>().retry,
            onScan: () => _scanAndConnect(context),
            onChangeMethod: () {
              context.read<ConnectionCubit>().resetAfterFailure();
              setState(() => _showManualAddress = false);
            },
          ),
        );
      }

      if (state.phase == ConnectionPhase.connected && state.status != null) {
        final destination = automaticConnectionDestination(widget.entryMode);
        if (destination != null && !_completedAutomatically) {
          _completedAutomatically = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _finishConnection(destination);
          });
        }
        return _stateScaffold(
          title: '设备已连接',
          showBack: false,
          bottomNavigationBar: BirdBottomNavigation(
            selectedIndex: 0,
            destinations: _connectionDestinations,
            onDestinationSelected: _finishConnection,
          ),
          child: ConnectionSuccessView(
            status: state.status!,
            onOpenGallery: () => _finishConnection(0),
            onOpenDevice: () => _finishConnection(
              2,
              initialRoute: BirdRoutes.settingsDeviceDetails,
            ),
          ),
        );
      }

      return Scaffold(
        backgroundColor: AppColors.paper,
        body: ConnectionBackground(
          child: SafeArea(
            child: Column(
              children: [
                _ConnectionTopBar(
                  title: '查找设备',
                  onHelp: () => _showHelp(context),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.pageHorizontal,
                      AppSpacing.xs,
                      AppSpacing.pageHorizontal,
                      AppSpacing.xxl,
                    ),
                    children: [
                      if (session.device != null && !session.isConnected) ...[
                        _ReconnectBanner(
                          onReconnect: () => _connectDevice(context, session.device!),
                        ),
                        const SizedBox(height: AppSpacing.ml),
                      ],
                      if (searching) const _SearchingView(),
                      if (error != null) ...[
                        ErrorNotice(
                          title: error.title,
                          message: error.message,
                          onRetry: () => context.read<ConnectionCubit>().retry(),
                        ),
                        const SizedBox(height: AppSpacing.md),
                      ],
                      if (available.isNotEmpty) ...[
                        const BirdSectionTitle(text: '可用设备'),
                        for (final device in available)
                          Padding(
                            padding: const EdgeInsets.only(
                              bottom: AppSpacing.sm,
                            ),
                            child: DiscoveredDeviceCard(
                              device: device,
                              onConnect: () => _connectDevice(context, device),
                            ),
                          ),
                        const SizedBox(height: AppSpacing.xs),
                      ],
                      if (showEmpty)
                        ConnectionEmptyView(
                          onRetry: () => context.read<ConnectionCubit>().discover(),
                          onScan: () => _scanAndConnect(context),
                          onManual: _showManualForm,
                        ),
                      if (recent.isNotEmpty) ...[
                        SizedBox(
                          height: showEmpty ? AppSpacing.xl : AppSpacing.sm,
                        ),
                        BirdSectionTitle(
                          text: '最近连接',
                          trailing: Text(
                            '连接时将重新验证状态',
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: Theme.of(
                                context,
                              ).colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        for (final device in recent)
                          Padding(
                            padding: const EdgeInsets.only(
                              bottom: AppSpacing.sm,
                            ),
                            child: DiscoveredDeviceCard(
                              device: device,
                              isRecent: true,
                              onConnect: () => _connectDevice(context, device),
                            ),
                          ),
                      ],
                      if (!showEmpty) ...[
                        const SizedBox(height: AppSpacing.xs),
                        _AlternativeActions(
                          connecting: false,
                          onScan: () => _scanAndConnect(context),
                          onManual: _showManualForm,
                        ),
                      ],
                      AnimatedCrossFade(
                        duration: const Duration(milliseconds: 180),
                        crossFadeState: _showManualAddress ? CrossFadeState.showSecond : CrossFadeState.showFirst,
                        firstChild: const SizedBox.shrink(),
                        secondChild: Padding(
                          padding: const EdgeInsets.only(top: AppSpacing.sm),
                          child: BirdCard(
                            child: ManualAddressForm(
                              isSubmitting: false,
                              initialAddress: session.device?.baseUri,
                              onConnect: (uri) => _connectUri(context, uri, NetworkMode.manual),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.lg),
                      const _PrivacyNote(),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  void _showManualForm() => setState(() => _showManualAddress = true);

  Widget _stateScaffold({
    required String title,
    required Widget child,
    bool showBack = true,
    Widget? bottomNavigationBar,
  }) => Scaffold(
    backgroundColor: AppColors.paper,
    bottomNavigationBar: bottomNavigationBar,
    body: ConnectionBackground(
      child: SafeArea(
        child: Column(
          children: [
            _ConnectionTopBar(
              title: title,
              onHelp: () => _showHelp(context),
              showBack: showBack,
            ),
            Expanded(child: child),
          ],
        ),
      ),
    ),
  );

  Future<void> _connectDevice(
    BuildContext context,
    DeviceConnection device,
  ) async {
    setState(() => _selectedDevice = device);
    await context.read<ConnectionCubit>().connect(
      device.baseUri,
      device.networkMode,
    );
  }

  Future<void> _connectUri(
    BuildContext context,
    Uri uri,
    NetworkMode mode,
  ) async {
    setState(
      () => _selectedDevice = DeviceConnection(
        id: uri.toString(),
        name: '拍鸟伴侣 K7',
        baseUri: uri,
        networkMode: mode,
      ),
    );
    await context.read<ConnectionCubit>().connect(uri, mode);
  }

  Future<void> _scanAndConnect(BuildContext context) async {
    final result = await Navigator.of(context).push<QrConnectionResult>(
      MaterialPageRoute<QrConnectionResult>(
        builder: (_) => const QrConnectionScannerPage(),
      ),
    );
    if (!context.mounted || result == null) return;
    if (result.type == QrConnectionResultType.manual) {
      _showManualForm();
      return;
    }
    final uri = result.uri;
    if (uri != null) {
      await _connectUri(context, uri, NetworkMode.qr);
    }
  }

  void _finishConnection(int shellIndex, {String? initialRoute}) {
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pushNamedAndRemoveUntil(
      BirdRoutes.shell,
      (route) => false,
      arguments: ShellArgs(
        initialIndex: shellIndex,
        initialRoute: initialRoute,
      ),
    );
  }

  void _showHelp(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => const SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.pageHorizontal,
            AppSpacing.xs,
            AppSpacing.pageHorizontal,
            AppSpacing.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              BirdSectionTitle(text: '连接帮助'),
              BirdListItem(
                leading: Icon(Icons.wifi_rounded),
                title: '连接同一网络',
                subtitle: '确保手机和拍鸟伴侣连接到同一个 Wi-Fi。',
              ),
              BirdListItem(
                leading: Icon(Icons.qr_code_scanner_rounded),
                title: '扫描设备二维码',
                subtitle: '扫描盒子上的二维码即可连接。',
              ),
              BirdListItem(
                leading: Icon(Icons.edit_outlined),
                title: '手动输入地址',
                subtitle: '也可以手动输入盒子的连接地址。',
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Reconnect and device-switch entries return to the album immediately after
/// verification. Initial setup retains the explicit success confirmation.
int? automaticConnectionDestination(ConnectionEntryMode entryMode) => entryMode == ConnectionEntryMode.addOrSwitch ? 0 : null;

class _ConnectionTopBar extends StatelessWidget {
  const _ConnectionTopBar({
    required this.title,
    required this.onHelp,
    this.showBack = true,
    this.onBack,
    this.backEnabled = true,
  });

  final String title;
  final VoidCallback onHelp;
  final bool showBack;
  final VoidCallback? onBack;
  final bool backEnabled;

  @override
  Widget build(BuildContext context) {
    final canPop = Navigator.of(context).canPop();
    final showLeading = onBack != null || (canPop && showBack);
    return SizedBox(
      height: 64,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
        child: Row(
          children: [
            SizedBox(
              width: AppSpacing.minimumTouchTarget,
              child: showLeading
                  ? IconButton(
                      tooltip: '返回',
                      onPressed: backEnabled ? onBack ?? () => Navigator.of(context).pop() : null,
                      icon: const Icon(Icons.arrow_back_ios_new_rounded),
                    )
                  : null,
            ),
            Expanded(
              child: Text(
                title,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.headlineSmall,
              ),
            ),
            IconButton(
              tooltip: '连接帮助',
              onPressed: onHelp,
              icon: const Icon(Icons.help_outline_rounded),
            ),
          ],
        ),
      ),
    );
  }
}

const _connectionDestinations = <NavigationDestination>[
  NavigationDestination(
    icon: Icon(Icons.photo_outlined),
    selectedIcon: Icon(Icons.photo),
    label: '相册',
  ),
  NavigationDestination(
    icon: Icon(Icons.task_outlined),
    selectedIcon: Icon(Icons.task),
    label: '处理进度',
  ),
  NavigationDestination(
    icon: Icon(Icons.person_outline),
    selectedIcon: Icon(Icons.person),
    label: '我的',
  ),
];

class _SearchingView extends StatelessWidget {
  const _SearchingView();

  @override
  Widget build(BuildContext context) => Column(
    children: [
      SizedBox(
        height: 210,
        child: Stack(
          alignment: Alignment.center,
          children: [
            for (final size in [200.0, 154.0, 108.0])
              Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: AppColors.brandSoft.withValues(alpha: .18),
                  ),
                ),
              ),
            const K7DeviceArtwork(size: 150),
          ],
        ),
      ),
      const SizedBox(height: AppSpacing.xs),
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const SizedBox.square(
            dimension: 24,
            child: CircularProgressIndicator(strokeWidth: 3),
          ),
          const SizedBox(width: AppSpacing.sm),
          Text(
            '正在搜索同一网络下的设备……',
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.lg),
    ],
  );
}

class _AlternativeActions extends StatelessWidget {
  const _AlternativeActions({
    required this.connecting,
    required this.onScan,
    required this.onManual,
  });

  final bool connecting;
  final VoidCallback onScan;
  final VoidCallback onManual;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      BirdButton(
        label: '扫码连接',
        onPressed: connecting ? null : onScan,
        icon: const Icon(Icons.qr_code_scanner_rounded),
        variant: BirdButtonVariant.outlined,
      ),
      const SizedBox(height: AppSpacing.sm),
      BirdButton(
        label: '手动输入地址',
        onPressed: connecting ? null : onManual,
        icon: const Icon(Icons.edit_outlined),
        variant: BirdButtonVariant.outlined,
      ),
    ],
  );
}

class _ReconnectBanner extends StatelessWidget {
  const _ReconnectBanner({required this.onReconnect});

  final VoidCallback? onReconnect;

  @override
  Widget build(BuildContext context) => BirdCard(
    backgroundColor: AppColors.amberLight,
    padding: EdgeInsets.zero,
    child: ListTile(
      leading: const Icon(
        Icons.error_outline_rounded,
        color: AppColors.pending,
      ),
      title: const Text('设备连接已中断'),
      subtitle: const Text('可以重新连接最近使用的设备'),
      trailing: TextButton(onPressed: onReconnect, child: const Text('重新连接')),
    ),
  );
}

class _PrivacyNote extends StatelessWidget {
  const _PrivacyNote();

  @override
  Widget build(BuildContext context) => Row(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      const Icon(Icons.shield_outlined, size: 18, color: AppColors.inkMuted),
      const SizedBox(width: AppSpacing.xs),
      Flexible(
        child: Text(
          '仅连接可信设备，连接过程不会上传照片',
          textAlign: TextAlign.center,
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: AppColors.inkMuted),
        ),
      ),
    ],
  );
}
