# Lumina 媒体协议架构与改造计划

审查日期为 2026-12-29，基线为 `9173662`。第 3 节记录基线审查结果，第 4 节区分本轮实现与后续目标。实际设备验收见第 5 节。

**建议保留现有协议客户端和单个 Mac 服务，先统一对文件状态、扫描结果和删除目标的判断。** 第一个验收场景是用 SMB 和 WebDAV 分别添加同一份 qBittorrent 目录。两份索引应独立，同一文件在相同证据下的下载状态应一致。

## 1. 从一次故障看架构边界

用户在隐私空间中发现，同一视频通过 WebDAV 显示已完成，通过 SMB 却一直显示下载中，反复刷新也无效。

| 阶段 | 基线行为 | 后果 |
| --- | --- | --- |
| 目录扫描 | SMB 返回的稀疏属性可直接触发 `.downloading` | 即使下载完成，属性仍可能保留 |
| 任务筛选 | 后台跳过 `.downloading` | 没机会通过读取内容纠正判断 |
| 内容探测 | 即使进入探测，SMB 读取器仍会根据稀疏属性或分配空间提前返回 | 仅改扫描器仍可能复发 |
| 展示与播放 | Mac 和 Web 允许部分文件确认后尝试播放，Android 拦截下载中条目，DLNA 过滤该条目 | 一个误判影响多个客户端 |

**本地已改。** [SMBClient](../Sources/Lumina/Services/Protocols/SMBClient.swift) 与 [SMBFileByteReader](../Sources/Lumina/Services/Playback/MP4TimelineInspector.swift) 不再用 SMB 稀疏标志或磁盘分配量推断完成度。仍检查临时后缀、伴随文件、目录、文件头和抽样空洞。普通重扫可让原来的误判记录回到待探测状态，无需删库。在一次独立手工实验中，模拟同一 MP4 只切换稀疏标志，修复前结果不同，修复后结果一致。尚未读取用户 NAS 的实际属性。

**仍有边界。** 抽样可能漏掉未覆盖的缺块，也可能遇到合法填充。应用无法仅靠文件属性和少量样本证明种子已完成校验。切勿用另一个媒体库的状态强行覆盖当前条目。

## 2. 当前实现

```mermaid
flowchart TD
    Mac[Mac 界面] --> LM[LibraryManager]
    Web[Web SPA / Android] --> API[RemoteWebServer]
    API --> LM
    API --> Headless[无界面扫描与探测]
    LM --> Scan[共享扫描与媒体探测]
    Headless --> Scan
    Scan --> Access[RemoteSourceAccess]
    Scan --> DB[(DatabaseManager / SQLite)]
    LM --> Bridge[SMBStreamingServer]
    API --> Bridge
    Access --> Files[本地 / SMB / NFS / WebDAV / FTP / FTPS]
    Bridge --> Files
    Host[DLNAHost] --> Endpoint[DLNA 独立监听与共享范围]
    Endpoint --> API
    Host --> Renderer[投影仪或电视]
```

图中表示主要调用关系。Mac 可直接打开本地文件，Web 和 Android 通过 Mac 的 HTTP 服务播放。DLNA 有独立的访问入口和共享范围，复用部分 HTTP 处理。开启 DLNA 不要求同时开放网页服务。

| 要改的行为 | 当前入口与职责 |
| --- | --- |
| 添加、连接、列目录、删除 | [MediaSource](../Sources/Lumina/Models/MediaSource.swift) 保存配置，[RemoteSourceAccess](../Sources/Lumina/Services/Protocols/RemoteSourceAccess.swift) 分派协议，`RemoteDirectoryWalk` 负责远端遍历 |
| 扫描与入库 | [LibraryManager](../Sources/Lumina/Services/Media/LibraryManager.swift) 的 `scanItems` 生成快照，[DatabaseManager](../Sources/Lumina/Services/Storage/DatabaseManager.swift) 的 `reconcileUnsafe` 在事务中对账 |
| 探测、封面与下载判断 | [MediaProbeService](../Sources/Lumina/Services/Media/MediaProbeService.swift) 包含 `DownloadCompletenessDetector`，[MediaItem](../Sources/Lumina/Models/MediaItem.swift) 提供客户端使用的状态 |
| 播放、拖动、预览 | [SMBStreamingServer](../Sources/Lumina/Services/Playback/SMBStreamingServer.swift) 同时承担本地 HTTP 桥接、连接池、头尾缓存、预读和部分转码 |
| Web 与 Android | [RemoteWebServer](../Sources/Lumina/Services/Remote/RemoteWebServer.swift) 处理 HTTP 路由、会话、快照、无界面任务、直出及转码 |
| 投屏 | [DLNAHost](../Sources/Lumina/Services/Remote/DLNAHost.swift) 管理发现和会话，[DLNARenderer](../Sources/Lumina/Services/Remote/DLNARenderer.swift) 负责设备控制 |

## 3. 基线风险和保留项

下表列出从代码可见的触发条件和潜在影响。具体 NAS 是否返回这些响应，需要实机确认。

| 协议 | 保留 | 待处理风险 |
| --- | --- | --- |
| 本地与 Finder 挂载卷 | 系统目录遍历、书签、废纸篓 | 实际分配空间偏小会被判下载中。读取小文件时先整体加载再截断，大小限制没有约束峰值内存 |
| [SMB](../Sources/Lumina/Services/Protocols/SMBClient.swift) | libsmb2、批量读取、自适应预读 | 文件覆盖或凭据更新后，原路径可能命中旧句柄和旧头尾缓存 |
| [NFS v3/v4](../Sources/Lumina/Services/Protocols/NFSClient.swift) | 版本协商、RPC 并发、句柄池 | 扫描和探测都使用分配量，压缩卷有误判风险。缓存命中路径未传预期文件大小。版本协商只保留最后一次失败信息 |
| [WebDAV](../Sources/Lumina/Services/Protocols/WebDAVClient.swift) | 持久会话、分片读取 | PROPFIND 未分辨条目和属性的失败状态。HEAD 回退 GET 可能缓冲整个文件。普通 206 读取未核对返回区间。DELETE 把全部 2xx 当作完成 |
| [FTP](../Sources/Lumina/Services/Protocols/FTPClient.swift) | libcurl、递归时复用连接、连续流 | LIST 未识别的行被静默丢弃。DOS 时间和部分解析失败的日期使用当前时间，导致文件指纹反复变化。连续发送存在无截止时间等待 |
| FTPS | 共用 FTP 传输代码 | 继承 FTP 问题。仅凭 990 端口判定隐式 TLS，无法指定非标准端口上的隐式模式 |
| HTTP 与 DLNA | Range 公共解析、直接播放、按需转码、共享范围限制 | SSDP 发现成功会更新存活时间，SOAP 成功未续期。发现中断超过 155 秒后，即使设备仍能被控制，定时清理也可能结束投屏 |

### 优先保护数据和隐私

1. **禁止不完整的目录结果触发删除。** FTP 无法解析的行、WebDAV 的 207 响应中某个条目返回 403、代理返回非目录页面，都可能产生缺项。数据库会清理不在扫描结果且未受保护的旧记录。这里影响索引、进度和封面，原文件仍在。非根目录请求整体返回 HTTP 403 时，基线已有跳过并保留该子树的保护。
2. **删除前确认实际文件。** Mac 和 Web 的指纹检查主要基于已有索引。NAS 在两次扫描间替换同名文件后，旧记录仍可能指向新文件。路径校验还会把反斜杠转换为分隔符，对允许该字符出现在文件名中的协议有歧义。
3. **补齐私密上下文。** 内部桥接的 FTP 分支调用 `serveFTPDirectStream` 时漏传 `target.isPrivate`，默认值为假，打开失败时可能输出隐私路径。Web 直出分支已传入该值。两条入口都应测试。
4. **统一证书验证默认值。** [Mac 表单](../Sources/Lumina/Views/AddSourceSheet.swift) 和 API 缺省值允许跳过验证，[Web 表单](../web/src/SourceForm.jsx) 与 [Android 表单](../android/app/src/main/java/io/lumina/client/Sources.java) 新建时默认验证。建议新建统一验证，编辑保留原选择。文案需说明跳过验证的实际影响。
5. **隔离缓存身份。** WebDAV 会话池已区分账号和 TLS 策略，文件头尾缓存却只区分空间、主机、端口与路径。同一空间的两个账号可能读取到不同内容。SMB、NFS 也需要处理同路径替换。当前头尾缓存最长保留 300 秒，不能只依赖过期时间。

## 4. 实施进度与目标行为

Mac 添加和编辑网络库、网页及 Android 提交的连接配置，统一由 [MediaSource.remote](../Sources/Lumina/Models/MediaSource.swift) 处理。SMB 共享名里多出的目录会并入子路径，NFS 保留根导出路径 `/`，WebDAV 根据 HTTPS 开关选择默认端口。

已保存的密码只供原连接使用。更换协议、主机、端口、账号，切换 WebDAV 的 HTTPS 设置或放宽证书校验时，需要重新输入密码。客户端负责提示，Mac 在读取凭据和连接 NAS 之前检查，写库时再次检查。仅改名称或共享目录可以沿用原密码。

### 本轮实现

| 优先级 | 已改动 | 限制与后续验证 |
| --- | --- | --- |
| P0 目录完整性 | FTP/FTPS 对未识别 LIST 行、无效大小或不支持的编码报错。WebDAV 检查多状态响应，按成功的属性组取值，缺少可靠的资源类型时放弃对账。重复媒体路径会回滚 | 目前 FTP 要求 UTF-8 和可识别的 Unix 或 DOS LIST，暂未增加 MLSD。WebDAV 扫描按媒体库类型补查大小，找字幕不补查，删除只查目标文件。仍无法确认则保留原库 |
| P0 私密访问 | 所有远程直出统一走 `serveTarget`，FTP 显式传入空间，失败日志不输出路径。新建 TLS 连接默认校验证书 | 保留显式保存的跳过验证选项。自签名设备需单独检查 |
| P1 状态 | 本地和远端均使用 `MediaFileEntry`、`scannedItems` 和 `hasDownloadMarker`。不再按分配量直接判定下载中。探测失败走失败状态，元数据成功但无封面时可播放 | 手动更新媒体信息可重试封面。内容抽样依然属于启发式判断，尚未引入独立的用户可见“待检查”状态 |
| P1 读取 | WebDAV 一字节探测使用有界接收，检查 206 返回区间。FTP 写出等待设超时。本地小文件按上限读取 | 需在不同 NAS 上验证不规范响应、超时和断开 |
| P1 缓存与删除 | 播放目标携带媒体库、条目、文件指纹、凭据标识、TLS 策略和空间代次。删除前复查实际文件及授权，拒绝路径歧义和无法确认的远端目标 | 远程删除会额外列出父目录。成功列目录且确认目标缺失时可清理索引。目录请求失败、匹配有歧义或授权失效时停止。大小和秒级时间无法区分所有替换，检查与删除之间仍可能发生变化。WebDAV 202/207 不直接移除索引 |
| 调度与投屏 | Mac 与无界面探测共享 `LibraryProbeQueue` 的并发上限。投屏设备按 ID 获取最新控制地址，SOAP 成功更新存活时间并重置重连计数，连续三次状态查询失败时显示重连提示 | 两套任务仍分别管理提交和界面更新。需实机验证投影仪持续播放、断线与恢复 |

锁定隐私空间后，旧会话的播放目标、头尾缓存和 SMB/NFS 句柄不能再写回。NFS 空闲连接的关闭移至后台队列，避免断网时阻塞主线程。本地根目录不可用时禁止清理索引，只有根目录仍可访问且目标文件缺失才视为已删除。隐私转码在登记进程前再次核验会话。

以下各批描述完整目标，未实现的部分保留为后续工作。

### 第一批：统一判断，阻止错误对账

让协议客户端返回可用事实，文件大小、修改时间、分配量等未知值显式留空。由共享规则解释证据。可先增加内部判断结果，保持现有 SQLite 字段和客户端接口兼容。

| 证据 | 用户看到的结果 | 后续动作 |
| --- | --- | --- |
| 临时后缀、对应下载控制文件、明确的下载临时目录 | 下载中 | 标记消失后允许普通重扫重新探测 |
| 仅有稀疏属性、分配量偏小、缺失长度 | 待检查 | 按需取样，未知长度不能当成零字节 |
| 多处有效样本显示内容缺失 | 可能未完成 | 保留原因，允许复检，不直接判定下载器状态 |
| 超时、断网、鉴权失败 | 暂时不可访问或登录失败 | 保留已有索引和进度，按错误类型提供重试或编辑入口 |
| 容器不支持、解析器失败 | 解析失败 | 保留可用元数据，允许重新解析 |
| 媒体可播放，但封面解码、加密或写入失败 | 可播放，显示占位封面 | 只重试封面，避免反复扫描整库 |

基线 `probeAndThumbnail` 在两种情况下可能误报下载中。一种是预读成功后 ffprobe 失败，另一种是已获得时长和尺寸但封面为空。优先拆开这两条路径。下载判断要区分读取失败和读到全零内容。不要把失败结果简单改成“已完成”。

沿用 `ScanSnapshot.items`、`skipped` 和事务回滚，按下表决定对账范围。

| 扫描结果 | 可以提交的变化 |
| --- | --- |
| 确认完整，包括确实为空的目录 | 按来源增加、更新、移除缺失条目 |
| 可准确定位的子树无权限 | 保护该前缀下的旧条目，只对账其余路径 |
| 列表无法可靠解析、根目录不可访问、连接中断、身份失效 | 放弃本次对账，保留原库 |
| 切换根路径后只获得部分结果 | 不替换原库，保留原配置和凭据 |
| 取消或扫描配置已变化 | 提交前终止，已完成的事务仍需刷新视图 |

FTP 优先尝试 MLSD，明确不支持时回退 LIST。区分已知可忽略行和解析失败。WebDAV 逐条检查 `response` 和 `propstat`，可选属性缺失不等于整个目录失败。没有可靠时间时不使用扫描时间伪造修改时间。

### 第二批：统一文件身份和资源释放

- 索引按来源隔离。缓存键至少包含空间、来源 ID、连接配置版本、协议原始相对路径、文件版本。凭据更新递增版本，键和日志中均不放明文密码。
- 当前文件指纹是大小与秒级修改时间。同大小、同秒替换仍可能冲突。有可靠版本标识时可补充使用。凭据更换、文件替换、移除来源和隐私锁定都要阻止旧请求回填缓存。
- 删除前按原始路径核对类型和当前版本。目标变化或路径有歧义时停止并提示刷新。有条件删除能力时优先使用。普通查询后再删除仍有竞态。WebDAV 202、207 需确认最终结果后再移除索引。
- 保持私密上下文贯穿读取、转码、错误和清理。锁定后取消旧任务，拒绝旧会话写入，日志只保留脱敏错误类别。
- WebDAV 大小探测使用有上限的响应读取，服务器忽略 Range 时及时停止。206 必须核对起止位置和响应长度。FTP 发送等待应对断开、取消和超时有明确退出路径。

### 第三批：收拢调度，保持协议各自的读取优势

`LibraryManager.streamTarget` 和 `RemoteWebServer.bridgeInputString` 已经共用播放目标构造逻辑。后续新增协议应沿用 `MediaFileEntry`、`RemoteSourceAccess` 与 `RandomAccessByteReader`，不得在调用方另写一套下载判定。

随后统一 Mac 与无界面任务的待探测条件、并发预算、取消、重试和提交后清理。基线 Mac 还检查封面缺失和版本，Web 无界面任务只查 `pending`。用相同输入分别走两条路径，确认结果一致后再删除重复实现。

最后按职责拆分 HTTP 路由、Range 响应、句柄池与缓存、转码生命周期。DLNA 保留独立授权和设备控制。设备发现与当前播放连接分别判断存活，SOAP 成功应延长活动设备的有效期。控制超时给出连接提示，进度只保存设备确认值。

### 普通媒体库刷新

Web 和 Android 在当前会话内保存已应用的完整索引和对应的 ETag。首次请求使用 `GET /api/library`，收到 `lib-v8-` 版本标识后，后续请求使用 `GET /api/library?delta=1` 和 `If-None-Match`。旧版 Mac 和旧版客户端继续使用完整响应。

- 版本一致时返回 304。收藏、稍后观看、投屏设置和扫描警告仍由 `/api/info` 独立更新。
- 同一快照内仅有进度变化时，返回最多 256 个变更条目 `progressItems`、相关剧集 `series`、最新 `continueWatchingIds` 和可选的 `heroId`。条目按 ID 匹配并核对来源和文件指纹，冲突时重新取完整索引。
- 快照重建、服务重启或变更过多时返回完整索引。客户端丢弃过期请求时不推进版本。隐私空间不参与此协议，仍逐次鉴权并禁止缓存。
- Android 逐条解析媒体列表，限制解压后的响应为 96 MiB，完整列表最多 10 万条。以上为保护上限，实际容量还受设备可用内存约束。

### 进度写入和扫描调度

- 完整库响应以 `progressSessions` 声明支持播放会话。每次打开影片向 `items/{id}/session` 发送文件指纹和随机请求标识。同一条目以最近建立的会话为准，客户端写进度时附带票据和单调递增序号。重复或迟到的序号不再次写库。旧客户端可读取媒体库，已有播放会话时不接受无票据覆盖。
- 页面退出无法等待建联时，使用相同请求标识随进度一起提交，服务端不会替换另一个活跃播放器。会话与 SQLite 进度写入共用串行队列，内存只保存最近 1024 个条目的归属。隐私锁定清除对应记录。
- 普通空间前台浏览时，支持会话的 Web、Android 客户端每 15 秒检查变化。播放时每约 10 秒及暂停、退出时保存。跨设备续播要求各端使用同一个 Mac 和同一来源的条目。
- 自动扫描每分钟检查一次调度条件，每轮选择一个到期来源。播放活跃、系统睡眠、低电量或已在处理任务时推迟。连续失败按来源退避，最长 4 小时，成功后恢复用户设置的间隔。

### 封面和预览缓存

- Mac 按封面路径把读盘和解码分配到 4 个串行队列。相同路径的请求排在同一个队列里，执行前再次检查缓存。预热和卡片共用解码结果。Web 接口单独缓存 JPEG 字节，私密图片写入前要同时验证访问令牌和解锁会话。
- 每次重新生成封面都会分配新的 UUID。普通库和隐私库使用各自的 URL，参数 `v` 标记封面版本。已被替换的旧版本请求返回 404，避免在旧地址下缓存新图片。
- Android 每个连接单独管理图片，最多同时下载和解码 4 张。相同条目、文件指纹和封面版本共享请求。视图回收后，最后一个使用者离开时取消请求。解码缓存预算取 16 MiB 和应用最大堆内存的十二分之一中的较小值，屏幕上仍在使用的图片不计入这项限制。
- Web 仅在卡片接近可视区域时加载封面。进度条预览按最近使用顺序淘汰，最多保留 120 张、合计不超过 8 MiB 的图片数据。切集或退出时释放对象 URL。浏览器解码后的显存和内存另计。

### 性能约束

- SMB、NFS、WebDAV 的冷启动与随机跳转从 256 KiB 起读，短 Range 按剩余字节截断。仅缓存完整的头块和实际请求的短片尾，单端上限 256 KiB。WebDAV 首次 GET 在客户端断开监听就绪后发出。NFS 取消不提前归还仍在读取的句柄。
- Web 和 Android 松开进度条时立即跳转。需要重新读取的连续快进、快退按最后一次输入合并，原画等待 120 ms，兼容转码等待 160 ms。切集和关闭播放器时清除未执行的跳转。
- Web「播放统计」和 Android「播放设置」显示最近一次装载媒体到首帧回调的耗时。浏览器不支持视频帧回调时显示横线。此数值不含打开播放器之前的操作，不能代替网络首包耗时。

- 保留 SMB 的小块起步和有上限的自适应预读，预览继续使用小块按需读取。NFS 保留批量 RPC，WebDAV 复用会话，FTP 顺序播放保留单条连续数据连接。
- 目录扫描不为每个文件追加网络请求。版本在扫描、首次打开、配置变化和删除时核对，连续读取不逐块查询文件属性。
- 统一取消与资源释放，不强制统一分块尺寸。用同一文件、网络和客户端分别记录冷启动、热缓存、随机跳转、连续吞吐、峰值内存和取消后的残留连接。首批数据到达时间与视频首帧时间分开报告。

## 5. 验收清单

以下是改造验收目标，未勾选表示尚未完成整组验证。

- [ ] 同一目录分别通过 SMB、WebDAV、NFS 和本地卷读取。覆盖完成后保留稀疏属性、真实空洞、临时后缀及控制文件消失。普通与隐私空间分别验证，重扫保留条目 ID 和播放进度。
- [ ] 用 FTP 未知列表行、WebDAV 混合成功与失败的 207、真实空目录、扫描中断验证对账范围。重复扫描未变化文件不反复生成封面。
- [ ] 模拟失效凭据和证书错误。Mac、Web、Android 新建行为一致。隐私 FTP 打开失败不记录路径，锁定后无旧任务回写。
- [ ] 替换同名文件、更换账号后刷新，验证首尾字节与新文件一致。删除测试只用临时副本，确认旧记录不能删除替换后的文件。
- [ ] 模拟忽略 Range、错位 206、提前 EOF 和客户端断开。验证返回内容、内存上限、取消和句柄释放。
- [ ] 用小米投影仪连续投屏至少 10 分钟，分别测试仅发现报文中断、真正断网、暂停、跳转、换片、停止和恢复。
- [ ] 同一组任务分别从 Mac、Web 和 Android 发起，核对取消单任务、锁定空间、休眠恢复及封面失败后的最终状态。

### 可复用的测试入口

在具备项目依赖的 macOS 环境执行。下列命令用于定位相关测试，不代表本次审查已运行。

```sh
swift test --filter 'ScanSafetyTests|PrivateSpaceTests|SubtitleAndLibraryTypeTests'
swift test --filter 'NetworkProtocolTests|SMBIntegrationTests|RemoteWebServerTests|DLNATests'
(cd web && npm test)
```

- [扫描安全测试](../Tests/LuminaTests/ScanSafetyTests.swift) 和 [隐私空间测试](../Tests/LuminaTests/PrivateSpaceTests.swift) 包含本地新增的跨协议标记与旧记录重扫用例。模拟目录项不能代替真实协议响应。
- [网络协议测试](../Tests/LuminaTests/NetworkProtocolTests.swift) 的实机入口依赖 `LUMINA_LIVE_HOST` 等环境变量。NFS 需要额外设置 `LUMINA_LIVE_NFS_EXPORT`，部分失败只记录诊断。核对每个协议实际完成的步骤，跳过或仅输出诊断的结果单列。
- [SMB 测速](../Tests/LuminaTests/SMBIntegrationTests.swift) 使用独立的 `LUMINA_TEST_SMB_*` 配置，详见 [README](../README.md)。真实设备使用专用测试目录，避免将账号、文件名或隐私路径写入共享报告。
- [Web 测试](../web/README.md) 使用打包资源和模拟 API。改动前端后先在 `web/` 运行 `npm run build`。Android 构建与界面验证参见 [Android 客户端说明](../android/README.md)。
