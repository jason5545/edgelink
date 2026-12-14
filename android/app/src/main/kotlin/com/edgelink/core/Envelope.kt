package com.edgelink.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject

@Serializable
data class Envelope<T>(
    val t: String,
    val b: T
)

@Serializable
object EmptyBody

@Serializable
data class StatusPingBody(
    val t0: Long? = null
)

@Serializable
data class StatusPongBody(
    val t0: Long? = null,
    val ta: Long? = null,
    val tb: Long? = null
)

object EnvelopeTypes {
    const val STATUS_PING = "status.ping"
    const val STATUS_PONG = "status.pong"
    const val STATUS_CAPS = "status.caps"
    const val INPUT_POINTER = "input.pointer"
    const val INPUT_KEY = "input.key"
    const val INPUT_TEXT = "input.text"
    const val SCREEN_START = "screen.start"
    const val SCREEN_STOP = "screen.stop"
    const val SCREEN_META = "screen.meta"
    const val SCREEN_VIEWER_VISIBILITY = "screen.viewerVisibility"
    const val CTRL_POINTER = "ctrl.pointer"
    const val CTRL_KEY = "ctrl.key"
    const val CTRL_TEXT = "ctrl.text"
    const val CTRL_GLOBAL = "ctrl.global"
    const val RTC_OFFER = "rtc.offer"
    const val RTC_ANSWER = "rtc.answer"
    const val RTC_ICE = "rtc.ice"
    const val MILINK_MIRROR_RTC_OFFER = "milink.mirror.rtc.offer"
    const val MILINK_MIRROR_RTC_ANSWER = "milink.mirror.rtc.answer"
    const val MILINK_MIRROR_RTC_ICE = "milink.mirror.rtc.ice"
    const val CLIPBOARD_SET = "clipboard.set"
    const val CLIPBOARD_HISTORY_REQUEST = "clipboard.history.request"
    const val CLIPBOARD_HISTORY_RESPONSE = "clipboard.history.response"
    const val CLIPBOARD_BLOB_REQUEST = "clipboard.blob.request"
    const val CLIPBOARD_BLOB_CHUNK = "clipboard.blob.chunk"
    const val NOTIFICATION_POST = "notification.post"
    const val NOTIFICATION_REMOVE = "notification.remove"
    const val SMS_MESSAGE = "sms.message"
    const val SMS_SEND = "sms.send"
    const val SMS_SEND_RESULT = "sms.send.result"
    const val PHONE_ACTION = "phone.action"
    const val PHONE_ACTION_RESULT = "phone.action.result"
    const val PHONE_RELAY_START = "phone.relay.start"
    const val PHONE_RELAY_ENDPOINT = "phone.relay.endpoint"
    const val PHONE_RELAY_MEDIA = "phone.relay.media"
    const val PHONE_CALL_STATUS = "phone.call.status"
    const val PHONE_LOCK_STATE = "phone.lockState"
    const val MILINK_STATUS = "milink.status"
    const val MILINK_FRAME = "milink.frame"
    const val MILINK_MIRROR_MEDIA = "milink.mirror.media"
    const val MILINK_COMMAND = "milink.command"
    const val MILINK_COMMAND_RESULT = "milink.command.result"
    const val ANDROID_MIC_STATUS = "android.mic.status"
    const val MAC_SLEEP = "mac.sleep"
    const val MAC_AWAKE = "mac.awake"
    const val TUNNEL_OPEN = "tunnel.open"
    const val TUNNEL_OPEN_RESULT = "tunnel.open.result"
    const val TUNNEL_DATA = "tunnel.data"
    const val TUNNEL_CLOSE = "tunnel.close"
    const val TUNNEL_ERROR = "tunnel.error"
    const val TUNNEL_FLOW = "tunnel.flow"
    const val BATTERY_STATUS = "battery.status"
    const val PHOTO_MANIFEST = "photo.manifest"
    const val PHOTO_REQUEST = "photo.request"
    const val PHOTO_BEGIN = "photo.begin"
    const val PHOTO_CHUNK = "photo.chunk"
    const val PHOTO_ACK = "photo.ack"
    const val PHOTO_SYNC_REQUEST = "photo.sync.request"
    const val PHOTO_STATUS = "photo.status"
    const val XIAOMI_TRUST_STATUS = "xiaomi.trustStatus"
    const val XIAOMI_TRUST_BIND = "xiaomi.trustBind"
    const val XIAOMI_LYRA_SEED = "xiaomi.lyraSeed"
    const val XIAOMI_LYRA_SEED_RESULT = "xiaomi.lyraSeedResult"
    const val RELAY_MESH_DATAGRAM = "relay.mesh.datagram"
    const val RELAY_CHANNEL_DATAGRAM = "relay.channel.datagram"
    const val RELAY_CHANNEL_LISTEN = "relay.channel.listen"
}

object EnvelopeCodec {
    val json: Json = Json {
        encodeDefaults = true
        ignoreUnknownKeys = true
    }

    inline fun <reified T> encode(type: String, body: T): ByteArray =
        json.encodeToString(Envelope(type, body)).encodeToByteArray()

    inline fun <reified T> decode(bytes: ByteArray): Envelope<T> =
        json.decodeFromString(bytes.decodeToString())

    fun type(bytes: ByteArray): String =
        json.decodeFromString<Envelope<JsonObject>>(bytes.decodeToString()).t
}

@Serializable
data class InputPointerBody(
    val dx: Double = 0.0,
    val dy: Double = 0.0,
    val scrollX: Double? = null,
    val scrollY: Double? = null,
    val btn: String? = null
)

@Serializable
data class InputKeyBody(
    val key: String,
    val mods: List<String> = emptyList()
)

@Serializable
data class InputTextBody(
    val text: String
)

@Serializable
data class ScreenMetaBody(
    val w: Int,
    val h: Int,
    val scale: Double,
    val dpi: Int
)

@Serializable
data class ScreenViewerVisibilityBody(
    val visible: Boolean
)

@Serializable
data class CtrlPointerBody(
    val x: Int,
    val y: Int,
    val action: String,
    val wheelDy: Int? = null
)

@Serializable
data class CtrlKeyBody(
    val key: String,
    val down: Boolean,
    val mods: List<String> = emptyList()
)

@Serializable
data class CtrlTextBody(
    val text: String
)

@Serializable
data class CtrlGlobalBody(
    val action: String
)

@Serializable
data class RtcSdpBody(
    val sdp: String
)

@Serializable
data class RtcIceBody(
    val mid: String,
    val index: Int,
    val candidate: String
)

@Serializable
data class MiLinkMirrorRtcOfferBody(
    val sessionId: String,
    val sdp: String
)

@Serializable
data class MiLinkMirrorRtcAnswerBody(
    val sessionId: String,
    val sdp: String
)

@Serializable
data class MiLinkMirrorRtcIceBody(
    val sessionId: String,
    val mid: String,
    val index: Int,
    val candidate: String
)

@Serializable
data class ClipboardSetBody(
    val text: String,
    val ts: Long,
    val hash: String,
    val kind: String? = null,
    val thumbnailBase64: String? = null,
    val sourceDeviceId: String? = null
)

enum class ClipboardKind(val intValue: Int) {
    TEXT(0),
    IMAGE(1),
    HTML(2),
    FILE(3);

    val wireName: String get() = name.lowercase()

    companion object {
        fun fromInt(value: Int): ClipboardKind? =
            entries.firstOrNull { it.intValue == value }

        fun fromWire(name: String?): ClipboardKind? =
            name?.let { needle -> entries.firstOrNull { it.wireName == needle } }
    }
}

@Serializable
data class StatusCapsBody(
    val clipboardHistory: Boolean = true,
    val clipboardThumbnail: Boolean = true,
    val clipboardBlob: Boolean = false,
    val photoSync: Boolean = false,
    val mirrorTurnDataChannel: Boolean = false,
    val deviceName: String? = null,
    /** Call-audio backend this phone uses: xiaomi_milink | aosp_telephony | none. */
    val callAudioBackend: String? = null
)

@Serializable
data class ClipboardHistoryRequestBody(
    val sinceTs: Long? = null,
    val limit: Int? = null
)

@Serializable
data class ClipboardHistoryItemBody(
    val id: String,
    val kind: String,
    val ts: Long,
    val hash: String,
    val text: String? = null,
    val thumbnailBase64: String? = null,
    val sourceDeviceId: String? = null
)

@Serializable
data class ClipboardHistoryResponseBody(
    val items: List<ClipboardHistoryItemBody> = emptyList()
)

@Serializable
data class ClipboardBlobRequestBody(
    val id: String
)

@Serializable
data class ClipboardBlobChunkBody(
    val id: String,
    val seq: Int,
    val fin: Boolean,
    val hash: String? = null,
    val mime: String? = null,
    val payloadBase64: String
)

@Serializable
data class NotificationPostBody(
    val id: String,
    val sourceDeviceId: String? = null,
    val sourcePlatform: String? = null,
    val app: String,
    val bundle: String? = null,
    val iconPngBase64: String? = null,
    val title: String,
    val text: String,
    val subtitle: String? = null,
    val ts: Long
)

@Serializable
data class NotificationRemoveBody(
    val id: String,
    val sourceDeviceId: String? = null
)

@Serializable
data class SmsMessageBody(
    val id: String,
    val sourceDeviceId: String? = null,
    val sourcePlatform: String? = null,
    val address: String,
    val text: String,
    val direction: String,
    val isBackfill: Boolean = false,
    val ts: Long
)

@Serializable
data class SmsSendBody(
    val requestId: String,
    val to: String,
    val text: String
)

@Serializable
data class SmsSendResultBody(
    val requestId: String,
    val to: String,
    val success: Boolean,
    val error: String? = null,
    val ts: Long
)

@Serializable
data class PhoneActionBody(
    val requestId: String,
    val action: String,
    val number: String? = null,
    val relayHost: String? = null,
    val relayPort: Int? = null,
    val relaySessionId: String? = null,
    val relayControlPort: Int? = null,
    val lanHost: String? = null,
    val lanPort: Int? = null,
    val lanProbePort: Int? = null,
    val skipDial: Boolean? = null,
    /**
     * Mac 的 lyra device id。dial action 需要它把官方 handleRelayDialRequest
     * 的 OUTGOING_CALL_EXTRAS 寫進 placeCall bundle：沒有 relay extras 的
     * 雲橋撥號會被手機當成純本地通話——TeleService 不註冊 relay connection、
     * InCallUI 維持 EARPIECE 路由與本地麥克風，與 MirrorCall 媒體平行出聲
     * （2026-09-05 19:04 現場「兩邊都出聲」）。
     */
    val peerDeviceId: String? = null
)

@Serializable
data class PhoneActionResultBody(
    val requestId: String,
    val action: String,
    val success: Boolean,
    val error: String? = null,
    val ts: Long
)

@Serializable
data class PhoneRelayStartRequestBody(
    val requestId: String,
    val reason: String,
    val ts: Long
)

@Serializable
data class PhoneRelayEndpointBody(
    val requestId: String,
    val relayHost: String? = null,
    val relayPort: Int? = null,
    val relaySessionId: String? = null,
    val relayControlPort: Int? = null,
    val lanHost: String? = null,
    val lanPort: Int? = null,
    val lanProbePort: Int? = null,
    val success: Boolean = true,
    val error: String? = null,
    val ts: Long
)

@Serializable
data class PhoneRelayMediaBody(
    val sessionId: String,
    val direction: String,
    val kind: String,
    val dataBase64: String? = null,
    val bytes: Int? = null,
    val sequence: Int? = null,
    val event: String? = null,
    val ts: Long,
    /** kind=pcm only: "pcm_s16le" (see docs/protocol.md「通用 AOSP 通話音訊」). */
    val codec: String? = null,
    /** kind=pcm only: 16000. */
    val sampleRate: Int? = null,
    /** kind=pcm only: 1. */
    val channels: Int? = null,
    /** kind=status only: short machine-readable reason (never audio or phone numbers). */
    val detail: String? = null
)

@Serializable
data class MiLinkMirrorMediaBody(
    val sessionId: String,
    val direction: String,
    val kind: String,
    val dataBase64: String? = null,
    val bytes: Int? = null,
    val sequence: Int? = null,
    val event: String? = null,
    val ts: Long
)

@Serializable
data class PhoneCallStatusBody(
    val callId: String,
    val state: String,
    val handle: String? = null,
    val displayName: String? = null,
    val direction: String? = null,
    val canAnswer: Boolean = false,
    val canHangUp: Boolean = false,
    val isActive: Boolean = false,
    val reason: String,
    val ts: Long
)

@Serializable
data class AndroidMicStatusBody(
    val active: Boolean,
    val source: Int? = null,
    val sourceName: String? = null,
    val sessionId: Int? = null,
    val silenced: Boolean? = null,
    val activeRecordingCount: Int = 0,
    val reason: String,
    val ts: Long
)

@Serializable
data class MiLinkServiceCapabilityBody(
    val id: String,
    val packageName: String,
    val appName: String,
    val serviceName: String,
    val category: String,
    val route: String,
    val available: Boolean,
    val preferred: Boolean = false,
    val bindAction: String? = null,
    val evidence: String
)

@Serializable
data class MiLinkStatusBody(
    val sourceDeviceId: String? = null,
    val sourcePlatform: String = "android",
    val route: String = "edgelink.secure",
    val officialDiscoveryRequired: Boolean = false,
    val available: Boolean,
    val rootProbeOk: Boolean,
    val attributionProbeOk: Boolean,
    val messengerTransportOk: Boolean,
    val castServiceOk: Boolean,
    val phoneContinuityOk: Boolean = false,
    val phoneCallRelayServiceOk: Boolean = false,
    val phoneMediaRelayCallbackOk: Boolean = false,
    val phoneRemoteDeviceCount: Int = 0,
    val phoneMediaRelayCandidateCount: Int = 0,
    val services: List<MiLinkServiceCapabilityBody> = emptyList(),
    val preferredRoutes: Map<String, String> = emptyMap(),
    val mirrorScreenRemoteActive: Boolean = false,
    val lyraMeshPorts: List<Int> = emptyList(),
    val summary: String,
    val ts: Long
)

@Serializable
data class MiLinkFrameBody(
    val sourceDeviceId: String? = null,
    val sourcePlatform: String = "android",
    val route: String = "edgelink.secure",
    val clientNo: String,
    val sequence: Int,
    val dataBase64: String,
    val bytes: Int,
    val hasNext: Boolean,
    val ts: Long
)

@Serializable
data class MiLinkCommandBody(
    val requestId: String,
    val command: String,
    val args: Map<String, String> = emptyMap(),
    val ts: Long
)

@Serializable
data class MiLinkCommandResultBody(
    val requestId: String,
    val command: String,
    val success: Boolean,
    val route: String,
    val message: String,
    val data: Map<String, String> = emptyMap(),
    val ts: Long
)

@Serializable
data class BatteryStatusBody(
    val level: Int,
    val charging: Boolean,
    val plugged: String? = null,
    val temperature: Double? = null,
    val ts: Long
)

// Truthful keyguard state from this device (KeyguardManager.isDeviceLocked).
// Pushed on lock/unlock transitions and on session connect; the Mac mirror
// falls back to it because duo.screen status polls lie on om1.
@Serializable
data class PhoneLockStateBody(
    val locked: Boolean,
    val ts: Long
)

// Mac-reported TDIF (小米互聯) pairing state, pushed when the duo.screen
// trust state resolves. The phone itself cannot cheaply query the TA bind
// slot, so the Mac (which gets the truthful bindStatus) is the source.
@Serializable
data class XiaomiTrustStatusBody(
    val paired: Boolean,
    val ts: Long
)

@Serializable
data class XiaomiLyraSeedBody(
    val action: String,
    val deviceId: String,
    val cred: String? = null,
    val ticket: String? = null
)

@Serializable
data class XiaomiLyraSeedResultBody(
    val action: String,
    val deviceId: String,
    val ok: Boolean,
    val hasCred: Boolean = false,
    val hasTicket: Boolean = false,
    val credNotAfter: Long? = null,
    val output: String = ""
)

@Serializable
data class PhotoManifestItemBody(
    val id: String,
    val name: String,
    val mime: String,
    val bytes: Long,
    val dateTakenMs: Long,
    val isVideo: Boolean = false
)

@Serializable
data class PhotoManifestBody(
    val items: List<PhotoManifestItemBody> = emptyList()
)

@Serializable
data class PhotoRequestBody(
    val ids: List<String> = emptyList()
)

@Serializable
data class PhotoBeginBody(
    val id: String,
    val name: String,
    val mime: String,
    val bytes: Long,
    val dateTakenMs: Long,
    val isVideo: Boolean = false
)

@Serializable
data class PhotoChunkBody(
    val id: String,
    val seq: Int,
    val fin: Boolean,
    val hash: String? = null,
    val payloadBase64: String
)

@Serializable
data class PhotoAckBody(
    val ids: List<String> = emptyList(),
    val failedIds: List<String> = emptyList()
)

@Serializable
data class PhotoStatusBody(
    val state: String,
    val total: Int = 0,
    val done: Int = 0,
    val ts: Long
)
