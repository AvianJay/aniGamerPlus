# NativeBridge's callbacks are only invoked from JNI (agp_discord_jni.cpp).
-keep class tw.avianjay.discord_social_sdk.NativeBridge { *; }
# The SDK AAR ships its own keep rules for com.discord.** and org.webrtc.**.
