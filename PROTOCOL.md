# AuraCam 通信仕様 (v1)

Aura = サーバー（既定ポート 8765。使われていれば 8766〜8770 の空き）、iPhone = クライアント。

## ペアリング

Aura は Bonjour で `_auracam._tcp`（実際に使っているポート）を公開し、`GET /api/hello`（認証なし）に `{"app":"auracam","v":1,"name":"...","port":8765}` を返す。
iPhone は Bonjour とサブネット探索でこれを見つける。

### A. iPhone の QR を Aura のカメラで読む

iPhone が自分で生成した認証キーを QR で表示する。

```
auracam://key?t=<token>&n=<iPhone name>
```

Aura は読み取った `t` を登録済み端末の一覧に追加する（前に登録した端末は消さない）。iPhone は見つけた Aura に `GET /api/ping` を送り続け、401 から 200 に変わったら接続する。

### B. 6 桁コード

Aura はグラスに 6 桁コードを表示する。iPhone は `POST /api/pair` に `{"pin":"123456","name":"...","port":8765}` を送り、成功すると `{"token":"...","name":"..."}` を受け取る。`token` はその端末専用に作ったキーで、一覧に追加される。間違いは 403。コードは成功のたびに変わり、5 回間違えても変わる。

### 登録済み端末

Aura は端末ごとのキーを最大 10 台まで覚える（`{token, name, addedAt, lastSeenAt}`。超えたら最後の接続がいちばん古いものから消す）。Aura の「登録済みの端末」で個別に解除、またはすべて解除できる。解除した端末がつながっていれば切断する。
以前の版の 1 つだけのキーは「以前の端末」として一覧に移し、そのキーでつないできた端末には接続時に専用のキーを `rekey` で渡し直す。

### 同時につなぐのは 1 台

新しい端末がつながると、前の端末には `{"type":"replaced","by":"<新しい端末名>"}` を送ってから切断する（CloseReason `replaced`）。切られた側は自動では取り返さず、「〇〇 が接続中」と表示する（タップで切り替え）。
`GET /api/ping` の応答に `busy`（ほかの端末がつながっているか）と `peer`（その名前）を入れる。iPhone/iPad は起動時や前面に戻ったときも `busy` なら接続せず表示だけにし、5 秒ごとに確認して空いたら自動で接続する。ペアリング直後とユーザーが切り替えを選んだときは `busy` でも接続する。

## 認証

- HTTP：`Authorization: Bearer <token>`（`/api/hello` と `/api/pair` を除く）
- WebSocket：`ws://<host>:<port>/ws?t=<token>`

## HTTP

| メソッド・パス | 方向 | 内容 |
|---|---|---|
| `GET /api/hello` | iPhone→Aura | 認証なし。Aura の検出用 |
| `POST /api/pair` | iPhone→Aura | 認証なし。6 桁コードで認証キーを取得 |
| `GET /api/ping` | iPhone→Aura | 認証キーの確認。正しければ 200（`{"ok":true,"name":"...","busy":false,"peer":"..."}`）、違えば 401。ヘッダ `X-Device-Name`（%エンコード）で端末名を送る |
| `POST /api/photo` | iPhone→Aura | 写真本体。ヘッダ：`Content-Type`（image/*）、`X-File-Name`（%エンコード）、`X-Source`（`capture` / `library` / `share` / `roll`）、`X-Asset-Id`（任意、%エンコード） |
| `POST /api/thumb` | iPhone→Aura | ライブラリのサムネイル JPEG。ヘッダ：`X-Asset-Id`、`X-Created`（epoch ms）、`X-Preview: 1`（`requestPreview` の返事のとき。一覧には足さず全画面表示に使う） |
| `GET /api/outbox/{id}` | Aura→iPhone | Aura が `offer` した写真の本体。レスポンスヘッダ `X-File-Name` |

## WebSocket

バイナリフレームは映像 1 枚。方向で中身が決まる。

- iPhone → Aura：iPhone カメラのライブプレビュー
- Aura → iPhone：Aura の画面共有（MediaProjection）

形式：`[種類 1B][フラグ 1B][送信時刻 8B][ペイロード]`

- 種類：`0` = JPEG 1 枚（フォールバック）、`1` = H.264 のアクセスユニット（Annex-B。キーフレームには SPS/PPS を前置）
- フラグ：bit0 = キーフレーム
- 送信時刻：epoch ms（ビッグエンディアン）。遅延の目安に使う（2 台の時計のずれを含む）

送信側は詰まり始めたらフレームを捨てずにビットレートを下げ、空いてきたら少しずつ戻す（適応ビットレート）。同時送信が 10 フレーム溜まったときだけ P フレームを捨て、キーフレームを出させてそこから再開する。キーフレーム間隔は 4 秒（必要なら `keyframe` で要求）。受信側は約 70 ms のバッファで等間隔に表示する。
カメラ映像はセンサーの向き（横長）のまま送り、端末の向きは `videoConfig` の `rotation`（時計回りの角度）で伝える。受信側が表示で回す。

| 経路 | H.264 | JPEG（フォールバック） |
|---|---|---|
| カメラ iPhone→Aura | 長辺 1280・30fps・約 4Mbps（VideoToolbox） | 長辺 960・最大 24fps |
| 画面共有 Aura→iPhone | 1280x800・30fps・約 6Mbps（MediaCodec に VirtualDisplay を直結） | 長辺 960・最大 25fps |

テキストフレームは JSON で、`type` で種類を区別する。

### iPhone → Aura

| type | フィールド | 意味 |
|---|---|---|
| `hello` | `name`, `app` | 接続直後に送る |
| `status` | `cameraReady`, `autoSend` | 状態通知 |
| `received` | `id` | `offer` された写真を保存した |
| `libraryDone` | `count`, `hasMore` | `listLibrary` のサムネイル送信が完了した |
| `cameraState` | 下記 | カメラの設定と使える範囲。接続時と変更時に送る |
| `videoConfig` | `codec`（h264 / jpeg）, `width`, `height`, `fps`, `rotation` | カメラ映像の形式。開始時と解像度が変わったとき |
| `keyframe` | – | 画面共有のキーフレームがほしい |
| `stats` | `stream`, `fps`, `latencyMs` | 画面共有を受信した fps と遅延（1 秒ごと、計測用） |
| `castRequest` | – | Aura の画面共有を頼む（許可ダイアログは Aura 側でしか出せないので、Aura に案内を出す） |
| `castStop` | – | 画面共有をやめる |
| `error` | `message` | エラー表示用 |

### Aura → iPhone

| type | フィールド | 意味 |
|---|---|---|
| `replaced` | `by` | ほかの端末に切り替えた。このあと切断する |
| `rekey` | `token` | この端末専用の新しい認証キー（以前の共有キーからの移行）。保存して以後これを使う |
| `shutter` | – | 撮影して `/api/photo`（source=capture）で送る |
| `preview` | `enabled` | ライブプレビューの送信オン/オフ |
| `switchCamera` | – | 前面と背面を切り替える |
| `camera` | `cameraState` の設定キーの一部、`ramp?` | カメラ設定を変える（例 `{"type":"camera","zoom":2}`、`{"type":"camera","afMode":"mf","lensPosition":0.4}`）。`ramp:false` でズームを即時に |
| `focusAt` | `x`, `y`（0〜1） | プレビュー画像上のその点にピントと露出を合わせる |
| `castState` | `active`, `width`, `height` | 画面共有の状態。接続時と変化時に送る |
| `videoConfig` | `codec`, `width`, `height`, `fps`, `rotation` | 画面共有の形式。共有開始時 |
| `keyframe` | – | カメラ映像のキーフレームがほしい |
| `videoCodec` | `codec`: `"jpeg"` | H.264 をデコードできないので JPEG で送ってほしい |
| `listLibrary` | `limit`, `before?`（epoch ms） | 新しい順にサムネイルを `/api/thumb` で送る |
| `requestAsset` | `id` | 元画像を `/api/photo`（source=library, X-Asset-Id）で送る |
| `requestPreview` | `id`, `side` | 全画面表示用に長辺 `side` px の縮小 JPEG を `/api/thumb`（X-Preview: 1）で送る。Aura には保存しない |
| `offer` | `id`, `name`, `size`, `mime` | `/api/outbox/{id}` を取得して写真ライブラリに保存し、`received` を返す |

### cameraState

```json
{
  "type": "cameraState",
  "caps": {
    "lenses": [0.5, 1, 2, 4],          // レンズ切替ボタンの表示倍率
    "zoomMin": 0.5, "zoomMax": 10,     // 表示倍率
    "evMin": -8, "evMax": 8,
    "isoMin": 32, "isoMax": 3200,
    "shutterMin": 0.00002, "shutterMax": 0.5,   // 秒
    "manualExposure": true, "manualFocus": true, "customWhiteBalance": true,
    "flash": true,
    "silent": "system" | "video"      // 静音撮影の方式（video は動画フレームから静止画を作る）
  },
  "zoom": 1, "ev": 0, "aeLock": false,
  "exposureMode": "auto" | "manual", "iso": 100, "shutter": 0.0166,
  "afMode": "caf" | "saf" | "mf", "lensPosition": 0.5,
  "wbMode": "auto" | "lock" | "daylight" | "cloudy" | "tungsten" | "fluorescent",
  "flash": "off" | "auto" | "on", "silent": false, "position": "back" | "front"
}
```

`camera` で `exposureMode:"manual"` だけを送ると、iPhone は今の自動露出の ISO とシャッターからマニュアルを始める。
