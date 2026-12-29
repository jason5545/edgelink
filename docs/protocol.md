# EdgeLink Protocol v1

這份文件是 EdgeLink 協定的唯一真相來源。Swift、Kotlin、Worker 只能依這裡實作；
`kdeconnect-kde-upstream` 只能讀概念，不能複製 GPL 程式碼或沿用它的 Git 歷史。

## 1. 安全邊界

EdgeLink 的端到端加密層放在 transport 之上。LAN socket 與 relay WebSocket 都只是
`ByteChannel`，握手與加密 frame 在兩種通道上跑完全相同的 bytes。

Cloudflare Workers / Durable Objects 可以看到：

- deviceId
- 連線狀態
- frame 大小
- frame 時間

Cloudflare 不應該能解密 payload。即使 Worker 被攻擊者控制，最多只能中斷、延遲、
丟棄、重放或嘗試 MITM；MITM 會被 SAS 數字比對或釘選公鑰驗證擋下。

## 2. Device ID

Device ID 是 9 位十進位數字字串，範圍 `100000000` 到 `999999999`。

範例：

```json
"949758990"
```

UI 顯示時每三位一組：

```text
949 758 990
```

Device ID 是路由識別碼，不是秘密，也不是憑證。知道 ID 不能配對、不能連線、不能解密：

- 配對只在 host 開啟 5 分鐘配對視窗時受理。
- 配對必須通過 SAS 人眼比對確認。
- Relay 連線必須通過該 deviceId 綁定公鑰的 Ed25519 簽章。
- E2EE 握手驗的是本地釘選公鑰，不信任 Worker 即時回報的 ID 對應。

### Register

Endpoint:

```http
POST /v1/device/register
```

Request:

```json
{
  "pubkey": "<base64 Ed25519 public key>",
  "name": "Jason's Mac",
  "platform": "macos"
}
```

Response:

```json
{
  "deviceId": "949758990"
}
```

`RegistryDO` 使用 `idFromName("global")` 做單例配發。它隨機產生 9 位數字，若 storage
已有 `device:<id>` 就重試。裝置必須把 deviceId 與身分金鑰一起持久化；重灌 app 代表
新金鑰與新 ID。

## 3. Pairing

配對不用 QR code，也不用相機。信任錨點是兩邊螢幕顯示同一組 6 位 SAS，使用者看一眼，
Android 點確認，Mac 點接受。

### Pairing Window

Mac 開始配對：

```http
POST /v1/pair/start
```

```json
{
  "hostId": "949758990",
  "hostPk": "<base64 Ed25519 public key>",
  "name": "Jason's Mac"
}
```

Worker 建立或喚醒 `PairingDO(idFromName(hostId))`，開啟 5 分鐘視窗。視窗外的 claim
一律拒絕。

Android 輸入 Mac ID 後 claim：

```http
POST /v1/pair/claim
```

```json
{
  "hostId": "949758990",
  "clientId": "137245816",
  "clientPk": "<base64 Ed25519 public key>",
  "name": "Pixel 9"
}
```

PairingDO 只盲轉 pair 訊息，不解密、不替任一端做信任判斷。

雙方掛 PairingDO WebSocket：

```http
GET /v1/pair/ws?hostId=949758990
Upgrade: websocket
```

WebSocket 只在 pairing window 尚未過期時接受。

### Confirmation

SAS 相同時，Android 與 Mac 都要各自呼叫：

```http
POST /v1/pair/confirm
```

Host confirmation:

```json
{
  "role": "host",
  "hostId": "949758990",
  "clientId": "137245816",
  "hostPk": "<base64 Ed25519 public key>",
  "clientPk": "<base64 Ed25519 public key>",
  "hostName": "Jason's Mac",
  "clientName": "Pixel 9"
}
```

Client confirmation has the same fields with `"role": "client"`。

PairingDO stores each side's confirmation. Pairing is complete only when both confirmations refer to
the same `hostId/clientId/hostPk/clientPk`. On completion, PairingDO stores the pair in RelayDO and
broadcasts:

```json
{"t":"pair.complete","b":{"hostId":"949758990","clientId":"137245816"}}
```

### Commitment

所有公鑰與 nonce 都是 raw bytes；JSON 中使用標準 base64。

Android 的 PairingDO WebSocket 連上後先送一個 readiness 訊息，通知 Mac 可以送 commitment。
這個訊息不是信任資料，只是避免 Mac 在 Android WebSocket 尚未接上時送出的 commitment 被盲轉掉包：

```json
{
  "t": "pair.ready",
  "b": {
    "deviceId": "137245816"
  }
}
```

Mac 先送 commitment：

```json
{
  "t": "pair.commit",
  "b": {
    "commit": "<base64 SHA256(hostPk || nonceH)>"
  }
}
```

Android reveal：

```json
{
  "t": "pair.reveal_client",
  "b": {
    "clientId": "137245816",
    "clientPk": "<base64 Ed25519 public key>",
    "nonceC": "<base64 32 random bytes>",
    "name": "Pixel 9"
  }
}
```

Mac reveal：

```json
{
  "t": "pair.reveal_host",
  "b": {
    "hostId": "949758990",
    "hostPk": "<base64 Ed25519 public key>",
    "nonceH": "<base64 32 random bytes>",
    "name": "Jason's Mac"
  }
}
```

Android 必須驗證：

```text
SHA256(hostPk || nonceH) == commit
```

### SAS

雙方計算：

```text
digest = SHA256(hostPk || clientPk || nonceH || nonceC)
SAS = digest mod 1000000
```

`digest mod 1000000` 不要求 BigInt。平台實作應使用 byte 迭代：

```text
remainder = 0
for byte in digest:
  remainder = (remainder * 256 + byte) % 1000000
```

結果補滿 6 位並顯示成 `000 000` 格式。單次 MITM 猜中機率是 `10^-6`。

使用者在兩邊確認後，雙方釘選對方 Ed25519 public key 到本地 storage。SAS 不符、逾時、
任一端取消，都整段重來，不做部分重試。

測試向量：`docs/test-vectors/pairing-sas-v1.json`

### Dev Pair（測試用後門）

給 fake phone / 測試 harness 用的 pairing 注入端點，繞過 SAS ceremony，
直接把 pair record 寫進 RelayDO。只有在 worker 設了 `DEV_PAIR_SECRET`
secret 時才存在；未設定時回 404。

```text
POST /v1/dev/pair
{ "secret": "<DEV_PAIR_SECRET>",
  "hostId": "949758990", "clientId": "123456789",
  "hostPk": "base64-32B", "clientPk": "base64-32B",
  "hostName": "Mac (dev)", "clientName": "FakePhone" }
```

`hostName` / `clientName` 可省略（預設 `dev-host` / `fake-phone`）。
secret 比較是 SHA-256 digest 對 digest。成功後 client 可用正常的
`relay.auth` 以 client 角色連上該 host 的 relay。client 仍需先走
`/v1/device/register` 註冊（relay auth 驗簽會查 RegistryDO）。

設定：`cd worker && npx wrangler secret put DEV_PAIR_SECRET`，重新 deploy。

## 4. Handshake

每台裝置有一把長期 Ed25519 身分金鑰。每次連線使用新的 X25519 ephemeral key，
完成 3-message signed ECDH：

1. Initiator -> Responder: `hs.hello`
2. Responder -> Initiator: `hs.ack`
3. Initiator -> Responder: `hs.confirm`

Android 連 Mac 的常見情境中，Android 是 initiator，Mac 是 responder。

### Message Shape

```json
{
  "t": "hs.hello",
  "b": {
    "deviceId": "137245816",
    "ephPk": "<base64 X25519 public key>",
    "nonce": "<base64 32 random bytes>",
    "sig": "<base64 Ed25519 signature>"
  }
}
```

`hs.ack` 欄位相同，但由 responder 簽；`hs.confirm` 只需要 `sig`。

驗簽必須使用配對時釘選的 Ed25519 public key，不能只相信 Worker 或 peer 宣稱的 deviceId。

### Canonical Signature Bytes

簽章不直接簽 JSON，避免欄位排序與序列化差異。

`peerRecord`：

```text
u16be(len(deviceIdUtf8)) || deviceIdUtf8 ||
u16be(32) || ephPkRaw ||
u16be(32) || nonceRaw
```

Signature inputs：

```text
helloSigInput   = utf8("EdgeLink hs.v1 hello\n")   || clientPeerRecord
ackSigInput     = utf8("EdgeLink hs.v1 ack\n")     || clientPeerRecord || hostPeerRecord
confirmSigInput = utf8("EdgeLink hs.v1 confirm\n") || clientPeerRecord || hostPeerRecord || helloSig || ackSig
```

`clientPeerRecord` 是 initiator；`hostPeerRecord` 是 responder。

測試向量中的 signature bytes 是一組固定 transcript 範例。平台測試必須驗證這些 signature
能由對應 public key 驗過，並用這些 bytes 計算 transcript hash；但不要求每個 Ed25519
implementation 對同一訊息產生逐 byte 相同的 signature。

### Key Schedule

```text
sharedSecret = X25519(initiatorEphSk, responderEphPk)
transcriptHash = SHA256(
  utf8("EdgeLink hs.v1 transcript\n") ||
  clientPeerRecord || helloSig ||
  hostPeerRecord || ackSig ||
  confirmSig
)
okm = HKDF-SHA256(
  ikm = sharedSecret,
  salt = transcriptHash,
  info = utf8("EdgeLink secure channel v1"),
  length = 64
)
initiatorToResponderKey = okm[0..32)
responderToInitiatorKey = okm[32..64)
```

每次重連都重新握手並換新 ephemeral key。不要持久化 session key。

測試向量：`docs/test-vectors/handshake-channel-v1.json`

## 5. Secure Frame

握手後所有 frame：

```text
u32be(ciphertextAndTagLength) || ciphertextAndTag
```

AEAD：

- Algorithm: ChaCha20-Poly1305
- Key: direction-specific 32-byte key
- Nonce: `u32be(0) || u64be(counter)`
- Counter: 每個方向各自從 0 開始遞增，不可重用
- AAD:
  - initiator -> responder: `utf8("EdgeLink frame v1 i2r")`
  - responder -> initiator: `utf8("EdgeLink frame v1 r2i")`

單一 frame 上限：64 KB，此上限不改動。超過上限的資料有兩條路：

- 即時媒體（螢幕、音訊）：走 WebRTC side channel，不進控制通道。
- 偶發大 payload（剪貼簿原圖等）：**application layer chunked envelope**。
  見 §6「Clipboard Blob Transfer」。secure frame 層永遠不做分片——nonce 由
  counter 單向導出、接收 counter 隱含遞增，frame 層分片會與 replay/計數器
  糾纏，且每個 chunk 本來就要各吃一個 counter，frame 層分片省不到任何東西。

## 6. Envelope

解密後 payload 是 UTF-8 JSON：

```json
{"t":"input.pointer","b":{"dx":5,"dy":-2,"scrollX":null,"scrollY":null,"btn":null}}
{"t":"input.key","b":{"key":"a","mods":["cmd"]}}
{"t":"input.text","b":{"text":"你好"}}
{"t":"screen.start","b":{}}
{"t":"screen.meta","b":{"w":1080,"h":2400,"scale":1.0,"dpi":420}}
{"t":"ctrl.pointer","b":{"x":540,"y":1200,"action":"down","wheelDy":null}}
{"t":"ctrl.key","b":{"key":"Escape","down":true,"mods":[]}}
{"t":"ctrl.text","b":{"text":"你好"}}
{"t":"ctrl.global","b":{"action":"back"}}
{"t":"rtc.offer","b":{"sdp":"v=0\r\n..."}}
{"t":"rtc.answer","b":{"sdp":"v=0\r\n..."}}
{"t":"rtc.ice","b":{"mid":"0","index":0,"candidate":"candidate:..."}}
{"t":"clipboard.set","b":{"text":"...","ts":1751941000,"hash":"...","kind":"text"}}
{"t":"clipboard.set","b":{"text":"","ts":1751941001,"hash":"...","kind":"image","thumbnailBase64":"iVBORw0KGgo...","sourceDeviceId":"137245816"}}
{"t":"status.caps","b":{"clipboardHistory":true,"clipboardThumbnail":true}}
{"t":"clipboard.history.request","b":{"sinceTs":1751940600,"limit":20}}
{"t":"clipboard.history.response","b":{"items":[{"id":"137245816#1751941001","kind":"image","ts":1751941001,"hash":"...","thumbnailBase64":"iVBORw0KGgo...","sourceDeviceId":"137245816"}]}}
{"t":"clipboard.blob.request","b":{"id":"137245816#1751941001-0"}}
{"t":"clipboard.blob.chunk","b":{"id":"137245816#1751941001-0","seq":0,"fin":false,"hash":"...","mime":"image/png","payloadBase64":"..."}}
{"t":"notification.post","b":{"id":"android:0|com.chat|42","sourceDeviceId":"137245816","sourcePlatform":"android","app":"Chat","bundle":"com.chat","iconPngBase64":"iVBORw0KGgo...","title":"Alice","text":"晚上吃什麼","subtitle":null,"ts":1751941000}}
{"t":"notification.remove","b":{"id":"android:0|com.chat|42","sourceDeviceId":"137245816"}}
{"t":"status.ping","b":{}}
{"t":"mac.sleep","b":{}}
{"t":"mac.awake","b":{}}
{"t":"battery.status","b":{"level":85,"charging":true,"plugged":"usb","temperature":27.5,"ts":1751941000}}
```

規則：

- `t` 是短字串 type。
- `b` 一律存在；沒有內容時是 `{}`。
- MVP 使用 JSON；若之後滑鼠或檔案傳輸量太大，再新增 CBOR 或 side channel。
- 滑鼠移動以 16ms 合併 delta，一則 envelope 是一個 batch。
- 大檔案不要進控制通道。

### Screen Session

螢幕會話與既有遠端輸入是角色反轉的另一條路：

- 既有 `input.*` 是 Android -> Mac，語意是 trackpad / keyboard，指標使用 delta。
- 新增 `screen.*`、`ctrl.*` 是 Mac -> Android 螢幕控制，指標使用 Android 裝置像素空間的絕對座標。
- 兩組 envelope 並存，不互相取代，也不要重用 `input.pointer` 來表示螢幕點擊。

螢幕會話啟停與 WebRTC signaling 仍走現有 secure frame，也就是 E2EE envelope、
64 KB frame 上限、relay/LAN 兩種 transport 共用。Mac 送 `screen.start` 要求 Android
開始或重接螢幕串流；Mac 送 `screen.stop` 結束 WebRTC 串流。Android 可保留 foreground
MediaProjection service 與既有 virtual display，讓下一次 `screen.start` 不必重新消耗一次性
permission token。Android 開始投影後回：

Android 端在活躍螢幕串流開始後可持有 wake lock 防止螢幕鎖定、暫時停用 screensaver/daydream
避免進入 wall clock，並在約 5 秒後暫時把系統亮度降到最低；收到 `screen.stop`、relay 斷線、或
projection 結束時必須恢復原本亮度與 screensaver 設定。亮度寫入需要 Android `WRITE_SETTINGS`
special app access；screensaver 寫入需要 `WRITE_SECURE_SETTINGS`。未授權時不應阻擋螢幕串流。

部分 Android / OEM build 會在整螢幕 MediaProjection 期間隱藏通知或受保護內容。Android app 的
「投放隱私保護」是本機 opt-in policy：建立 MediaProjection 前，EdgeLink 會 snapshot 並覆寫 Android
`disable_screen_share_protections_for_apps_and_notifications` 與 Xiaomi
`screen_project_private_on`；真正結束 MediaProjection 後才還原。`screen.stop` 只結束 WebRTC 串流並
保留 warm projection，因此不能在這個時間點還原。投放進行中切換 policy 會釋放現有 projection，
下一次 `screen.start` 才能保證 Android 與 OEM policy 都使用新值。

這些系統 key 只控制投放畫面的隱私行為，不取代 notification sync。不同 Android / OEM build 仍可能
不支援其中一顆 key，寫入後也必須 read-back 驗證；無法完整套用時不應阻擋螢幕串流。

通知轉發必須走 `NotificationListenerService` 本身：螢幕分享開始後 Android 端會主動 resync active
notifications，分享期間短週期 polling active notifications，並在 secure session 建立後再補抓一次。
這讓 notification sync 不依賴系統是否把通知 banner 顯示在被 capture 的畫面上。

```json
{"t":"screen.meta","b":{"w":1080,"h":2400,"scale":1.0,"dpi":420}}
```

`screen.meta.b.w` / `h` 是 Android 回報的裝置像素尺寸；`ctrl.pointer.b.x` / `y`
必須使用同一個座標空間。`scale` 保留給視窗顯示比例與未來密度換算，`dpi` 是 Android
display density DPI。

Mac -> Android 控制 envelope：

- `screen.start` b:`{}`
- `screen.stop` b:`{}`
- `screen.viewerVisibility` b:`{"visible":bool}`
- `ctrl.pointer` b:`{"x":int,"y":int,"action":"down|move|up|rightUp|wheel","wheelDy":int?}`
- `ctrl.key` b:`{"key":string,"down":bool,"mods":[string]}`
- `ctrl.text` b:`{"text":string}`
- `ctrl.global` b:`{"action":"back|home|recents|power"}`

`ctrl.*` 與 `screen.viewerVisibility` envelope 的 JSON 格式不因傳輸路徑而改變。WebRTC
session 建立後，Android 會開 `edgelink-control` data channel；Mac 若看到該 channel
open，優先把 `ctrl.pointer`、`ctrl.key`、`ctrl.text`、`ctrl.global`、
`screen.viewerVisibility` 以 binary `RTCDataBuffer` 送入 channel。channel 尚未 open 或送出
失敗時，Mac 必須 fallback 到既有 secure frame。

`screen.viewerVisibility.b.visible` 表示 Mac 端 phone viewer 視窗是否至少部分可見；視窗被
order out、關閉、或 AppKit occlusion state 顯示完全遮住時送 `false`。Android 收到 `true`
時可使用較高螢幕串流 bitrate，收到 `false` 時應降到背景 profile。重新建立 Android screen
session 時預設 `visible=true`。

Android -> Mac metadata envelope：

- `screen.meta` b:`{"w":int,"h":int,"scale":double,"dpi":int}`

`ctrl.pointer.action == "wheel"` 時 `wheelDy` 表示垂直滾輪量；其他 action 可省略或設為
`null`。`rightUp` 表示右鍵釋放語意，Android 端以長按 gesture 對應。

### WebRTC Media Plane

螢幕畫面與音訊不進 secure frame 的 64 KB 控制通道。媒體使用 WebRTC：

- Android 螢幕是 video track。
- Android app 播放音訊 -> Mac 是 audio track。
- Mac 麥克風 -> Android 喇叭是另一條 audio track。
- 媒體封包走 P2P DTLS-SRTP；NAT 穿不過時走 TURN。

Mac 麥克風 audio track 必須由使用者明確啟用；EdgeLinkMac 目前用「通話麥克風」開關啟用
`edgelink-mac-microphone` track，並沿用 `edgelink-screen` WebRTC session 送到 Android。

#### PHONERELAY 通話音訊（正式路徑）

PHONERELAY 通話音訊已於真實通話（IVR）驗證，現由正式通話流程持有，不再是 probe。
通話控制（dial/answer/hangup/DTMF）走 `phone.action`；音訊有兩條互斥傳輸路，
由 Android 端依 `lanHost`/`lanProbePort` reachability 選路，Mac 兩者同時準備：

1. Secure channel relay（預設）：Android 端 `AndroidCallRelayBridge` 在手機本機與
   通話音訊 endpoint 做 RTSP/RTP 橋接，RTP 封包以 base64 裝入 `phone.relay.media`
   envelope（`kind=rtp`，`direction=android_to_mac` / `mac_to_android`）。
2. LAN direct（同網段且 reachability probe 通過）：手機直接連 Mac 正式
   `MacPhoneRelaySession` 的 RTSP listener（TCP/UDP 7102），RTP 不走 secure channel。

DTMF 即時模式：Mac 通話中面板採即時送鍵，每個按鍵各自送一個 `phone.action`
（`action="dtmf"`，`number` 可為單一 tone；一次貼上的多字元仍送單一 sequence）。
Android 端把連續 dtmf action 依到達順序序列化執行，不會同時播放多個 tone。

埠號：

- RTSP：TCP 7102（雙向控制；兩端都同時實作 server 與 client 角色）。
- 下行 RTP/RTCP（手機 -> Mac）：UDP 19000/19001。
- 上行 RTP（Mac -> 手機）：Mac 從 UDP 19002 送出；目的埠為對端回報的
  `wfd_client_rtp_ports` 或 SETUP `Transport: client_port`。UDP 19003 保留給上行 RTCP。

RTSP 方法序：

- 下行：手機送 OPTIONS/GET_PARAMETER/SET_PARAMETER；Mac 回 audio-only WFD 參數
  （`wfd_audio_codecs: AAC 00000001 00`、`wfd_client_rtp_ports: RTP/AVP/UDP;unicast 19000 0 mode=play`），
  收到 `wfd_trigger_method: SETUP` 後 Mac 送 sink 側 SETUP/PLAY。
- 上行：Mac 送 GET_PARAMETER（取 `wfd_client_rtp_ports`）-> SET_PARAMETER
  （`wfd_presentation_URL` + trigger SETUP）-> SETUP/PLAY。目前對端對 source 側
  SETUP/PLAY 回 405，但仍建立 RTP sink 並解碼上行流；405 視為非致命。

封包格式：

- RTP payload type 33（marker bit 設置），90 kHz clock，timestamp 每封包 +1800；
  Mac 上行 SSRC 固定為 `0xed9e1101`。
- RTP payload = MPEG-TS，每包至多 5 個 188-byte TS packet，不完整的尾段由 40 ms
  flush timer 補齊送出。
- 上行 TS：PAT（PMT PID 0x1000）/PMT 每 5 個 PES 重複；音訊 PID 0x1100，
  stream_type 0x0F（AAC ADTS），PES stream_id 0xC0；每個 PES 第一個 TS packet 的
  adaptation field 帶 PCR；每個 AAC access unit 加 7-byte ADTS header、一個 access
  unit 一個 PES。音訊為 AAC-LC 48 kHz mono 64 kbps，由 AVFoundation 編碼、
  EdgeLinkKit 自幹 TS muxer 封裝，不依賴外部 ffmpeg。
- 下行 TS：音訊 PID 0x1100 的 PES payload 為 8 kHz mono s16 PCM，Mac 端以
  AVAudioPlayerNode 內建播放，不依賴外部 ffplay。

狀態機與降級：

- dial/answer 或 `phone.relay.start` -> Mac 準備 endpoint（下行播放器 + RTSP
  listener + secure session）。
- Android bridge 回 `source_start`，或 LAN 模式學到上行 destination -> 啟動上行
  管線（mic -> AAC -> TS -> RTP）。
- `source_stop` / PAUSE / TEARDOWN / hangup / 通話狀態全滅 / 傳輸中斷 -> 停上行；
  通話結束 -> 停下行與 RTSP listener。手機拿起來講（路由切換）由 Android 端
  關閉 source/sink 並回 `source_stop` 處理。
- 上行管線建立失敗（mic 權限、編碼器、音訊引擎）-> 降級為純 call control，
  不影響 `phone.action`；`bridge_failed` -> 停上行、保留下行至通話結束。

回音消除（AEC）：

- 「通話回音消除」開關（`phoneRelayEchoCancellationEnabled`，預設 ON，持久化，
  狀態寫入 diagnostics 的 `phonerelay.mac.*` 事件）。
- ON：mic 擷取走 Apple voice processing（`setVoiceProcessingEnabled(true)`），並設定
  `voiceProcessingOtherAudioDuckingConfiguration`（advanced ducking on、level min）；
  下行播放 attach 到同一個 voice processing engine，避免下行自己也被系統 duck。
  副作用與 FaceTime 相同：通話中系統會 duck 其他 app 音訊。
- OFF：上行與下行各自使用獨立 AVAudioEngine，無系統副作用，但也無 AEC 與
  Voice Isolation。

`MiLinkPhoneRelayProbe` 保留為 diagnostics 工具（hidden defaults 啟用，含外部
ffplay/ffmpeg 實驗路徑），正式路徑不依賴它。協商觀察細節見
`docs/milink-apk-notes.md`。

SDP / ICE signaling 仍是 secure frame envelope，雙向傳送：

- `rtc.offer` b:`{"sdp":string}`
- `rtc.answer` b:`{"sdp":string}`
- `rtc.ice` b:`{"mid":string,"index":int,"candidate":string}`

這裡只定義 signaling envelope；WebRTC library、MediaProjection、AudioPlaybackCapture、
AccessibilityService 的平台實作不屬於本章協定格式。

#### 通用 AOSP 通話音訊（非小米手機）

手機上沒有小米 Mirror（`com.xiaomi.mirror`，MirrorCallService 所在）時，PHONERELAY
改走通用 AOSP 路徑；有 Mirror 的手機行為完全不變。後端由 Android 端在 Mac 發起
relay session（`phone.action` dial/answer，帶 `relaySessionId`）時判定：

| 條件 | 後端 |
| --- | --- |
| 有 `com.xiaomi.mirror` | `xiaomi_milink`（上一節的 RTSP/RTP 路徑） |
| 沒有，Shizuku 以 root（uid 0）執行 | `aosp_telephony` |
| 都不是 | `none`：只有通話控制（dial/answer/hangup/DTMF） |

Android 在 `status.caps` 帶 `callAudioBackend`（`xiaomi_milink` / `aosp_telephony` /
`none`，舊版 peer 省略）。Mac 看到 `aosp_telephony` 時不做原生小米 relay dial、
不準備小米音訊管線，直接送一般 `phone.action` dial。`aosp_telephony` 撥號時
Android 不在 placeCall 帶小米的 relay extras。

手機端實作：

- 音訊在 root 的 `app_process` 子程序（`CallAudioHelperMain`）裡做，由 Shizuku user
  service 啟動、用 stdin/stdout 的 `u8 type || u16be length || payload` frame 溝通。
  Shizuku user service 程序本身建立 `VOICE_DOWNLINK` AudioRecord 會被拒
  （"Cannot create AudioRecord"），單純的 root app_process 可以（OnePlus 13 /
  OOS 16，2026-12-14 實測）。
- 下行：`AudioRecord`，`AudioSource.VOICE_DOWNLINK`，16 kHz mono PCM16。
- 上行：`AudioTrack`（`USAGE_MEDIA` / `CONTENT_TYPE_SPEECH`，16 kHz mono），
  `setPreferredDevice(TYPE_TELEPHONY)`，audio policy 送到 `in_call_music` mix port。
  先累積 200 ms 才開始播（jitter buffer），track buffer 600 ms。
- 啟動閘門：(1) 已配對 Mac 發起的 relay session；(2) `PhoneCallReportPolicy` 判定的
  SIM 通話處於 STATE_ACTIVE；(3) 子程序自己再確認 `AudioManager.mode == MODE_IN_CALL`。
- Fail-closed：下行 routedDevice 不是 TYPE_TELEPHONY(18)、或 audio mode 離開
  IN_CALL → 整個停掉並回 `pcm_audio_failed`；上行 `setPreferredDevice` 失敗、
  routedDevice 不是 TYPE_TELEPHONY、或持續寫入但 playbackHead 不動 → 只停上行並回
  `pcm_uplink_failed`，下行照常。
- 本人通話上行 600 ms 未收到音框就釋放音軌。代理模式的手機端暖機規則見下文。
  安全連線中斷時 Android 停止音訊接力，通話留給使用者，EdgeLink 不會因此掛斷。
- 不寫任何錄音檔；log 只記計數與事件，不記音訊內容與完整電話號碼。

Envelope（雙向同格式，`direction` 區分）：

```json
{"t":"phone.relay.media","b":{"sessionId":"…","direction":"android_to_mac","kind":"pcm","codec":"pcm_s16le","sampleRate":16000,"channels":1,"dataBase64":"…","bytes":1280,"sequence":12,"ts":1765700000000}}
{"t":"phone.relay.media","b":{"sessionId":"…","direction":"android_to_mac","kind":"status","event":"pcm_uplink_failed","detail":"uplink_head_stalled","ts":1765700000000}}
```

- PCM s16le、16 kHz、mono，每則 40 ms（640 samples / 1280 bytes）。接收端拒收
  `codec`/`sampleRate`/`channels` 不符、長度為奇數、超過 150 ms（4800 bytes）或
  `bytes` 與實際長度不一致的 frame。Test vector：`docs/test-vectors/phone-relay-pcm-v1.json`。
- 為什麼 40 ms、不壓縮：16 kHz PCM 是 32 KB/s，base64 後每則約 1.9 KB，遠低於
  64 KB frame 上限。走 relay 時每個方向每秒 25 則，Durable Object 一秒收 50 則
  incoming message，遠低於單一 object 1,000 req/s 的 soft limit；計費以 20:1 換算，
  一小時通話約 9,000 個 billed request（Cloudflare Durable Objects limits / pricing
  文件，2026-12-14 查）。20 ms 一則也撐得住，但訊息數加倍；40 ms 只多 20 ms 延遲。
  同網段時 secure channel 本身走 LAN，不經過 Worker。Worker 不用改。
- `kind=status` 事件（Android → Mac）：`pcm_downlink_started`、`pcm_uplink_ready`
  （Mac 開始送上行）、`pcm_uplink_failed`（Mac 停上行來源，下行繼續）、
  `pcm_audio_stopped`、`pcm_audio_failed`（Mac 停整個 session）。`detail` 是短的
  機器可讀原因。

Mac 端：`GenericPhoneCallAudioSession` 把下行交給可抽換的 `PhoneCallDownlinkSink`、
上行取自 `PhoneCallUplinkSource`。預設是喇叭與麥克風；「通話回音消除」開著時兩者
共用一個開了 voice processing 的 AVAudioEngine（與小米路徑同一個開關）。上行
envelope 經單一序列 sender 送出，保證順序。

測試 hooks（WAV）：只有用 `EDGELINK_EXTRA_SWIFT_CONDITIONS=EDGELINK_TEST_INSTANCE`
建置時才會編進去，預設 build（含裝在 `/Applications` 的那份）沒有。啟用後讀該 app
的 UserDefaults：`callAudioTestDownlinkWAVPath`（下行另存 16 kHz WAV）、
`callAudioTestUplinkWAVPath`（上行改播指定 WAV）、`callAudioTestUplinkDelayMs`、
`callAudioTestMuteSpeaker`，另有 URL `edgelink://call-audio-test?number=…&seconds=…`
（撥號、保持 ≤ 60 秒、掛斷）與 `pair-start` / `pair-accept?sas=…`（SAS 必須等於 Mac
算出的值）。測完要部署不帶旗標的 build。用不同 bundle ID 後綴
（`EDGELINK_BUNDLE_SUFFIX=.xxx`）直接啟動的 debug build 有自己的 identity、
Application Support 目錄與 log，並關掉小米整合，不會跟已安裝的 app 搶 relay host。

#### 本人通話與代理通話

Mac 的 AOSP 通話接力提供兩種代理通話方式。由誰開始通話，決定是否需要手動切換。
身分驗證只在對方要求本人驗證時進行。

- **全程代理通話**（`call_mode=direct`）　使用者授權代理全程處理時，例如訂外送，
  代理透過 T3 呼叫 `call_dial` 或 `call_answer`，接通後直接應答，完成任務後掛斷。
  不需等待本人交接。撥號仍受允許清單限制。
- **通話中轉交**（`call_mode=handoff`）　本人從 Mac 撥號或接聽時，預設為「本人通話」。
  代理在 T3 呼叫 `call_wait_for_handoff` 待命，每次最長 60 秒，逾時可繼續等候。
  待命期間不接收音訊。選單顯示「代理已就緒」後，按「切換至代理通話」即可轉交。
  手機確認靜音指令成功後，代理才會收到對方的語音。Mac 仍會播放對方的語音。

兩種模式都可以按「切換至本人通話」或由代理呼叫 `call_return_to_person` 接回同一通電話。
切回時，系統清除尚未送出的代理語音與待辨識片段，恢復本人麥克風。再次轉交需由本人操作。
手機未確認靜音、代理服務斷線或更換程序時，系統會恢復本人通話。若 T3 停止回應而本機
服務仍連線，請使用切換按鈕。切換不會啟動 T3 對話或指定模型。

手機直接接聽且未建立 Mac 音訊接力的通話，以及小米 MiLink 通話，均不顯示切換按鈕。

本機代理啟動時只連線與註冊。`call_status` 的 `speech_models` 會顯示 `cold`、
`loading` 或 `ready`。撥號、接聽或待命時才載入並暖機兩個語音模型，暖機失敗會回報
`speech_unavailable`，不撥號、不接聽、不開放轉交。待命逾時包含暖機時間，可再次待命。
本人轉交前，Mac 會確認代理已註冊且正在待命。代理交還通話、掛斷或結束待命後，
若連續 60 秒沒有代理輪次或新請求，就卸載兩個模型並清除 MLX 快取。查詢狀態不延長保留時間。

Mac 與本機代理在 `agent-bridge.sock` 交換 `hello`、`register`（`handoffVersion=1`）。
每次交給代理都建立新的 `turn`，僅這次授權能送按鍵、掛斷、交回或傳送上行語音。
框架格式為 1 位元組類型、4 位元組大端序長度、內容。類型 1 是 JSON，2 是下行 PCM，
4 是本輪 UUID 的 36 個 ASCII 位元組加上行 PCM，舊的類型 3 不再接受。Mac 到手機沿用
原本的 `relaySessionId` 與遞增的音訊序號。切換不重撥，也不傳送本人通話期間的語音給代理。

全程代理通話沿用測試時間上限。切回本人通話時，系統取消計時器，之後再轉交代理也不會
重啟原計時器。通話模式切換不會變更允許清單。

#### 代理通話的收音與音量

預設由 Mac 的 Qwen3-ASR 辨識對方語音，代理透過 `call_listen` 取得文字。
經使用者授權將對方的語音交給模型時，在 `call_dial`、`call_answer` 或本人交接前的
`call_wait_for_handoff` 指定 `direct_audio=true`。確認 `listen_mode=audio` 後使用
`call_listen_audio`。這不會更改撥號權限、允許清單或接管範圍。

- 音訊模式仍在 Mac 偵測停頓，略過對方語音的本機轉錄。工具回傳 MCP 的
  `audio/wav` 音訊區塊（16 kHz、單聲道、PCM16），狀態欄另附 `heard_revision`。
  若工具沒有交付可聽的音訊，不得依情境猜測對方的回答。
- 本機服務僅暫存最近 20 秒的未讀語音，超過時標記 `clarification_needed`。
  讀取、掛斷、斷線或切換至本人時清除。此模式不在本機逐字稿記錄對方的語音。
  傳送後的音訊由接收端及模型服務處理，可能留在對話紀錄中。
- 兩種模式都只調整代理發話的音量。每句取 20 ms 音框，略過靜音和底噪後，
  以有聲部分的 RMS −19 dBFS 為目標。整句共用一個增益，最多提高 12 dB，
  取樣峰值上限 −2 dBFS。Qwen 回驗實際送出的 PCM，冷啟動用的前置靜音另外加入。
  `call_say` 的 `levels` 只反映 Mac 上行訊號，不能當成對方接收到的音量。

#### 即時代理通話的中止與回驗

- 對方停頓 400 ms 時先開始辨識。回傳 `call_listen` 結果時一併提供 `heard_revision`。
  代理把它帶入 `call_say` 或 `call_dtmf`。若有補充，或有待處理、辨識中或未讀的語句，
  回覆 `listen_again`，代理應再聽取更正。若 `clarification_needed` 為真，請對方重述。
- 合成可與等待重疊。送出前確認同一輪通話、同一版語句、對方已停頓至少 800 ms。
  以收到的音框計算停頓。對方開始說話會取消合成，播放中則另發 `clear_uplink`。
  不能撤回已經播出或仍在網路上傳輸的語音。
- 每次發話的所有句子都必須通過逐句回驗。比對時統一標點和等值數字寫法，保留
  前導零、小數及否定詞。任一句重試後仍有差異，回覆 `speech_unverified`，整次不播放。
  回驗只比對預定文字與語音辨識結果，無法判斷訂單內容是否符合使用者原意。
- Mac 透過同一條有序的 `phone.relay.media` 上行傳送 `kind=status` 控制訊息，
  每個工作階段的 `sequence` 遞增。`pcm_agent_reset` 清除舊音訊，手機確認代理靜音
  後在本機填入靜音維持音軌。僅在路由和播放進度確認後回覆 `pcm_agent_warm`，
  `detail` 帶回控制序號。收到相符的回覆後，代理才省略 500 ms 前置靜音。
  `pcm_agent_stop` 終止暖機並清空手機佇列。切換至本人時也會撤銷舊輪次。

#### Xiaomi 鏡像 KCP-over-TURN 媒體（`milink.mirror.rtc.*`）

Xiaomi 鏡像在 cloudflare fallback 場景（LAN probe 失敗）有一條獨立的 WebRTC data
channel 媒體路線，與 `edgelink-screen` 的 `rtc.*` session 完全分開：

- `milink.mirror.rtc.offer` b:`{"sessionId":string,"sdp":string}`
- `milink.mirror.rtc.answer` b:`{"sessionId":string,"sdp":string}`
- `milink.mirror.rtc.ice` b:`{"sessionId":string,"mid":string,"index":int,"candidate":string}`

- `sessionId` 與 `milink.command` args / `milink.mirror.media` 的 `mirrorSessionId` 相同，
  用來區分同時存在的多個鏡像協商，避免與 screen 路線的 `rtc.*` 糾纏。
- 發起方向：Mac 是 offerer（鏡像控制方），Android 是 answerer。
- 選路：`milink.command` args 的 `mediaTransport=cloudflare` + `mirrorTurn=1` 表示 Mac
  支援 TURN 路線；Android 在 LAN probe 失敗後，若雙端 `status.caps` 的
  `mirrorTurnDataChannel` 皆為 true，回 `milink.command.result` 帶
  `mediaTransport=turn`，否則維持 `cloudflare`（WS/TCP fallback，行為不變）。
- PeerConnection 只用 `/v1/turn/credentials` 回傳的 TURN UDP url（
  `iceTransportPolicy=relay`，不帶 STUN/host candidate）。
- Data channel：label `edgelink-mirror-media`，`ordered=false`、`maxRetransmits=0`，
  binary message；一則 message 承載一個原始 libmpt KCP datagram（手機 bridge 不終結
  KCP，Mac 端餵進與 LAN direct 相同的 `MiplayKcpTransport` sink；ACK 沿同一 channel
  送回手機注入 loopback source endpoint）。
- 逾時與降級：data channel 建立逾時 8 秒（或 ICE/協商失敗、TURN credential 取不到）
  時，雙端各自落回現行 WS/TCP cloudflare 路線（手機 bridge 切回終結 KCP +
  `rtp_payload_batch` envelope），不需額外協商。
- Relay-carried 官方鏡像（無 LAN）：Mac 先經 relay cast channel 送
  OPEN_MIRROR_SCREEN（手機帶起 WFD source，RTSP 在手機本機 7236），隨後送
  `milink.command xiaomi.mirror.startMainDisplay`，args 帶
  `mediaBridgeOnly=1` + `peerPort=7236` + cloudflare media args（**不帶**
  peerHost／lanProbePort，probe 不可能過）。`mediaBridgeOnly=1` 讓 Android
  直接走 media bridge 選路，跳過 native remote-device 啟動（relay announcer
  會把 Mac 註冊成真實 mirror remote，native 路線會把這個 command 劫持成
  「手機反向鏡像 Mac」的嘗試）。選路落到 TURN／cloudflare 後，cloud bridge
  在手機本機 dial 自己的 7236 RTSP source，把 KCP 媒體送過 data channel；
  Mac 端由 command result（`mediaTransport=turn|cloudflare`）啟動 TURN session
  與 KCP sink receiver。RTSP 不走 route-b tunnel：媒體面唯一出路是這條 bridge。
- 加密：小米 TS 層 AES-CBC（不變）+ WebRTC DTLS-SCTP；媒體不進 secure frame，
  control/signaling 維持原 E2EE envelope。

### Notification Sync

`notification.post` 與 `notification.remove` 是雙向 envelope。接收端用 `id + sourceDeviceId`
建立本機顯示用 identifier，讓 remove 可以取消之前由 EdgeLink 顯示的遠端通知。

`notification.post.iconPngBase64` 是選填的 app 圖示，內容為 Base64 編碼 PNG。Android 會把來源 app
的 adaptive/legacy icon rasterize 成 64 x 64 PNG；macOS 將它加為 notification attachment。舊版接收端
可忽略此欄位，未提供或圖示無效時仍照常顯示文字通知。

Android 可以用 `NotificationListenerService` 讀系統通知；為了 app 不在前景時也能同步，
Android 端由 foreground service 持有 relay / secure session。Android 必須過濾 EdgeLink
自己顯示的通知，避免遠端通知被 listener 再送回去造成迴圈。

macOS app 用 `UserNotifications` 顯示遠端通知。Mac -> Android 鏡射使用本機
`usernoted` SQLite DB backend，這是 local non-sandbox build 的能力，不是 App Store/public
API 路線；不接 entitlement-gated private XPC。Mac notification source 調查見
`docs/macos-notifications.md`。

### SMS Sync

SMS 不走一般 notification payload，避免 Android / OEM 對 OTP 類通知的 listener redaction
讓簡訊內容消失。Android 端使用三個 runtime permission：

- `RECEIVE_SMS`：用 `SMS_RECEIVED_ACTION` 接新進簡訊
- `READ_SMS`：連線時從 inbox 同步最近 50 筆訊息（`isBackfill=true`，id 為 `sms:inbox:<rowId>`，Mac 依 id 去重）
- `SEND_SMS`：接收 Mac 的 `sms.send` 後用 `SmsManager` 送出

這版不要求 EdgeLink 成為預設 SMS app，也不寫入系統簡訊資料庫、不改已讀狀態。

Debug APK 另外提供本機測試通道，用來驗證 Android -> relay -> Mac 的 SMS pipeline，
不需要真的收一則電信簡訊，也不會寫入系統簡訊資料庫或推進 inbox backfill marker：

```sh
tools/inject-debug-sms.sh 123720 "EdgeLink local SMS test"
```

這個入口只存在 `debug` source set，release build 不會註冊
`com.edgelink.app.DEBUG_INJECT_SMS` receiver。

`sms.message` 由 Android 送到 Mac：

```json
{
  "t": "sms.message",
  "b": {
    "id": "sms:inbox:42",
    "sourceDeviceId": "119946699",
    "sourcePlatform": "android",
    "address": "123720",
    "text": "message body",
    "direction": "inbound",
    "isBackfill": false,
    "ts": 1783510253
  }
}
```

`sms.send` 由 Mac 送到 Android：

```json
{
  "t": "sms.send",
  "b": {
    "requestId": "uuid",
    "to": "0912345678",
    "text": "message body"
  }
}
```

`sms.send.result` 由 Android 回覆 Mac。`success=true` 代表訊息已交給 Android
`SmsManager` 排入送出，不代表電信商已送達。

```json
{
  "t": "sms.send.result",
  "b": {
    "requestId": "uuid",
    "to": "0912345678",
    "success": true,
    "error": null,
    "ts": 1783510254
  }
}
```

### Battery Status

`battery.status` 由 Android 送到 Mac，best-effort（不重傳、不阻塞其他 envelope）：

```json
{
  "t": "battery.status",
  "b": {
    "level": 85,
    "charging": true,
    "plugged": "usb",
    "temperature": 27.5,
    "ts": 1751941000
  }
}
```

- `level`：Int，0–100
- `charging`：Bool（`BATTERY_STATUS_CHARGING` 或 `BATTERY_STATUS_FULL` 即為 true）
- `plugged`：選填，`"usb" | "ac" | "wireless" | null`
- `temperature`：選填，攝氏度
- `ts`：Int，Unix seconds

觸發時機：secure session 建立後立即送一次；`ACTION_BATTERY_CHANGED` broadcast
（電量百分比、充電狀態、插頭類型任一變化）；每 60 秒 heartbeat 強制送一次。

Xiaomi 裝置另有相容路線：Mac 在 `milink.command.result` 處理路徑中攔截帶
`electricQuantity` / `chargeStatus` 的 power topic 資料，轉成同一個內部狀態。
兩條路線以 `ts` 較新者覆蓋 UI 狀態；兩條都不可用時 UI 顯示「—」。

### Capability Exchange

`status.caps` 在 secure session 建立後由兩端各送一次（best-effort，不重傳），advertise
自己支援的 feature：

```json
{"t":"status.caps","b":{"clipboardHistory":true,"clipboardThumbnail":true,"clipboardBlob":true}}
```

- `clipboardHistory`：是否支援 clipboard history（`clipboard.history.request` / `.response`）。
- `clipboardThumbnail`：是否能在 history item / `clipboard.set` 帶 capped thumbnail。
- `clipboardBlob`：是否支援 `clipboard.blob.request` / `.chunk` 按需拉取原始 blob
  （見「Clipboard Blob Transfer」）。省略視為 false。
- `mirrorTurnDataChannel`：是否支援 Xiaomi 鏡像的 KCP-over-TURN 媒體路線
  （`milink.mirror.rtc.*` signaling + `edgelink-mirror-media` data channel）。
  省略視為 false；任一端不支援時鏡像 fallback 維持現行 cloudflare WebSocket 路線。
- `callAudioBackend`（只有 Android 送）：`xiaomi_milink` / `aosp_telephony` / `none`，
  見「通用 AOSP 通話音訊」。省略視為未知，Mac 維持原本的小米流程。

未知欄位一律忽略（前向相容）。舊版 peer 收到 `status.caps` 直接丟掉；新版 peer 收到沒帶
caps（或舊版）視為 `clipboardHistory=false, clipboardThumbnail=false, clipboardBlob=false`，
只走單筆文字 sync。

> 設計參考：小米 `dist_clipboard` 在 service discovery 時以
> `protocol=0x%02X v2.0: clipboard_history=%d thumbnail=%d` 協商同類旗標。EdgeLink 不抄其
> topic / 封包 / 私有 method，只在自家 secure envelope 上放對等的 boolean 旗標。

### Clipboard History & Thumbnails

`clipboard.set` 除原本單筆文字同步，再加 optional 欄位把 kind 與縮圖帶進來：

```json
{"t":"clipboard.set","b":{"text":"...","ts":1751941000,"hash":"...","kind":"text"}}
{"t":"clipboard.set","b":{"text":"","ts":1751941001,"hash":"...","kind":"image","thumbnailBase64":"iVBORw0KGgo...","sourceDeviceId":"137245816"}}
```

- `kind`：選填，`"text" | "image" | "html" | "file"`（預設 `text`，等於舊行為）。對應內部
  DB 的 `clipboard_type` int：text=0 / image=1 / html=2 / file=3。
- `thumbnailBase64`：選填，image item 的 capped（最大 96×96）PNG base64。只放縮圖，不放原圖。
- `sourceDeviceId`：選填，標記此 clip 來源裝置，供 history UI 顯示 provenance。

舊版 peer 收到帶 `kind`/`thumbnailBase64` 的 `clipboard.set` 會忽略未認得的 key，仍當單筆
文字處理（decode 容錯未知 key）。

歷史存取走 request/response，各自查本機 SQLite：Mac 為
`~/Library/Application Support/EdgeLink/clipboard-history.db`，Android 為對等的
`clipboard_history.db`，內含 EdgeLink 自建的 `clipboard_history` 表。schema 結構參考小米的
`event_id, item_index, timestamp, clipboard_type, text_data, file_path, thumbnail`，但欄名與
封包由 EdgeLink 自訂（clean-room）。

```json
{"t":"clipboard.history.request","b":{"sinceTs":1751940600,"limit":20}}
```

- `sinceTs`：選填，回傳 `ts > sinceTs` 的 item；省略代表不限。
- `limit`：選填，上限（建議 ≤ 50）。

```json
{"t":"clipboard.history.response","b":{"items":[{"id":"137245816#1751941001","kind":"image","ts":1751941001,"hash":"...","thumbnailBase64":"iVBORw0KGgo...","sourceDeviceId":"137245816"}]}}
```

`ClipboardHistoryItem`：

- `id`：`"{sourceDeviceId}#{ts}-{itemIndex}"` 樣式的穩定 key。
- `kind` / `ts` / `hash`：同 `clipboard.set`。
- `text`：選填；image/file 的 text 可為空或檔名。
- `thumbnailBase64`：選填，capped 縮圖；只當 peer `clipboardThumbnail` 支援時才帶。
- `sourceDeviceId`：選填。

規則：

- history 只存近 N 筆（先試 200），超過 prune by timestamp desc。
- **寫入時設限，不是上線時才過濾**：單筆 text 寫入上限 256 KB，超過整筆不收；
  圖片原圖不進 `clipboard_history` 表，改存 blob table（見下節），history row 只留
  thumbnail + metadata。舊版資料庫升級時一次性 purge text 超過上限的 row。
- thumbnail 固定 capped（96×96、PNG），不進控制通道原始大圖。
- `clipboard.history.response` 的 item 永遠只帶 thumbnail，不帶原圖；原圖走
  `clipboard.blob.request` 按需拉取。
- 收到 `clipboard.history.response` 的 item 入本機 store（去重 by id），不回環給對端。
- 收到 `clipboard.history.request` 時送回本機 store 的 recent items；對不支援 history 的
  peer 不回應。
- 螢幕鎖定 / clipboard 功能關閉時暫停寫入 history（與既有鎖屏閘一致）。
- Wire filter（單筆 24 KB / 整包 48 KB）保留為 defense-in-depth，不再是主要防線。

> 設計參考：小米 `dist_clipboard` 的 `ClipboardHistory` SQLite schema 與
> `RequestRemoteClipboardHistory(deviceId)`；其內部字串
> `Clipboard history feature not yet implemented` 顯示連原廠都只搭好骨架。EdgeLink 在自家
> protocol 上把同等概念做完。

### Clipboard Blob Transfer

背景：2026-07-25 事故——手機剪貼簿一張圖片 clip 的 coerceToText 產生 ~1 MB text 進
history DB，之後每次重連的 `clipboard.history.response` 高達 4 MB，超過 secure frame
64 KB 上限，seal() 丟 frameTooLarge，session 斷線重連無限循環。治本方式：大 blob
不進單一 envelope，改走 application layer chunked transfer。

設計原則：

- **分片做在 envelope 層，不動 secure frame 層**（理由見 §5）。
- 沿用 `TunnelChunker` 已驗證的 pattern：32 KB raw chunk → base64 → JSON，一個 chunk
  一個 secure frame，流量約 42.7 KB base64 + JSON overhead，穩穩落在 64 KB 以內。
- transport（WebSocket / TCP）保證有序無遺失，chunk 只依賴 `seq` 去重與 `fin` 收尾，
  不需要重傳；session 斷線則整個 transfer 作廢，由 requester 重發 `blob.request`。
- 雙端同時只各有一個 in-flight blob transfer；收到新 `blob.request` 時丟棄舊的
  reassembly 狀態。blob 大小上限 8 MB，超過拒絕（見下）。

流程：

```json
{"t":"clipboard.blob.request","b":{"id":"137245816#1751941001-0"}}
```

- `id`：history item 的穩定 key（`"{sourceDeviceId}#{ts}-{itemIndex}"`）。

回應方查本機 blob table：

- 有 blob：切成 N 個 `clipboard.blob.chunk` 依序送出。
- 沒有（已被 LRU 淘汰或從未保存）：送一個 `fin=true, seq=0, payloadBase64=""` 的
  空 chunk 表示 `not_available`；requester 收到後視同拉取失敗，不寫入剪貼簿。
- blob 超過 8 MB 上限：同上回空 chunk（requester 端 log `clipboard.blob.too_large`）。

```json
{"t":"clipboard.blob.chunk","b":{"id":"137245816#1751941001-0","seq":0,"fin":false,"hash":"<sha256 hex of full blob>","mime":"image/png","payloadBase64":"..."}}
```

- `seq`：從 0 遞增。
- `fin`：最後一個 chunk 為 true；單 chunk 的 blob 直接 `seq=0, fin=true`。
- `hash` / `mime`：只在 `seq=0` 帶。`hash` 是完整 blob 的 SHA-256 hex，receiver
  重組後校驗，不符則丟棄。`mime` 例如 `image/png`、`image/jpeg`。
- 每個 chunk 的 `payloadBase64` 解碼後 ≤ 32 KB。

Requester 行為：

- 使用者在 history UI 點選 image item 才發 `blob.request`；不主動預拉。
- 收齊 `fin` 且 hash 校驗通過後：寫入本機 pasteboard（圖片），並把 blob 存入本機
  blob table（之後本機其他裝置再要就不用回源頭拉）。
- 逾時（建議 10 秒未收齊）丟棄 reassembly 狀態，UI 顯示拉取失敗，可手動重試。
- 對端 `status.caps` 沒有 `clipboardBlob=true`：不發 request，UI 把原圖拉取入口
  隱藏（退化成只看 thumbnail）。

Blob table（本機，不進 wire）：

- key 同 history item `id`；value 是原始 blob bytes + mime + hash。
- 來源有二：本機剪貼簿產生 image clip 時存入；或從 peer 拉取成功後存入。
- 容量配額 50 MB，LRU 淘汰；被淘汰的 item history row 仍在，但之後的
  `blob.request` 只能回 `not_available`。

`clipboard.set` 的降級規則（有 blob transfer 後）：

- 圖片 clip：永遠只送 thumbnail（≤ 24 KB），原圖不主動推；這是正常行為，不是降級，
  不提示使用者。
- 純文字 ≤ 48 KB（wire limit）：照舊整段放在 `clipboard.set.text`。
- 純文字 > 48 KB 且 ≤ 256 KB：`clipboard.set.text` 放前 48 KB 預覽，完整文字存入
  本機 blob table（mime `text/plain`）；peer 端使用者點選時同樣走 `blob.request`
  拉全文。超過 256 KB 的 text 寫入端整筆拒收，log 記錄，不提示使用者（病態 payload）。
- 對端沒有 `clipboardBlob=true`：退回舊行為——> 48 KB 的 text 截斷送出、圖片只有
  thumbnail。

### Photo Sync（Android → Mac）

單向同步相機照片、相機影片和截圖。Android 掃描 MediaStore 新項目，Mac 挑選未同步的項目拉取，
驗證後匯入系統「照片」圖庫（進而上傳 iCloud）。檔案大小不受 clipboard blob 的
8 MB 上限限制，傳輸改為串流落盤。

能力協商：雙端 `status.caps` 帶 `photoSync: true`（布林，向前相容，缺席視為 false）。

流程：

1. Android（session 建立後自動、或收到 `photo.sync.request`、或使用者手動觸發）
   掃描 `DATE_ADDED > watermark` 且未被 ack 過的項目，送 `photo.manifest`。
   只收 `DCIM/Camera/` 直接存放的圖片與影片，以及 `Pictures/Screenshots/`、
   `DCIM/Screenshots/` 直接存放的圖片。下載檔、螢幕錄影、子資料夾和路徑不明的項目不列入清單。
   Android 10 起比對 `RELATIVE_PATH`，舊版從主儲存空間的 `_data` 取得相對資料夾。
   item `id` 為 `img-<mediastore id>` / `vid-<mediastore id>`。
2. Mac 以本機 SQLite（`synced_photos.item_id`）去重，回 `photo.request` 帶想要的
   `ids`（作為 dispatcher reply）。
3. Android 依序串流每個檔案：`photo.begin` → N 個 `photo.chunk` → 最後一個 chunk
   `fin=true` 並帶完整檔案的 SHA-256 hex（單趟讀取、邊送邊算）。
4. Mac 串流寫入暫存檔，收齊 `fin` 後逐塊讀回驗證 hash，每塊讀完即釋放緩衝區。
   讀取失敗視為同步失敗。驗證通過則以 PhotoKit
   （`PHAssetCreationRequest`，保留 `creationDate`）匯入照片圖庫，成功後寫入
   `synced_photos` 並回 `photo.ack`；失敗的 id 放 `failedIds`。
5. Android 收到 ack：把成功 id 記入 acked set（不再重送）；若無 failed，把
   watermark 推進到這批的最大 `DATE_ADDED`。失敗項留在下一輪 manifest 重試。

Envelope：

```json
{"t":"photo.manifest","b":{"items":[{"id":"img-123","name":"IMG_0001.jpg","mime":"image/jpeg","bytes":3456789,"dateTakenMs":1751941001000,"isVideo":false}]}}
{"t":"photo.request","b":{"ids":["img-123"]}}
{"t":"photo.begin","b":{"id":"img-123","name":"IMG_0001.jpg","mime":"image/jpeg","bytes":3456789,"dateTakenMs":1751941001000,"isVideo":false}}
{"t":"photo.chunk","b":{"id":"img-123","seq":0,"fin":false,"payloadBase64":"..."}}
{"t":"photo.chunk","b":{"id":"img-123","seq":104,"fin":true,"hash":"<sha256 hex of full file>","payloadBase64":"..."}}
{"t":"photo.ack","b":{"ids":["img-123"],"failedIds":[]}}
{"t":"photo.sync.request","b":{}}
{"t":"photo.status","b":{"state":"sending","total":12,"done":3,"ts":1751941001}}
```

規則：

- chunk payload 解碼後 ≤ 32 KB，`seq` 從 0 遞增且必須連續（out-of-order 即丟棄該
  傳輸並回 failed）。與 clipboard blob 不同：`hash` 只在 `fin` chunk 帶（單趟串流），
  不在 `seq=0` 帶。
- `photo.begin` 必須先於該 id 的第一個 chunk；同 id 重新 begin 視為重啟傳輸。
- session 結束時 Mac 丟棄所有未完成傳輸與暫存檔；Android 未收 ack 的項目不推進
  watermark，下次 session 的 manifest 會再次包含。
- Android 端需要 `READ_MEDIA_IMAGES` + `READ_MEDIA_VIDEO`（API 33+）或
  `READ_EXTERNAL_STORAGE`（≤ 32）；未授權時靜默跳過並在 UI 提示。
- `photo.status` 僅供 UI 進度顯示，`state` ∈ `idle|manifest|sending|acked`。

## 7. Transports

### Relay

Mac 對 `/v1/connect?hostId=<hostId>` 維持 WebSocket。連上後第一包 text message 必須是
Ed25519 授權：

```json
{
  "t": "relay.auth",
  "b": {
    "hostId": "949758990",
    "deviceId": "949758990",
    "ts": 1751941000,
    "sig": "<base64 Ed25519 signature>"
  }
}
```

`ts` 是 Unix seconds。Signature input 不簽 JSON，而是：

```text
utf8("EdgeLink relay auth v1\n" || deviceId || "\n" || ts)
```

RegistryDO 用 register 時綁定的 Ed25519 public key 驗簽，允許 5 分鐘 clock skew。
`RelayDO(idFromName(hostDeviceId))` 允許 host 自己連線；client 必須已完成配對才可連線。
RelayDO 通過驗證後回：

```json
{"t":"relay.ready","b":{"role":"host"}}
```

之後只轉送 binary frame。未驗證 socket 傳 binary frame 會被關閉。RelayDO 必須使用
Hibernatable WebSockets API：`state.acceptWebSocket()`、`serializeAttachment()` 與
`webSocketMessage()`。

兩端要同時維持 relay transport 與 secure channel 活性。WebSocket ping/pong 用來避免
裝置到 Worker 的連線被閒置中斷；握手後的 secure channel 另外用
`status.ping` / `status.pong` 做端到端 keepalive。任一端超過 15 秒沒有收到
secure pong，應主動關閉目前 channel，交由 reconnect loop 建新連線與新 handshake。

### Mac Sleep / Wake

Mac 即將進入系統休眠前（`NSWorkspace.willSleepNotification`）會做兩件事：送 `mac.sleep`
（b:`{}`）給 Android，並向 Worker 回報 power presence，然後完全拆除連線（取消 reconnect
loop、關閉 channel），讓系統可以真正休眠。喚醒後重新連線，並在 handshake 成功後補送
`mac.awake`（b:`{}`）與回報 `awake` presence。

Power presence 是 Worker 上的小狀態（存在 RelayDO storage）：

```
POST /v1/presence   {"hostId":"...","deviceId":"...","state":"sleeping","ts":1751941000,"sig":"..."}
GET  /v1/presence?hostId=...&deviceId=...&ts=...&sig=...
```

簽章方式與 `relay.auth` / TURN credentials 相同（Ed25519 對 `deviceId:ts` 簽名）。只有
host 角色可以寫入 presence；配對的 client 可以讀取。回應為
`{"state":"awake"|"sleeping","updatedAt":1751941000}`，從未回報過則是
`{"state":"unknown","updatedAt":0}`。

Android 收到 `mac.sleep` 後進入 suppressed 狀態：關閉目前 session、停止 WebSocket 重連，
UI 顯示「Mac 睡眠中」。suppressed 期間不再嘗試建立 secure session，改為每 2 分鐘向 Worker
GET 一次 presence（數百 bytes 的 HTTPS 請求）；看到 fresh 的 `awake` 才重新啟動連線。
presence 查詢失敗或資料不明時，每累積 5 次（約 10 分鐘）仍會嘗試一次真正連線作為
fallback。以下事件會立即喚醒 suppressed 狀態：收到 `mac.awake`、handshake 成功、app 回到
前景、Android 網路變化、使用者手動 reconnect。手動 disconnect 會清除 suppressed 狀態。

### TURN Credentials

媒體層需要跨網路時，app 不持有 TURN server 的永久 shared secret。兩端用跟 relay WebSocket
相同的 Ed25519 身分簽章向 Worker 換短效 credential：

`POST /v1/turn/credentials`

```json
{
  "hostId": "949758990",
  "deviceId": "949758990",
  "ts": 1751941000,
  "sig": "<base64 Ed25519 signature>"
}
```

`sig` 的輸入仍是：

```text
utf8("EdgeLink relay auth v1\n" || deviceId || "\n" || ts)
```

Worker 會把 request route 到 `RelayDO(idFromName(hostId))`，只有 host 本身或已配對的 client
可以取得 TURN credential。回傳內容可直接塞給 WebRTC `RTCConfiguration.iceServers`：

```json
{
  "urls": ["turn:turn.cloudflare.com:3478?transport=udp", "turn:turn.cloudflare.com:3478?transport=tcp", "turns:turn.cloudflare.com:443?transport=tcp"],
  "username": "<Cloudflare ephemeral username>",
  "credential": "<Cloudflare ephemeral password>",
  "credentialType": "password",
  "ttlSeconds": 86400,
  "issuedAt": 1751941000,
  "expiresAt": 1752027400,
  "realm": "turn.cloudflare.com",
  "role": "host",
  "iceServers": [
    {
      "urls": ["turn:turn.cloudflare.com:3478?transport=udp", "turn:turn.cloudflare.com:3478?transport=tcp", "turns:turn.cloudflare.com:443?transport=tcp"],
      "username": "<Cloudflare ephemeral username>",
      "credential": "<Cloudflare ephemeral password>",
      "credentialType": "password"
    }
  ]
}
```

credential 到期前 app 可以重取。正式環境由 Cloudflare Realtime TURN 的全球 Anycast 節點
提供 relay；TURN key API token 只存在 Worker secret store，app 不會拿到永久金鑰。Cloudflare
回傳的 53 port endpoint 會在 Worker 端濾掉，避免部分網路把它攔截成 DNS 而拖慢 ICE；優先走
UDP 3478，並保留 TCP/TLS fallback。自架 coturn 設定只留作切換期間的保底，Cloudflare 金鑰
設定完整後不會再使用。

目前 app wiring：

- Screen WebRTC：Mac 與 Android 會在 relay 連線成功後預取 TURN credential，建立
  `RTCPeerConnection` 時把 Worker 回傳的 `iceServers` 放進 `RTCConfiguration`，並保留 STUN
  fallback。
- Phone continuity / MiLink call relay 不再使用獨立 origin。Android 把 MiLink 的 RTSP/RTP
  相容段限制在手機本機 loopback (`127.0.0.1:7102`)；downlink RTP 以
  `phone.relay.media` 送進既有 EdgeLink secure channel，Mac mic 產生的 MPEG-TS/RTP 也沿同一條
  端對端加密通道送回 Android，再由手機本機 bridge 注入 MiLink source RTP endpoint。若 Android
  先完成下節的 LAN probe，則改用 Mac 公告的 direct MiLink endpoint；probe 不成功仍維持這條
  Cloudflare secure media path。
- `phone.relay.media` 只帶短命 `sessionId`、方向、序號與 RTP payload。Cloudflare Worker / RelayDO
  只看到加密 frame，沒有電話音訊明文。這條資料流與控制訊息共用 Cloudflare WebSocket；螢幕
  WebRTC 則使用 Cloudflare Realtime TURN 的 UDP 3478 與 TCP/TLS fallback。專案不再需要
  `edgelink-call-relayd`、public RTSP/RTP port range 或 Linode origin。

### LAN

完整 EdgeLink `ByteChannel` 的 LAN transport 留在 M5。Mac 將使用 `_edgelink._tcp` Bonjour；
Android 使用 `NsdManager`，並提供手動 IP 備援。連上 LAN 後仍跑同一套 handshake 與 secure frame。

MiLink media 先使用較小範圍的 LAN-first preflight，不切換控制 channel：

- Mac 在 TCP `7103` 接受固定 `EDGELINK-LAN-PROBE/1` request，並只回固定
  `EDGELINK-LAN-OK/1` response。listener 未 ready 時不公告 candidate。
- `phone.action` 與 `phone.relay.endpoint` 保留目前可工作的 Cloudflare `relayHost`、`relayPort`、
  `relaySessionId`，另以選填 `lanHost`、`lanPort`、`lanProbePort` 公告 direct endpoint。
- Xiaomi mirror command 保留 `mediaTransport=cloudflare` 與 `mirrorSessionId` fallback，另帶
  `peerHost`、`peerPort`、`lanProbePort`。Android 每次 start/recovery 都重新 probe。
- Android 只 probe private/link-local、非 loopback address。750ms 內拿到完整固定 response 才選
  direct LAN；任何 timeout、欄位缺失、public address 或 response 不符都保持 Cloudflare 路徑不變。

這個 direct media path 沿用 Xiaomi 原本的 LAN RTSP/RTP，而不是 EdgeLink secure frame；Cloudflare
fallback 才是包在 EdgeLink E2EE envelope 裡的 media。LAN probe 與 route selection 都經過已配對的
secure control session 協調，但 probe 本身只證明 local reachability，不是新的信任錨點。

未來完整 LAN `ByteChannel` 不需要另加 TLS，因為那條路的信任與加密仍在 EdgeLink secure channel 層。

## 8. Platform Notes

macOS：

- 身分金鑰存 Keychain。
- CryptoKit：Ed25519、X25519、HKDF、ChaChaPoly。
- `CGEventKeyboardSetUnicodeString` 用於文字輸入，避免鍵盤配置問題。
- `UserNotifications` 僅用於顯示遠端通知；macOS 不提供讀取其他 app 通知的公開 API。

Android：

- 身分金鑰種子存 EncryptedSharedPreferences，由 Android Keystore 包裝 master key。
- libsodium / Lazysodium：Ed25519、X25519、HKDF-SHA256、ChaCha20-Poly1305。
- 配對畫面使用自製大按鍵數字鍵盤，不叫系統鍵盤。
- Foreground service 持有長連線；`NotificationListenerService` 只負責把本機通知事件交給
  現有 secure session。

Cloudflare：

- Worker 原生 fetch router。
- `RegistryDO`、`PairingDO`、`RelayDO` 三個 Durable Object class。
- PairingDO claim 要限速；Relay frame 上限 64 KB。

## 9. TCP Tunnel (Port Forwarding)

EdgeLink 提供裝置間通用 TCP 隧道，支援 adb over tunnel、任意 port forward（local/remote）。
兩條路線並存，依 device profile 選路：

- **Route (a) micont 相容 tunnel**：Xiaomi 裝置走 Lyra mesh + LogiConn TransDataType 6，
  手機原生 TunnelManager 當對端。協議細節見 `docs/lyra-netbus-notes.md`。
- **Route (b) EdgeLink 自有 tunnel**：任何 Android 裝置，走 E2EE secure envelope。

### Envelope 格式（Route b）

所有 tunnel envelope 走現有 E2EE secure frame（JSON envelope，64 KB frame 上限）。
大於 48 KB 的 TCP 資料切塊為多個 `tunnel.data` envelope。

```json
{"t":"tunnel.open","b":{"tunnelId":"uuid","direction":"local|remote","targetHost":"127.0.0.1","targetPort":5555,"label":"adb"}}
{"t":"tunnel.open.result","b":{"tunnelId":"uuid","ok":true,"error":null,"listenPort":15555}}
{"t":"tunnel.data","b":{"tunnelId":"uuid","streamId":1,"seq":0,"payload":"<base64>","fin":false}}
{"t":"tunnel.close","b":{"tunnelId":"uuid","streamId":1,"fin":true,"reset":false}}
{"t":"tunnel.error","b":{"tunnelId":"uuid","streamId":null,"code":"target_refused","message":"..."}}
{"t":"tunnel.flow","b":{"tunnelId":"uuid","streamId":1,"credit":65536}}
```

### 方向

- `direction: "local"`（local forward，ssh -L 類）：Mac 開 listen port，手機端 dial 目標。
- `direction: "remote"`（remote forward，ssh -R 類）：手機開 listen port，Mac 端 dial 目標。

### 狀態機

每條 stream：`opening → open → halfClosedLocal / halfClosedRemote → closed`。

- `tunnel.data` 帶 `fin: true` 表示該方向 FIN（half-close）。
- `tunnel.close` 帶 `reset: true` 表示 RST（立即斷線，不等 FIN）。
- 兩端都 FIN 或任一端 RST → stream closed。

### Flow Control

- 初始 credit：每 stream 每方向 64 KB。
- `tunnel.flow` 授予額外 credit。Sender 不可超過可用 credit。
- Receiver 消化本機 socket buffer 後回 `tunnel.flow` 補充 credit。
- 單條 stream 卡死不影響其他 stream（獨立 credit）。

### 錯誤碼

| code | 語意 |
|------|------|
| `target_refused` | 目標連線被拒 |
| `target_timeout` | 目標連線逾時 |
| `not_allowed` | 目標不在 allowlist |
| `tunnel_not_found` | tunnelId 不存在 |
| `stream_not_found` | streamId 不存在 |
| `flow_violation` | 超過 credit 限制 |
| `internal_error` | 其他內部錯誤 |

### 安全限制

- 預設 allowlist：只允許 loopback 目標（`127.0.0.1`、`::1`、`localhost`）。
- adb 場景：port 5555 寫死允許。
- 雙端各自維護 allowlist；非 allowlist 目標回 `not_allowed`。
- 不允許 wildcard / 0.0.0.0 / public IP（除非明確加入 allowlist）。

### 降級與重連

- Tunnel 不可用不影響既有功能（clipboard、notification、screen 等）。
- LAN↔relay handover：所有 active stream 收 RST；tunnel 定義存活，重連後可開新 stream。
- Idle timeout：stream 60 秒無資料 → close；tunnel 5 分鐘無 stream → tear down。
- Route (a) 失敗時 fallback 到 route (b)（若對端非 Xiaomi 或 tunnel 協商失敗）。

### 切塊

- 單一 `tunnel.data` envelope 的 `payload` 最大 48 KB（base64 編碼前）。
- 超過 48 KB 的 TCP read 切為多個 chunk，各自帶递增 `seq`。
- 最後一個 chunk 帶 `fin: true`（若該方向已 FIN）。

## 10. Relay Transport Datagrams（Xiaomi mesh / channel over relay）

把 Xiaomi 原生的 mesh 與 channel datagram 原封不動地搬進 E2EE relay
session，讓通話接線（announce → relayCall dial → channel → relay:// URI）與
鏡像控制面（cast dial → peer port → channel → duo.screen / OPEN_MIRROR_SCREEN）
在 cloud relay 路徑上跑與 LAN 完全相同的 bytes。Worker 依然只看得到 frame
大小與時間。

### Envelope 格式

```json
{"t":"relay.mesh.datagram","b":{"payload":"<base64 UDP datagram>","f":0}}
{"t":"relay.channel.datagram","b":{"payload":"<base64 UDP datagram>"}}
```

- `f`（只用於 `relay.mesh.datagram`）：邏輯 mesh flow index，省略或 `0`
  代表 flow 0。手機端每個 flow index 綁一個獨立 UDP socket（不同 source
  port），Xiaomi mesh service 因此把每個 flow 當成不同 peer。
- `p`（只用於 `relay.channel.datagram`）：Mac 端 channel socket dial 的
  手機本機 Xiaomi channel port。手機端 bridge 不知道該把 channel flow 轉給
  哪個 listener，所以由 Mac 在 envelope 上帶目標 port；bridge 收到第一顆
  datagram 時 lazy bind，port 改變時 rebind（relayCall 與 cast 的 channel
  listener port 不同）。
- `relay.mesh.datagram`：一條 LyraMeshDatagram（KCP segment），內容是
  length-prefixed LyraMeshPack frame stream（announce、auth、sync push、
  relayCall quick-conn logi、cast dial、packType-5 peer port command 都走這裡）。
- `relay.channel.datagram`：一條 channel datagram（relayCall 或 cast channel），
  與真實 UDP channel socket 相同的 KCP segment framing（sn/una + ack），內容是
  plaintext 協商 TLV，或 trans key 加密的 LyraSocketPacket／LyraChannelFragment。

### Mesh flow 分配

- **flow 0**：announce／relayCall dial（`LyraMeshAnnouncer` 與 relayCall
  quick-conn）。
- **flow 1**：cast trust dial（`LyraCastTrustSession` 的 phys sync → cookie →
  sync auth → upgrade → logi）。原因：Xiaomi mesh service 以 source endpoint
  區分 peer，且不會對「已通過 auth 的 peer」回應第二次 phys sync；LAN 上
  cast session 用自己的 UDP socket（新 peer），relay 路徑必須重現同樣語義，
  所以 cast dial 走獨立 flow，讓手機端 bridge 用新 socket 轉送。

### 語義

- 每端每個 mesh flow index 一條 flow、加一條 channel flow，單 peer，不做
  port demux。relayCall 與 cast 不會同時佔用同一條 relay channel flow。
  announce（flow 0）與 cast（flow 1）可同時存在，互不干擾。
- 發送端必須保持同一 flow 內的 datagram 順序（KCP sn 依賴有序送達）；
  EdgeLink 端用串行 send chain 保證。
- 兩端各自維持 KCP sn/una 與 ack，與 UDP 路徑一致。
- 接收端不得以 command byte 過濾資料：真機 mesh service 在 relay 路徑上
  會用 ack-command datagram 夾帶回應 payload（0x52 + data，例如 phys sync
  回應），與 push（0x51）混用；凡是帶 payload 的 segment 都當資料處理
  （sn 排序 + 回 ack），無 payload 的純 ack 才忽略。2026-08-08 實測：
  push-only 過濾會把 phys sync 回應丟掉，cast dial 卡死在 physSync。
- 手機端 bridge 在 flow 尚未綁定目標時（relay 重連後 milink status 還沒
  補上 mesh port 的空窗）必須 buffer datagram 而不是丟棄，startMesh 補上
  目標後 flush；socket 死亡（send/recv failure）時保留 target，下一顆
  datagram 觸發 rebind。
- Mac 實作：EdgeLinkKit 的 `LyraVirtualMeshPipe`／`LyraVirtualChannelPipe`
  （`LyraMeshDatagramPipe`／`LyraChannelDatagramPipe` 傳輸縫）＋
  `LyraRelayTransportBridge`（relay-connected 時由 `EdgeLinkRuntime` 綁到
  session send path，並驅動 announcer／relayCall 與 cast trust session；LAN UDP
  路徑保留為 fallback）。
- Android 實作：`AndroidLyraRelayTransportBridge` 把 relay datagram 原樣轉給
  手機本機的 Xiaomi mesh endpoint／cast channel（不終結 KCP），回應送回 relay；
  只在 relay session 連線時啟用，LAN 可達時 Mac 直接走 LAN。WFD RTSP 走
  既有 route b TCP tunnel（§9），媒體走 §6 的 `milink.mirror.rtc.*` TURN 路線。
