import 'dart:async';

import 'package:aves/bird_companion/app/app_dependencies.dart';
import 'package:aves/bird_companion/app/theme/app_spacing.dart';
import 'package:aves/bird_companion/app/theme/bird_ui.dart';
import 'package:aves/bird_companion/features/connection/presentation/direct_ap_handoff_cubit.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_repository.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/ble_diagnostic_export_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class DirectApHandoffPanel extends StatelessWidget {
  const DirectApHandoffPanel({super.key, required this.cubit, required this.onBack});
  final DirectApHandoffCubit cubit;
  final VoidCallback onBack;
  static const _wifi = MethodChannel('bird_companion/birdbox_wifi/methods');

  @override
  Widget build(BuildContext context) {
    final state = cubit.state;
    final pending = state.pending!;
    final dependencies = BirdCompanionScope.maybeOf(context);
    final failed = state.phase == DirectApHandoffPhase.failure || state.phase == DirectApHandoffPhase.directApJoinTimeout;
    Future<void> openWifiSettings() async {
      try {
        final opened = await _wifi.invokeMapMethod<String, dynamic>('openWifiSettings');
        final component = opened?['component'];
        dependencies?.phoneDiagnostics.record({
          'event': 'wifi_settings_opened',
          'attempt_id': pending.attemptId,
          'device_id': pending.deviceId,
          'source': 'manual_rescue',
          if (component is String && component.length <= 180) 'component': component,
        });
      } catch (_) {
        /* System settings unavailable. */
      }
    }

    final title = switch (state.phase) {
      DirectApHandoffPhase.joiningPhoneAp => switch (state.networkStage) {
        PhoneNetworkStage.checkingCurrentNetwork => '正在检查手机当前网络',
        PhoneNetworkStage.obtainingNetwork => '已取得网络，正在建立访问',
        PhoneNetworkStage.routeReady => '网络已就绪，正在接续验证',
        _ => '等待系统确认并连接热点',
      },
      DirectApHandoffPhase.verifyingDirectApHttp => '正在验证盒子',
      DirectApHandoffPhase.directApJoinTimeout => '等待连接超时',
      DirectApHandoffPhase.failure => '盒子验证未完成',
      DirectApHandoffPhase.directApConnected => '盒子已连接',
      _ => pending.isSta ? '等待 Wi-Fi 连接验证' : '等待手机连接盒子热点',
    };
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) onBack();
      },
      child: ListView(
        padding: const EdgeInsets.all(AppSpacing.pageHorizontal),
        children: [
          const SizedBox(height: AppSpacing.xl),
          const Icon(Icons.wifi_rounded, size: 72),
          const SizedBox(height: AppSpacing.lg),
          Text(title, textAlign: TextAlign.center, style: Theme.of(context).textTheme.headlineSmall),
          const SizedBox(height: AppSpacing.md),
          Text(
            pending.isSta
                ? '请让手机与盒子连接同一 Wi-Fi。App 会验证设备身份、授权和实时连接后自动进入首页。'
                : cubit.manualRescue
                ? '正在验证手工连接的盒子，身份与授权确认后即可继续使用。'
                : failed
                ? '本次连接已停止，请根据下方原因选择重试或备用连接。'
                : '连接目标：${pending.ssid ?? '盒子热点'}。如系统显示设备列表或 WLAN 页面，请选择同名热点并确认连接。',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            pending.isSta
                ? '无需再次配对或重复提交密码。返回前台后会继续检查连接。'
                : cubit.manualRescue
                ? '请保持当前 Wi-Fi 连接，App 会继续检查盒子的业务访问。'
                : 'App 已提供盒子连接参数。如系统要求确认无互联网连接，请按提示保留连接。网络就绪后，App 会自动验证设备身份、授权和实时连接。',
          ),
          const SizedBox(height: AppSpacing.md),
          if (!failed && state.phase != DirectApHandoffPhase.directApConnected) Text('本轮总验证剩余：${state.remainingSeconds} 秒 · 已验证 ${state.attempt} 次', textAlign: TextAlign.center),
          if (state.phase == DirectApHandoffPhase.joiningPhoneAp && state.networkStage != PhoneNetworkStage.checkingCurrentNetwork) const Text('系统入网请求最多等待 30 秒；如列表为空、返回或超时，App 会结束本次请求并说明下一步。'),
          if (state.message != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              child: Text(state.message!),
            ),
          if (!pending.isSta && failed) const Text('如果本手机正在开热点且无法加入盒子热点，请按系统提示关闭手机热点后重试。'),
          if (state.phase == DirectApHandoffPhase.verifyingDirectApHttp || state.phase == DirectApHandoffPhase.joiningPhoneAp) const LinearProgressIndicator(),
          const SizedBox(height: AppSpacing.lg),
          // 按钮之间必须留缝：三个实心绿块贴在一起会被看成一整块（现场反馈）。
          ..._actions(cubit, state, failed: failed, sta: pending.isSta, onBack: onBack, onOpenWifiSettings: () => unawaited(openWifiSettings())),
          if (!failed) TextButton(onPressed: onBack, child: const Text('返回连接方式')),
          if (dependencies != null)
            TextButton(
              onPressed: () async {
                final export = await dependencies.bleDiagnosticSnapshotService.capture(pending.attemptId ?? pending.operationId, includeRetainedHistory: true);
                if (context.mounted) {
                  await showDialog<void>(
                    context: context,
                    builder: (_) => BleDiagnosticExportDialog(export: export, title: '回传连接诊断', files: dependencies.bleDiagnosticFilePlatform),
                  );
                }
              },
              child: const Text('导出本次连接诊断'),
            ),
        ],
      ),
    );
  }

  /// 备用动作最多三个，且只有一个主色按钮：其余用描边，块与块之间留 10。
  List<Widget> _actions(
    DirectApHandoffCubit cubit,
    DirectApHandoffState state, {
    required bool failed,
    required bool sta,
    required VoidCallback onBack,
    required VoidCallback onOpenWifiSettings,
  }) {
    final items = <({String label, VoidCallback? onPressed, bool primary})>[
      if (sta || failed) (label: sta ? '打开 WLAN 设置' : '故障备用：打开 WLAN 设置', onPressed: onOpenWifiSettings, primary: false),
      if (failed && state.lastError == 'ProvisioningCredentialSaveException') (label: '重试保存并继续验证', onPressed: () => unawaited(cubit.continueVerification()), primary: true),
      if (failed && cubit.canUseManualRescue) (label: '我已手动连接，验证备用连接', onPressed: () => unawaited(cubit.continueAfterManualJoin()), primary: true),
      if (failed) (label: '返回连接方式后重试', onPressed: onBack, primary: false),
      if (!failed && (sta || state.lastError == 'ProvisioningCredentialSaveException')) (label: '继续验证', onPressed: state.canContinue ? () => unawaited(cubit.continueVerification()) : null, primary: true),
    ];
    final primaryIndex = items.indexWhere((item) => item.primary);
    return [
      for (final (index, item) in items.indexed) ...[
        if (index > 0) const SizedBox(height: 10),
        BirdButton(
          label: item.label,
          onPressed: item.onPressed,
          variant: index == primaryIndex ? BirdButtonVariant.filled : BirdButtonVariant.outlined,
        ),
      ],
    ];
  }
}
