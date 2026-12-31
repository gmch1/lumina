<div align="center">

<img src="docs/images/hero-showcase.jpg" alt="Lumina — Native Apple Silicon NAS Media Center & 4K Video Player" width="100%" />

# Lumina

**专为 Apple Silicon Mac 打造的原生 NAS 影院与 4K 播放器**  
**不挂载访达 · 零 SSD 写入 · 进度条秒出预览 · 一键把 Mac 变成全家都能看的局域网影院**

[![Platform](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-0A84FF?style=flat-square&logo=apple)](https://github.com/gmch1/lumina)
[![Swift](https://img.shields.io/badge/Swift-5%20Native-F05138?style=flat-square&logo=swift)](https://github.com/gmch1/lumina)
[![Protocols](https://img.shields.io/badge/NAS-SMB3%20%7C%20WebDAV%20%7C%20NFS%20%7C%20FTPS-22C55E?style=flat-square)](https://github.com/gmch1/lumina)
[![Zero SSD Write](https://img.shields.io/badge/Transcode-RAM%20Only%20(0%20SSD%20Writes)-8B5CF6?style=flat-square)](https://github.com/gmch1/lumina)

[为什么做 Lumina](#-为什么做-lumina说人话版) · [核心亮点](#-核心亮点一览) · [和常见播放器对比](#-和-infuse--iina--jellyfin-对比差在哪) · [底层为什么这么快](#-底层为什么这么快) · [快速上手](#-3-步安装运行) · [English Summary](#-english-summary)

</div>

---

## 💬 为什么做 Lumina？（说人话版）

如果你有一台 **M 系列 Mac** 和一台 **NAS（群晖 / 飞牛 / 威联通 / 极空间 / 自建 Linux 等）**，平时看片大概率踩过这些坑：

- **用访达挂 SMB 看片很折磨**：Mac 合盖休眠再打开经常断连卡死，访达转半天菊花，桌面还挂一堆网络磁盘图标。
- **装 Jellyfin / Emby / Plex 太重了**：只是家里看看片，还得在 NAS 上折腾 Docker、映射目录、配核显硬解权限，转码时还会疯狂读写硬盘切片。
- **单机播放器（比如 IINA）缺“影院感”**：每次得手动翻文件夹找视频，没有海报墙、没有剧集自动归类、没有跨设备续播，也没有隐私隔离。
- **收费播放器（比如 Infuse）订阅贵，且只能在苹果生态里看**：家里如果还有一台 Windows 电脑或安卓手机，就没法一起用。

**Lumina 想做的事情很简单**：  
**在 Mac 上像 IINA 一样点开即用，像 Infuse 一样不挂载直连 NAS、有海报墙，同时一键开关就能变身局域网里的 Jellyfin，让家里任何设备打开浏览器就能直接看。**

---

## ✨ 核心亮点一览

<p align="center">
  <img src="docs/images/features-overview.jpg" alt="Lumina Four Core Features: Zero-Mount NAS, Instant Seek & Preview, Isolated Private Space, Built-in LAN Web Server" width="100%" />
</p>

### 1. 🔌 全协议直连 NAS，彻底告别访达挂载
- 原生内置 **SMB2/3、WebDAV (HTTP/HTTPS)、NFS (v3/v4)、FTPS/FTP** 与本地磁盘读取引擎，直接和 NAS 握手拉流，**访达里不挂载任何虚拟盘**。
- 支持局域网自动发现（Bonjour）与粘贴链接自动解析，合盖休眠自动释放连接，唤醒不卡死。

### 2. ⚡ 进度条悬停秒出图，点哪跳哪不转圈
- **进程内直解关键帧（CLibAV）**：跳过传统反复起停 `ffmpeg` 子进程的开销，单张预览图仅需 **30–80ms**；播放时后台静默预热 48 个全片节点放进内存，鼠标扫过进度条几乎 **0ms 出图**。
- **点击跳转 0ms 响应**：局域网拖拽或点击进度条立刻触发跳转，SMB 首块直接拉取 1 MB 吃下完整 4K 关键帧，配合“先模糊过渡帧、后清晰正片”的视觉衔接，告别黑屏干等。
- **自动识别“没下完的 BT 文件”**：自动检测 qBittorrent 等下载器产生的临时后缀与稀疏预分配空洞，在卡片和对应文件夹上标出“下载中”，避免点开报错。

### 3. 🧠 4K 硬解 + 内存管道转码，零 SSD 写放大
- Mac 端基于 `libmpv` + Apple `VideoToolbox` 原生硬解，通吃 4K HEVC / AV1 / HDR、DTS / EAC3 / AAC 及 ASS / SRT / PGS 字幕；遇到奇葩封装自动三段静默自愈（硬解 → 软解 → 兼容流），不弹一堆看不懂的技术报错吓唬人。
- **保护 Mac 昂贵的板载 SSD**：需要降码率、修复异常时间轴，或给浏览器转码时，全程走 **纯内存管道（上限 512 MB 滚动窗口）**，**0 字节落地写盘**；跳回已缓冲区间 0ms 原地秒跳。
- **自动修复 B 帧时间轴错位视频**：自动检测缺少 `ctts` 表的异常 MP4/MOV（常见于部分录屏或二次封装片源），播放时静默修复卡顿掉帧，无需手动折腾。

### 4. 🌐 一键开启局域网网页影院（Windows / iPad / 手机都能看）
- 在 Mac 上打开 **设置 → 网页服务**，开启服务后，用同一局域网内的电脑、平板或手机扫码或在浏览器输入显示的地址。
- 网页端完整对齐 Jellyfin 风格：支持海报墙、文件夹/平铺双视图、4K HEVC 浏览器无损直通/零重编码封装（`<1% CPU`）、Apple Silicon 实时硬转码、外挂字幕自动转 WebVTT、手机端双指/触摸拖动预览，且进度与 Mac 端实时同步。
- 开启 **“接通电源时保持唤醒”** 后，接电且未启用低电量模式时可维持局域网服务。系统睡眠时暂停服务，唤醒后自动恢复。

### 5. 🔐 真正独立隔离的“隐私空间”
- 点界面上的钥匙图标，输入 **4 位数字密码** 即可进入独立隐私空间（自带错误次数冷却保护），Mac 端与局域网网页版均完整支持。
- **物理与逻辑双重隔离**：独立加密数据库、独立 AES-256-GCM 加密封面、独立内存缓存、独立凭据库；**零控制台日志**、退出或锁定时毫秒级销毁内存密钥与所有临时缓存、断开所有隐私网络会话。
- 支持在隐私空间外直接一键清理播放记录，方便安心使用。

### 6. 🎬 智能媒体库分类 + 字幕匹配 + 内置控制台
- **4 种媒体库分类**：混合影视 / 电影 / 电视剧 / **家庭视频与照片**。影视库自动识别中英文片名、合并季和集、智能挑选最清晰关键帧做封面；家庭视频与照片**严格不联网**，直接按拍摄时间轴展示，竖屏手机视频自动纠正方向，支持原图灯箱。
- **智能字幕**：自动扫描同目录及 `Subs/`、`字幕/` 子目录，GBK/GB18030/UTF-16 自动转 UTF-8 防乱码；支持 OpenSubtitles（64KB MovieHash 精准匹配）与伪射手在线搜字幕。
- **内置资源与任务控制台**：应用内随时查看内存占用、实时下载吞吐、媒体信息更新和转码任务，支持一键释放缓存与清理孤儿缩略图。

---

## 🆚 和 Infuse / IINA / Jellyfin 对比，差在哪？

不吹不黑，按日常真实使用体验做一张横评表，帮你一眼判断 Lumina 适不适合你：

| 对比维度 | **Lumina** | **Infuse** | **IINA** | **Jellyfin / Emby / Plex** |
| :--- | :---: | :---: | :---: | :---: |
| **定位** | Mac 原生影院 + 一键局域网网页服 | 苹果生态商业海报墙播放器 | 轻量级本地单机播放器 | 重型 C/S 架构流媒体服务端 |
| **费用与开源** | **完全免费 · 开源** | 订阅 / 买断收费 | 免费开源 | 开源免费（部分硬解/客户端收费） |
| **上手门槛** | **极低（打开填 NAS 地址即看）** | 低 | 极低 | 较高（需 Docker/服务端/权限配置） |
| **NAS 直连（免访达挂载）** | **支持（SMB3 / WebDAV / NFS / FTPS）** | 支持 | ❌ 需先在访达手动挂载 | 依赖服务端本地挂载或扫盘 |
| **海报墙 / 剧集聚合 / 文件夹模式** | **全部内置（平铺 & 文件夹随时切）** | 优秀（偏在线元数据） | ❌ 无媒体库管理 | 完整 |
| **进度条悬停预览速度** | **极快（进程内直解 + 48 点内存预热，0 SSD 写）** | 较快 | ❌ 无（依赖文件本身） | 需提前生成大量 BIF/图集占硬盘 |
| **实时转码是否伤 SSD** | **零写入（纯内存管道流）** | 仅客户端直解，不提供服务端转码 | 无转码服务 | 默认写硬盘临时切片（需手配内存盘） |
| **Windows / 安卓 / iPad 同享** | **一键开网页端，浏览器直接看** | ❌ 仅限 Apple 生态 | ❌ 仅限 macOS | 支持（多端 App + 网页） |
| **内置加密隐私空间** | **独立加密库 + 4 位密码 + 零日志** | ❌ 无原生隔离 | ❌ 无 | 需建独立账号与权限隔离 |
| **BT 未下完文件防误点** | **自动识别并标“下载中”** | ❌ 易点开报错 | ❌ 易点开报错 | ❌ 易扫出残缺条目 |
| **适合谁？** | **Mac + NAS 家庭用户，追求省心、快、护硬盘、全屋浏览器能看** | 全家桶 Apple TV + iOS 重度用户 | 临时双击打开单个本地视频 | 需要公网外网访问、多用户分权的重度玩家 |

> **坦诚说一句边界**：Lumina 专为 **Apple Silicon Mac + 家庭局域网** 场景打磨，不做公网穿透，也不做复杂的多租户企业权限系统；如果你正好有一台 M 系列 Mac 和一台 NAS，想在家里获得最丝滑的看片体验，它就是为你做的。

---

## ⚙️ 底层为什么这么快？

<p align="center">
  <img src="docs/images/architecture-pipeline.jpg" alt="Lumina Architecture: Zero-Mount User-Space I/O, In-Process CLibAV Preview, RAM-Only Transcode Pipe, and VideoToolbox 4K Decode" width="100%" />
</p>

[媒体协议架构与改造计划](docs/protocol-architecture.md) 记录了各协议的读取方式、下载状态误判原因、扫描与删除保护，以及跨端验收清单。
[三端控件与布局约定](docs/interface-controls.md) 说明按钮尺寸、播放器布局与界面验收方式。

- **局域网读取**：SMB 和 NFS 的分片读取最多各有 8 个请求在途。SMB 使用自适应预读，空闲句柄复用期限为 25 秒。WebDAV 复用 URLSession，FTP 与 FTPS 顺序播放使用连续传输。
- **进程内 `CLibAV` 抽帧引擎**：直接链接 Homebrew `libavformat / libavcodec / libswscale`，一次解析 MKV Cues / MP4 `moov` 索引常驻内存，跳帧解码直走 `CGImageDestination` 硬件 JPEG 编码，彻底摆脱频繁 `fork/exec` 外部进程。
- **缩略图 RAM 缓存 + ETag 304**：Web 端 `/api/thumb/:id` 命中纯内存字节缓存 0ms 返回并支持 `304 Not Modified`，冷读与隐私 AES-GCM 解密全部离屏异步执行，不卡 UI 主线程；Mac 启动自动预解首屏 24 张封面。
- **硬件绑定静态加密**：隐私空间主密钥由 `PBKDF2-HMAC-SHA256`（绑定本机 `IOPlatformUUID`）封存，库路径、封面与凭据全部通过 `AES-256-GCM` 隔离加密，锁定时通过代次号（`sessionGeneration`）杜绝任何异步任务回写缓存或泄露响应。

---

## 🚀 3 步安装运行

### 环境要求
- **macOS 14.0+**（Apple Silicon `arm64`：M1 / M2 / M3 / M4）
- Xcode 15+（用于 Swift 编译与本地代码签名）
- Homebrew

### 1. 安装底层依赖

```bash
brew install mpv ffmpeg libnfs
```

### 2. 克隆、编译并打包 `.app`

```bash
git clone https://github.com/gmch1/lumina.git
cd lumina
./scripts/build_app.sh debug
open build/Lumina.app
```

> **提示**：如果你本机配置了 Apple Development 开发者证书，`scripts/build_app.sh` 会自动使用固定证书签名，这样每次重新编译后 macOS 的**“本地网络”权限只需授权一次**，不会反复弹窗。

### 3. 运行单元测试（可选）

```bash
swift test --arch arm64
```

---

### 可选的 SMB 播放测速

在 Mac 上通过环境变量设置 `LUMINA_TEST_SMB_HOST`、`LUMINA_TEST_SMB_SHARE` 和 `LUMINA_TEST_SMB_FILE`。文件路径相对共享根目录或已配置的 `LUMINA_TEST_SMB_SUBPATH`，选择至少 128 MiB 的视频。有需要时设置 `LUMINA_TEST_SMB_USER`、`LUMINA_TEST_SMB_PASS` 和 `LUMINA_TEST_SMB_PORT`。

运行 `swift test -c release --filter SMBIntegrationTests.testLiveSMBPlaybackRanges`。测试只读，先用 HEAD 打开文件，再测文件头尾、10 次随机读取 256 KiB 的耗时以及 64 MiB 顺序读取时的首批数据延迟和吞吐量。结果包含本机 HTTP 桥接开销，不包含解码。比较不同版本时请用相同文件与网络，并分开记录首次和重复读取的结果。

## 家庭服务

普通空间的视频菜单提供「加入收藏」和「加入稍后观看」。两个列表由 Mac 保存，同一家庭网络的客户端刷新后共享。隐私空间不使用这两个列表。同名剧集按媒体库分开，播完一集后可从「继续追剧」找到后续未看的集数。

隐私空间首次设置需在 Mac 完成。「设置 → 网页服务 → 允许远程解锁隐私空间」默认关闭，已有明确设置继续生效。局域网传输使用明文 HTTP，请只在可信网络中启用。

开启网页或 DLNA 后，默认关闭最后一个主窗口仍在菜单栏运行。点菜单栏的播放图标可重新打开窗口、复制网页地址或完全退出。可在「设置 → 网页服务」关闭驻留，或按需打开「登录 Mac 时启动 Lumina」。首次启用登录项时，macOS 可能要求在系统设置中确认。

普通空间不要求账号。只在可信局域网使用，网页连接使用明文 HTTP。允许远程删除原文件的开关默认关闭，适用于普通和隐私空间。移除媒体库仍会清除索引及相关记录，但不会删除原片。

## Web 客户端

[React + Next.js 前端开发说明](web/README.md) · 浏览器运行纯 SPA，Mac 直接提供静态文件，不需要部署 Node 服务。普通 Mac 打包沿用已有脚本。修改前端源码后，先在 `web/` 下运行 `npm ci && npm run build && npm test`。

## 跨设备续播与自动扫描

- 同一媒体库、同一文件在新设备上开始播放后，新播放器负责保存进度。旧设备不会被强制停止，退出时也不会覆盖新位置。换设备前先暂停，便于同步最后几秒。通过不同协议分别添加的两个来源仍独立记录。
- Mac 侧栏可直接打开「继续观看」「继续追剧」「电影」「收藏」和「稍后观看」。隐私空间隐藏普通收藏。
- 在 Mac 设置中打开「自动扫描」，可选 5、15、30 或 60 分钟。默认关闭。接电、未开启低电量模式且空闲时，逐个检查普通媒体库中的新增文件和下载状态。离线来源延迟重试，手动扫描无需等待。

## Android 手机、平板与电视

[原生客户端与构建说明](android/README.md) · 在 Mac 端开启网页服务后，可在手机或平板上管理媒体库、浏览照片、加载外挂字幕、同步播放进度及切换原画和兼容转码。普通视频支持离线下载和通过 Mac 控制 DLNA 投屏。隐私空间需在 Mac 单独开启访问权限。

支持安装 Android 应用的小米投影仪可以直接运行同一个 APK。在 Mac 上开启网页服务，电视端选择同一局域网内的 Mac。没有自动识别为电视的设备可在横屏宽窗口进入「更多 → 切换到电视布局」。详见 [遥控器说明](android/README.md#android-tv-和投影仪)。

## 📽️ 小米投影仪与其他 DLNA 设备

1. 将 Mac 和投影仪接入同一个家庭局域网。在 Mac 的「设置 → 投屏」中开启「DLNA 家庭共享」，只勾选希望共享的普通媒体库。首次使用时允许 macOS 本地网络和防火墙入站访问。
2. **遥控器选片**。在支持 DLNA 浏览的投影仪或播放器中打开「媒体服务器」或「家庭网络」，选择 Lumina，按媒体库和文件夹浏览。此功能使用独立的只读端口，不需要开启网页服务。
3. **Mac 主动投屏**。在投影仪上打开无线投屏或 DLNA 接收功能。右键点击 Lumina 的视频卡片选择「投屏…」，或点击播放窗口顶部的投屏按钮，选择设备。可在投屏窗口或投屏设置中控制播放、暂停、停止及跳转。
4. **手机控制**。另外开启「网页服务」和「允许局域网网页控制投屏」，刷新手机网页，在视频卡片的「更多」菜单或播放器中点击投屏。手机可以息屏，Mac 需要保持唤醒和联网。

列表优先显示上次成功投屏的设备。投屏后遥控器会显示设备、影片、进度和停止按钮。设备断开时，Mac 不会把本地估算时间写入观看记录。

自动模式会参考接收端声明的媒体类型，默认尝试原画。黑屏或无声时可手动选「兼容」，由 Mac 转为最高 1080p 的 H.264 + AAC 双声道 MPEG-TS 实时流。兼容模式通过从目标时间重新转码实现跳转。原画续播、跳转和字幕能力取决于接收端。投屏控制面板会向支持状态查询的接收端同步播放状态和位置，并同步观看进度。当前不支持外挂字幕烧录或屏幕镜像。

主动投屏剧集时，若同一来源还有可播放的后续集，遥控器会显示「下一集」和「自动连播」。自动连播默认关闭。仅当接收端能报告播放位置和时长，且接近片尾后连续报告停止时才尝试切集。使用「停止投屏」会结束播放。

不同小米机型及系统版本支持的协议不同。能浏览媒体库和能接收主动投屏是两种独立能力。只支持 Miracast 或 Google Cast 的接收端不会出现在 DLNA 列表里。搜索不到时检查访客网络、AP 隔离、组播限制（UDP 1900）和 Mac 防火墙，再点「重新搜索」。目前只使用同一子网的私有 IPv4 地址。

网页服务和 DLNA 共用插电防休眠开关，任一服务运行时均按现有电源策略生效。共享和网页控制默认关闭。开启共享后，同一局域网的设备无需密码即可读取所选内容和封面。隐私空间不加入 DLNA 目录。更换媒体源位置后需重新勾选共享。关闭共享或修改共享范围会断开正在进行的 DLNA 传输。

## ⌨️ 常用快捷键

| 按键 | 功能 |
| :--- | :--- |
| `Space` | 播放 / 暂停 |
| `←` / `→` | 快退 / 快进 10 秒（支持连按） |
| `↑` / `↓` | 增大 / 减小音量 |
| `F` / 双击画面 | 进入 / 退出全屏 |
| `I` / 右键画面 | 显示播放与转码统计信息（Stats for Nerds） |
| `Z` / `X` | 字幕时间轴微调（-0.1s / +0.1s） |
| `⌘⇧L` | 立即锁定并退出隐私空间 |
| `Esc` | 返回上一级 / 关闭播放器 |

---

## ❓ 常见问题（FAQ）

<details>
<summary><b>为什么网页服务只提供 IPv4 地址？</b></summary>

家庭局域网中 IPv4（如 `192.168.x.x`）最稳定、输入最直观，且手机/平板/Windows 浏览器兼容性最好；过滤掉 IPv6 与虚拟网卡地址可以避免给出无法连通的无效链接。
</details>

<details>
<summary><b>远程模式开启后，Mac 会不会休眠导致手机断连？</b></summary>

在「局域网网页服务」或「投屏」中开启「接通电源时保持唤醒」，并关闭 macOS 低电量模式。合盖使用时，先接好电源、外接显示器和外接键盘鼠标，确认外接屏可操作后再合盖。参见 [Apple 外接显示器说明](https://support.apple.com/zh-cn/102501)。

仅显示器熄屏不会触发 Lumina 停服。Mac 真正进入系统睡眠时会中断播放，唤醒后自动恢复已开启的服务，隐私空间需要重新解锁。扩展坞切换网卡可能导致 IP 变化，请核对设置里显示的地址。若怀疑发生过睡眠，在终端运行 `pmset -g log | grep -E 'Entering Sleep|Wake from' | tail -20` 并对照断线时间。
</details>

<details>
<summary><b>隐私空间忘记 4 位密码怎么办？</b></summary>

出于真正的本地加密安全，隐私空间没有“找回密码”后门。如果确实忘记密码，可以在解锁弹窗中选择“重置隐私空间”，系统会彻底清空隔离目录 `.private/` 并允许你重新设置密码，完全不会影响外部普通媒体库的数据。
</details>

---

## 🌍 English Summary

**Lumina** is a free, open-source, native **Apple Silicon (`arm64`) macOS NAS media center & 4K video player** built with Swift, `libmpv`, `CLibAV`, `libsmb2`, and `libnfs`.

- **Zero-Mount NAS Streaming**: Connects directly to **SMB2/3, WebDAV, NFS, and FTPS/FTP** in user-space — no Finder mounting, no stale network volumes after sleep.
- **0ms Hover Previews & Instant Seek**: In-process `CLibAV` keyframe decoder (~30–80ms/frame) + 48-point RAM timeline prewarming + 1 MB first-chunk SMB read-ahead.
- **Zero-SSD-Write Transcoding**: Hardware-accelerated VideoToolbox decoding & live RAM-pipe transcoding (512 MB rolling buffer, 0 bytes written to SSD).
- **One-Click LAN Web Cinema**: Turn your Mac into a Jellyfin-style IPv4 web media server for Windows, iPad, and mobile browsers with live HEVC remux/transcoding and synced progress.
- **Isolated Private Space**: 4-digit PIN protected, hardware-bound `AES-256-GCM` encrypted library, thumbnails, and credentials with zero console logging and instant lock-purge.

---

<div align="center">
Made for Apple Silicon & Home NAS lovers. If Lumina saves you from Finder SMB freezes or Docker headaches, feel free to leave a ⭐!
</div>
