package tw.avianjay.discord_social_sdk;

import androidx.annotation.Keep;
import androidx.annotation.NonNull;

import java.nio.charset.StandardCharsets;

/**
 * One Discord Social SDK client (see src/agp_discord_core.h).
 *
 * <p>Every method, including {@link #runCallbacks()}, must be called on the main thread; SDK
 * callbacks are delivered from inside runCallbacks and therefore also arrive on it.
 */
final class NativeBridge {
    static final class Outcome {
        final boolean ok;
        final int type;
        final int httpStatus;
        final int errorCode;
        final boolean retryable;
        final float retryAfter;
        /** Short SDK error description. Never contains tokens; never logged. */
        final String message;

        Outcome(boolean ok, int type, int httpStatus, int errorCode, boolean retryable,
                float retryAfter, byte[] message) {
            this.ok = ok;
            this.type = type;
            this.httpStatus = httpStatus;
            this.errorCode = errorCode;
            this.retryable = retryable;
            this.retryAfter = retryAfter;
            this.message = text(message);
        }
    }

    interface Listener {
        void onStatus(int status, int error, int detail);

        void onTokenExpiring();

        void onTokens(long request, Outcome outcome, String access, String refresh, String scope,
                      int expiresIn);

        void onUser(long request, Outcome outcome, String id, String name);

        void onDone(long request, Outcome outcome);
    }

    private static boolean loaded = false;

    private final Listener listener;
    private long handle;

    /** Loads the SDK (through its own init class) before this bridge, which links against it. */
    static synchronized void load() {
        if (loaded) return;
        System.loadLibrary("agp_discord_bridge");
        loaded = true;
    }

    NativeBridge(long applicationId, @NonNull Listener listener) {
        this.listener = listener;
        this.handle = nativeCreate(applicationId);
        if (handle == 0) throw new IllegalStateException("Discord Social SDK bridge failed to start");
    }

    boolean alive() {
        return handle != 0;
    }

    void destroy() {
        long value = handle;
        handle = 0;
        if (value != 0) nativeDestroy(value);
    }

    static void runCallbacks() {
        nativeRunCallbacks();
    }

    static String version() {
        return text(nativeVersion());
    }

    void authorize(long request) {
        nativeAuthorize(handle, request);
    }

    void abortAuthorize() {
        nativeAbortAuthorize(handle);
    }

    void refreshToken(long request, String token) {
        nativeRefreshToken(handle, request, bytes(token));
    }

    void fetchCurrentUser(long request, String token) {
        nativeFetchCurrentUser(handle, request, bytes(token));
    }

    void connect(long request, String token) {
        nativeConnect(handle, request, bytes(token));
    }

    void disconnect() {
        nativeDisconnect(handle);
    }

    void revokeToken(long request, String token) {
        nativeRevokeToken(handle, request, bytes(token));
    }

    void updatePresence(long request, int type, String name, String details, String state,
                        String largeImage, String largeText, long startMs, long endMs) {
        nativeUpdatePresence(handle, request, type, bytes(name), bytes(details), bytes(state),
                bytes(largeImage), bytes(largeText), startMs, endMs);
    }

    void clearPresence() {
        nativeClearPresence(handle);
    }

    private static byte[] bytes(String value) {
        return value == null ? new byte[0] : value.getBytes(StandardCharsets.UTF_8);
    }

    private static String text(byte[] value) {
        return value == null ? "" : new String(value, StandardCharsets.UTF_8);
    }

    // ------------------------------------------------------------ called from JNI

    @Keep
    private void onNativeStatus(int status, int error, int detail) {
        listener.onStatus(status, error, detail);
    }

    @Keep
    private void onNativeTokenExpiring() {
        listener.onTokenExpiring();
    }

    @Keep
    private void onNativeTokens(long request, boolean ok, int type, int httpStatus, int errorCode,
                                boolean retryable, float retryAfter, byte[] message,
                                byte[] access, byte[] refresh, byte[] scope, int expiresIn) {
        listener.onTokens(request,
                new Outcome(ok, type, httpStatus, errorCode, retryable, retryAfter, message),
                text(access), text(refresh), text(scope), expiresIn);
    }

    @Keep
    private void onNativeUser(long request, boolean ok, int type, int httpStatus, int errorCode,
                              boolean retryable, float retryAfter, byte[] message, byte[] id,
                              byte[] name) {
        listener.onUser(request,
                new Outcome(ok, type, httpStatus, errorCode, retryable, retryAfter, message),
                text(id), text(name));
    }

    @Keep
    private void onNativeDone(long request, boolean ok, int type, int httpStatus, int errorCode,
                              boolean retryable, float retryAfter, byte[] message) {
        listener.onDone(request,
                new Outcome(ok, type, httpStatus, errorCode, retryable, retryAfter, message));
    }

    private native long nativeCreate(long applicationId);

    private native void nativeDestroy(long handle);

    private static native void nativeRunCallbacks();

    private static native byte[] nativeVersion();

    private native void nativeAuthorize(long handle, long request);

    private native void nativeAbortAuthorize(long handle);

    private native void nativeRefreshToken(long handle, long request, byte[] token);

    private native void nativeFetchCurrentUser(long handle, long request, byte[] token);

    private native void nativeConnect(long handle, long request, byte[] token);

    private native void nativeDisconnect(long handle);

    private native void nativeRevokeToken(long handle, long request, byte[] token);

    private native void nativeUpdatePresence(long handle, long request, int type,
                                                    byte[] name, byte[] details, byte[] state,
                                                    byte[] largeImage, byte[] largeText,
                                                    long startMs, long endMs);

    private native void nativeClearPresence(long handle);
}
