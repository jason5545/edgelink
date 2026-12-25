package com.edgelink.app

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * [CallAudioEngine] backed by the root Shizuku user service
 * ([EdgeLinkShizukuService] → [RootCallAudioEngine]).
 */
class ShizukuCallAudioEngine(context: Context) : CallAudioEngine {
    private val appContext = context.applicationContext

    @Volatile
    private var service: IEdgeLinkShizukuService? = null

    @Volatile
    private var listener: ICallAudioListener.Stub? = null

    override suspend fun start(callbacks: CallAudioEngineCallbacks): String? = withContext(Dispatchers.IO) {
        val bound = runCatching { AndroidShizukuSupport.callAudioService(appContext) }.getOrElse { error ->
            return@withContext "shizuku_unavailable ${error.javaClass.simpleName}"
        }
        val stub = object : ICallAudioListener.Stub() {
            override fun onDownlinkFrame(pcm: ByteArray?) {
                if (pcm != null) {
                    callbacks.onDownlinkFrame(pcm)
                }
            }

            override fun onEvent(event: String?) {
                if (event != null) {
                    callbacks.onEvent(event)
                }
            }
        }
        val result = runCatching { bound.startCallAudio(stub) }.getOrElse { error ->
            return@withContext "start_call_audio_failed ${error.javaClass.simpleName}"
        }
        if (result != "ok") {
            return@withContext result.removePrefix("error:").ifBlank { "unknown" }
        }
        service = bound
        listener = stub
        null
    }

    override fun writeUplink(pcm: ByteArray) {
        val bound = service ?: return
        // oneway binder call: returns immediately, never blocks the caller.
        runCatching { bound.writeCallUplink(pcm) }
    }

    override fun resetUplink(epoch: Int) {
        runCatching { service?.resetCallUplink(epoch) }
    }

    override suspend fun stop(reason: String) = withContext(Dispatchers.IO) {
        val bound = service
        service = null
        listener = null
        if (bound != null) {
            runCatching { bound.stopCallAudio(reason) }
        }
        Unit
    }

    suspend fun status(): String? = withContext(Dispatchers.IO) {
        runCatching { service?.callAudioStatus() }.getOrNull()
    }
}
