package tw.avianjay.discord_social_sdk;

import android.app.Activity;
import android.app.UiModeManager;
import android.content.Context;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.os.Handler;
import android.os.Looper;

import androidx.annotation.NonNull;

import com.discord.socialsdk.DiscordSocialSdkInit;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Iterator;
import java.util.Map;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.MethodChannel.Result;

/**
 * Flutter bindings for the official Discord Social SDK (account linking and Rich Presence).
 *
 * <p>All SDK work happens on the main thread, which is also where Flutter delivers method calls.
 * {@link NativeBridge#runCallbacks()} is pumped from a main-thread Handler while a client exists,
 * so SDK callbacks keep flowing whenever the process runs (foreground, picture-in-picture, or
 * background playback). No service is started to keep the process alive for Discord.
 */
public class DiscordSocialSdkPlugin implements FlutterPlugin, ActivityAware,
        MethodChannel.MethodCallHandler, EventChannel.StreamHandler, NativeBridge.Listener {
    private static final String CHANNEL = "tw.avianjay/discord_social_sdk";
    private static final long CALLBACK_INTERVAL_MS = 100;
    private static final String NOTICES = "discord_social_sdk/License-Notices.txt";
    /** discordpp::ErrorType::Aborted */
    private static final int ABORTED = 7;

    private final Handler main = new Handler(Looper.getMainLooper());
    private final Map<Long, Result> pending = new HashMap<>();
    private final Runnable pump = new Runnable() {
        @Override
        public void run() {
            if (bridge == null) return;
            try {
                NativeBridge.runCallbacks();
            } finally {
                if (bridge != null) main.postDelayed(this, CALLBACK_INTERVAL_MS);
            }
        }
    };

    private MethodChannel channel;
    private EventChannel events;
    private EventChannel.EventSink sink;
    private Context context;
    private Activity activity;
    private NativeBridge bridge;
    private long nextRequest = 1;
    private long authorizeRequest = 0;
    private String loadError = "";

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
        events = new EventChannel(binding.getBinaryMessenger(), CHANNEL + "/events");
        events.setStreamHandler(this);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        shutdown();
        channel.setMethodCallHandler(null);
        events.setStreamHandler(null);
        channel = null;
        events = null;
        sink = null;
        context = null;
    }

    @Override
    public void onAttachedToActivity(@NonNull ActivityPluginBinding binding) {
        attach(binding.getActivity());
    }

    @Override
    public void onReattachedToActivityForConfigChanges(@NonNull ActivityPluginBinding binding) {
        attach(binding.getActivity());
    }

    @Override
    public void onDetachedFromActivityForConfigChanges() {
        activity = null;
    }

    @Override
    public void onDetachedFromActivity() {
        // DiscordSocialSdkInit keeps its own static reference until the next
        // setEngineActivity(); it does not accept null, so that reference is
        // replaced (not cleared) when the next FlutterActivity attaches.
        activity = null;
    }

    private void attach(Activity value) {
        activity = value;
        try {
            // Loads libdiscord_partner_sdk.so and hands the SDK an Activity for the
            // authorization flow, as the official Android setup requires.
            DiscordSocialSdkInit.setEngineActivity(value);
            NativeBridge.load();
            loadError = "";
        } catch (Throwable error) {
            loadError = error.getClass().getSimpleName();
        }
    }

    // ------------------------------------------------------------------ events

    @Override
    public void onListen(Object arguments, EventChannel.EventSink events) {
        sink = events;
    }

    @Override
    public void onCancel(Object arguments) {
        sink = null;
    }

    private void emit(Map<String, Object> event) {
        if (sink != null) sink.success(event);
    }

    // ----------------------------------------------------------------- methods

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull Result result) {
        switch (call.method) {
            case "availability":
                result.success(availability());
                return;
            case "licenseNotices":
                result.success(notices());
                return;
            case "initialize":
                initialize(result);
                return;
            case "shutdown":
                shutdown();
                result.success(null);
                return;
            default:
                break;
        }
        if (bridge == null) {
            result.error("not_initialized", "Discord Social SDK is not initialized", null);
            return;
        }
        switch (call.method) {
            case "authorize": {
                // Android TV links through the OAuth2 device flow (the app's server
                // requests the code); the browser / Discord-app flow is phone-only.
                if (television()) {
                    result.error("unavailable", "television", null);
                    return;
                }
                if (authorizeRequest != 0) {
                    result.error("busy", "Authorization is already in progress", null);
                    return;
                }
                if (activity == null) {
                    result.error("unavailable", "No foreground activity for authorization", null);
                    return;
                }
                authorizeRequest = enqueue(result);
                bridge.authorize(authorizeRequest);
                return;
            }
            case "abortAuthorize": {
                bridge.abortAuthorize();
                // Answer the pending authorize here instead of relying on the SDK to
                // call back (e.g. the user never came back from the Discord app). A
                // late SDK callback finds no pending result and is ignored.
                Result waiting = authorizeRequest != 0 ? take(authorizeRequest) : null;
                if (waiting != null) {
                    waiting.error("discord_error", "Authorization aborted",
                            outcome(ABORTED, 0, 0, false, 0));
                }
                result.success(null);
                return;
            }
            case "refreshToken":
                bridge.refreshToken(enqueue(result), string(call, "refreshToken"));
                return;
            case "fetchCurrentUser":
                bridge.fetchCurrentUser(enqueue(result), string(call, "accessToken"));
                return;
            case "connect":
                bridge.connect(enqueue(result), string(call, "accessToken"));
                return;
            case "disconnect":
                bridge.disconnect();
                result.success(null);
                return;
            case "revokeToken":
                bridge.revokeToken(enqueue(result), string(call, "token"));
                return;
            case "updateRichPresence": {
                Number type = call.argument("type");
                Number start = call.argument("startMs");
                Number end = call.argument("endMs");
                bridge.updatePresence(enqueue(result), type == null ? 3 : type.intValue(),
                        string(call, "name"), string(call, "details"), string(call, "state"),
                        string(call, "largeImage"), string(call, "largeText"),
                        start == null ? 0 : start.longValue(), end == null ? 0 : end.longValue());
                return;
            }
            case "clearRichPresence":
                bridge.clearPresence();
                result.success(null);
                return;
            default:
                result.notImplemented();
        }
    }

    private static String string(MethodCall call, String key) {
        Object value = call.argument(key);
        return value instanceof String ? (String) value : "";
    }

    private long enqueue(Result result) {
        long request = nextRequest++;
        pending.put(request, result);
        return request;
    }

    private Map<String, Object> availability() {
        Map<String, Object> value = new HashMap<>();
        String id = applicationId();
        String reason = "";
        if (id.isEmpty()) {
            reason = "no_application_id";
        } else if (!loadError.isEmpty()) {
            reason = "load_failed";
        }
        value.put("supported", reason.isEmpty());
        value.put("reason", reason);
        value.put("applicationId", id);
        value.put("sdkVersion", reason.isEmpty() && activity != null ? safeVersion() : "");
        return value;
    }

    private String safeVersion() {
        try {
            NativeBridge.load();
            return NativeBridge.version();
        } catch (Throwable error) {
            return "";
        }
    }

    private void initialize(Result result) {
        if (bridge != null) {
            result.success(null);
            return;
        }
        Map<String, Object> state = availability();
        if (!Boolean.TRUE.equals(state.get("supported"))) {
            result.error("unavailable", String.valueOf(state.get("reason")), null);
            return;
        }
        if (activity == null) {
            result.error("unavailable", "no_activity", null);
            return;
        }
        try {
            NativeBridge.load();
            bridge = new NativeBridge(Long.parseLong(applicationId()), this);
        } catch (Throwable error) {
            bridge = null;
            result.error("unavailable", "load_failed", null);
            return;
        }
        main.removeCallbacks(pump);
        main.postDelayed(pump, CALLBACK_INTERVAL_MS);
        result.success(null);
    }

    private void shutdown() {
        main.removeCallbacks(pump);
        NativeBridge current = bridge;
        bridge = null;
        authorizeRequest = 0;
        if (current != null) current.destroy();
        Iterator<Map.Entry<Long, Result>> iterator = pending.entrySet().iterator();
        while (iterator.hasNext()) {
            Result result = iterator.next().getValue();
            iterator.remove();
            result.error("discord_error", "Discord client was shut down", outcome(5, 0, 0, false, 0));
        }
    }

    private String applicationId() {
        if (context == null) return "";
        int id = context.getResources().getIdentifier(
                "discord_application_id", "string", context.getPackageName());
        if (id == 0) return "";
        String value = context.getString(id).trim();
        return value.matches("[0-9]{15,19}") ? value : "";
    }

    private boolean television() {
        if (context == null) return false;
        UiModeManager uiMode = (UiModeManager) context.getSystemService(Context.UI_MODE_SERVICE);
        return (uiMode != null
                && uiMode.getCurrentModeType() == Configuration.UI_MODE_TYPE_TELEVISION)
                || context.getPackageManager().hasSystemFeature(PackageManager.FEATURE_LEANBACK);
    }

    private String notices() {
        if (context == null) return null;
        try (InputStream input = context.getAssets().open(NOTICES)) {
            ByteArrayOutputStream output = new ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int read;
            while ((read = input.read(buffer)) > 0) output.write(buffer, 0, read);
            return new String(output.toByteArray(), StandardCharsets.UTF_8);
        } catch (Exception error) {
            return null;
        }
    }

    // ----------------------------------------------------------- SDK callbacks

    private static Map<String, Object> outcome(int type, int httpStatus, int errorCode,
                                               boolean retryable, float retryAfter) {
        Map<String, Object> details = new HashMap<>();
        details.put("type", type);
        details.put("httpStatus", httpStatus);
        details.put("errorCode", errorCode);
        details.put("retryable", retryable);
        details.put("retryAfter", (double) retryAfter);
        return details;
    }

    private Result take(long request) {
        if (request == authorizeRequest) authorizeRequest = 0;
        return pending.remove(request);
    }

    private static void fail(Result result, NativeBridge.Outcome outcome) {
        result.error("discord_error", outcome.message, outcome(outcome.type, outcome.httpStatus,
                outcome.errorCode, outcome.retryable, outcome.retryAfter));
    }

    @Override
    public void onStatus(int status, int error, int detail) {
        Map<String, Object> event = new HashMap<>();
        event.put("event", "status");
        event.put("status", status);
        event.put("error", error);
        event.put("detail", detail);
        emit(event);
    }

    @Override
    public void onTokenExpiring() {
        Map<String, Object> event = new HashMap<>();
        event.put("event", "tokenExpiring");
        emit(event);
    }

    @Override
    public void onTokens(long request, NativeBridge.Outcome outcome, String access, String refresh,
                         String scope, int expiresIn) {
        Result result = take(request);
        if (result == null) return;
        if (!outcome.ok) {
            fail(result, outcome);
            return;
        }
        Map<String, Object> tokens = new HashMap<>();
        tokens.put("accessToken", access);
        tokens.put("refreshToken", refresh);
        tokens.put("scope", scope);
        tokens.put("expiresIn", expiresIn);
        result.success(tokens);
    }

    @Override
    public void onUser(long request, NativeBridge.Outcome outcome, String id, String name) {
        Result result = take(request);
        if (result == null) return;
        if (!outcome.ok) {
            fail(result, outcome);
            return;
        }
        Map<String, Object> user = new HashMap<>();
        user.put("id", id);
        user.put("name", name);
        result.success(user);
    }

    @Override
    public void onDone(long request, NativeBridge.Outcome outcome) {
        Result result = take(request);
        if (result == null) return;
        if (outcome.ok) {
            result.success(null);
        } else {
            fail(result, outcome);
        }
    }
}
