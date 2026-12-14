# AuraCam Link：iPhone のカメラを XREAL Aura で使う

iPhone で撮った写真がその場で XREAL Aura に入り、Aura からシャッターも押せるアプリです。
iPhone・iPad アプリと Aura（Android XR）アプリの 2 つで構成されています（どちらも名前は「AuraCam Link」）。

> **カメラ側は今のところ iPhone / iPad だけです。Android スマホのカメラ用アプリはまだ用意していません。**<br>
> The camera side is iPhone / iPad only for now. There is no app for Android phones yet.

## 必要なもの / Requirements

| | 日本語 | English |
|---|---|---|
| **Aura 側** | [Releases](https://github.com/haiatto/AuraCam-Link/releases) の `AuraCam-Link-v0.1.0.apk` を入れるだけ（`adb install` など）。ビルド不要 | Install `AuraCam-Link-v0.1.0.apk` from [Releases](https://github.com/haiatto/AuraCam-Link/releases) (`adb install`, etc.). No build needed |
| **iPhone / iPad 側** | ビルド済みのアプリはありません。Mac の Xcode と自分の Apple ID でソースからビルドして入れます。無料の Apple ID だと 7 日ごとに入れ直し、有料の Apple Developer 登録なら 1 年もちます | No prebuilt app. Build from source on a Mac with Xcode and your own Apple ID. A free Apple ID needs reinstalling every 7 days; a paid Apple Developer membership lasts 1 year |

おすすめの順番：まず Aura に APK を入れて試し、そのうえで iPhone アプリをビルドするか決めてください。<br>
Suggested flow: try the Aura APK first, then decide whether to build the iOS app.

![しくみ：iPhone と Aura が同じネットワークの中で直接つながる](docs/images/architecture.png)

## スクリーンショット / Screenshots

画面の写真はすべてアプリが描いたサンプル画像です（デモモードで撮影）。<br>
All photos in these screenshots are generated sample images (captured in demo mode).

### Aura

| カメラ映像と操作 / Live preview & controls | まとめて選んで送る / Select & send |
|---|---|
| ![Aura のメイン画面](docs/images/aura-main.png) | ![選択モード](docs/images/aura-select.png) |
| **全画面で左右に切り替え / Full-screen viewer** | **iPhone の写真を取り込む / Import from iPhone** |
| ![全画面表示](docs/images/aura-viewer.png) | ![iPhone の写真](docs/images/aura-iphone-photos.png) |

### iPhone

| カメラ / Camera | ペアリング / Pairing | 設定 / Settings |
|---|---|---|
| ![iPhone のカメラ画面](docs/images/iphone-camera.png) | ![ペアリング画面](docs/images/iphone-pairing.png) | ![設定画面](docs/images/iphone-settings.png) |


## できること（v0.1）

| 機能 | 操作 |
|---|---|
| ペアリング（A：QR） | iPhone の AuraCam Link が QR（認証キー）を表示 → Aura の「QR を読み取る」でグラスのカメラから読み取り |
| ペアリング（B：コード） | Aura のグラスに表示される 6 桁コードを iPhone に入力（Aura のカメラが使えない場合） |
| 自動検出 | iPhone が Bonjour とサブネット探索で同じネットワーク上の Aura を自動で見つける。IP の入力は不要 |
| 撮影 → Aura に自動取り込み | iPhone の AuraCam Link でシャッターを押すと、iPhone の写真ライブラリに保存しつつ Aura に送信 |
| Aura からシャッター | Aura の白い丸ボタン。iPhone 側で撮影され、すぐ Aura に入ります |
| ライブプレビュー | iPhone のカメラ映像を Aura にリアルタイム表示（オン/オフ切替可） |
| カメラ切替 | Aura からも iPhone からも前面/背面を切替 |
| iPhone の写真を Aura に取り込む | ① Aura の「iPhone の写真」タブで一覧 → タップ（または全部取り込む）<br>② iPhone 左下のボタンで写真を選んで送信 |
| 標準カメラで撮った写真も送る | 設定でオンにすると、iPhone 標準カメラで撮って AuraCam Link に戻ったとき、その間の写真を自動で Aura へ |
| Aura の写真を iPhone に送る | Aura の「Aura の写真」タブ →「iPhone へ送る」で選択。iPhone の写真ライブラリに保存されます |

動画は今回は対象外です（後述の「次のステップ」参照）。

## 使い方

1. iPhone のテザリング（または同じ Wi-Fi）に Aura をつなぐ
2. Aura で **AuraCam Link** を起動 → ペアリング画面（6 桁コードと「QR を読み取る」ボタン）が出る
3. iPhone で **AuraCam Link** を起動 → ペアリング画面に QR が出る
4. どちらかで接続
   - A：Aura で「QR を読み取る」を押し、iPhone の QR をグラス越しに見る
   - B：Aura に見えている 6 桁コードを iPhone に入力して「接続」
5. つながると Aura にプレビューが出ます。あとは iPhone でも Aura でもシャッターを押すだけ

2 回目以降は iPhone が前回の接続先を覚えていて、アプリを開くと自動で再接続します。
Aura は端末ごとにキーを覚えるので、iPhone と iPad など複数台（最大 10 台）をそれぞれ一度ペアリングしておけば、毎回ペアリングし直す必要はありません。同時につなげるのは 1 台で、ほかの端末が使っている間は「〇〇 が接続中（タップで切替）」と表示されます（勝手に奪い合いません）。空くと自動でつながります。
Aura の「登録済みの端末」から、端末ごとに解除・すべて解除ができます（解除した端末は再度ペアリングが必要）。

## ビルド方法

### Aura アプリ（`aura-android/`）

ビルド済みの APK は [Releases](https://github.com/haiatto/AuraCam-Link/releases) にあります（`adb install AuraCam-Link-v*.apk` か、Aura のファイルアプリから入れる）。自分でビルドする場合：

- Android Studio（最新版）で `aura-android` フォルダを開く → Gradle Sync
- Aura を USB（または Wi-Fi デバッグ）で接続して ▶ Run
- 構成：AGP 9.5 / Kotlin 2.4 / Compose BOM 2026.12 / Ktor 3.6（サーバー）/ Coil 3 / ZXing
- 普通の Android アプリなので、Android スマホやエミュレーターでも動作確認できます（Android 10 以上）
- README のスクリーンショットはデモモードで撮っています（本物の写真・端末名・アドレスを出さない。debug ビルドのみ）。Aura は `Demo.kt`、iPhone は `Demo.swift`（シミュレーターで起動引数 `-demo`）の説明を参照
- リリース版に署名するときは `aura-android/keystore.properties`（`storeFile` / `storePassword` / `keyAlias` / `keyPassword`、git には入れない）を置いて `./gradlew assembleRelease`。無ければ署名なしの APK になります
- 自分でビルドした debug 版とリリース版は署名が違うので、入れ替えるときはアンインストールが必要です（Aura に保存した写真やペアリングの登録が消えます）

> バージョンは 2026 年 12 月時点の最新安定版に合わせています。Sync で警告が出たら Android Studio の提案どおり上げてください。

### iPhone アプリ（`iphone-ios/`）

Xcode プロジェクトは [XcodeGen](https://github.com/yonaskolb/XcodeGen) で生成します。

```bash
brew install xcodegen
cd iphone-ios
cp Config/Local.xcconfig.example Config/Local.xcconfig   # 自分の Team ID とバンドル ID を書く
xcodegen          # AuraCam.xcodeproj ができる
open AuraCam.xcodeproj
```

- `Config/Local.xcconfig` に自分の Apple Developer の Team ID（`DEVELOPMENT_TEAM`）と、他と被らないバンドル ID（`AURACAM_BUNDLE_ID`、例: `com.yourname.auracamlink`）を書く。このファイルは git に入りません
- iPhone 実機を選んで ▶ Run（カメラを使うのでシミュレーター不可）。iOS 17 以上

初回起動時にカメラ・写真・**ローカルネットワーク**の許可を求められます。ローカルネットワークを許可しないと Aura に接続できません（設定 › プライバシー › ローカルネットワーク で後から変更可）。

## しくみ・セキュリティ

- Aura 側がサーバー（ポート 8765）、iPhone 側がクライアント
- iPhone の QR の中身：`auracam://key?t=<認証キー>&n=<iPhone名>`。Aura はこのキーを登録済み端末の一覧に加え、一覧にあるキーを持つ端末だけを受け付けます（6 桁コードの場合は Aura がその端末専用のキーを作って渡します）
- 6 桁コードは使い捨て（成功すると変わる）。5 回間違えるとコードが変わります
- iPhone は Bonjour（`_auracam._tcp`）とサブネット探索（テザリング / Wi-Fi、/24 まで）で Aura を見つけ、`/api/ping` でキーを確認してから接続します
- 認証キーは 144bit のランダム値。HTTP は `Authorization: Bearer`、WebSocket は `?t=` で照合し、一致しない接続は拒否します
- 通信は LAN 内の平文 HTTP です。自宅やテザリングなど信頼できるネットワークで使ってください（TLS 化は将来の課題）
- 詳細なメッセージ仕様は [PROTOCOL.md](PROTOCOL.md)

## ファイル構成

```
aura-android/app/src/main/java/dev/auracam/aura/
  AuraServer.kt       HTTP/WebSocket サーバー、認証、iPhone へのコマンド送信
  MainViewModel.kt    画面の状態とイベント処理
  AuraCamScreen.kt    Compose UI（プレビュー・シャッター・QR・ギャラリー）
  QrScanner.kt        CameraX + ZXing で iPhone の QR を読み取る
  Pairing.kt          IP 列挙
  PhotoStore.kt       Pictures/AuraCam への保存と一覧
iphone-ios/AuraCam/
  AuraCamApp.swift    エントリ
  AppModel.swift      全体ロジック（撮影→送信、Aura からの命令処理）
  AuraConnection.swift  WebSocket / HTTP クライアント、自動再接続
  CameraController.swift  AVFoundation カメラ、プレビュー用フレーム生成
  PhotoLibraryService.swift  写真ライブラリの読み書き、HEIC→JPEG 変換
  ContentView.swift   カメラ画面と設定画面
  PairingView.swift   ペアリング画面（QR 表示・6 桁コード入力）
  AuraDiscovery.swift Bonjour / サブネット探索で Aura を見つける
```

## 既知の制限と次のステップ

- Aura のアプリから外向きカメラが使えるかは端末次第です。「QR を読み取る」でカメラが使えないと表示されたら 6 桁コードで接続してください

- **iPhone アプリは前面に出ている間だけ動作**します（iOS の制約でバックグラウンドではカメラ・常時通信ができません）
- 標準カメラ連携は「AuraCam Link に戻ったときに送る」方式です（iOS では他アプリの撮影を即時に検知できないため）
- Aura アプリを再インストールすると、以前保存した写真は一覧に出なくなります（ファイルは `Pictures/AuraCam` に残ります）
- 次のステップ候補
  - 動画撮影と転送（HTTP の分割アップロードで実装予定）
  - Aura 側を Jetpack XR（SceneCore）の空間パネルにして、プレビューを大きく浮かせる
  - ズーム・露出などのリモート操作
  - TLS による暗号化

## ライセンス

[MIT License](LICENSE)

使っているライブラリ（AndroidX / Jetpack Compose / CameraX、Ktor、Coil、ZXing、Kotlin）はすべて Apache License 2.0 です。iPhone アプリは Apple の標準フレームワークだけを使っています。

XREAL・Aura・iPhone・iPad は各社の商標です。このプロジェクトは XREAL および Apple とは関係のない個人の非公式プロジェクトです。
