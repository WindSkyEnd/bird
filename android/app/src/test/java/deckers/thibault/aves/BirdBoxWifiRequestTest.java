package deckers.thibault.aves;

import static org.junit.Assert.*;
import static org.mockito.ArgumentMatchers.*;
import static org.mockito.Mockito.*;
import static org.robolectric.Shadows.shadowOf;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.pm.PackageManager;
import android.location.LocationManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.wifi.ScanResult;
import android.net.wifi.SupplicantState;
import android.net.wifi.WifiInfo;
import android.net.wifi.WifiManager;
import android.net.wifi.WifiNetworkSpecifier;
import android.os.Looper;
import androidx.annotation.NonNull;
import java.lang.reflect.Field;
import java.time.Duration;
import java.util.*;
import org.junit.*;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.annotation.Config;
import org.robolectric.annotation.LooperMode;
import io.flutter.plugin.common.*;

/** Native request/ownership tests. No RF, OEM selector or approval claims. */
@RunWith(RobolectricTestRunner.class)
@Config(sdk = 31, manifest = Config.NONE)
@LooperMode(LooperMode.Mode.PAUSED)
public final class BirdBoxWifiRequestTest {
    private final Activity activity = mock(Activity.class);
    private final Context application = mock(Context.class);
    private final ConnectivityManager connectivity = mock(ConnectivityManager.class);
    private final WifiManager wifi = mock(WifiManager.class);
    private final LocationManager location = mock(LocationManager.class);
    private final List<Map<?, ?>> events = new ArrayList<>();
    private final List<ConnectivityManager.NetworkCallback> callbacks = new ArrayList<>();
    private BirdBoxWifiChannel channel;
    private NetworkRequest lastRequest;
    private boolean fine = true;

    @Before public void setUp() throws Exception {
        when(activity.getApplicationContext()).thenReturn(application);
        when(application.getSystemService(Context.WIFI_SERVICE)).thenReturn(wifi);
        when(activity.getSystemService(Context.CONNECTIVITY_SERVICE)).thenReturn(connectivity);
        when(activity.getSystemService(Context.LOCATION_SERVICE)).thenReturn(location);
        when(location.isLocationEnabled()).thenReturn(true);
        when(activity.checkPermission(anyString(), anyInt(), anyInt())).thenAnswer(invocation ->
            !fine && Manifest.permission.ACCESS_FINE_LOCATION.equals(invocation.getArgument(0))
                ? PackageManager.PERMISSION_DENIED : PackageManager.PERMISSION_GRANTED);
        when(connectivity.getAllNetworks()).thenReturn(new Network[0]);
        when(connectivity.bindProcessToNetwork(any())).thenReturn(true);
        when(wifi.getScanResults()).thenReturn(Collections.emptyList());
        doAnswer(invocation -> {
            lastRequest = invocation.getArgument(0);
            callbacks.add(invocation.getArgument(1));
            return null;
        }).when(connectivity).requestNetwork(any(NetworkRequest.class), any(ConnectivityManager.NetworkCallback.class), eq(30000));
        channel = new BirdBoxWifiChannel(activity, mock(BinaryMessenger.class));
        Field sink = BirdBoxWifiChannel.class.getDeclaredField("networkEventsSink");
        sink.setAccessible(true);
        sink.set(channel, new EventChannel.EventSink() {
            @Override public void success(Object event) { events.add((Map<?, ?>) event); }
            @Override public void error(String code, String message, Object details) { fail(code); }
            @Override public void endOfStream() { }
        });
    }

    @After public void tearDown() { channel.dispose(); shadowOf(Looper.getMainLooper()).idle(); }

    private Result join(String attempt, String security) {
        Map<String, Object> arguments = new LinkedHashMap<>();
        arguments.put("ssid", " Exact-Box ");
        arguments.put("passphrase", "TEST_ONLY_PASSWORD");
        arguments.put("security", security);
        arguments.put("attemptId", attempt);
        Result result = new Result();
        channel.onMethodCall(new MethodCall("joinDirectAp", arguments), result);
        return result;
    }
    private Result call(String method, Map<String, Object> arguments) {
        Result result = new Result();
        channel.onMethodCall(new MethodCall(method, arguments), result);
        return result;
    }
    private Network associated(int id, String ssid) {
        Network network = mock(Network.class);
        when(network.getNetworkHandle()).thenReturn((long) id);
        NetworkCapabilities caps = mock(NetworkCapabilities.class);
        WifiInfo info = mock(WifiInfo.class);
        when(info.getSSID()).thenReturn("\"" + ssid + "\"");
        when(caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)).thenReturn(true);
        when(caps.getTransportInfo()).thenReturn(info);
        when(connectivity.getNetworkCapabilities(network)).thenReturn(caps);
        return network;
    }

    @Test public void requestPreservesExactSsidSecurityAndLocalOnlyIntent() {
        assertEquals("wifi_security_unsupported", join("attempt-a", "wpa3_personal").error);
        // The platform can explicitly lack WPA3 support.
        when(wifi.isWpa3SaeSupported()).thenReturn(true);
        join("attempt-b", "wpa3_personal");
        assertNotNull(lastRequest);
        assertFalse(lastRequest.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET));
        assertEquals(new WifiNetworkSpecifier.Builder().setSsid(" Exact-Box ").setWpa3Passphrase("TEST_ONLY_PASSWORD").build(), lastRequest.getNetworkSpecifier());
        verify(wifi, never()).startScan();
    }

    @Test public void unavailableIsNotReportedAsUserRejection() {
        Result result = join("attempt", "wpa2_personal");
        callbacks.get(0).onUnavailable();
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals("unavailable", ((Map<?, ?>) result.value).get("outcome"));
        assertEquals("wifi_request_unavailable", ((Map<?, ?>) result.value).get("errorCode"));
        callbacks.get(0).onAvailable(associated(1, " Exact-Box "));
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals(1, result.successes);
    }

    @Test public void missingSystemCallbackEndsAtOwnDeadlineAndRejectsLateSuccess() {
        Result result = join("attempt", "wpa2_personal");
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(30));
        assertEquals("wifi_request_timeout", ((Map<?, ?>) result.value).get("errorCode"));
        callbacks.get(0).onAvailable(associated(1, " Exact-Box "));
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals(1, result.successes);
        verify(connectivity).unregisterNetworkCallback(callbacks.get(0));
    }

    @Test public void oldCallbacksCannotCompleteOrReleaseNewRequest() {
        Result old = join("old", "wpa2_personal");
        call("releaseNetwork", Collections.singletonMap("reason", "user_cancelled"));
        Result next = join("next", "wpa2_personal");
        callbacks.get(0).onUnavailable();
        callbacks.get(0).onAvailable(associated(1, " Exact-Box "));
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals(0, next.successes);
        callbacks.get(1).onAvailable(associated(2, " Exact-Box "));
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals("user_cancelled", ((Map<?, ?>) old.value).get("outcome"));
        assertEquals("joined", ((Map<?, ?>) next.value).get("outcome"));
    }

    @Test public void differentVisibleSsidIsRejectedBeforeBinding() {
        Result result = join("attempt", "wpa2_personal");
        Network wrong = associated(1, "Other-Box");
        callbacks.get(0).onAvailable(wrong);
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals("wifi_target_mismatch", result.error);
        verify(connectivity, never()).bindProcessToNetwork(wrong);
    }

    @Test public void currentAssociationNeedsNoSelectorAndRemainsReleasable() {
        Network network = associated(1, " Exact-Box ");
        when(connectivity.getAllNetworks()).thenReturn(new Network[]{network});
        Result reused = call("reuseCurrentNetwork", Map.of("ssid", " Exact-Box ", "attemptId", "cold"));
        assertNotNull(reused.value);
        verify(connectivity, never()).requestNetwork(any(NetworkRequest.class), any(ConnectivityManager.NetworkCallback.class), anyInt());
        Result bound = call("bindProcessToNetwork", Collections.singletonMap("handle", Long.toUnsignedString(network.getNetworkHandle())));
        assertNull(bound.error);
        verify(connectivity).bindProcessToNetwork(network);
        call("releaseNetwork", Collections.singletonMap("reason", "verification_stopped"));
        verify(connectivity, atLeastOnce()).bindProcessToNetwork(null);
    }

    @Test public void knownDifferentNetworkCannotUseStaleWifiManagerName() {
        Network network = associated(1, "Other");
        when(connectivity.getAllNetworks()).thenReturn(new Network[]{network});
        WifiInfo stale = mock(WifiInfo.class);
        when(stale.getSSID()).thenReturn("\" Exact-Box \"");
        when(stale.getNetworkId()).thenReturn(7);
        when(stale.getSupplicantState()).thenReturn(SupplicantState.COMPLETED);
        when(wifi.getConnectionInfo()).thenReturn(stale);
        assertNull(call("reuseCurrentNetwork", Collections.singletonMap("ssid", " Exact-Box ")).value);
        verify(connectivity, never()).registerNetworkCallback(any(NetworkRequest.class), any(ConnectivityManager.NetworkCallback.class));
    }

    @Test public void diagnosticsContainOnlyHashedTargetAndScopedMetadata() {
        ScanResult scan = new ScanResult(); scan.SSID = " Exact-Box "; scan.frequency = 2412;
        when(wifi.getScanResults()).thenReturn(Collections.singletonList(scan));
        join("attempt-a", "wpa2_personal");
        shadowOf(Looper.getMainLooper()).idle();
        Map<?, ?> snapshot = events.stream().filter(e -> "wifi_candidate_snapshot".equals(e.get("event"))).findFirst()
                .orElseThrow(() -> new AssertionError("Missing candidate snapshot event"));
        assertEquals(1, snapshot.get("candidate_count"));
        assertEquals(2412, snapshot.get("candidate_frequency_mhz"));
        assertEquals("attempt-a", snapshot.get("attempt_id"));
        assertEquals(BirdBoxWifiChannel.ssidHash(" Exact-Box "), snapshot.get("target_hash"));
        assertFalse(events.toString().contains("TEST_ONLY_PASSWORD"));
        assertFalse(events.toString().contains("Exact-Box"));
    }

    @Test public void inaccessibleScanIsUnknownRatherThanZeroCandidates() {
        fine = false;
        join("attempt-a", "wpa2_personal");
        shadowOf(Looper.getMainLooper()).idle();
        Map<?, ?> snapshot = events.stream().filter(e -> "wifi_candidate_snapshot".equals(e.get("event"))).findFirst()
                .orElseThrow(() -> new AssertionError("Missing candidate snapshot event"));
        assertEquals("permission_unavailable", snapshot.get("candidate_read_status"));
        assertFalse(snapshot.containsKey("candidate_count"));
        verify(wifi, never()).getScanResults();
    }

    @Test public void availableCancelsWatchdogWhileRoutingStillWorks() {
        Result result = join("attempt", "wpa2_personal");
        Network network = associated(1, " Exact-Box ");
        callbacks.get(0).onAvailable(network);
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(31));
        assertEquals(1, result.successes);
        assertEquals("joined", ((Map<?, ?>) result.value).get("outcome"));
        assertNull(call("bindProcessToNetwork", Collections.singletonMap("handle", Long.toUnsignedString(network.getNetworkHandle()))).error);
    }

    @Test public void linkReadinessRecordsPresenceWithoutAddressContents() throws Exception {
        join("attempt", "wpa2_personal");
        Network network = associated(1, " Exact-Box ");
        callbacks.get(0).onAvailable(network);
        android.net.LinkProperties properties = mock(android.net.LinkProperties.class);
        android.net.LinkAddress address = mock(android.net.LinkAddress.class);
        when(address.getAddress()).thenReturn(java.net.InetAddress.getByAddress(new byte[]{(byte) 192, 0, 2, 7}));
        when(properties.getLinkAddresses()).thenReturn(Collections.singletonList(address));
        callbacks.get(0).onLinkPropertiesChanged(network, properties);
        shadowOf(Looper.getMainLooper()).idle();
        Map<?, ?> link = events.stream().filter(e -> "wifi_link_properties_received".equals(e.get("event"))).findFirst()
                .orElseThrow(() -> new AssertionError("Missing link properties event"));
        assertEquals(1, link.get("link_address_count"));
        assertEquals(true, link.get("has_ipv4"));
        assertFalse(link.toString().contains("192.0.2.7"));
    }

    private static final class Result implements MethodChannel.Result {
        Object value; String error; int successes;
        @Override public void success(Object value) { this.value = value; successes++; }
        @Override public void error(@NonNull String code, String message, Object details) { error = code; }
        @Override public void notImplemented() { fail("missing native method"); }
    }
}
