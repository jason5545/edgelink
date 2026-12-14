package com.edgelink.app;

// Callbacks from the root Shizuku service's call-audio engine back to the app.
// oneway: the capture thread must never block on the app process.
oneway interface ICallAudioListener {
    // One downlink frame: PCM s16le, 16 kHz, mono (40 ms nominal).
    void onDownlinkFrame(in byte[] pcm) = 1;

    // Lifecycle / fail-closed event: "<event>" or "<event>:<reason>".
    void onEvent(String event) = 2;
}
