import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';

/// A Wi-Fi target the user already confirmed.
///
/// Deliberately holds no password: after a failed join the App keeps the name,
/// security type and network identity so the user can retype only the password,
/// while the credential itself stays in the widget that owns it until submit.
final class WifiJoinTarget {
  const WifiJoinTarget({
    required this.ssid,
    required this.security,
    required this.networkKind,
    required this.selectionMethod,
    this.bssid,
  });

  final String ssid;
  final WifiSecurity security;
  final StaNetworkKind networkKind;
  final WifiSelectionMethod selectionMethod;
  final String? bssid;

  factory WifiJoinTarget.fromConfiguration(StaNetworkConfiguration configuration) => WifiJoinTarget(
    ssid: configuration.ssid,
    security: configuration.security,
    networkKind: configuration.networkKind,
    selectionMethod: configuration.selectionMethod,
    bssid: configuration.bssid,
  );

  bool get fromScanResult => selectionMethod == WifiSelectionMethod.scanResult;

  @override
  String toString() => 'WifiJoinTarget(ssid: $ssid, security: ${security.wireValue}, kind: ${networkKind.wireValue}, source: ${selectionMethod.wireValue})';
}

/// Whether this box can join its own saved Wi-Fi without the phone sending the
/// password again.
///
/// The current BLE contract only has `set_sta_config`, which requires a password
/// for a secured network; `saved` in the status payload is metadata, not a
/// reusable credential. Until a formal receipt defines the command, its response
/// and the rollback rule, the entry stays visible-but-unavailable with an
/// explicit reason instead of being simulated with an empty password.
final class StaSavedReuseOption {
  const StaSavedReuseOption._({required this.available, required this.reason, this.ssid});

  /// True only when the box declares the capability, a saved target is
  /// identifiable, and the App has the confirmed command ([implemented]).
  final bool available;

  /// Shown next to the entry. Never empty: an unavailable entry must explain why.
  final String reason;
  final String? ssid;

  static const catalog = StaSavedReuseOption._(available: true, reason: '可在盒子已保存的配置中选择 Wi-Fi，无需再次输入密码。');
  static const pending = StaSavedReuseOption._(available: true, reason: '上次免密连接的结果待确认。');

  static const noSnapshot = StaSavedReuseOption._(
    available: false,
    reason: '尚未读取盒子保存的网络配置。',
  );

  /// [implemented] becomes true only together with the B6.2 protocol receipt.
  factory StaSavedReuseOption.of({
    required DeviceCapabilities? capabilities,
    required InfrastructureStaSnapshot? saved,
    bool implemented = false,
  }) {
    if (saved == null) return noSnapshot;
    if (!saved.saved) {
      return const StaSavedReuseOption._(available: false, reason: '盒子当前没有保存的 Wi-Fi 配置，首次连接需要填写密码或扫码。');
    }
    final ssid = saved.ssid;
    if (ssid == null || ssid.isEmpty) {
      return const StaSavedReuseOption._(available: false, reason: '盒子保存的配置没有返回网络名称，无法确认复用目标。');
    }
    if (capabilities?.staSavedConfigReuse != true) {
      return StaSavedReuseOption._(
        available: false,
        reason: '盒子已保存「$ssid」，但免密复用的能力与命令尚未与板端确认；请填写密码，或直接验证盒子当前网络。',
        ssid: ssid,
      );
    }
    if (!implemented) {
      return StaSavedReuseOption._(
        available: false,
        reason: '板端已声明复用能力，App 侧的正式命令与回执仍在接入（B6.2）；当前请填写密码或直接验证盒子当前网络。',
        ssid: ssid,
      );
    }
    return StaSavedReuseOption._(available: true, reason: '复用盒子已保存的「$ssid」配置，无需再次输入密码。', ssid: ssid);
  }

  @override
  String toString() => 'StaSavedReuseOption(available: $available, ssid: $ssid)';
}
