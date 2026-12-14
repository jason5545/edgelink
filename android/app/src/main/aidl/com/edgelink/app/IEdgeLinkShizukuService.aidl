package com.edgelink.app;

import com.edgelink.app.ICallAudioListener;

interface IEdgeLinkShizukuService {
    void destroy() = 16777114;

    String runCommand(in String[] command) = 1;

    void setMiConnectPermissionSwitch(boolean enabled) = 6;

    String lyraSeed(String requestJson, in byte[] dexBytes) = 7;

    // Generic AOSP call audio (RootCallAudioEngine). Narrow on purpose:
    // start capture of the SIM call downlink (refused unless the audio mode
    // is IN_CALL), feed one uplink frame, stop everything, read status.
    // Returns "ok" or "error:<reason>".
    String startCallAudio(ICallAudioListener listener) = 8;

    oneway void writeCallUplink(in byte[] pcm) = 9;

    void stopCallAudio(String reason) = 10;

    String callAudioStatus() = 11;
}
