<img src="AirSignUI/Assets/AppIcon.png" width="96" alt="AirSign 应用图标">

# AirSign

AirSign 是面向 Apple Silicon Mac 的 SwiftUI 侧载工具。它通过 Xcode 的开发签名、系统钥匙串、codesign 和 devicectl，将有权使用的 iOS/iPadOS IPA 安装到已配对设备。支持 USB 和局域网，设备端无需额外客户端或 VPN。所有操作以当前 macOS 用户身份运行。

已在 iPadOS 27.3.1 上用自有 Probe 验证免费账号签发、USB 和无线安装、覆盖安装及数据保留。安装结果以设备回查的标识和版本为准。首次启动可能需要在设备上确认开发者身份。0.3.0 回归时，设备拒绝了从 Mac 发起的启动请求，原因待设备端确认。有效期延长仍待真机验证。详见 [验证记录](VALIDATION.md)。

## 准备

1. 使用 macOS 27 或更新版本、完整 Xcode 和 Swift 6.4。首次打开 Xcode，完成许可和组件安装，确保已安装 iOS 平台支持。项目使用 Xcode 27.3 和 macOS 27.3 SDK 构建。其他 Xcode 版本的 devicectl JSON 结构可能有差异。
2. 在 Xcode 的 Settings → Accounts 中登录 Apple Account。免费账号显示 Personal Team。在 Manage Certificates 中创建 Apple Development 证书。私钥由 Xcode 和系统钥匙串管理。
3. 用 USB 连接设备，解锁并确认信任 Mac。在 Xcode 的 Device Hub 中完成配对。按设备提示开启开发者模式并重启。首次启动应用时，按提示在设备的「设置 → 通用 → VPN 与设备管理」中信任自己的开发者身份。
4. 无线使用时，先完成 USB 配对，保持设备与 Mac 在同一局域网。拔线后检查 `airsign devices` 的连接类型和在线状态。显示「已锁定」时解锁设备。若持续离线，请检查 Xcode 的 Device Hub 是否能发现设备。

## 构建和安装

在项目根目录运行。Xcode 位于其他路径时修改第一行。指定 `DEVELOPER_DIR` 只影响当前终端会话。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -version
xcrun devicectl --version
swift test
swift build
.build/debug/airsign devices
swift run AirSignUI
```

### 在 Xcode 中编译

1. 打开 [AirSign.xcodeproj](AirSign.xcodeproj)。
2. 顶部选择 Scheme `AirSign` 和运行目标 `My Mac`。
3. 点击 Run（⌘R）即可编译并启动；只编译用 Build（⌘B）。

`AirSign` 是原生 macOS App Target，已配置共享 Scheme、App 图标、版本号和本地 `AirSignCore` 包。构建时会自动编译并内嵌 `AirSignAgent` 与后台服务的 LaunchAgent 配置。命令行工具 `airsign` 仍通过上面的 `swift build` 或打包脚本生成。

当前版本为 1.0.0（build 1）。Xcode 工程在 Target → General → Identity 中维护 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION`；命令行打包读取 `AirSignAgent/Packaging/Info.plist`，修改版本时两处需要同步。

制作应用包并安装到当前用户的 Applications 目录。打包脚本拒绝覆盖已有目标。默认使用本地 ad hoc 签名，适合本机使用。也可通过 `AIRSIGN_MAC_IDENTITY` 指定有效的 Mac 签名身份。

```sh
mkdir -p ~/Applications
sh AirSignAgent/Packaging/build.sh ~/Applications/AirSign.app
codesign --verify --deep --strict ~/Applications/AirSign.app
open ~/Applications/AirSign.app
export PATH="$HOME/Applications/AirSign.app/Contents/MacOS:$PATH"
airsign devices
```

如需永久使用 CLI，将上面的 PATH 设置添加到个人 shell 配置。若直接使用 `.build/debug/airsign`，请保留同目录的 `AirSignAgent` 和 `AirSign_AirSignCore.bundle`。升级或移动应用包前先停止后台服务，完成后重新启用。

## 使用

在窗口左侧选择在线设备，拖入一个 IPA 或点击工具栏的「+」。确认文件、设备和团队后安装。多个团队时填入 10 位 Team ID，多个设备时明确选择目标。右键点击设备标题可复制 UDID。应用行显示剩余有效期、到期日、上次结果和失败原因。侧栏和菜单栏提供后台续签开关。

窗口打开时，AirSign 每次检查结束后等待 12 秒再查询。Mac 唤醒、应用切回前台或按 ⌘R 时会刷新。已有查询时，多次唤醒会合并为下一次检查。安装和续签结束后也会重新查询。

AirSign 对可连接的已配对设备并行发起 `devicectl device info lockState` 只读查询，让 CoreDevice 重建无线隧道并确认锁屏状态。单台设备探测失败只影响该设备。整个列表查询失败时，窗口会清除旧的在线状态并暂停安装。设备列表刷新独立于后台续签开关。

```sh
airsign devices
airsign install app.ipa
airsign list
airsign refresh
airsign service start
airsign service stop
```

安装默认沿用原 Bundle ID。若需要映射到自己有权使用的标识，首次安装时指定 `--bundle-id`。后续导入相同原始标识的版本时自动复用该映射。已有同名应用但缺少 AirSign 记录时会拒绝覆盖。团队、原标识和目标标识冲突时需重新核对参数。

```sh
airsign install app.ipa --device "$UDID" --team "$TEAM_ID" --bundle-id org.example.myapp
airsign refresh --device "$UDID" --bundle-id org.example.myapp
```

其中 `UDID` 和 `TEAM_ID` 分别为设备标识和开发团队 ID。只有一个在线设备和一个有效团队时可以省略。未创建开发证书时可显式指定团队，让 Xcode 尝试自动创建。

### 自动签名与手动描述文件

AirSign 只构建内置的自有 Probe 工程。它向 xcodebuild 传入目标 Bundle ID、团队和设备，允许 Xcode 自动更新授权和注册设备。每个扩展需要独立的授权。该流程会使用账号配额。AirSign 检查 Apple CMS 签名、开发证书、应用标识、团队、设备、有效期和权限，再用 codesign 由内向外签名。安装前执行严格校验，安装后通过 devicectl 回查标识和版本。

若 Xcode 无法为目标签发合适的描述文件，可以用自己的 Xcode 工程配置相应能力，使用其构建产物中的 `embedded.mobileprovision`。把文件放入同一目录，按目标标识命名，例如 `org.example.myapp.mobileprovision` 和 `org.example.myapp.widget.mobileprovision`。CLI 可使用该目录进行安装或续签。

```sh
airsign install app.ipa --profiles ./profiles
airsign refresh --bundle-id org.example.myapp --profiles ./profiles
```

手动模式会记住目录路径，后续需将新签发文件放在相同位置。受限能力需要对应的开发权限。对无法匹配的权限，AirSign 会停止签名。对于需要特定能力的自有应用，优先通过原 Xcode 工程重新构建。

### 自动续签

打包版通过 SMAppService 注册用户级 LaunchAgent，独立 CLI 使用当前用户的 LaunchAgents 目录。两种方式共用一个服务名称。切换方式前，请用原来的程序停止服务。遇到来源不明的同名任务时，AirSign 会提示冲突并保留现有配置。服务按需启用，首次启动立即检查，之后每 300 秒检查一次。若系统要求授权，在「系统设置 → 通用 → 登录项与扩展」中允许 AirSign 在后台运行。

剩余有效期不足 48 小时才触发常规续签。失败的任务会记录下次重试时间，设备离线或锁定时每 5 分钟检查一次，其他失败从 5 分钟开始指数退避，最长 320 分钟。CLI、窗口与后台共用一把进程锁。Mac 休眠时任务暂停，唤醒后依据当前时间重新判断。

若升级过程中连接中断，已确认版本和待安装版本的 IPA 会分别缓存。启用后台服务后，未确认的安装可以在 48 小时窗口之外重试。重试使用待安装版本，设备回查成功后才会替换旧记录并清理旧缓存。待安装文件缺失时，需重新导入。

手动 `refresh` 会立即重新签名并覆盖安装。Xcode 可能提供相同的描述文件，此时显示「已覆盖安装，未延长有效期」。后台任务在新有效期未延长时会等待重试。所有更新使用覆盖安装。删除应用或修改标识可能导致数据丢失。

### 数据与范围

原始 IPA、SwiftData 记录和互斥锁保存在 `~/Library/Application Support/AirSign`。其中包含设备标识、团队、应用映射、安装时间、签名有效期及任务状态。AirSign 只调用 Apple 工具，Xcode 负责账号认证和开发者服务通信。OSLog 仅记录工具名、退出状态和任务结果，密码及令牌由 Xcode 管理。

IPA 仅支持一个 `Payload/*.app`、iOS arm64 主程序、常见动态库、Framework 和直接 App Extension。使用 Apple Compression 和受限 ZIP 解析器，支持存储与 DEFLATE，限制归档和解压体积各 4 GiB、20,000 个条目。拒绝路径穿越、符号链接、加密条目、ZIP64、不受支持的嵌套目标及检测到的 DRM 代码。应用兼容性还取决于最低系统版本和设备能力。

免费团队每台设备最多安装 3 个应用，最多注册 10 个 App ID 和 3 台设备，描述文件有效期为 7 天。扩展也会消耗 App ID。准确过期时间以 Apple 签发文件和证书的较早日期为准。参见 [Apple 开发者账号说明](https://developer.apple.com/help/account/basics/about-your-developer-account)。

## 自有测试 IPA

以下命令在临时目录中构建自有 Probe，并使用 ditto 打包。首次安装会请求一个 App ID 和设备注册。若该标识已被占用，可使用自己有权注册的唯一标识。运行后点击计数按钮，再执行手动续签，检查计数是否保留。

```sh
work=$(mktemp -d)
xcodebuild -project AirSignCore/Signing/Probe/Probe.xcodeproj -scheme Probe \
  -destination 'generic/platform=iOS' -derivedDataPath "$work/Derived" \
  CODE_SIGNING_ALLOWED=NO build
mkdir "$work/Payload"
ditto "$work/Derived/Build/Products/Debug-iphoneos/Probe.app" "$work/Payload/Probe.app"
ditto -c -k --norsrc --keepParent "$work/Payload" "$work/Probe.ipa"
airsign install "$work/Probe.ipa"
airsign refresh --bundle-id org.airsign.local.probe
airsign list
```

## 项目结构

- `AirSignCore/Device` 负责 devicectl JSON 解析、无线重连、设备选择和安装回查。
- `AirSignCore/Signing` 负责自有 Xcode 工程、描述文件、Mach-O 检查和签名。
- `AirSignCore/Application` 负责安全解包、原始 IPA 缓存、安装和 SwiftData。
- `AirSignCore/Scheduler` 负责续签窗口、任务状态和退避。
- `AirSignCore/Infrastructure` 负责进程、临时目录和后台注册。
- `AirSignUI/Views` 负责窗口和交互，`AirSignUI/Presentation` 管理展示状态，定义界面需要的 `AirSignBackend` 协议。GUI、CLI 和后台任务共用核心层的 `AppManager`。核心层不导入 SwiftUI，也不依赖任何客户端。
- `AirSignUI/Assets/AppIcon.png` 是唯一的图标源文件，打包时生成各尺寸的图标和资源目录。
- `Tests` 使用 Swift Testing，模拟进程和授权数据，测试无需连接设备或申请证书。
