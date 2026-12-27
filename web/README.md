# Lumina Web

React 19 + Next.js 16 Pages Router，单入口、纯客户端渲染。构建时导出空的 HTML 外壳，浏览器挂载后才访问同源 Mac API。生产环境不需要 Node.js、Next 服务、SSR 或额外端口。

## 开发和交付

使用 Node.js 20.9+ 和 npm，在本目录运行。

```sh
npm ci
npm run build
npm test
```

测试使用 Playwright Core 和 Chromium。如本机没有 Playwright 配套浏览器，可用 `npx playwright-core install chromium` 安装，或设置 `CHROMIUM_PATH` 指向已有浏览器可执行文件。测试拦截 API 请求，使用仓库里的无声 MP4，不访问实际 NAS。

本地 UI 开发可用 `npm run dev`。开发代理默认连接 `http://127.0.0.1:8096`，可用环境变量 `LUMINA_API` 指定 Mac 服务地址。Mac 对写请求做同源校验，最终联调请从打包后的 Mac 服务打开网页。

`npm run build` 先生成静态导出目录 `out/`，再按入口引用顺序将脚本和样式合并到 `../Sources/Lumina/Resources/Web/`。原有 Swift 服务继续处理 `/assets/app.js`、`/assets/app.css`、HTML 回退、压缩和 ETag。不要手改三份产物。提交前端改动时请同时提交源码、必要的依赖锁文件和重新生成的三份资源。运行 `npm test` 验证的是实际打包资源，修改源码后需要先构建。

当前交付格式只支持同步引入的单页。新增按需加载的 JS 或其他独立资源前，要同步修改打包脚本和 Mac 静态资源路由。

## 代码导航

- `pages/index.jsx` 和 `src/Cinema.jsx` 管理客户端挂载、浏览历史、媒体库刷新及空间切换。保留 `/watch/:id?t=秒数`、`/series/:id?s=季数` 和 `/library/:id`。进入隐私空间后地址固定为 `/private`。
- `src/api.js` 按会话隔离 API、取消过期请求并串行写入观看进度。切换空间会卸载旧组件树。
- `src/catalog.js` 构建索引，`Library.jsx` 渲染媒体库，`Windowed.jsx` 负责横排和纵向网格的可见范围。
- `Player.jsx`、`Timeline.jsx`、`media.js` 和 `subtitles.js` 分别处理播放、拖动预览、播放策略与诊断、字幕流。
- `Cast.jsx`、`Dialogs.jsx`、`SourceForm.jsx` 和 `Shell.jsx` 负责投屏、隐私与媒体操作、网络库表单、导航及任务轮询。
