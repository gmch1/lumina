# Lumina 控件与布局约定

同一行、同一用途的按钮使用相同高度、图标基准和间距。主操作依靠明暗和强调色突出。文字按钮按内容伸展，图标按钮保持正方形。状态标签与可点击控件分开处理。

| 角色 | Mac（pt） | Web 桌面（px） | Web 触控或窄屏（px） | Android（dp） |
| --- | ---: | ---: | ---: | ---: |
| 导航工具、常规控件 | 34 | 36 | 44 | 48 |
| 主次操作 | 40 | 40 | 44 | 48 |
| 播放工具栏 | 36 | 36 | 44 | 48 |
| 快退、播放、快进 | 48 | 36 | 竖屏 56，横屏 44 | 56 |
| 同组基础间距 | 8 | 8 | 8 | 8 |

## 布局

- 手机竖屏把播放组放在靠下的位置。三列等宽，按钮中心落在各列中点；整组最宽 456。横屏和分屏按可用窗口重新布局。
- 播放键用亮色底，前后跳转保持镜像。不要通过缩小两侧热区或插入固定空格来定位。
- 字幕为自动定位时避开进度条。切换横竖屏、切集后再次检查。预设了位置的 Web 字幕保留作者设置。
- 并列提交和取消操作对齐。窄屏容不下时整组改为列表或等宽分栏，避免末尾只剩一个孤立按钮。
- 选集等可变长度列表应随内容收缩，长列表保持滚动。危险操作与普通操作在颜色上区分。

## 维护入口

- [Android 主题](../android/app/src/main/res/values/themes.xml) 统一 Material 3 的颜色和按钮样式。[Ui](../android/app/src/main/java/io/lumina/client/Ui.java) 负责按钮、输入框、开关、滑杆和媒体条目。[播放器](../android/app/src/main/java/io/lumina/client/Playback.java) 决定播放组在窗口中的位置。
- [Android 操作面板](../android/app/src/main/java/io/lumina/client/Sheet.java) 在手机上从底部展开，在可用宽度达到 640 dp 或使用电视布局时居中显示。标题与提交按钮固定，中间内容可滚动。倍速、字号等短选项直接并排展示，音轨和字幕等长列表区分当前选择与遥控焦点。
- [Android 真机示例](../android/README.md) 使用 [模拟片库](../android/app/src/androidTest/java/io/lumina/client/GalleryTest.java)。测试默认不保存截图。仅在调试包的缓存目录中创建 `lumina-gallery` 后才会保存样例画面，密码和隐私页面禁止采集。
- [Web 样式](../web/styles.css) 的 `--control`、`--action`、`--transport` 与 `--control-gap` 定义尺寸。[播放测试](../Tests/Web/playback.cjs) 检查按钮等大、对齐与竖屏间距。
- [Mac 设计常量](../Sources/Lumina/Views/LuminaDesignTokens.swift) 的 `LuminaUI.Control`、`luminaToolIcon()` 和 `luminaActionLabel()` 定义工具栏及主次按钮尺寸。

检查新页面时，至少覆盖短标题和长标题、无字幕和有字幕、播放和暂停、单集和多集。手机检查 320 和 390 像素宽度、横屏及安全区。平板和桌面检查窗口缩放后按钮有没有挤压、错行或失去点击区域。
