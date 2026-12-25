package com.edgelink.app

import android.os.IBinder
import android.os.Looper
import com.edgelink.core.PhoneRelayPcm
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.InputStream
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * Framing between the Shizuku user service and [CallAudioHelperMain] over the
 * helper's stdin/stdout: `u8 type || u16be length || payload`.
 *
 * helper → service: PCM (downlink frame) or EVENT (utf-8).
 * service → helper: PCM (uplink frame), RESET (ASCII epoch) or STOP (utf-8 reason).
 */
internal object CallAudioPipeProtocol {
    const val TYPE_PCM = 1
    const val TYPE_EVENT = 2
    const val TYPE_STOP = 3
    const val TYPE_RESET = 4
    const val MAX_PAYLOAD = 8_192

    data class Frame(val type: Int, val payload: ByteArray)

    fun write(output: DataOutputStream, type: Int, payload: ByteArray) {
        require(payload.size <= MAX_PAYLOAD) { "payload too large ${payload.size}" }
        synchronized(output) {
            output.writeByte(type)
            output.writeShort(payload.size)
            output.write(payload)
            output.flush()
        }
    }

    /** Returns null at a clean end of stream; throws on a corrupt stream. */
    fun read(input: DataInputStream): Frame? {
        val type = input.read()
        if (type < 0) {
            return null
        }
        val length = input.readUnsignedShort()
        if (length > MAX_PAYLOAD) {
            throw IllegalStateException("frame too large $length")
        }
        val payload = ByteArray(length)
        input.readFully(payload)
        return Frame(type, payload)
    }
}

// 同一個有界佇列負責語音和清除指令。佇列滿時可以捨棄舊音框，不能捨棄清除指令。
internal class CallUplinkQueue(private val capacity: Int) {
    private val frames = ArrayBlockingQueue<CallAudioPipeProtocol.Frame>(capacity + 1)

    @Synchronized
    fun offer(pcm: ByteArray): Boolean {
        val frame = CallAudioPipeProtocol.Frame(CallAudioPipeProtocol.TYPE_PCM, pcm)
        if (frames.offer(frame)) return true
        val oldest = frames.firstOrNull { it.type == CallAudioPipeProtocol.TYPE_PCM }
        if (oldest != null) frames.remove(oldest)
        frames.offer(frame)
        return false
    }

    @Synchronized
    fun reset(epoch: Int) {
        require(epoch >= 0)
        frames.clear()
        frames.add(CallAudioPipeProtocol.Frame(CallAudioPipeProtocol.TYPE_RESET, epoch.toString().encodeToByteArray()))
    }

    fun poll(timeoutMs: Long): CallAudioPipeProtocol.Frame? =
        frames.poll(timeoutMs, TimeUnit.MILLISECONDS)
}

/**
 * Entry point of the root call-audio helper, started by the Shizuku user
 * service as `CLASSPATH=<EdgeLink apk> app_process /system/bin
 * com.edgelink.app.CallAudioHelperMain`. Runs [RootCallAudioEngine] and
 * exits when its stdin closes or the engine stops.
 */
class CallAudioHelperMain {
    companion object {
        private const val TAG = "EdgeLinkCallAudio"

        @JvmStatic
        fun main(args: Array<String>) {
            Looper.prepareMainLooper()
            val output = DataOutputStream(BufferedOutputStream(System.out, 4_096))
            val input = DataInputStream(BufferedInputStream(System.`in`, 4_096))
            val engine = RootCallAudioEngine()
            val sink = object : CallAudioOutput {
                override fun onDownlinkFrame(pcm: ByteArray) {
                    runCatching { CallAudioPipeProtocol.write(output, CallAudioPipeProtocol.TYPE_PCM, pcm) }
                }

                override fun onEvent(event: String) {
                    runCatching {
                        CallAudioPipeProtocol.write(output, CallAudioPipeProtocol.TYPE_EVENT, event.encodeToByteArray())
                    }
                    if (event.startsWith("stopped:")) {
                        exitSoon()
                    }
                }
            }
            val result = engine.start(sink)
            CallAudioPipeProtocol.write(output, CallAudioPipeProtocol.TYPE_EVENT, "start:$result".encodeToByteArray())
            if (result != "ok") {
                exitSoon()
                return
            }
            try {
                while (true) {
                    val frame = CallAudioPipeProtocol.read(input) ?: break
                    when (frame.type) {
                        CallAudioPipeProtocol.TYPE_PCM -> engine.writeUplink(frame.payload)
                        CallAudioPipeProtocol.TYPE_RESET -> {
                            frame.payload.decodeToString().toIntOrNull()?.takeIf { it >= 0 }?.let(engine::resetUplink)
                        }
                        CallAudioPipeProtocol.TYPE_STOP -> {
                            engine.stop(frame.payload.decodeToString().take(64).ifBlank { "stop" })
                            break
                        }
                    }
                }
                engine.stop("parent_closed")
            } catch (error: Throwable) {
                android.util.Log.w(TAG, "callaudio helper input failed: ${error.javaClass.simpleName}")
                engine.stop("parent_pipe_error")
            }
            exitSoon()
        }

        private fun exitSoon() {
            thread(isDaemon = true) {
                Thread.sleep(200)
                System.out.flush()
                System.exit(0)
            }
        }
    }
}

/**
 * Service-side handle on one helper process (inside [EdgeLinkShizukuService],
 * uid 0). Forwards helper output to the app's [ICallAudioListener], feeds
 * uplink frames to the helper, and kills it when the app's binder dies.
 */
internal class CallAudioHelperProcess {
    private companion object {
        const val TAG = "EdgeLinkShizuku"
        const val HELPER_CLASS = "com.edgelink.app.CallAudioHelperMain"
        const val START_TIMEOUT_MS = 8_000L
        const val UPLINK_QUEUE_FRAMES = 10
    }

    private val lock = Any()
    private var process: Process? = null
    private var listener: ICallAudioListener? = null
    private var deathRecipient: IBinder.DeathRecipient? = null
    private var uplinkQueue: CallUplinkQueue? = null
    private var stdin: DataOutputStream? = null

    @Volatile
    private var lastStatus = "idle"

    fun start(newListener: ICallAudioListener): String {
        stop("replaced")
        val apkPath = resolveApkPath() ?: return "error:no_apk_path"
        val helper = runCatching {
            ProcessBuilder("/system/bin/app_process", "/system/bin", HELPER_CLASS)
                .apply { environment()["CLASSPATH"] = apkPath }
                .start()
        }.getOrElse { error ->
            return "error:helper_spawn_failed ${error.javaClass.simpleName}"
        }
        val output = DataOutputStream(BufferedOutputStream(helper.outputStream, 4_096))
        val input = DataInputStream(BufferedInputStream(helper.inputStream, 8_192))
        drainStderr(helper.errorStream)

        val startResult = ArrayBlockingQueue<String>(1)
        val queue = CallUplinkQueue(UPLINK_QUEUE_FRAMES)
        val recipient = IBinder.DeathRecipient { stop("client_died") }
        synchronized(lock) {
            process = helper
            listener = newListener
            uplinkQueue = queue
            stdin = output
            deathRecipient = recipient
        }
        runCatching { newListener.asBinder().linkToDeath(recipient, 0) }.onFailure {
            stop("listener_dead")
            return "error:listener_dead"
        }
        thread(name = "edgelink-callaudio-helper-out", isDaemon = true) {
            readHelper(helper, input, newListener, startResult)
        }
        thread(name = "edgelink-callaudio-helper-in", isDaemon = true) {
            feedHelper(helper, output, queue)
        }
        val result = startResult.poll(START_TIMEOUT_MS, TimeUnit.MILLISECONDS) ?: "error:helper_start_timeout"
        if (result != "ok") {
            stop("start_failed")
            return if (result.startsWith("error:")) result else "error:$result"
        }
        lastStatus = "running pid=${processPid(helper)}"
        android.util.Log.i(TAG, "callaudio helper started $lastStatus")
        return "ok"
    }

    fun writeUplink(pcm: ByteArray) {
        if (!PhoneRelayPcm.isValidPcmLength(pcm.size)) {
            return
        }
        val queue = synchronized(lock) { uplinkQueue } ?: return
        queue.offer(pcm)
    }

    fun resetUplink(epoch: Int) {
        synchronized(lock) { uplinkQueue }?.reset(epoch)
    }

    fun stop(reason: String) {
        val helper: Process?
        val output: DataOutputStream?
        val stoppedListener: ICallAudioListener?
        val recipient: IBinder.DeathRecipient?
        synchronized(lock) {
            helper = process
            output = stdin
            stoppedListener = listener
            recipient = deathRecipient
            process = null
            stdin = null
            listener = null
            deathRecipient = null
            uplinkQueue = null
        }
        if (helper == null) {
            return
        }
        if (recipient != null) {
            runCatching { stoppedListener?.asBinder()?.unlinkToDeath(recipient, 0) }
        }
        runCatching {
            if (output != null) {
                CallAudioPipeProtocol.write(output, CallAudioPipeProtocol.TYPE_STOP, reason.take(64).encodeToByteArray())
            }
        }
        runCatching { helper.outputStream.close() }
        val exited = runCatching { helper.waitFor(1_500, TimeUnit.MILLISECONDS) }.getOrDefault(false)
        if (!exited) {
            helper.destroyForcibly()
        }
        lastStatus = "idle last_stop=$reason exited=$exited"
        android.util.Log.i(TAG, "callaudio helper stopped reason=$reason exited=$exited")
    }

    fun status(): String = lastStatus

    private fun readHelper(
        helper: Process,
        input: DataInputStream,
        target: ICallAudioListener,
        startResult: ArrayBlockingQueue<String>
    ) {
        var started = false
        try {
            while (true) {
                val frame = CallAudioPipeProtocol.read(input) ?: break
                when (frame.type) {
                    CallAudioPipeProtocol.TYPE_PCM -> if (started) {
                        runCatching { target.onDownlinkFrame(frame.payload) }
                    }
                    CallAudioPipeProtocol.TYPE_EVENT -> {
                        val event = frame.payload.decodeToString()
                        if (!started && event.startsWith("start:")) {
                            started = event == "start:ok"
                            startResult.offer(event.removePrefix("start:"))
                        } else {
                            runCatching { target.onEvent(event) }
                        }
                    }
                }
            }
        } catch (_: EOFException) {
        } catch (error: Throwable) {
            android.util.Log.w(TAG, "callaudio helper output failed: ${error.javaClass.simpleName}")
        }
        startResult.offer("error:helper_exited")
        // Helper gone while it was still ours: fail closed and tell the app.
        val stillCurrent = synchronized(lock) { process === helper }
        if (stillCurrent) {
            runCatching { target.onEvent("failed:helper_exited") }
            stop("helper_exited")
        }
    }

    private fun feedHelper(helper: Process, output: DataOutputStream, queue: CallUplinkQueue) {
        try {
            while (synchronized(lock) { process === helper }) {
                val frame = queue.poll(500) ?: continue
                CallAudioPipeProtocol.write(output, frame.type, frame.payload)
            }
        } catch (_: Throwable) {
            // stop() closes the pipe; nothing else to do.
        }
    }

    private fun drainStderr(stream: InputStream) {
        thread(name = "edgelink-callaudio-helper-err", isDaemon = true) {
            runCatching {
                stream.bufferedReader().useLines { lines ->
                    lines.forEach { line -> android.util.Log.w(TAG, "callaudio helper stderr: ${line.take(200)}") }
                }
            }
        }
    }

    private fun resolveApkPath(): String? = runCatching {
        resolveRootServiceContext()
            ?.packageManager
            ?.getApplicationInfo("com.edgelink.app", 0)
            ?.sourceDir
    }.getOrNull()

    private fun processPid(process: Process): String =
        runCatching {
            process.javaClass.getDeclaredField("pid").apply { isAccessible = true }.get(process).toString()
        }.getOrDefault("?")
}
