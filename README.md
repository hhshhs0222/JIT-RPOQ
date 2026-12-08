# JIT RPOQ

iPad / iPhone 上的 **JIT 启动器**。导入配对文件后，点一下有 `get-task-allow` 权限的应用就能开 JIT；支持 iOS 26 的 RPP 配对 + LocalDevVPN 回环隧道，也支持经典配对文件。

## 它做了什么

| 能力 | 说明 |
| --- | --- |
| 配对文件导入 | 支持 `.mobiledevicepairing` / `.plist` / 粘贴 plist 文本；区分「经典配对文件」与「RPP 配对文件（iOS 26）」 |
| 配对校验 | 用 libidevice 的 `rp_pairing_file_read` 真实解析，坏文件直接报错 |
| 回环检测 | 探测 `10.7.0.1:49152`，判断 LocalDevVPN 是否已连上 |
| 应用扫描 | 通过 `installation_proxy` 读取设备上全部应用，并从 `Entitlements` 里的 `get-task-allow` 判断哪些能开 JIT |
| 一键开 JIT | 带调试启动 → debugserver `vAttach` → `D` 分离，应用获得 JIT |
| iOS 26 脚本模式 | 内置 `jit26.js`，处理 `brk #0xf00d` 的 JIT 页请求（`prepare_memory_region`） |
| 自动跳转 | `jitrpoq://enable?bundle=xxx`，应用里需要 JIT 时跳过来自动开 |
| 脚本系统 | JavaScriptCore + `send_command` / `prepare_memory_region` / `get_pid`，可导入自定义 `.js` |
| 额外功能 | 应用搜索 / 收藏 / 普通启动 / 复制跳转链接 / 实时日志 / 一键自检 |

## 使用顺序

1. 电脑用 `idevicepair` / 爱思助手 / iloader 生成配对文件，或让设备侧导出；
2. 打开 JIT RPOQ → 主页「导入配对文件」→ 选择是经典还是 RPP；
3. iOS 26：打开 **LocalDevVPN** 并连接（必须，否则 `10.7.0.1` 不可达）；
4. 「应用」页刷新 → 点目标应用 → 自动开 JIT；
5. 应用需要 JIT 时，让它打开 `jitrpoq://enable?bundle=<BundleID>`，会跳回启动器并自动开启。

## 两种配对文件

- **经典配对文件**：`idevicepair pair`、爱思、iTunes 时代留下的 `pairing record`，就是一张包含 `HostCertificate` / `HostPrivateKey` / `DeviceCertificate` / `RootCertificate` 的 plist。
- **RPP 配对文件**：iOS 17.4+/26 走 RemotePairing Protocol，同一张配对 plist 通过 RPP 隧道（`_remotepairing._tcp`，回环入口 `10.7.0.1:49152`）连到设备。iOS 26 上必须由 LocalDevVPN 建出这个回环入口。

## 技术链路

```
配对 plist ──rp_pairing_file_read──▶ RpPairingFile
        ──tunnel_create_rppairing(10.7.0.1:49152)──▶ Adapter + RSD Handshake
        ├─ heartbeat_connect_rsd  (调试心跳保活)
        ├─ remote_server_connect_rsd ─ process_control_launch_app(start_suspended)
        └─ debug_proxy_connect_rsd ─ vAttach / QStartNoAckMode
                                   └─ 脚本模式：brk #0xf00d 循环 + prepare_memory_region
```

JIT 的本质：应用以「被调试」状态启动并挂上 debugserver，`get-task-allow` 生效，进程拿到可执行内存权限；随后 detach，应用继续跑，JIT 保留。

## 云打包（GitHub Actions）

推送到 `main` 或手动触发 `Build JIT RPOQ`，runner 会：

1. `brew install xcodegen` → `xcodegen generate`
2. `xcodebuild -sdk iphoneos CODE_SIGNING_ALLOWED=NO` 编译未签名 arm64 包
3. 打成 `JITRPOQ-unsigned.ipa` 并上传 artifact；同时按 `project.yml` 的版本号自动创建 / 更新对应 Release 并附上安装包

下载后用你自己的证书（全能签 / 小白签 / 个人证书）签名安装即可。

## 给其他 JIT 启动器用

- **配对文件导出**：主页「导出配对文件（给其他启动器用）」会把配对文件复制到「文件」App › 我的 iPhone › JIT RPOQ › Export › `JITRPOQ-pairing.plist`，StikDebug、SideStore 等启动器可以直接导入。
- **URL Scheme 互调**：其他启动器可以 `open jitrpoq://enable?bundle=<BundleID>` 让 JIT RPOQ 接管这次开启（`jitrpoq://launch?bundle=` 普通启动，`jitrpoq://auto` 回到自动模式）。
- **应用主动申请 JIT**：见下一节，任意应用一条链接就能请求开启，并带回跳。
- **批量开启**：应用页点「选择」勾选多个带 `get-task-allow` 的应用，底部「一键开 JIT」会逐个启动并附加。
- **一键补齐配置**：主页一次完成配对校验 → VPN 探测 → 应用列表 → 图标预载。
- **一键生成配对文件（iOS 27）**：本机广播 `_remotepairing-pairable-host._tcp`，在设置 › 开发者模式里点「Pair with JIT RPOQ」+ 输入配对码，配对文件直接就位并自动导入。

## 应用主动申请 JIT

任何应用都可以在需要 JIT 时直接跳转到本启动器，本启动器弹出申请面板，显示是哪个应用、是否需要脚本，走完进度后自动跳回原应用，并让 JIT 会话持续保持。

链接格式：

```
jitrpoq://enable?bundle=<BundleID>&name=<应用名>&from=<调用方>&back=<回跳地址>
```

| 参数 | 说明 |
| --- | --- |
| `bundle` | 目标应用 Bundle ID，必填。只允许字母、数字、`.`、`-`、`_` |
| `name` | 面板上显示的应用名 |
| `from` | 调用方名字，面板显示为「xxx 申请开启 JIT」 |
| `script` | 内联 JS 脚本，需要 URL 编码 |
| `script64` | 内联 JS 脚本，Base64 编码，推荐用这个避免特殊字符被截断 |
| `scriptname` | 使用启动器内置脚本，目前支持 `jit26` |
| `require_script=1` | 强制走脚本模式，不走调试附加 |
| `back` | 完成后回跳的完整地址，一般是调用方自己的 scheme |
| `auto=0` | 不自动回跳，停在完成界面 |

执行阶段（面板上按顺序打勾）：

1. 配对与隧道：校验配对文件、探测 `10.7.0.1` 回环
2. 启动应用：`process_control_launch_app` 带调试启动目标
3. 附加 JIT：`debug_proxy` 建立 `vAttach`，标记可执行区域
4. 运行脚本：需要脚本的应用在此处由 `jit26.js` 接管 `brk #0xf00d`
5. 保持会话：`BackgroundKeepAlive` 起 20 秒续期的后台任务与静音音轨，防止会话被系统回收

完成后如果没有 `back`，本启动器会用隧道把目标应用重新拉到前台。会话在目标应用退出时自动结束。

示例（Objective-C / Swift）：

```swift
let bundle = Bundle.main.bundleIdentifier ?? ""
let back = "mygame://jit-done".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
let url = URL(string: "jitrpoq://enable?bundle=\(bundle)&name=我的游戏&from=我的游戏&back=\(back)")!
UIApplication.shared.open(url)
```

调用方需要在自己的 `Info.plist` 里声明 `mygame` 这个 scheme，才能接住回跳。

## 协议与实现边界

本项目只用公开的协议事实与系统接口，不复制任何第三方启动器的实现：

- **配对**：iOS 17.4+ 的 RemotePairing Protocol（Bonjour 服务 `_remotepairing._tcp`、回环入口 `10.7.0.1:49152`）；iOS 27 的本机配对广播 `_remotepairing-pairable-host._tcp`，由 `pairable_host_prepare` / `pairable_host_accept_fd` / `rp_pairing_file_write` 完成。
- **隧道与进程控制**：`remote_server_connect_rsd` + `process_control_launch_app`（带调试启动）、`debug_proxy_connect_rsd` + `vAttach` / `D` 分离。
- **JIT 页**：iOS 26 起由内置 `jit26.js` 在 `brk #0xf00d` 处接管，配合 `prepare_memory_region` 标记可执行区域。
- **第三方代码**：只有 `idevice`（MIT，静态库 `libidevice_ffi.a`，内部静态链接 libplist LGPL-2.1），详见 `THIRD_PARTY_NOTICES.md`。Swift 源码、`jit26.js`、界面与图标均为本项目原创。
- **签名**：仓库只产出未签名 IPA，签名与安装由使用者用自己的证书完成。

## 许可证

本项目使用 **MIT License**，见 [`LICENSE`](LICENSE)。第三方组件许可见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

欢迎 Issue / PR：fork 后改代码推 `main`，GitHub Actions 会自动出未签名 IPA。

## 目录

```
JITRPOQ/
├── App/RootView.swift           # 入口 + TabView + URL Scheme
├── Core/JITEngine.swift         # RPP 隧道、应用扫描、开 JIT
├── Core/JITScriptRunner.swift   # JavaScriptCore 桥 + JIT 页写入
├── Core/AppModel.swift          # 状态、配对、自动开启
├── Views/                       # 主页 / 应用 / 脚本 / 日志
├── Resources/jit26.js           # 内置 iOS 26 JIT 脚本
└── idevice/                     # libidevice FFI（arm64 静态库 + 头 + modulemap）
```
