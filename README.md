# Lumina

专为 Apple Silicon (`arm64`) macOS 打造的 Apple TV 风格原生影音中心与本地硬解播放器。

## 核心特性

- **无挂载 SMB2/3 直连**：内置静态编译 `libsmb2` 用户态客户端，直接通过 TCP 445 与 NAS 通信，**不在访达中挂载虚拟磁盘**；支持局域网 Bonjour (`_smb._tcp`) 自动发现。
- **本地硬件直解 & 零写盘实时转码**：
  - `libmpv` + `VideoToolbox` 硬件解码，支持 MKV / MP4 / MOV / TS、HEVC / H.264 / AV1、HDR、DTS / EAC3 / AAC、ASS / SRT / PGS 字幕；
  - 支持软/硬解热切换（默认 `auto-safe` 硬解优先、异常静默三段自愈）；
  - 支持本地实时多档码率转码（纯内存管道流，**零 SSD 写放大**，RAM 窗口内 0ms 原地秒跳）；
  - 集成 MP4 B 帧缺 `ctts` 时间轴盒级检测，命中文件自动启用时间轴修复流。
- **离线智能刮削 & 媒体库分类**：
  - 4 种媒体库类型：**混合影视 / 电影 / 电视剧 / 家庭视频与照片**；
  - 影视库支持中英文发布名清洗、剧集季/集自动聚合、多点关键帧清晰度评分抽帧（3 路并发、本地增量缓存）；
  - 家庭视频与照片严格离线，支持 EXIF 拍摄时间轴、相册文件夹与原图灯箱浏览。
- **智能字幕系统**：
  - 扫描视频同目录及 `Subs/`、`Subtitles/`、`字幕/` 子目录，自动 GB18030/GBK/UTF-16 转 UTF-8；
  - 支持 OpenSubtitles REST API v1（64KB 首尾 MovieHash 精准匹配 + 关键词）与伪射手 Assrt API；
  - 播放器内置时间轴偏移（`Z`/`X`）与字号调节。
- **隐私加密与版本迁移**：
  - 硬件绑定 `HKDF-SHA256 (IOPlatformUUID)` + `AES-256-GCM` 加密凭据、NAS 配置及观看进度；
  - SQLite `PRAGMA user_version` + `schema_migrations` 事务性迁移与独立刮削/抽帧版本管理；
  - 内置存储统计、孤儿缩略图自动保洁与一键 SQLite `VACUUM`。

## 构建与运行

依赖（Apple Silicon Homebrew）：

```bash
brew install mpv ffmpeg
```

编译、签名并打包 `build/Lumina.app`：

```bash
./scripts/build_app.sh debug
open build/Lumina.app
```

运行单元测试：

```bash
swift test --arch arm64
```
