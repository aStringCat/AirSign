# AirSign 可行性与验证记录

## 技术判断

免费 Personal Team 可以在 Xcode 中为自己的应用做真机开发测试。Apple 规定每台设备最多 3 个应用，最多 10 个 App ID、3 台注册设备，注册和描述文件有效期为 7 天。实际到期时间取自签发的描述文件。App ID、团队、设备、证书和权限必须一并匹配。带有受限能力、加密主程序或不兼容扩展的 IPA 可能无法安装。

xcodebuild 的 `-allowProvisioningUpdates` 针对自动签名的工程目标。实验使用自有的最小 iOS 工程，将目标 Bundle ID 和 Personal Team 作为构建设置，检查构建产物中的 embedded.mobileprovision。需要验证 Xcode 是否能为指定 ID 签发描述文件，以及该文件能否用于另一个同 ID 的自有应用。若自动签名失败，可在 Xcode 中手动配置目标并选择其生成的描述文件。Apple 设备最终判定签名与授权。

## 实施顺序与验收条件

1. 设备查询原型。通过 devicectl JSON 确认设备和连接方式。用自有工程在 USB 配对后测试无线安装，验证自动签名与目标描述文件、重新签名、覆盖安装和续签。
2. CLI。使用临时目录安全解包，验证目标权限和签名，再安装并回查。用 SwiftData 持久化原始 IPA、身份和结果。使用模拟进程测试故障路径。
3. 后台任务。验证 48 小时窗口、离线、退避和互斥，再用用户级 LaunchAgent 测试实际调度。真实签发和设备测试单独记录。
4. 真机核心流程通过后开发 SwiftUI 界面。检查设备选择、导入、状态显示和菜单栏。

## 0.3.0 · 架构与真机回归

使用 Xcode 27.3 (27C47)、macOS SDK 27.3 构建。最低部署版本 macOS 27.0。Debug 和 Release 配置分别通过全部 43 项 Swift Testing 测试。测试用的设备和后台服务由模拟实现提供，下表单独列出真机结果。

| 项目 | 验证结果 |
| --- | --- |
| 前后端分离 | 移除重复构造 DeviceManager 的转发层。界面通过协议接收设备和应用快照。模拟后端验证了唤醒请求合并、查询失败后清除在线状态、待授权提示和失败时清除旧的成功提示 |
| 设备探测 | 多台设备并行探测，按发现顺序展示。模拟单台设备超时、锁屏 JSON、查询响应标识不匹配。真机 CLI 和窗口均显示 iPad 局域网在线 |
| 更新与恢复 | 临时旧版 SwiftData 库自动迁移成功。实际升级后保留原 Probe 记录。模拟安装拒绝和丢失回执，重启后重试待确认的新版本。缺少新缓存时停止，避免回退到旧版本 |
| 无线安装 | 使用打包版 CLI 和现有自有测试应用，完成两轮重新签名、无线安装和设备回查。devicectl 独立确认标识为 `org.airsign.local.probe`，版本 1.0，构建号 1 |
| 数据保留 | 第一轮后未找到以前的标记，缺少本轮安装前基线，原因不明。第二轮前写入并读回 34 字节新标记，安装后再次读回，`cmp` 逐字节一致 |
| 启动 | 第二轮后两次从 Mac 启动均被设备拒绝，CoreDeviceError 10002，原因归类为 Security。该错误可能涉及签名、权限或开发者信任，仅凭错误码无法确定具体原因。待设备端确认 |
| 到期时间 | 两次均保持 2027-01-06 01:57:42 UTC。界面和 CLI 均显示「已覆盖安装，未延长有效期」。真机有效期延长仍待验证 |
| 后台服务 | 应用包通过 SMAppService 启用。launchctl 记录运行 1 次、退出码 0、间隔 300 秒。剩余有效期超过 48 小时，本次未触发续签。停止后确认已注销。同名冲突、未授权和失败路径通过模拟测试 |
| 图标与应用包 | 通过 `codesign --verify --deep --strict`。检查 32 像素图标和 macOS「关于 AirSign」窗口，图标与版本 0.3.0 (3) 显示正确 |

### 图标设计

使用内置 imagegen 生成 [白底图标](AirSignUI/Assets/AppIcon.png)，用 sips 规范为 1024 × 1024。打包时通过 actool 编译。最终生成提示词如下。

> AirSign — 白底单色极简图标。一个由两道同心圆弧和一枚圆角上行尖峰自然组成的蓝色符号，整体隐约形成字母 A。曲线柔和，轮廓清晰，线条粗细一致，端点圆润，留白宽松。扁平矢量质感，图形居中占画布 65%，纯白满版方形背景。无文字、无方框、无阴影、无立体效果、无装饰。

## 0.2.0 · 无线重连与 macOS 27 界面

在 macOS 27.3.1、Xcode 27.3 和 macOS 27.3 SDK 上构建，最低运行版本为 macOS 27.0。完整测试套件通过 31 项测试，其中新增 3 项覆盖断开后的重连、已有隧道上的解锁及失败或设备标识不匹配的查询。

| 场景 | 实测结果 |
| --- | --- |
| 旧版误报离线 | iPad 已配对且在局域网中。CoreDevice 显示 `disconnected`，同时提供 `connectdevice` 能力。旧版只读取隧道状态，未触发连接 |
| 主动重连 | `device info details` 返回 `connecting`。随后 `device info lockState` 成功，设备清单更新为 `connected`。锁屏时 `passcodeRequired=true`，解锁后为 `false` |
| 合盖复测 | 用户合盖约 20 秒再打开并解锁，USB 保持断开。新版窗口自行显示「局域网 · 在线」，无需手动刷新。未单独测量本次隧道中断时长 |
| 多设备 | 已配对的 iPhone 在不可用状态下保持离线，iPad 在线。CLI 与 SwiftUI 一致 |
| 新界面 | 核对设备切换、剩余有效期、自动续签开关、导入选择器和 Probe.ipa 安装确认表单。前台窗口显示原生红黄绿渐变按钮 |
| 打包 | 使用 actool 编译新图标，生成 Assets.car 和 AppIcon.icns。应用包通过严格签名检查 |

## 第一阶段 · 2026-12-30 真机实验

| 项目 | 结果 |
| --- | --- |
| 环境 | Apple Silicon arm64，macOS 27.3.1，Swift 6.4.4，Xcode 27.3 (27C47)，iPhoneOS SDK 27.3，devicectl 699.4 |
| 工具选择 | 默认 Command Line Tools 无 devicectl、xcodebuild。指定 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer 后工具及 SDK 可用 |
| 设备查询 | 沙箱内 CoreDeviceService 连接失败，JSON outcome=failed。在正常用户会话查询成功，设备数 0 |
| USB 配对 | 用户完成配对，SwiftUI 原型和 CLI 均识别到 iPad Air 11 英寸 M4，iPadOS 27.3.1，开发者模式开启。设备锁定时 DDI 挂载失败，解锁后可查询应用 |
| 免费账号签发 | 没有指定团队时 xcodebuild 退出码 65。通过 Xcode 创建 Apple Development 证书后，使用 Personal Team 和真机目标执行自动签名成功。Xcode 为 `org.airsign.local.probe` 生成 Apple 签名的开发描述文件 |
| 描述文件 | 通过系统 Security 检查 CMS、证书、设备、Bundle ID 和权限。签发时间为 2026-12-30 01:57:42 UTC，到期时间为 2027-01-06 01:57:42 UTC。授权包括应用标识、团队标识、调试及团队钥匙串组 |
| 本地签名 | 使用独立构建的自有 Probe IPA 验证解包、两个动态库先签、主程序后签、权限回读及 `codesign --verify --deep --strict`。另用已签名的 Xcode 产物和手动提供的真实描述文件重新签名成功 |
| USB 安装 | 真机首次安装成功，CLI 因安装 JSON 字段解析错误报告失败。通过 `device info apps` 确认应用存在，修正解析后再次覆盖安装，回查 Bundle ID 和版本 1 成功 |
| 启动 | Xcode 直接签名的版本和 AirSign 签名版本初次启动均返回安全拒绝。用户在设备上打开 Probe 后，devicectl 启动成功，用户确认计数按钮可见 |
| 数据保留 | 向 Probe 的 Documents 写入 34 字节测试文件，USB 覆盖安装后读回，`cmp` 一致 |
| 无线 | 拔掉 USB 后，devicectl 返回 `localNetwork` 和 `connected`。通过 `airsign refresh` 完成无线覆盖安装、版本回查、启动和数据回读。测试文件逐字节一致 |
| 有效期 | 两次手动续签使用了相同到期日的描述文件。确认了重新签名和覆盖安装，实际有效期延长待验证 |

## 第二阶段 · CLI 与持久化

通过完整 Xcode 工具链运行 `swift test`，最终 28 项测试通过。测试覆盖设备查询、锁屏、安装回查、异常 IPA、受保护的 Mach-O、嵌套签名顺序、权限匹配、身份选择、缓存、持久化、互斥和后台服务。模拟授权仅用于测试。

真机安装使用 devicectl 699.4、JSON 版本 6。列表读取 `result.devices`，应用查询读取 `result.apps[].bundleIdentifier` 和 `bundleVersion`，安装读取 `result.installedApplications[].bundleID`。首次安装的字段差异导致误报，修正后已在 USB 与无线连接上回归通过。新进程运行 `airsign list` 能读取上次确认时间、团队、设备、有效期和续签结果。后台任务和窗口均使用同一数据目录。

## 第三阶段 · 后台任务

独立 CLI 通过用户级 LaunchAgent 注册成功。应用包首次使用 SMAppService 时遇到 `.notFound` 初始状态，修正注册逻辑后成功。两种方式均由 launchctl 确认运行 1 次、退出码 0、间隔 300 秒。测试结束后停止服务，确认任务已注销。

模拟测试覆盖 48 小时边界、离线、指数退避、签发过期和未延长的描述文件、重新打开数据库及并发互斥。真机测试时剩余有效期超过 48 小时。后台实际延长有效期、长期运行、睡眠唤醒及离线重连后的自动安装待验证。

## 第四阶段 · SwiftUI 和打包

通过 SwiftPM 构建 GUI、CLI 和 Agent，打包脚本生成了本地签名的 AirSign.app。应用包通过 `codesign --verify --deep --strict`，内置 Probe 工程存在。检查了实际窗口、已配对设备、离线状态、到期时间和工具栏。菜单栏操作和拖放触发的完整安装待交互验证。

## 已知边界与复验

本次真机验证只覆盖自有 Probe。任意 IPA 的授权无法保证。Xcode 自动签名基于工程配置，内置 Probe 只申请基本开发能力。带受限权限的应用需要其原工程及适用授权。未知或不匹配的权限会被拒绝。扩展和 Framework 的嵌套签名有模拟测试，复杂应用、其他 iOS/iPadOS 版本及 iPhone 真机待验证。

在测试描述文件剩余不足 48 小时后，启用后台服务并保持设备可连接。检查 `airsign list` 的实际到期时间是否推后，以及设备是否能启动应用。若 Xcode 重用旧文件，观察重试状态。Apple 提醒描述文件内部结构可能变化，升级 Xcode 后应重新检查解析及设备回查。

## Apple 公开资料

- [Personal Team 限制](https://developer.apple.com/help/account/basics/about-your-developer-account)
- [支持的 iOS 能力](https://developer.apple.com/help/account/reference/supported-capabilities-ios/)
- [设备配对和局域网连接](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub)
- [开发者模式](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device/)
- [devicectl 与 JSON](https://developer.apple.com/documentation/xcode/interacting-with-devices-using-the-command-line)
- [TN3125 描述文件与权限](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)
- [SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice)
