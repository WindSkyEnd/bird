package deckers.thibault.aves;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.location.LocationManager;
import android.net.Uri;
import android.net.wifi.WifiInfo;
import android.net.wifi.WifiManager;
import android.provider.MediaStore;
import android.provider.Settings;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.LinkProperties;
import android.net.wifi.ScanResult;
import android.net.wifi.WifiNetworkSpecifier;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.annotation.RequiresApi;
import androidx.core.app.ActivityCompat;
import androidx.core.content.ContextCompat;
import androidx.core.location.LocationManagerCompat;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.List;
import java.util.ArrayList;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;

import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/** Android 10+ local-only Wi-Fi request and process routing bridge. */
final class BirdBoxWifiChannel implements MethodChannel.MethodCallHandler {
    private static final String METHOD_CHANNEL = "bird_companion/birdbox_wifi/methods";
    private static final String NETWORK_EVENTS_CHANNEL = "bird_companion/birdbox_wifi/network_events";
    private static final int PERMISSION_REQUEST = 0xB172;
    private static final int PICK_IMAGE_REQUEST = 0xB173;
    private static final int JOIN_TIMEOUT_MS = 30000;
    /** Local-only guard: a QR photo is a few megabytes at most and is deleted after parsing. */
    private static final long MAX_PICKED_IMAGE_BYTES = 32L * 1024L * 1024L;

    private final Activity activity;
    private final ConnectivityManager connectivityManager;
    private final MethodChannel channel;
    private final EventChannel networkEventsChannel;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Object stateLock = new Object();

    @Nullable private EventChannel.EventSink networkEventsSink;
    @Nullable private MethodChannel.Result pendingPermissionResult;
    @Nullable private MethodChannel.Result pendingPickResult;
    @Nullable private MethodChannel.Result pendingJoinResult;
    @Nullable private ConnectivityManager.NetworkCallback networkCallback;
    @Nullable private Network requestedNetwork;
    @Nullable private String requestedSsid;
    private long requestGeneration;
    private boolean disposed;
    @Nullable private RequestTrace requestTrace;
    @Nullable private Runnable joinDeadline;

    private static final class RequestTrace {
        final long generation, startedAt = SystemClock.elapsedRealtime();
        final String attemptId, ssid, security;
        RequestTrace(long generation, String attemptId, String ssid, String security) {
            this.generation = generation;
            this.attemptId = attemptId == null ? "native-" + generation : attemptId;
            this.ssid = ssid;
            this.security = security;
        }
        Map<String, Object> event(String name) {
            Map<String, Object> result = new LinkedHashMap<>();
            result.put("type", "request");
            result.put("event", name);
            result.put("attempt_id", attemptId);
            result.put("request_generation", generation);
            result.put("elapsed_ms", SystemClock.elapsedRealtime() - startedAt);
            result.put("timeout_ms", JOIN_TIMEOUT_MS);
            result.put("security", security);
            result.put("target_utf8_bytes", ssid.getBytes(StandardCharsets.UTF_8).length);
            result.put("target_hash", ssidHash(ssid));
            return result;
        }
    }

    BirdBoxWifiChannel(
            @NonNull Activity activity,
            @NonNull BinaryMessenger messenger
    ) {
        this.activity = activity;
        this.connectivityManager = (ConnectivityManager) activity.getSystemService(Context.CONNECTIVITY_SERVICE);
        this.channel = new MethodChannel(messenger, METHOD_CHANNEL);
        this.networkEventsChannel = new EventChannel(messenger, NETWORK_EVENTS_CHANNEL);
        this.channel.setMethodCallHandler(this);
        this.networkEventsChannel.setStreamHandler(new EventChannel.StreamHandler() {
            @Override
            public void onListen(Object arguments, EventChannel.EventSink events) {
                networkEventsSink = events;
            }

            @Override
            public void onCancel(Object arguments) {
                networkEventsSink = null;
            }
        });
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        if (disposed && !"dispose".equals(call.method)) {
            result.error("invalid_state", "Wi-Fi bridge is disposed.", null);
            return;
        }
        switch (call.method) {
            case "networkSnapshot":
                final Map<String, Object> snapshot = new LinkedHashMap<>();
                final Network active = connectivityManager == null ? null : connectivityManager.getActiveNetwork();
                final NetworkCapabilities caps = active == null ? null : connectivityManager.getNetworkCapabilities(active);
                snapshot.put("transport", caps == null ? "unknown" : caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ? "wifi" : caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) ? "cellular" : "other");
                boolean ssidAvailable = false;
                try {
                    final android.net.wifi.WifiManager manager = (android.net.wifi.WifiManager) activity.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
                    final String ssid = manager == null || manager.getConnectionInfo() == null ? null : manager.getConnectionInfo().getSSID();
                    ssidAvailable = ssid != null && !"<unknown ssid>".equals(ssid);
                } catch (SecurityException ignored) {
                    // Diagnostics do not request additional location permissions.
                }
                snapshot.put("ssid_available", ssidAvailable);
                result.success(snapshot);
                return;
            case "openWifiSettings":
                try {
                    Intent intent = new Intent(Settings.ACTION_WIFI_SETTINGS);
                    android.content.ComponentName component = intent.resolveActivity(activity.getPackageManager());
                    activity.startActivity(intent);
                    Map<String, Object> opened = new LinkedHashMap<>();
                    opened.put("component", component == null ? "unknown" : component.flattenToShortString());
                    result.success(opened);
                } catch (Exception error) {
                    result.error("wifi_settings_unavailable", "Open WLAN settings manually.", null);
                }
                return;
            case "ensurePermissions":
                ensurePermissions(result);
                return;
            case "joinDirectAp":
                joinDirectAp(call, result);
                return;
            case "reuseCurrentNetwork":
                reuseCurrentNetwork(call, result);
                return;
            case "bindProcessToNetwork":
                bindProcessToNetwork(call, result);
                return;
            case "releaseNetwork":
                releaseNetwork("user_cancelled".equals(call.argument("reason")));
                result.success(null);
                return;
            case "currentSsid":
                currentSsid(result);
                return;
            case "pickWifiQrImage":
                pickWifiQrImage(result);
                return;
            case "dispose":
                dispose();
                result.success(null);
                return;
            default:
                result.notImplemented();
        }
    }

    private void ensurePermissions(@NonNull MethodChannel.Result result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            result.error("wifi_unsupported", "Direct Wi-Fi requests require Android 10 or newer.", null);
            return;
        }
        final String permission = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                ? Manifest.permission.NEARBY_WIFI_DEVICES
                : Manifest.permission.ACCESS_FINE_LOCATION;
        if (ContextCompat.checkSelfPermission(activity, permission) == PackageManager.PERMISSION_GRANTED) {
            result.success(true);
            return;
        }
        if (pendingPermissionResult != null) {
            result.error("invalid_state", "A Wi-Fi permission request is already active.", null);
            return;
        }
        pendingPermissionResult = result;
        ActivityCompat.requestPermissions(activity, new String[]{permission}, PERMISSION_REQUEST);
    }

    boolean onRequestPermissionsResult(int requestCode, @NonNull int[] grantResults) {
        if (requestCode != PERMISSION_REQUEST) return false;
        final MethodChannel.Result result = pendingPermissionResult;
        pendingPermissionResult = null;
        if (result != null) {
            result.success(grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED);
        }
        return true;
    }

    /**
     * Read-only hint used to pre-fill the provisioning form. The SSID is returned to the page
     * only and is never cached, logged or forwarded to diagnostics; when it cannot be read the
     * caller gets an explicit reason instead of an empty string.
     */
    private void currentSsid(@NonNull MethodChannel.Result result) {
        final Map<String, Object> response = new LinkedHashMap<>();
        response.put("ssid", null);
        response.put("reason", null);
        // Android still gates SSID visibility on location permission; NEARBY_WIFI_DEVICES is not enough.
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
            // Android 12+ lets the user grant only an approximate location, which is not enough to read the SSID.
            final boolean approximate = ContextCompat.checkSelfPermission(activity, Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED;
            response.put("reason", approximate ? "permission_approximate" : "permission_denied");
            result.success(response);
            return;
        }
        if (isLocationDisabled()) {
            response.put("reason", "location_disabled");
            result.success(response);
            return;
        }
        try {
            final WifiManager manager = (WifiManager) activity.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
            final WifiInfo info = manager == null ? null : manager.getConnectionInfo();
            final boolean connected = info != null && info.getNetworkId() >= 0
                    && info.getSupplicantState() == android.net.wifi.SupplicantState.COMPLETED;
            final String ssid = connected ? normalizeSsid(info.getSSID()) : null;
            if (!connected) {
                // No client association says nothing about whether this phone is providing a hotspot.
                response.put("reason", "not_connected");
            } else if (ssid == null) {
                response.put("reason", "unavailable");
            } else {
                response.put("ssid", ssid);
            }
        } catch (SecurityException error) {
            response.put("reason", "permission_denied");
        } catch (RuntimeException error) {
            response.put("reason", "unavailable");
        }
        result.success(response);
    }

    @Nullable
    private static String normalizeSsid(@Nullable String raw) {
        if (raw == null) return null;
        String value = raw.trim();
        if (value.length() >= 2 && value.startsWith("\"") && value.endsWith("\"")) {
            value = value.substring(1, value.length() - 1);
        }
        if (value.isEmpty() || "0x".equalsIgnoreCase(value) || "<unknown ssid>".equalsIgnoreCase(value)) return null;
        return value;
    }

    private boolean isLocationDisabled() {
        try {
            final LocationManager manager = (LocationManager) activity.getSystemService(Context.LOCATION_SERVICE);
            if (manager == null) return false;
            return !LocationManagerCompat.isLocationEnabled(manager);
        } catch (RuntimeException error) {
            // Diagnostics must not fail when the setting is unreadable.
            return false;
        }
    }

    /** Opens the system image picker so a standard Wi-Fi QR photo can be imported (D1). */
    private void pickWifiQrImage(@NonNull MethodChannel.Result result) {
        if (pendingPickResult != null) {
            result.error("invalid_state", "An image picker is already active.", null);
            return;
        }
        final Intent selected = resolveImagePickerIntent();
        if (selected == null) {
            result.error("picker_unavailable", "No system image picker is available.", null);
            return;
        }
        pendingPickResult = result;
        try {
            activity.startActivityForResult(selected, PICK_IMAGE_REQUEST);
        } catch (RuntimeException error) {
            pendingPickResult = null;
            result.error("picker_unavailable", "The system image picker could not be opened.", null);
        }
    }

    @Nullable
    private Intent resolveImagePickerIntent() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            final Intent photoPicker = new Intent(MediaStore.ACTION_PICK_IMAGES);
            photoPicker.setType("image/*");
            photoPicker.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            if (photoPicker.resolveActivity(activity.getPackageManager()) != null) return photoPicker;
        }
        final Intent documents = new Intent(Intent.ACTION_GET_CONTENT);
        documents.addCategory(Intent.CATEGORY_OPENABLE);
        documents.setType("image/*");
        documents.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        return documents.resolveActivity(activity.getPackageManager()) == null ? null : documents;
    }

    boolean onActivityResult(int requestCode, int resultCode, @Nullable Intent data) {
        if (requestCode != PICK_IMAGE_REQUEST) return false;
        final MethodChannel.Result result = pendingPickResult;
        pendingPickResult = null;
        if (result == null) return true;
        final Uri picked = resultCode == Activity.RESULT_OK && data != null ? data.getData() : null;
        if (picked == null) {
            // Cancelling the picker is a normal outcome: the page keeps its state and can retry.
            result.success(null);
            return true;
        }
        copyPickedImage(picked, result);
        return true;
    }

    private void copyPickedImage(@NonNull Uri uri, @NonNull MethodChannel.Result result) {
        final Thread worker = new Thread(() -> {
            File target = null;
            String path = null;
            String failure = null;
            try {
                final File directory = new File(activity.getCacheDir(), "wifi_qr_import");
                if (!directory.isDirectory() && !directory.mkdirs()) throw new IOException("cache directory unavailable");
                deleteChildren(directory);
                target = new File(directory, "qr-" + System.nanoTime() + guessImageExtension(uri));
                long total = 0L;
                try (InputStream source = activity.getContentResolver().openInputStream(uri);
                     OutputStream sink = new FileOutputStream(target)) {
                    if (source == null) throw new IOException("selected image cannot be opened");
                    final byte[] buffer = new byte[16 * 1024];
                    int read;
                    while ((read = source.read(buffer)) > 0) {
                        total += read;
                        if (total > MAX_PICKED_IMAGE_BYTES) throw new IOException("selected image is too large");
                        sink.write(buffer, 0, read);
                    }
                }
                if (total == 0L) throw new IOException("selected image is empty");
                path = target.getAbsolutePath();
            } catch (IOException | SecurityException error) {
                failure = "The selected image could not be read.";
            }
            if (failure != null && target != null) {
                try {
                    deleteCachedImage(target);
                } catch (IOException | SecurityException cleanupError) {
                    failure = "The selected image could not be removed from temporary storage.";
                }
            }
            final String resolvedPath = path;
            final String failureReason = failure;
            mainHandler.post(() -> {
                if (failureReason != null) {
                    result.error("picker_read_failed", failureReason, null);
                } else {
                    result.success(resolvedPath);
                }
            });
        }, "birdbox-wifi-qr-import");
        worker.setDaemon(true);
        worker.start();
    }

    @NonNull
    private String guessImageExtension(@NonNull Uri uri) {
        final String type;
        try {
            type = activity.getContentResolver().getType(uri);
        } catch (RuntimeException error) {
            return ".img";
        }
        if (type == null) return ".img";
        return switch (type) {
            case "image/jpeg" -> ".jpg";
            case "image/png" -> ".png";
            case "image/webp" -> ".webp";
            case "image/gif" -> ".gif";
            case "image/heic", "image/heif" -> ".heic";
            default -> ".img";
        };
    }

    private static void deleteChildren(@NonNull File directory) throws IOException {
        final File[] children = directory.listFiles();
        if (children == null) return;
        for (File child : children) {
            // Only copies written by this channel live in the directory.
            if (child.isFile()) deleteCachedImage(child);
        }
    }

    private static void deleteCachedImage(@NonNull File image) throws IOException {
        if (!image.delete() && image.exists()) {
            // Do not silently accumulate QR images that may contain credentials.
            // The existing picker_read_failed path reports a generic failure.
            throw new IOException("QR cache cleanup did not complete");
        }
    }

    static String ssidHash(String ssid) {
        try {
            byte[] bytes = MessageDigest.getInstance("SHA-256").digest(ssid.getBytes(StandardCharsets.UTF_8));
            StringBuilder hex = new StringBuilder();
            for (byte value : bytes) hex.append(String.format(java.util.Locale.ROOT, "%02x", value & 0xff));
            return hex.toString();
        } catch (java.security.NoSuchAlgorithmException error) {
            throw new IllegalStateException(error);
        }
    }

    @Nullable static String associationSsid(@Nullable String raw) {
        if (raw == null || raw.isEmpty() || "<unknown ssid>".equals(raw) || "0x".equals(raw)) return null;
        // Whitespace is part of an SSID. Strip Android's quotes, never trim.
        return raw.length() >= 2 && raw.startsWith("\"") && raw.endsWith("\"") ? raw.substring(1, raw.length() - 1) : raw;
    }

    private void emitTrace(RequestTrace trace, String name, @Nullable Map<String, Object> details) {
        final EventChannel.EventSink sink = networkEventsSink;
        if (sink == null || disposed) return;
        final Map<String, Object> event = trace.event(name);
        if (details != null) event.putAll(details);
        mainHandler.post(() -> {
            if (!disposed && sink == networkEventsSink) sink.success(event);
        });
    }

    private void candidateSnapshot(RequestTrace trace) {
        Map<String, Object> fields = new LinkedHashMap<>();
        try {
            if (ContextCompat.checkSelfPermission(activity, Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                fields.put("candidate_read_status", "permission_unavailable");
            } else if (isLocationDisabled()) {
                fields.put("candidate_read_status", "location_disabled");
            } else {
                WifiManager manager = (WifiManager) activity.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
                List<ScanResult> scans = manager == null ? null : manager.getScanResults();
                if (scans == null) fields.put("candidate_read_status", "unavailable");
                else {
                    int count = 0;
                    for (ScanResult scan : scans) if (trace.ssid.equals(scan.SSID)) {
                        count++;
                        fields.put("candidate_frequency_mhz", scan.frequency);
                    }
                    fields.put("candidate_count", count);
                    if (count != 1) fields.remove("candidate_frequency_mhz");
                    fields.put("candidate_read_status", "cached_scan");
                }
            }
        } catch (SecurityException error) {
            fields.put("candidate_read_status", "permission_unavailable");
        } catch (RuntimeException error) {
            fields.put("candidate_read_status", "unavailable");
        }
        // A cached scan is evidence of visibility only, not the system selector
        // contents or approval. This code never starts a scan or requests access.
        emitTrace(trace, "wifi_candidate_snapshot", fields);
    }

    @Nullable private String networkSsid(Network network) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || connectivityManager == null) return null;
        try {
            NetworkCapabilities caps = connectivityManager.getNetworkCapabilities(network);
            if (caps == null || !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) return null;
            if (caps.getTransportInfo() instanceof WifiInfo) return associationSsid(((WifiInfo) caps.getTransportInfo()).getSSID());
        } catch (RuntimeException ignored) { }
        return null;
    }

    @Nullable private Network exactCurrentNetwork(String ssid) {
        if (connectivityManager == null) return null;
        List<Network> wifi = new ArrayList<>();
        Network[] all = connectivityManager.getAllNetworks();
        for (Network network : all) {
            NetworkCapabilities caps = connectivityManager.getNetworkCapabilities(network);
            if (caps == null || !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) continue;
            wifi.add(network);
            if (ssid.equals(networkSsid(network))) return network;
        }
        // On devices redacting transportInfo, the completed WifiManager
        // association is attributable only when there is exactly one Wi-Fi.
        if (wifi.size() == 1 && networkSsid(wifi.get(0)) == null) {
            WifiManager manager = (WifiManager) activity.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
            WifiInfo info = manager == null ? null : manager.getConnectionInfo();
            if (info != null && info.getNetworkId() >= 0 && info.getSupplicantState() == android.net.wifi.SupplicantState.COMPLETED && ssid.equals(associationSsid(info.getSSID()))) return wifi.get(0);
        }
        return null;
    }

    private void reuseCurrentNetwork(MethodCall call, MethodChannel.Result result) {
        String ssid = call.argument("ssid");
        if (ssid == null || ssid.isEmpty()) {
            result.error("invalid_request", "SSID is required.", null);
            return;
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || connectivityManager == null) { result.success(null); return; }
        final Network current;
        try { current = exactCurrentNetwork(ssid); }
        catch (RuntimeException error) { result.success(null); return; }
        if (current == null) { result.success(null); return; }
        synchronized (stateLock) {
            if (current.equals(requestedNetwork) && networkCallback != null && pendingJoinResult == null) {
                result.success(networkResult(current, ssid));
                return;
            }
        }
        releaseNetwork(false);
        final long generation;
        synchronized (stateLock) { generation = ++requestGeneration; }
        final RequestTrace trace = new RequestTrace(generation, call.argument("attemptId"), ssid, "existing_association");
        final ConnectivityManager.NetworkCallback observer = new ConnectivityManager.NetworkCallback() {
            @Override public void onLost(@NonNull Network network) {
                synchronized (stateLock) {
                    if (isStaleCallback(this, generation) || !current.equals(network)) return;
                    requestedNetwork = null;
                    unbindProcess();
                }
                emitTrace(trace, "wifi_network_lost", null);
                emitNetworkLost(Long.toUnsignedString(network.getNetworkHandle()), ssid);
                releaseCallback(this, generation);
            }
        };
        synchronized (stateLock) {
            requestedNetwork = current;
            requestedSsid = ssid;
            requestTrace = trace;
            networkCallback = observer;
        }
        try {
            connectivityManager.registerNetworkCallback(new NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), observer);
            if (connectivityManager.getNetworkCapabilities(current) == null) { releaseNetwork(false); result.success(null); return; }
            emitTrace(trace, "wifi_current_network_reused", null);
            result.success(networkResult(current, ssid));
        } catch (RuntimeException error) {
            releaseNetwork(false);
            result.success(null);
        }
    }

    private static Map<String, Object> networkResult(Network network, String ssid) {
        Map<String, Object> result = new LinkedHashMap<>();
        result.put("handle", Long.toUnsignedString(network.getNetworkHandle()));
        result.put("ssid", ssid);
        return result;
    }

    private void joinDirectAp(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            result.error("wifi_unsupported", "Direct Wi-Fi requests require Android 10 or newer.", null);
            return;
        }
        if (connectivityManager == null) {
            result.error("wifi_unsupported", "Connectivity service is unavailable.", null);
            return;
        }
        // Normal permission: only the packaged manifest can grant it.
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.CHANGE_NETWORK_STATE) != PackageManager.PERMISSION_GRANTED) {
            result.error("wifi_change_network_state_missing", "APK missing android.permission.CHANGE_NETWORK_STATE.", null);
            return;
        }
        if (pendingJoinResult != null) {
            result.error("invalid_state", "A Wi-Fi join request is already active.", null);
            return;
        }
        final String ssid = call.argument("ssid");
        final String passphrase = call.argument("passphrase");
        final String security = call.argument("security");
        if (ssid == null || ssid.isEmpty() || passphrase == null || passphrase.isEmpty()) {
            result.error("invalid_request", "SSID and passphrase are required.", null);
            return;
        }

        if (!isSupportedDirectApSecurity(security)) {
            result.error("wifi_security_unsupported", "The box Wi-Fi security type is unsupported.", null);
            return;
        }
        final WifiManager wifiManager = (WifiManager) activity.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        if ("wpa3_personal".equals(security) && (wifiManager == null || !wifiManager.isWpa3SaeSupported())) {
            result.error("wifi_security_unsupported", "WPA3 is unavailable on this phone.", null);
            return;
        }
        final WifiNetworkSpecifier specifier;
        final NetworkRequest request;
        try {
            specifier = directApSpecifier(ssid, passphrase, security);
            request = new NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .setNetworkSpecifier(specifier)
                    .build();
        } catch (IllegalArgumentException | IllegalStateException error) {
            result.error("invalid_request", "The Wi-Fi request is invalid.", null);
            return;
        }

        releaseNetwork(false);
        final long generation;
        final RequestTrace trace;
        synchronized (stateLock) {
            pendingJoinResult = result;
            requestedSsid = ssid;
            generation = ++requestGeneration;
            trace = new RequestTrace(generation, call.argument("attemptId"), ssid, security);
            requestTrace = trace;
        }
        candidateSnapshot(trace);
        emitTrace(trace, "wifi_request_started", null);
        networkCallback = new ConnectivityManager.NetworkCallback() {
            @Override
            public void onAvailable(@NonNull Network network) {
                final MethodChannel.Result pending;
                final String responseSsid;
                synchronized (stateLock) {
                    if (isStaleCallback(this, generation)) return;
                    final String actual = networkSsid(network);
                    if (actual != null && !ssid.equals(actual)) {
                        completeJoinError(generation, "wifi_target_mismatch", "System returned a different Wi-Fi network.");
                        return;
                    }
                    cancelJoinDeadline();
                    requestedNetwork = network;
                    pending = pendingJoinResult;
                    pendingJoinResult = null;
                    responseSsid = requestedSsid;
                }
                if (pending == null) return;
                final Map<String, Object> response = new LinkedHashMap<>();
                response.put("outcome", "joined");
                response.put("handle", Long.toUnsignedString(network.getNetworkHandle()));
                response.put("ssid", responseSsid == null ? "" : responseSsid);
                Map<String, Object> match = new LinkedHashMap<>();
                match.put("ssid_match", networkSsid(network) == null ? "unavailable" : "exact");
                emitTrace(trace, "wifi_network_available", match);
                mainHandler.post(() -> pending.success(response));
            }

            @Override
            public void onUnavailable() {
                // Android uses the same callback for denial and connection
                // failure. Without stronger evidence do not call it rejection.
                completeJoinUnavailable(this, generation, false);
            }

            @Override public void onLinkPropertiesChanged(@NonNull Network network, @NonNull LinkProperties properties) {
                synchronized (stateLock) {
                    if (isStaleCallback(this, generation) || !network.equals(requestedNetwork)) return;
                }
                Map<String, Object> details = new LinkedHashMap<>();
                details.put("link_address_count", properties.getLinkAddresses().size());
                boolean ipv4 = false;
                for (android.net.LinkAddress address : properties.getLinkAddresses()) if (address.getAddress() instanceof java.net.Inet4Address) ipv4 = true;
                details.put("has_ipv4", ipv4);
                emitTrace(trace, "wifi_link_properties_received", details);
            }

            @Override
            public void onLost(@NonNull Network network) {
                final String handle;
                final String ssid;
                synchronized (stateLock) {
                    if (isStaleCallback(this, generation) || !network.equals(requestedNetwork)) return;
                    handle = Long.toUnsignedString(network.getNetworkHandle());
                    ssid = requestedSsid;
                    requestedNetwork = null;
                    unbindProcess();
                }
                emitNetworkLost(handle, ssid);
                emitTrace(trace, "wifi_network_lost", null);
                releaseCallback(this, generation);
            }
        };
        final ConnectivityManager.NetworkCallback callback = networkCallback;
        joinDeadline = () -> completeJoinUnavailable(callback, generation, true);
        mainHandler.postDelayed(joinDeadline, JOIN_TIMEOUT_MS);
        try {
            connectivityManager.requestNetwork(request, networkCallback, JOIN_TIMEOUT_MS);
        } catch (SecurityException error) {
            completeJoinError(generation, "wifi_permission_denied", "Wi-Fi permission was denied.");
        } catch (RuntimeException error) {
            completeJoinError(generation, "wifi_join_failed", "Wi-Fi request failed.");
        }
    }

    static boolean isSupportedDirectApSecurity(@Nullable String security) {
        return "wpa2_personal".equals(security) || "wpa3_personal".equals(security)
                || "wpa2_wpa3_transition".equals(security);
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    static WifiNetworkSpecifier directApSpecifier(String ssid, String passphrase, String security) {
        if (!isSupportedDirectApSecurity(security)) throw new IllegalArgumentException("Unsupported AP security");
        final WifiNetworkSpecifier.Builder builder = new WifiNetworkSpecifier.Builder().setSsid(ssid);
        if ("wpa3_personal".equals(security)) builder.setWpa3Passphrase(passphrase);
        // Transition mode explicitly permits WPA2; never silently map an
        // unknown or WPA3-only AP to a WPA2 request.
        else builder.setWpa2Passphrase(passphrase);
        return builder.build();
    }

    private void bindProcessToNetwork(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        if (connectivityManager == null) {
            result.error("wifi_unsupported", "Connectivity service is unavailable.", null);
            return;
        }
        synchronized (stateLock) {
        final Network network = requestedNetwork;
        final String handle = call.argument("handle");
        if (network == null || handle == null || !handle.equals(Long.toUnsignedString(network.getNetworkHandle()))) {
            result.error("invalid_state", "The requested Wi-Fi network is no longer available.", null);
            return;
        }
        try {
            if (!connectivityManager.bindProcessToNetwork(network)) {
                result.error("wifi_bind_failed", "Process routing could not be bound.", null);
                return;
            }
        } catch (SecurityException error) {
            result.error("wifi_permission_denied", "Wi-Fi routing permission was denied.", null);
            return;
        } catch (RuntimeException error) {
            result.error("wifi_bind_failed", "Process routing could not be bound.", null);
            return;
        }
        result.success(null);
        if (requestTrace != null) emitTrace(requestTrace, "wifi_process_bound", null);
        }
    }

    private void completeJoinUnavailable(
            @NonNull ConnectivityManager.NetworkCallback callback,
            long generation,
            boolean timedOut
    ) {
        final MethodChannel.Result result;
        final RequestTrace trace;
        synchronized (stateLock) {
            if (isStaleCallback(callback, generation)) return;
            result = pendingJoinResult;
            pendingJoinResult = null;
            trace = requestTrace;
        }
        releaseCallback(callback, generation);
        if (result != null) {
            final Map<String, Object> response = new LinkedHashMap<>();
            response.put("outcome", "unavailable");
            response.put("errorCode", timedOut ? "wifi_request_timeout" : "wifi_request_unavailable");
            if (trace != null) {
                Map<String, Object> details = new LinkedHashMap<>();
                details.put("error_code", response.get("errorCode"));
                emitTrace(trace, timedOut ? "wifi_request_timeout" : "wifi_request_unavailable", details);
            }
            mainHandler.post(() -> result.success(response));
        }
    }

    private void completeJoinError(long generation, @NonNull String code, @NonNull String message) {
        final MethodChannel.Result result;
        synchronized (stateLock) {
            if (generation != requestGeneration) return;
            result = pendingJoinResult;
            pendingJoinResult = null;
        }
        if (result != null) mainHandler.post(() -> result.error(code, message, null));
        if (requestTrace != null) {
            Map<String, Object> details = new LinkedHashMap<>();
            details.put("error_code", code);
            emitTrace(requestTrace, "wifi_request_failed", details);
        }
        releaseNetwork(false);
    }

    private void cancelJoinDeadline() {
        if (joinDeadline != null) mainHandler.removeCallbacks(joinDeadline);
        joinDeadline = null;
    }

    private boolean isStaleCallback(
            @NonNull ConnectivityManager.NetworkCallback callback,
            long generation
    ) {
        return disposed || generation != requestGeneration || callback != networkCallback;
    }

    private void releaseCallback(
            @NonNull ConnectivityManager.NetworkCallback callback,
            long generation
    ) {
        synchronized (stateLock) {
            if (generation != requestGeneration || callback != networkCallback) return;
            cancelJoinDeadline();
            networkCallback = null;
            requestedSsid = null;
            requestGeneration++;
        }
        unregisterCallback(callback);
    }

    private void releaseNetwork(boolean userInitiated) {
        final ConnectivityManager.NetworkCallback callback;
        final MethodChannel.Result pending;
        final RequestTrace trace;
        synchronized (stateLock) {
            cancelJoinDeadline();
            unbindProcess();
            callback = networkCallback;
            networkCallback = null;
            requestedNetwork = null;
            requestedSsid = null;
            pending = pendingJoinResult;
            pendingJoinResult = null;
            trace = requestTrace;
            requestTrace = null;
            requestGeneration++;
        }
        unregisterCallback(callback);
        if (trace != null) {
            Map<String, Object> details = new LinkedHashMap<>();
            details.put("source", userInitiated ? "user_cancelled" : "cleanup");
            emitTrace(trace, "wifi_request_released", details);
        }
        if (pending != null) {
            final Map<String, Object> response = new LinkedHashMap<>();
            response.put("outcome", userInitiated ? "user_cancelled" : "failed");
            response.put("errorCode", userInitiated ? "wifi_join_cancelled" : "wifi_request_released");
            mainHandler.post(() -> pending.success(response));
        }
    }

    private void unbindProcess() {
        if (connectivityManager == null) return;
        try {
            connectivityManager.bindProcessToNetwork(null);
        } catch (RuntimeException ignored) {
            // Cleanup is idempotent even if connectivity service state changed.
        }
    }

    private void unregisterCallback(@Nullable ConnectivityManager.NetworkCallback callback) {
        if (callback != null && connectivityManager != null) {
            try {
                connectivityManager.unregisterNetworkCallback(callback);
            } catch (IllegalArgumentException | SecurityException ignored) {
                // The timed request may already have been automatically released.
            }
        }
    }

    private void emitNetworkLost(
            @NonNull String handle,
            @Nullable String ssid
    ) {
        final EventChannel.EventSink sink = networkEventsSink;
        if (sink == null || disposed) return;
        final Map<String, Object> event = networkLostEvent(handle, ssid);
        mainHandler.post(() -> {
            if (!disposed && sink == networkEventsSink) sink.success(event);
        });
    }

    @NonNull
    static Map<String, Object> networkLostEvent(
            @NonNull String handle,
            @Nullable String ssid
    ) {
        final Map<String, Object> event = new LinkedHashMap<>();
        event.put("type", "lost");
        event.put("handle", handle);
        event.put("ssid", ssid == null ? "" : ssid);
        event.put("reason", "network_lost");
        return event;
    }

    void dispose() {
        if (disposed) return;
        disposed = true;
        releaseNetwork(false);
        if (pendingPermissionResult != null) {
            pendingPermissionResult.error("invalid_state", "Wi-Fi bridge was disposed.", null);
            pendingPermissionResult = null;
        }
        if (pendingPickResult != null) {
            pendingPickResult.error("invalid_state", "Wi-Fi bridge was disposed.", null);
            pendingPickResult = null;
        }
        channel.setMethodCallHandler(null);
        networkEventsChannel.setStreamHandler(null);
        networkEventsSink = null;
    }
}
