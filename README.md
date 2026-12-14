# 映匣 Yingxia · iOS

映匣的独立 iOS 源码，面向 iPhone / iPad，最低 iOS 16.2。当前快照为 **1.8.13 / build13**，于 **2026-12-09** 从对应 build13 的维护源码更新。

保留 Python、Node、QuickJS、FFmpeg、KSPlayer、原盘读取和离线语音字幕；iOS 不执行 JVM、JAR 或 DEX。此次同步涵盖 build06 之后的播放器、画中画、缓存与跳转、搜索与订阅、阅读与备份等源码更新，并包含完整 ASS 字幕渲染、FSRCNN ×2 画质增强资源、Telegram 运行模块和新的 Python 网络模块。

## 源码内容

- `App/`：SwiftUI 界面、播放器、应用资源和 iOS 原生桥。
- `Sources/`：媒体、订阅、搜索、脚本运行、弹幕、阅读及原生播放器接口。
- `Runtime/`：Python / Node / JavaScript 宿主及其随包运行模块。
- `Vendor/`：本地适配、固定版本信息、补丁、模型资源、许可证及依赖下载清单。
- `Config/`、`Packages/`：iOS 配置、资源和 Swift Package 入口。
- `Scripts/`：依赖准备、iOS 工程生成、IPA 构建及包体完整性校验。
- `Services/`、`website/`：可选服务和介绍网站；服务部署不参与 iOS IPA 编译，`website/public/releases.json` 是应用使用的资源。
- `SOURCE-MANIFEST.json`：导出文件清单、大小、SHA-256 与相对链接。

目录不包含 `Docs/`、开发测试脚本与说明、测试数据、QA 启动参数、模拟器探针、本机缓存、已编译 App、签名证书或个人账号配置。构建所需的第三方许可证、来源说明和包体校验保留。大型依赖归档通过固定下载清单准备，此目录不是完整的离线依赖包。

## 编译环境

- macOS，完整安装并选中的 Xcode；维护环境为 **Xcode 16.1 / Swift 6.0.2 / iPhoneOS SDK 18.1**。
- Python 3.10 或以上、Git、curl、XcodeGen、ripgrep、pkg-config、patch。
- Python 原生扩展使用 CPython 3.14 构建工具；依赖脚本准备固定版本 Rust、Meson 和 Ninja。

使用 Homebrew 可安装命令行依赖：

```sh
brew install python xcodegen ripgrep pkgconf
```

`XCODEGEN` 可指向自定义 XcodeGen 可执行文件，`HOST_PYTHON` 可指向 CPython 3.14。

## 准备依赖

第三方归档以固定 URL 和 SHA-256 记录在 `Vendor/dependency-downloads.json`，准备后写入 Git 忽略的目录。FFmpeg、dav1d、CPython、NodeMobile 的固定版本与校验信息在对应构建脚本中；LibASS 的固定源码修订与许可证校验在 `Vendor/LibASS/dependencies.json` 中。

AV3A 参考实现按独立许可准备。此源码目录保留本地适配、来源清单及 UWA 条款，未附带参考源码和其中的模型。按 `Vendor/AV3A/UPSTREAM.md` 取得清单指定的归档，准备工具会逐文件核对 SHA-256。

在项目根目录执行：

```sh
python3 Scripts/prepare-ios-dependencies.py --av3a-archive /path/to/av3a-pinned-source.tar.gz
```

该命令准备原生源码归档、Python、NodeMobile、原盘库、FFmpeg、LibASS、离线语音库及 Swift Package 缓存，并生成 `Yingxia-iOS.xcodeproj`。依赖已齐备时可不带 `--av3a-archive`。

FSRCNN 原始权重、转换后的 Core ML 资源及许可证随源码保留，普通 IPA 编译由 Xcode 编译模型。只有重新转换模型时才需要 `Scripts/convert-native-video-model.py` 所列的 Python 工具。Telegram 的随包模块、固定 npm 锁和许可证同样保留，普通 IPA 编译无需重新生成该模块。

本次导出未在全新机器上重新下载和编译全部依赖。准备脚本会在缺少工具、下载失败或哈希不匹配时停止。

## 构建 IPA

```sh
python3 Scripts/build-ios-ipa.py --check --build-number 13
python3 Scripts/build-ios-ipa.py --build-number 13
```

构建目标为 `TVBox-iOS`，Release，`generic/platform=iOS`，arm64，iPhone/iPad，最低 iOS 16.2。`--check` 仅检查已准备的依赖和构建命令；并行度可用 `--jobs 4` 调整。

首次构建不指定 `--build-number` 时采用本快照的构建号 13；已有最新交付记录时，在记录的构建号基础上递增。输出为未签名 IPA：

```text
artifacts/latest/Yingxia-1.8.13-build13-iOS16.2-NoJava-unsigned.ipa
```

只有归档、源码一致性、原生依赖、部署信息、Java 排除、运行脚本、图标、ZIP 和校验和检查通过后，才更新 `artifacts/latest/`。包体检查不能替代真实设备的播放与运行验证；安装需要自行签名。

工程文件和依赖缓存由本机生成。保留 `Package.resolved`，通过脚本生成工程即可；构建工具能从普通源码目录读取输入，不依赖父目录或既有 Git 历史。

## 凭据与可选服务

用户自行添加订阅与弹幕 API。官方 Dandanplay API 如需应用凭据，在仓库外创建包含 `appId` 和 `appSecret` 的 JSON，再通过环境变量 `DANDANPLAY_CONFIG` 指向它；未提供时不嵌入凭据。

`Services/` 和 `website/` 的部署配置保留占位值，部署前按各自 README 配置自己的资源、域名和凭据。个人配置、密钥、签名材料及生成的运行数据不应提交到仓库。

## 许可证

本地版本基于 [jo32/tvbox-silicon](https://github.com/jo32/tvbox-silicon)，项目许可见 [LICENSE](LICENSE)。当前维护范围为独立版本，不自动同步应用上游。

第三方组件分别遵循原始许可。保留 `Vendor/*/LICENSE*`、`Vendor/*/licenses/`、`Vendor/*/UPSTREAM.md` 及应用资源中的第三方许可文本；FSRCNN 使用 Apache-2.0，AV3A/UWA 和部分可下载语音模型有独立条款。当前 FFmpeg 组合带有 GPL/nonfree 标记，各依赖的授权以各自许可为准。
