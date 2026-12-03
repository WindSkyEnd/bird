import 'dart:async';

import 'package:aves/bird_companion/app/app_dependencies.dart';
import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:aves/bird_companion/app/theme/app_spacing.dart';
import 'package:aves/bird_companion/app/theme/bird_ui.dart';
import 'package:aves/bird_companion/core/errors/user_message_mapper.dart';
import 'package:aves/bird_companion/core/widgets/error_notice.dart';
import 'package:aves/bird_companion/features/connection/data/platform/phone_wifi_platform.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_error.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';
import 'package:aves/bird_companion/features/connection/domain/sta_network_reuse.dart';
import 'package:aves/bird_companion/features/connection/domain/wifi_qr_credentials.dart';
import 'package:aves/bird_companion/features/connection/presentation/network_provisioning_cubit.dart';
import 'package:aves/bird_companion/features/connection/presentation/pages/wifi_qr_scanner_page.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/provisioning_method_card.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/sta_network_form.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:permission_handler/permission_handler.dart';

enum WifiSettingsAction { currentPhone, qr, scan, manual }

class NetworkProvisioningPage extends StatefulWidget {
  const NetworkProvisioningPage({
    super.key,
    required this.onBack,
    this.onCompleted,
    this.onChangeWifi,
    this.onMethodStarted,
    this.inlineMethodPicker = false,
    this.onReauthorize,
    this.onExportDiagnostic,
    this.completing = false,
    this.completionLabel = '正在进入首页…',
    this.phoneWifi,
    this.requestLocationPermission,
    this.demoMode = false,
    this.initialAction,
  });

  final VoidCallback onBack;
  final ValueChanged<Uri>? onCompleted;
  final VoidCallback? onChangeWifi;

  /// Lets an embedding page switch from the compact method picker to the full flow.
  final VoidCallback? onMethodStarted;
  final bool inlineMethodPicker;
  final VoidCallback? onReauthorize;
  final VoidCallback? onExportDiagnostic;
  final bool completing;
  final String completionLabel;

  /// Phone Wi-Fi name prefill and gallery QR import. Defaults to the production channel
  /// implementation resolved from the app scope, and is injected in tests.
  final PhoneWifiPlatform? phoneWifi;

  /// Asks for the location access that Android still requires before an app may read the
  /// connected network's name. Injected in tests; defaults to a single runtime request.
  final Future<bool> Function()? requestLocationPermission;
  final bool demoMode;
  final WifiSettingsAction? initialAction;

  @override
  State<NetworkProvisioningPage> createState() => _NetworkProvisioningPageState();
}

class _NetworkProvisioningPageState extends State<NetworkProvisioningPage> {
  PhoneWifiPlatform? _phoneWifi;
  PhoneWifiSsid? _phoneSnapshot;
  StaNetworkKind _initialNetworkKind = StaNetworkKind.router;
  int _phoneReadGeneration = 0;
  bool _readingPhoneWifi = false;
  bool _openingQrScanner = false;
  bool _openingOptions = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final cubit = context.read<NetworkProvisioningCubit>();
      switch (widget.initialAction) {
        case WifiSettingsAction.currentPhone:
          await _connectCurrentPhoneWifi(cubit);
        case WifiSettingsAction.qr:
          await _openWifiQrScanner(cubit);
        case WifiSettingsAction.scan:
          await cubit.scanWifi();
        case WifiSettingsAction.manual:
          cubit.showManualWifi();
        case null:
          break;
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _phoneWifi = widget.phoneWifi ?? BirdCompanionScope.maybeOf(context)?.phoneWifi ?? const MethodChannelPhoneWifiPlatform();
  }

  Future<PhoneWifiSsid> _readPhoneWifi() async {
    try {
      return await _phoneWifi?.currentSsid().timeout(const Duration(seconds: 8)) ?? const PhoneWifiSsid.unreadable(PhoneWifiReadFailure.unsupported);
    } catch (_) {
      return const PhoneWifiSsid.unreadable(PhoneWifiReadFailure.unavailable);
    }
  }

  /// One runtime request for the location access that guards the SSID on Android 12+.
  static Future<bool> _requestLocationOnce() async {
    try {
      final status = await Permission.locationWhenInUse.request();
      return status.isGranted;
    } catch (_) {
      // Unsupported platform or a denied/absent plugin: fall back to manual entry.
      return false;
    }
  }

  void _openManualForm(NetworkProvisioningCubit cubit, {StaNetworkKind kind = StaNetworkKind.router}) {
    _phoneReadGeneration++;
    cubit.prepareWifiFormEvidence();
    setState(() {
      _phoneSnapshot = null;
      _readingPhoneWifi = false;
      _initialNetworkKind = kind;
    });
    cubit.showManualWifi();
  }

  bool _canReadPhoneWifi(NetworkProvisioningCubit cubit, int generation, String? deviceId) =>
      mounted &&
      !cubit.isClosed &&
      generation == _phoneReadGeneration &&
      identical(context.read<NetworkProvisioningCubit>(), cubit) &&
      cubit.state.trustedDeviceId == deviceId &&
      const {
        NetworkProvisioningPhase.enteringWifiManually,
        NetworkProvisioningPhase.scanningWifi,
        NetworkProvisioningPhase.choosingWifiNetwork,
        NetworkProvisioningPhase.failure,
        NetworkProvisioningPhase.cancelled,
      }.contains(cubit.state.phase);

  /// Open immediately so a slow platform read cannot block typing. Only the form
  /// decides whether the resulting name may still prefill its unchanged draft.
  Future<void> _connectCurrentPhoneWifi(NetworkProvisioningCubit cubit) async {
    if (cubit.state.phase == NetworkProvisioningPhase.choosingWifiMethod) _openManualForm(cubit);
    if (_readingPhoneWifi) return;
    final generation = ++_phoneReadGeneration;
    final deviceId = cubit.state.trustedDeviceId;
    setState(() => _readingPhoneWifi = true);
    var hint = await _readPhoneWifi();
    if (!_canReadPhoneWifi(cubit, generation, deviceId)) return;
    if (hint.failure == PhoneWifiReadFailure.permissionDenied || hint.failure == PhoneWifiReadFailure.approximateLocation) {
      // Without precise location access the name cannot be read at all: ask once and retry.
      // On Android 12+ this is also the request that offers upgrading "approximate" to "precise".
      final granted = await (widget.requestLocationPermission ?? _requestLocationOnce)();
      if (!_canReadPhoneWifi(cubit, generation, deviceId)) return;
      if (granted) hint = await _readPhoneWifi();
    }
    if (!_canReadPhoneWifi(cubit, generation, deviceId)) return;
    setState(() {
      _readingPhoneWifi = false;
      _phoneSnapshot = PhoneWifiSsid(ssid: hint.ssid, failure: hint.failure, readAt: hint.readAt ?? DateTime.now());
    });
  }

  /// Opens the QR page (camera or gallery) and submits the confirmed target exactly once.
  Future<void> _openWifiQrScanner(NetworkProvisioningCubit cubit) async {
    if (_openingQrScanner) return;
    widget.onMethodStarted?.call();
    _openingQrScanner = true;
    final deviceId = cubit.state.trustedDeviceId;
    final phase = cubit.state.phase;
    try {
      final credentials = await Navigator.of(context).push<WifiQrCredentials>(
        MaterialPageRoute<WifiQrCredentials>(
          builder: (_) => WifiQrScannerPage(phoneWifi: _phoneWifi, demoMode: widget.demoMode),
        ),
      );
      if (credentials != null && mounted && !cubit.isClosed && identical(context.read<NetworkProvisioningCubit>(), cubit) && cubit.state.trustedDeviceId == deviceId && cubit.state.phase == phase) {
        await cubit.submitWifiQrCredentials(credentials);
      } else if (mounted && widget.initialAction == WifiSettingsAction.qr) {
        widget.onBack();
      }
    } finally {
      _openingQrScanner = false;
    }
  }

  Future<void> _showConventionalWifiOptions(DeviceCapabilities? capabilities, NetworkProvisioningCubit cubit) async {
    if (capabilities == null || _openingOptions) return;
    _openingOptions = true;
    // The connection flow has no earlier status evidence; start the bounded read
    // while the user chooses, so the form can show the saved-config card.
    cubit.prepareWifiFormEvidence();
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const BirdSectionTitle(text: '选择连接方式'),
              BirdButton(
                label: '搜索附近 Wi-Fi',
                onPressed: capabilities.wifiScan
                    ? () {
                        widget.onMethodStarted?.call();
                        Navigator.of(sheetContext).pop();
                        _phoneReadGeneration++;
                        setState(() {
                          _phoneSnapshot = null;
                          _readingPhoneWifi = false;
                          _initialNetworkKind = StaNetworkKind.router;
                        });
                        unawaited(cubit.scanWifi());
                      }
                    : null,
                icon: const Icon(Icons.wifi_find_rounded),
              ),
              const SizedBox(height: AppSpacing.sm),
              if (cubit.canUseSavedSta) ...[
                BirdButton(
                  label: cubit.hasPendingSavedSta ? '核对上次免密连接' : '选择盒子已保存的 Wi-Fi',
                  onPressed: () {
                    widget.onMethodStarted?.call();
                    Navigator.of(sheetContext).pop();
                    unawaited(_openSavedSta(cubit));
                  },
                  icon: const Icon(Icons.restore_rounded),
                  variant: BirdButtonVariant.outlined,
                ),
                const SizedBox(height: AppSpacing.sm),
              ],
              BirdButton(
                label: '手动输入 Wi-Fi',
                onPressed: capabilities.wifiManual
                    ? () {
                        widget.onMethodStarted?.call();
                        Navigator.of(sheetContext).pop();
                        _openManualForm(cubit);
                      }
                    : null,
                icon: const Icon(Icons.edit_rounded),
                variant: BirdButtonVariant.outlined,
              ),
            ],
          ),
        ),
      ),
    );
    _openingOptions = false;
  }

  Future<void> _openSavedSta(NetworkProvisioningCubit cubit) async {
    if (cubit.hasPendingSavedSta) {
      await cubit.resumeSavedSta();
      return;
    }
    final device = cubit.state.trustedDeviceId;
    final selected = await showDialog<SavedStaProfile>(
      context: context,
      builder: (_) => _SavedStaPicker(cubit.savedStaProfiles),
    );
    if (mounted && selected != null && cubit.state.trustedDeviceId == device) await cubit.activateSavedSta(selected);
  }

  @override
  Widget build(BuildContext context) => BlocBuilder<NetworkProvisioningCubit, NetworkProvisioningState>(
    builder: (context, state) {
      final cubit = context.read<NetworkProvisioningCubit>();
      final formPhase =
          const {NetworkProvisioningPhase.enteringWifiManually, NetworkProvisioningPhase.scanningWifi, NetworkProvisioningPhase.choosingWifiNetwork}.contains(state.phase) ||
          (state.failureOrigin == NetworkProvisioningFailureOrigin.wifiScan && const {NetworkProvisioningPhase.failure, NetworkProvisioningPhase.cancelled}.contains(state.phase));
      final savedSta = state.observedSta ?? cubit.savedStaSnapshot;
      final reuse = cubit.canUseSavedSta
          ? cubit.hasPendingSavedSta ? StaSavedReuseOption.pending : StaSavedReuseOption.catalog
          : StaSavedReuseOption.of(capabilities: state.capabilities, saved: savedSta);
      final content = formPhase
          ? StaNetworkForm(
              key: ValueKey('wifi-form-${state.trustedDeviceId}'),
              initialNetworkKind: _initialNetworkKind,
              initialTarget: state.lastWifiTarget,
              phoneWifi: _phoneSnapshot,
              readingPhoneWifi: _readingPhoneWifi,
              onRefreshPhoneWifi: state.capabilities?.wifiManual == true ? () => unawaited(_connectCurrentPhoneWifi(cubit)) : null,
              manualSupported: state.capabilities?.wifiManual == true,
              savedNetwork: savedSta,
              savedReuse: savedSta == null && !cubit.canUseSavedSta ? null : reuse,
              onReuseSavedNetwork: cubit.canUseSavedSta ? () => unawaited(_openSavedSta(cubit)) : null,
              boxCurrentSsid: cubit.canContinueOnCurrentNetwork ? state.observedSta?.ssid : null,
              boxReadAt: state.boxNetworkReadAt,
              onContinueOnCurrentNetwork: cubit.canContinueOnCurrentNetwork ? () => unawaited(cubit.continueOnCurrentNetwork()) : null,
              networks: state.wifiNetworks,
              scanStatus: switch (state.phase) {
                NetworkProvisioningPhase.scanningWifi => WifiFormScanStatus.scanning,
                NetworkProvisioningPhase.choosingWifiNetwork => WifiFormScanStatus.complete,
                NetworkProvisioningPhase.failure => WifiFormScanStatus.failed,
                NetworkProvisioningPhase.cancelled => WifiFormScanStatus.cancelled,
                _ => WifiFormScanStatus.idle,
              },
              onScan: state.capabilities?.wifiScan == true ? () => unawaited(cubit.scanWifi()) : null,
              onCancelScan: state.canCancel ? () => unawaited(cubit.cancelWifiScan()) : null,
              onSubmit: (configuration) {
                _phoneReadGeneration++;
                _readingPhoneWifi = false;
                unawaited(cubit.submitStaConfiguration(configuration));
              },
            )
          : switch (state.phase) {
              NetworkProvisioningPhase.idle => ListView(
                padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
                children: [
                  const Icon(Icons.router_outlined, size: 64),
                  const Text('当前没有进行中的网络操作', textAlign: TextAlign.center),
                  if (state.observedMode != null)
                    Text(switch (state.observedMode!) {
                      ProvisioningNetworkMode.directAp => '盒子报告当前为直连模式，业务连接状态需另行验证。',
                      ProvisioningNetworkMode.infrastructureSta => '盒子报告当前为 Wi-Fi 模式，业务连接状态需另行验证。',
                      ProvisioningNetworkMode.none => '盒子当前没有建立网络连接。',
                    }),
                  const SizedBox(height: AppSpacing.md),
                  if (cubit.canRetryNetworkStatus) ...[
                    BirdButton(label: '选择 Wi-Fi 连接方式', onPressed: cubit.chooseWifiAfterStatus),
                    BirdButton(label: '重新读取网络状态', onPressed: () => unawaited(cubit.retryNetworkStatus())),
                  ],
                  BirdButton(label: '返回连接方式', onPressed: widget.onBack),
                ],
              ),
              NetworkProvisioningPhase.failure when cubit.canRetryNetworkStatus => ListView(
                padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
                children: [
                  const Text('网络状态尚未确认，请重新读取。当前业务连接保持原状。'),
                  BirdButton(label: '重新读取网络状态', onPressed: () => unawaited(cubit.retryNetworkStatus())),
                  BirdButton(label: '返回连接方式', onPressed: widget.onBack),
                ],
              ),
              NetworkProvisioningPhase.choosingWifiMethod => _WifiMethodView(
                state: state,
                readingPhoneWifi: false,
                onConnectPhoneWifi: () => unawaited(_connectCurrentPhoneWifi(cubit)),
                onConnectHotspot: () => _openManualForm(cubit, kind: StaNetworkKind.thisPhoneHotspot),
                onScanWifiQr: () => unawaited(_openWifiQrScanner(cubit)),
                onChooseNetwork: () => _showConventionalWifiOptions(state.capabilities, cubit),
              ),
              NetworkProvisioningPhase.scanningWifi => const _ProgressView(
                icon: Icons.wifi_find_rounded,
                title: '正在搜索 Wi-Fi',
                message: '盒子正在扫描附近网络，请稍候。',
              ),
              NetworkProvisioningPhase.success => _SuccessView(
                mode: state.confirmedMode,
                baseUri: state.baseUri,
                onCompleted: widget.onCompleted,
                completing: widget.completing,
                completionLabel: widget.completionLabel,
                onStopDirectAp: state.confirmedMode == ProvisioningNetworkMode.directAp ? () => unawaited(_confirmStopDirectAp(context, cubit)) : null,
                onChangeWifi: state.confirmedMode == ProvisioningNetworkMode.infrastructureSta ? widget.onChangeWifi : null,
              ),
              NetworkProvisioningPhase.recovered => _RecoveredView(
                mode: state.recoveredMode,
                onBack: widget.onBack,
              ),
              NetworkProvisioningPhase.stopped => _StoppedView(
                reason: state.directApStopReason,
                onBack: widget.onBack,
              ),
              NetworkProvisioningPhase.failure => _FailureView(
                error: state.error,
                failureOrigin: state.failureOrigin,
                onBack: widget.onBack,
                onRetry: _canRetryDpp(state) ? () => unawaited(cubit.startDppProvisioning()) : null,
                onRetrySave: () => unawaited(cubit.retryCredentialSave()),
                onSavedWifi: cubit.canUseSavedSta ? () => unawaited(_openSavedSta(cubit)) : null,
                savedWifiPending: cubit.hasPendingSavedSta,
                onRetryWithPassword: state.failureOrigin == NetworkProvisioningFailureOrigin.wifiJoin && cubit.canRetryLastWifiTarget ? cubit.retryLastWifiTarget : null,
                onReauthorize: widget.onReauthorize,
                onScanWifiQr: () => unawaited(_openWifiQrScanner(cubit)),
                onChooseNetwork: () => _showConventionalWifiOptions(state.capabilities, cubit),
              ),
              NetworkProvisioningPhase.dppUnavailable => _MessageView(
                icon: Icons.phonelink_erase_rounded,
                title: '手机暂不支持 DPP 配网',
                message: '请选择扫描 Wi-Fi 二维码，或选择/手动输入网络。',
                actionLabel: '选择其他方式',
                onAction: cubit.returnToWifiMethodSelection,
              ),
              NetworkProvisioningPhase.methodUnavailable => _UnavailableView(
                onBack: widget.onBack,
              ),
              NetworkProvisioningPhase.cancelled => _CancelledView(
                onBack: widget.onBack,
              ),
              _ => _ProgressView(
                icon: _phaseIcon(state.phase),
                title: _phaseTitle(state.phase),
                message: state.phase == NetworkProvisioningPhase.readingNetworkStatus ? '正在向盒子核对当前模式和已有操作；读取结束后即可继续。' : _operationMessage(state.operationState),
                onCancel: state.canCancel ? () => unawaited(cubit.cancelActiveOperation()) : null,
              ),
            };
      return Column(
        children: [
          Expanded(child: content),
          if (widget.onExportDiagnostic != null) TextButton.icon(onPressed: widget.onExportDiagnostic, icon: const Icon(Icons.description_outlined), label: const Text('导出本次连接诊断')),
        ],
      );
    },
  );
}

class _WifiMethodView extends StatelessWidget {
  const _WifiMethodView({
    required this.state,
    required this.readingPhoneWifi,
    required this.onConnectPhoneWifi,
    required this.onConnectHotspot,
    required this.onScanWifiQr,
    required this.onChooseNetwork,
  });

  final NetworkProvisioningState state;
  final bool readingPhoneWifi;
  final VoidCallback onConnectPhoneWifi;
  final VoidCallback onConnectHotspot;
  final VoidCallback onScanWifiQr;
  final VoidCallback onChooseNetwork;

  @override
  Widget build(BuildContext context) {
    final capabilities = state.capabilities!;
    final manualSupported = capabilities.wifiManual;
    final conventionalSupported = capabilities.wifiScan || capabilities.wifiManual;
    return ListView(
      padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
      children: [
        Text(
          '选择 Wi-Fi 配网方式',
          style: Theme.of(context).textTheme.headlineSmall,
        ),
        const SizedBox(height: AppSpacing.xxs),
        const Text('连接到现有 Wi-Fi'),
        const SizedBox(height: AppSpacing.md),
        // Task 2: the entry is the phone's own Wi-Fi, pre-filled by name only.
        // The password is always typed here — there is no password-less sharing route.
        ProvisioningMethodCard(
          icon: Icons.wifi_password_rounded,
          title: '连接手机当前 Wi-Fi',
          description: '可自动填入当前 Wi-Fi 名称，首次连接请填写密码。',
          badge: '推荐',
          onTap: manualSupported && !readingPhoneWifi ? onConnectPhoneWifi : null,
          disabledReason: readingPhoneWifi ? '正在读取手机当前 Wi-Fi…' : (manualSupported ? null : '此盒子不支持手动配置 Wi-Fi'),
        ),
        const Text('读取名称需要定位权限；拒绝后仍可手动填写或让盒子搜索。'),
        TextButton.icon(
          onPressed: manualSupported ? onConnectHotspot : null,
          icon: const Icon(Icons.wifi_tethering_rounded),
          label: const Text('使用这台手机的热点'),
        ),
        const SizedBox(height: AppSpacing.sm),
        ProvisioningMethodCard(
          icon: Icons.qr_code_scanner_rounded,
          title: '扫描 Wi-Fi 二维码',
          description: '扫描路由器或另一台设备提供的标准 Wi-Fi 二维码，也可以从相册选择二维码图片。',
          onTap: onScanWifiQr,
        ),
        const SizedBox(height: AppSpacing.sm),
        ProvisioningMethodCard(
          icon: Icons.wifi_find_rounded,
          title: '选择或手动输入网络',
          description: '让盒子搜索附近网络，或直接输入 Wi-Fi 信息。',
          onTap: conventionalSupported ? onChooseNetwork : null,
          disabledReason: conventionalSupported ? null : '此盒子不支持搜索或手动配网',
        ),
      ],
    );
  }
}

class _ProgressView extends StatelessWidget {
  const _ProgressView({
    required this.icon,
    required this.title,
    required this.message,
    this.onCancel,
  });

  final IconData icon;
  final String title;
  final String message;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
    children: [
      const SizedBox(height: AppSpacing.xl),
      Icon(icon, size: 64, color: AppColors.brand),
      const SizedBox(height: AppSpacing.md),
      Text(title, textAlign: TextAlign.center, style: Theme.of(context).textTheme.headlineSmall),
      const SizedBox(height: AppSpacing.sm),
      Text(message, textAlign: TextAlign.center),
      const SizedBox(height: AppSpacing.lg),
      const Center(child: CircularProgressIndicator()),
      if (onCancel != null) ...[
        const SizedBox(height: AppSpacing.xl),
        BirdButton(
          label: '取消当前操作',
          onPressed: onCancel,
          variant: BirdButtonVariant.outlined,
        ),
      ],
    ],
  );
}

class _SuccessView extends StatelessWidget {
  const _SuccessView({
    required this.mode,
    required this.baseUri,
    required this.onCompleted,
    required this.completing,
    required this.completionLabel,
    required this.onStopDirectAp,
    required this.onChangeWifi,
  });

  final ProvisioningNetworkMode? mode;
  final Uri? baseUri;
  final ValueChanged<Uri>? onCompleted;
  final bool completing;
  final String completionLabel;
  final VoidCallback? onStopDirectAp;
  final VoidCallback? onChangeWifi;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
    children: [
      const SizedBox(height: AppSpacing.xl),
      const Icon(Icons.check_circle_rounded, size: 72, color: AppColors.success),
      const SizedBox(height: AppSpacing.md),
      Text(
        mode == ProvisioningNetworkMode.directAp ? '盒子直连已就绪' : '盒子已加入 Wi-Fi',
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: AppSpacing.sm),
      const Text('网络状态已通过盒子再次确认。', textAlign: TextAlign.center),
      const SizedBox(height: AppSpacing.xl),
      BirdButton(
        label: completing ? completionLabel : '完成',
        onPressed: completing || baseUri == null || onCompleted == null ? null : () => onCompleted!(baseUri!),
      ),
      if (onStopDirectAp != null) ...[
        const SizedBox(height: AppSpacing.sm),
        BirdButton(
          label: '停止盒子直连',
          onPressed: onStopDirectAp,
          variant: BirdButtonVariant.outlined,
        ),
      ],
      if (onChangeWifi != null) ...[
        const SizedBox(height: AppSpacing.sm),
        BirdButton(
          label: '切换 Wi-Fi',
          onPressed: onChangeWifi,
          variant: BirdButtonVariant.outlined,
        ),
      ],
    ],
  );
}

class _RecoveredView extends StatelessWidget {
  const _RecoveredView({required this.mode, required this.onBack});
  final ProvisioningNetworkMode? mode;
  final VoidCallback onBack;

  /// Three outcomes must stay distinguishable (task 2):
  /// the box fell back to its previous network, it reopened its own AP, or it has no network at all.
  @override
  Widget build(BuildContext context) => _MessageView(
    icon: mode == ProvisioningNetworkMode.infrastructureSta ? Icons.settings_backup_restore_rounded : Icons.portable_wifi_off_rounded,
    title: switch (mode) {
      ProvisioningNetworkMode.infrastructureSta => '已恢复之前可用的 Wi-Fi',
      ProvisioningNetworkMode.directAp => '旧网络未能恢复',
      _ => '恢复旧网络失败',
    },
    message: switch (mode) {
      ProvisioningNetworkMode.infrastructureSta => '本次目标网络没有加入成功，盒子已回到之前可用的 Wi-Fi 并恢复原来的会话，不需要重新输入密码。',
      ProvisioningNetworkMode.directAp => '旧 Wi-Fi 暂时不可用，盒子已重新开启直连热点，请按盒子返回的热点信息重新连接。',
      _ => '盒子没有可恢复的旧网络，也没有重新开启直连热点，因此这次没有可用的业务网络。可以重试，或为盒子重新配网。',
    },
    actionLabel: '返回连接方式',
    onAction: onBack,
  );
}

class _StoppedView extends StatelessWidget {
  const _StoppedView({required this.reason, required this.onBack});
  final String? reason;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) => _MessageView(
    icon: Icons.wifi_tethering_off_rounded,
    title: '盒子直连已停止',
    message: reason == 'no_saved_sta_profile' ? '盒子已关闭直连热点，但没有可恢复的 Wi-Fi。蓝牙连接会保留，请重新为盒子配网。' : '盒子已退出直连网络，可以重新选择连接方式。',
    actionLabel: '返回连接方式',
    onAction: onBack,
  );
}

class _SavedStaPicker extends StatefulWidget {
  const _SavedStaPicker(this.load);
  final Future<List<SavedStaProfile>> Function() load;

  @override
  State<_SavedStaPicker> createState() => _SavedStaPickerState();
}

class _SavedStaPickerState extends State<_SavedStaPicker> {
  late Future<List<SavedStaProfile>> _profiles = widget.load();

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('盒子已保存的 Wi-Fi'),
    content: SizedBox(
      width: 360,
      child: FutureBuilder<List<SavedStaProfile>>(
        future: _profiles,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) return const Center(heightFactor: 2, child: CircularProgressIndicator());
          if (snapshot.hasError) {
            final message = UserMessageMapper.fromError(snapshot.error!);
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ErrorNotice(title: message.title, message: message.message),
                TextButton(onPressed: () => setState(() => _profiles = widget.load()), child: const Text('刷新配置')),
              ],
            );
          }
          final profiles = snapshot.data ?? const <SavedStaProfile>[];
          if (profiles.isEmpty) return const Text('盒子暂无已保存的 Wi-Fi 配置。');
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (index, profile) in profiles.indexed)
                  ListTile(
                    enabled: profile.reusable,
                    leading: const Icon(Icons.wifi),
                    title: Text(profile.ssid),
                    subtitle: Text([
                      if (profiles.where((other) => other.ssid == profile.ssid).length > 1) '配置 ${index + 1}',
                      if (profile.current) '当前连接',
                      if (profile.lastGood) '上次可用',
                      if (profile.security != null) profile.security!,
                      if (profile.lastSuccessAt != null) MaterialLocalizations.of(context).formatShortDate(profile.lastSuccessAt!.toLocal()),
                      if (!profile.reusable) profile.unavailableReason == 'unsupported_security' ? '安全类型不支持' : '保存的凭据不可用',
                    ].join(' · ')),
                    onTap: profile.reusable ? () => Navigator.of(context).pop(profile) : null,
                  ),
              ],
            ),
          );
        },
      ),
    ),
    actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('返回'))],
  );
}

class _FailureView extends StatelessWidget {
  const _FailureView({
    required this.error,
    required this.onBack,
    required this.onScanWifiQr,
    required this.onChooseNetwork,
    this.failureOrigin,
    this.onRetry,
    this.onRetrySave,
    this.onRetryWithPassword,
    this.onSavedWifi,
    this.savedWifiPending = false,
    this.onReauthorize,
  });
  final Object? error;
  final NetworkProvisioningFailureOrigin? failureOrigin;
  final VoidCallback onBack;
  final VoidCallback onScanWifiQr;
  final VoidCallback onChooseNetwork;
  final VoidCallback? onRetry;
  final VoidCallback? onRetrySave;

  /// Returns to the form with the confirmed target preserved, so a failed join
  /// only needs a new password instead of a full re-selection.
  final VoidCallback? onRetryWithPassword;
  final VoidCallback? onSavedWifi;
  final bool savedWifiPending;
  final VoidCallback? onReauthorize;

  /// Only a real authentication rejection blames the password; a missing, weak
  /// or timed-out network must not be presented as a wrong password.
  static bool isCredentialFailure(Object? error) =>
      error is ProvisioningException && const {ProvisioningErrorCode.wifiPasswordInvalid, ProvisioningErrorCode.dppAuthenticationFailed}.contains(error.code);

  @override
  Widget build(BuildContext context) {
    final message = UserMessageMapper.fromError(error ?? const NetworkStatusConfirmationException());
    final joinFailed = failureOrigin == NetworkProvisioningFailureOrigin.wifiJoin;
    final needsAuthorization =
        error is ProvisioningException &&
        const {
          ProvisioningErrorCode.authorizationRequired,
          ProvisioningErrorCode.authorizationFailed,
          ProvisioningErrorCode.pairingSessionInvalid,
          ProvisioningErrorCode.pairingSessionExpired,
          ProvisioningErrorCode.pairingSessionUsed,
          ProvisioningErrorCode.tokenInvalid,
          ProvisioningErrorCode.tokenExpired,
        }.contains((error as ProvisioningException).code);
    if (error is ProvisioningCredentialSaveException || needsAuthorization) {
      return ListView(
        padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
        children: [
          ErrorNotice(title: message.title, message: message.message),
          const SizedBox(height: AppSpacing.md),
          BirdButton(label: needsAuthorization ? '重新安全授权' : '重试保存连接', onPressed: needsAuthorization ? onReauthorize : onRetrySave),
        ],
      );
    }
    return ListView(
      padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
      children: [
        if (joinFailed) ...[
          Text('加入 Wi-Fi 失败', style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: AppSpacing.xs),
          Text(
            isCredentialFailure(error)
                ? '目标网络名称已保留，请重新输入密码后重试。上一次可用的网络不会被这次尝试覆盖。'
                : '盒子没能加入这个网络。上一次可用的网络不会被这次尝试覆盖，也不需要重新配对。',
          ),
          const SizedBox(height: AppSpacing.md),
        ],
        ErrorNotice(title: message.title, message: message.message),
        if (onSavedWifi != null) ...[
          const SizedBox(height: AppSpacing.md),
          BirdButton(label: savedWifiPending ? '核对上次免密连接' : '选择盒子已保存的 Wi-Fi', onPressed: onSavedWifi),
        ],
        if (onRetryWithPassword != null) ...[
          const SizedBox(height: AppSpacing.md),
          BirdButton(
            key: const ValueKey('wifi-retry-password'),
            label: isCredentialFailure(error) ? '重新输入密码' : '修改目标后重试',
            onPressed: onRetryWithPassword,
            icon: const Icon(Icons.password_rounded),
          ),
        ],
        if (onRetry != null) ...[
          const SizedBox(height: AppSpacing.md),
          BirdButton(label: '重新尝试安全共享', onPressed: onRetry),
        ],
        const SizedBox(height: AppSpacing.md),
        BirdButton(
          label: '扫描 Wi-Fi 二维码',
          onPressed: onScanWifiQr,
          variant: BirdButtonVariant.outlined,
        ),
        const SizedBox(height: AppSpacing.sm),
        BirdButton(
          label: '选择或手动输入网络',
          onPressed: onChooseNetwork,
          variant: BirdButtonVariant.outlined,
        ),
        const SizedBox(height: AppSpacing.sm),
        BirdButton(
          label: '返回盒子直连',
          onPressed: onBack,
          variant: BirdButtonVariant.outlined,
        ),
      ],
    );
  }
}

class _UnavailableView extends StatelessWidget {
  const _UnavailableView({required this.onBack});
  final VoidCallback onBack;
  @override
  Widget build(BuildContext context) => _MessageView(
    icon: Icons.info_outline_rounded,
    title: '盒子不支持此方式',
    message: '请返回后选择盒子当前支持的连接方式。',
    actionLabel: '返回连接方式',
    onAction: onBack,
  );
}

class _CancelledView extends StatelessWidget {
  const _CancelledView({required this.onBack});
  final VoidCallback onBack;
  @override
  Widget build(BuildContext context) => _MessageView(
    icon: Icons.cancel_outlined,
    title: '配网已取消',
    message: '当前网络操作已经取消，可以重新选择连接方式。',
    actionLabel: '返回连接方式',
    onAction: onBack,
  );
}

class _MessageView extends StatelessWidget {
  const _MessageView({
    required this.icon,
    required this.title,
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });
  final IconData icon;
  final String title;
  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
    children: [
      const SizedBox(height: AppSpacing.xl),
      Icon(icon, size: 64, color: AppColors.brand),
      const SizedBox(height: AppSpacing.md),
      Text(title, textAlign: TextAlign.center, style: Theme.of(context).textTheme.headlineSmall),
      const SizedBox(height: AppSpacing.sm),
      Text(message, textAlign: TextAlign.center),
      const SizedBox(height: AppSpacing.xl),
      BirdButton(label: actionLabel, onPressed: onAction),
    ],
  );
}

IconData _phaseIcon(NetworkProvisioningPhase phase) => switch (phase) {
  NetworkProvisioningPhase.startingDirectAp || NetworkProvisioningPhase.stoppingDirectAp => Icons.wifi_tethering_rounded,
  NetworkProvisioningPhase.preparingDpp => Icons.qr_code_2_rounded,
  _ => Icons.router_outlined,
};

String _phaseTitle(NetworkProvisioningPhase phase) => switch (phase) {
  NetworkProvisioningPhase.readingNetworkStatus => '正在读取盒子网络状态',
  NetworkProvisioningPhase.startingDirectAp => '正在启动盒子直连',
  NetworkProvisioningPhase.stoppingDirectAp => '正在停止盒子直连',
  NetworkProvisioningPhase.configuringSta => '正在连接 Wi-Fi',
  NetworkProvisioningPhase.preparingDpp => '正在进行 DPP 配网',
  NetworkProvisioningPhase.confirmingNetwork => '正在确认网络状态',
  _ => '正在准备网络',
};

String _operationMessage(NetworkOperationState? state) => switch (state) {
  NetworkOperationState.connectingSta => '盒子正在连接目标网络。',
  NetworkOperationState.obtainingIp => '盒子正在获取网络地址。',
  NetworkOperationState.waitingDppConfigurator => '请在 Android 系统界面中继续。',
  NetworkOperationState.dppAuthenticating => '正在安全验证 DPP 配置。',
  NetworkOperationState.recovering => '连接未完成，盒子正在恢复可用网络。',
  _ => '请保持手机靠近盒子，当前操作完成前不要关闭蓝牙。',
};

bool _canRetryDpp(NetworkProvisioningState state) => switch (state.error) {
  ProvisioningException(
    code: ProvisioningErrorCode.systemDppFailed || ProvisioningErrorCode.dppTimeout,
  ) =>
    true,
  _ => false,
};

Future<void> _confirmStopDirectAp(
  BuildContext context,
  NetworkProvisioningCubit cubit,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('断开盒子直连？'),
      content: const Text(
        '盒子将关闭自身热点并尝试恢复之前连接的 Wi-Fi。图片传输可能短暂中断。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('断开并恢复 Wi-Fi'),
        ),
      ],
    ),
  );
  if (confirmed == true && !cubit.isClosed) {
    await cubit.stopDirectAp();
  }
}
