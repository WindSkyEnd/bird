import 'package:aves/bird_companion/features/connection/domain/ble_scan_diagnostics.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';
import 'package:dio/dio.dart';

abstract interface class SavedStaRepository {
  String? get pendingSavedStaRequestId;
  Future<List<SavedStaProfile>> listSavedStaProfiles();
  Future<CommandAccepted> activateSavedStaProfile(SavedStaProfile profile);
  Future<SavedStaOperation> readSavedStaOperation(String activationRequestId);
  Future<void> cancelSavedStaOperation(String operationId);
  Future<void> clearSavedStaRequest(String activationRequestId);
}

abstract interface class DirectApHttpPreparation {
  Future<void> prepareDirectApHttp(ProvisioningCompletion completion, CancelToken cancelToken);
  Future<void> cancelDirectApHttp(String deviceId);
}

/// App-internal network preparation before public identity or credentials are sent.
/// The implementation is application-lived; presentation never owns a Wi-Fi handle.
abstract interface class DirectApNetworkPreparation {
  Future<bool> prepareDirectApNetwork(ProvisioningCompletion completion, {required String operationId, required String attemptId, required CancelToken cancelToken, bool manualRescue = false});
  void confirmDirectApNetwork(String attemptId);
  Future<void> releaseDirectApNetwork(String attemptId, {required String reason});
  Future<void> selectDirectApDevice(String? deviceId);
}

final class DirectApConfigurationUnavailable implements Exception {
  const DirectApConfigurationUnavailable();
}

abstract interface class SavedDirectApRecovery {
  Stream<void> get directApNetworkLosses;
  Future<bool> restoreSavedDirectApNetwork(String deviceId, String attemptId, CancelToken token, {bool userInitiated = false});
}

enum PhoneNetworkStage { checkingCurrentNetwork, waitingForSystem, obtainingNetwork, routeReady }

final class DirectApNetworkProgress {
  const DirectApNetworkProgress(this.attemptId, this.stage);
  final String attemptId;
  final PhoneNetworkStage stage;
}

abstract interface class DirectApNetworkProgressSource {
  Stream<DirectApNetworkProgress> get phoneNetworkProgress;
}

abstract interface class BleControlRecovery {
  Future<ProvisioningDeviceInfo> recoverBleControl(String deviceId, CancelToken cancelToken);
}

/// Reconciles an accepted stop after BLE reconnect cleared the request ledger.
/// Implementations must check their own identity-correlated status snapshot.
abstract interface class StoppedDirectApCleanup {
  Future<void> confirmStoppedNetwork(String deviceId, String operationId);
}

final class DirectApRestoreSuspended implements Exception {
  const DirectApRestoreSuspended({this.allowStatusRefresh = false});

  /// An unavailable native request stays blocked, but a later real network
  /// signal may still read the box's current mode without reopening a picker.
  final bool allowStatusRefresh;
}

/// Local readiness only; HTTP identity and authorization must still be verified.
/// Reading this view never consumes a pairing session or exposes its secrets.
abstract interface class ProvisioningHttpAuthorizationReadiness {
  Future<bool> hasHttpAuthorization(String deviceId);
}

/// Last identity-correlated snapshot read during Device Info verification.
/// It is only an endpoint hint; HTTP identity/auth still have to be checked.
abstract interface class ProvisioningEndpointSnapshot {
  ProvisioningNetworkStatus? get lastNetworkSnapshot;
}

/// The sole boundary used by presentation code for rc4 provisioning.
///
/// Implementations own client/request identifiers, authorization material,
/// retries and filtering stale operation events. Presentation must not call
/// Android MethodChannels or BLE data sources directly.
abstract interface class ProvisioningRepository {
  Stream<ProvisioningDevice> discoverDevices({Duration? timeout});
  Future<void> stopDiscovery();
  Future<ProvisioningDeviceInfo> connect(ProvisioningDevice device);
  Future<void> disconnect();

  Stream<ProvisioningEvent> get events;

  Future<PairingWindow> openPairing();
  Future<PairingAuthorization> authorizePairing(String pairingCode);
  Future<ProvisioningNetworkStatus> getNetworkStatus();
  Future<CommandAccepted> startDirectAp();
  Future<CommandAccepted> stopDirectAp();
  Future<CommandAccepted> scanWifi();
  Future<CommandAccepted> setStaConfig(StaNetworkConfiguration configuration);
  Future<CommandAccepted> startDppProvisioning();
  Future<CommandAccepted> cancelNetworkOperation(String operationId);

  Future<void> dispose();
}

/// Optional production capability implemented by repositories that can merge
/// the authenticated BLE/box state with the current phone's DPP support.
abstract interface class DppAvailabilityRepository {
  Future<DppAvailability> checkDppAvailability();
}

/// Optional lifecycle view exposed by long-lived provisioning repositories.
///
/// Settings pages use it to inspect the currently trusted BLE peer and to
/// react to transport loss without cancelling an operation already accepted
/// by the box.
abstract interface class ProvisioningSessionRepository {
  ProvisioningDeviceInfo? get connectedDeviceInfo;
  Stream<void> get disconnects;
  bool get networkStatusResumeRequired;
}

/// Read-only attachment for discovery pages. Observing an existing owner must
/// not cancel native preparation or acquire responsibility for its teardown.
abstract interface class ReusableBleSession {
  Object? get observableSessionOwner;
  ProvisioningDevice? get currentBleDevice;
  Stream<void> get sessionChanges;
}

/// Optional production verifier used before a status restored after BLE loss
/// is presented as a reachable terminal network.
abstract interface class ProvisioningNetworkStatusVerifier {
  Future<void> verifyNetworkStatus(ProvisioningNetworkStatus status);
}

/// Optional App-internal view of secret-safe BLE discovery evidence.
///
/// This is not part of the BirdBox RC4 or HTTP contract.
abstract interface class BleScanDiagnosticsRepository {
  Stream<BleScanDiagnosticSession> get scanDiagnostics;
}
