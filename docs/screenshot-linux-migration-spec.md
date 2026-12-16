# 截图功能完整行为规格（Linux 迁移参考）

本文整理 macToolBox 截图功能的全部功能、流程、算法、常量与边界行为，作为移植到 Linux 的规格依据。内容以 **代码为准**（截至 2026-10-15 的 `main`），与 README 不一致处已注明。

源码根目录：`Sources/ToolBox/Screenshot/`（下文简写为 `S/`），测试在 `Tests/ToolBoxTests/`。

---

## 0. 总览

### 0.1 功能清单

| 功能 | 说明 |
|---|---|
| 区域截图 | 全局热键 → 冻结所有显示器 → 跨屏选择层 → 选区 → 编辑器 |
| 智能候选 | 悬停高亮光标下的窗口 / 辅助功能（AX）元素，滚轮在子元素、父容器、窗口之间切换 |
| 多选拼接 | 按住 Shift 连续点击相接或重叠的候选，松开 Shift 提交并集 |
| 手动框选 | 拖拽矩形；方向键微调；Ctrl+方向键扩边；8 个手柄调整 |
| 滚动长截图 | 选择层切换到滚动模式 → 自动或手动滚动 → 重叠匹配 → 增量拼接 → 编辑器 |
| 标注编辑器 | 矩形、椭圆、箭头、画笔、高亮、文字、马赛克、序号；撤销/重做；缩放平移 |
| 抹除近似像素 | 整图按颜色相似度洪水填充并取均值（“去噪/平涂”效果），可调敏感度 |
| 本地 OCR | 在编辑器内对原图识别文字（PaddleOCR / System OCR），可选择行并复制 |
| 导出 | 复制到剪贴板（PNG+TIFF）、另存为 PNG |

**不存在的功能**（避免移植时误加或误找）：

- 菜单栏入口和 CLI 命令都没有，只能用热键触发。
- 选择层确定选区后没有浮动工具栏，会直接进入编辑器。
- 没有取色器、贴图（pin）、拖出（drag-out）、裁剪、模糊、直线工具。README 列了“直线”，但 `ScreenshotAnnotationTool` 里没有。
- 已画的标注不能选中、移动或删除，只能撤销。
- 截图后不会自动复制、自动保存或自动 OCR。

### 0.2 模块划分

```
Screenshot/
├── ScreenshotCoordinator.swift      顶层工作流状态机
├── ScreenshotModels.swift           工作流状态、错误
├── ScreenshotSettingsView.swift     设置页
├── ScreenshotPreviewView.swift      编辑器窗口 + 编辑器模型 + OCR 面板
├── Capture/                         冻结截屏、几何换算、跨屏合成、内存预算、权限
├── Selection/                       选择层窗口与视图、选择 reducer、窗口/AX 候选
├── Editor/                          文档模型、标注命令 reducer、渲染、导出、近似像素抹除
└── Scroll/                          滚动长截图全部逻辑
```

建议 Linux 版保留同样的分层。纯逻辑部分（reducer、几何、匹配、抹除、预算、存储）与平台无关，可以直接翻译并复用测试数据。需要重写的是平台层：截屏、覆盖窗口、窗口与 AX 枚举、事件注入、剪贴板。

### 0.3 坐标约定（迁移最易出错处）

- **全局坐标沿用 AppKit 约定**：单位是点（point），原点在**主屏左下角**，y 轴**向上**。副屏坐标可以为负，也可以位于主屏上方。
- CGWindowList 和 AX 返回的是左上原点、y 向下的坐标，转换公式为 `y_global = primaryScreenTop − y − h`。其中 `primaryScreenTop` 是原点为 (0,0) 那块屏幕的 `frame.maxY`。
- 截图像素坐标以左上为原点。
- **Linux 建议**：X11 和 Wayland 本身都是左上原点、y 向下，整套坐标统一改成 y 向下即可，可以删掉大部分翻转公式。复用测试数据时，需要先把其中的 y 翻转。

---

## 1. 入口与生命周期

| 项目 | 行为 |
|---|---|
| 全局热键 | `ShortcutActionID.captureRegion`，默认 **⌃⌥S**，默认启用，可在“快捷键”页改键或禁用（显示名“区域截图”）。规则以 JSON 存在 UserDefaults 键 `shortcuts.rules.v1`。分发位置在 `AppDelegate.swift:599-601`：新开一个 Task 调用 `screenshotCoordinator.startRegionCapture()` |
| 启动 | `ScrollCaptureCleanup.removeStaleSessions()` 删除 24 小时以前残留的滚动会话目录（单元测试宿主跳过） |
| 停止服务 | `screenshotCoordinator.cancel()`，然后 `screenshotPreview.close()` |
| 编辑器关闭 | 回调 `coordinator.previewClosed()`，状态从 previewing 回到 idle |

Linux 热键方案：X11 用 `XGrabKey`；Wayland 用 xdg-desktop-portal `GlobalShortcuts`（KDE、GNOME 46+），或者提供一个 CLI / D-Bus 方法，由用户在桌面环境里自行绑定快捷键。

---

## 2. 顶层工作流（`S/ScreenshotCoordinator.swift`）

### 2.1 状态

```
idle → preparing → selecting ─┬─(静态)→ previewing → idle
                              └─(滚动)→ longCapturing → previewing → idle
```

整个类运行在 `@MainActor` 上。

### 2.2 并发与重入

- 维护一个 `generation: UInt64` 计数器，`startRegionCapture` 和 `cancel` 各自增一次（`&+=`）。所有异步续体都要校验 `generation` 和当前 `state`，不匹配就丢弃结果。涉及的续体包括截屏返回、hover 解析、静态确认、长截图结果。
- 非 idle 状态下再次按热键：
  - 处于 selecting 时，调用 `overlay.beginInteraction(on: 第一块屏)`，把选择层拿回前台并聚焦，不开新会话；
  - 处于 previewing 时，把编辑器窗口提到最前；
  - 处于 preparing 或 longCapturing 时，忽略。
- hover 解析每次先取消上一次的任务，只保留最新结果。

### 2.3 startRegionCapture

1. 设 `lastError = nil`，generation 自增，清理残留的滚动任务和控制面板，并恢复之前激活过的目标应用。
2. 进入 `state = .preparing`。
3. **权限**：如果是 denied，调用 `requestAccess()`；仍然失败，就以 `.permissionDenied` 回到 idle，不截屏也不显示选择层。
4. `captureDisplays()` 冻结所有屏幕（见 §3）。
5. 截屏返回后再次校验 generation，并确认状态仍是 preparing。
6. 保存冻结帧，重置选择状态，进入 selecting，调用 `overlay.show(...)`。
7. 错误映射：截屏错误记为 `.capture(e)`，其他错误记为 `.overlay`。然后清帧、结束会话、回到 idle。

### 2.4 选择阶段动作

- `cycleCandidate(offset)` 由 Coordinator 自己处理：`index = ((i+offset) % n + n) % n`，首尾相接循环。
- 其余动作交给 `SelectionReducer`（§4.2）。之后按下表决定是否结束选择：

| 动作 | 结果 |
|---|---|
| `click(additive:false)`、`manualDrag`、`confirm` | **立即结束选择**，进入当前 captureMode 对应的流程 |
| `click(additive:true)`、`setCaptureMode`、`deleteLast`、`undo`、`beginAdjustment`、`adjustRegion` | 只刷新选择层 |

- 静态模式结束时，先 `await Task.yield()` 再确认。这样不会在选择层的事件回调里就把选择层拆掉，测试锁定了这一点。
- `SelectionError`（选区无效、为空、不连通）只记到 `lastError`，**会话继续**。合成失败时关闭选择层并回到 idle。

### 2.5 静态确认 confirmSelection

1. 取 `captureBounds`，为空时抛 `emptySelection`。
2. 在**冻结帧**上裁剪合成（§3.4），**不重新截屏**。
3. 释放冻结帧，结束选择会话（恢复 AX 标志），关闭选择层。
4. 进入 previewing，打开编辑器。

### 2.6 cancel

幂等，idle 时直接返回。具体动作：generation 自增；结束选择会话；取消滚动子协调器和任务；关闭控制面板；恢复目标应用；清空帧和状态。如果当前在 selecting，调用 `overlay.close(cancelled:true)`，把焦点还给截图前的前台应用。最后回到 idle。

### 2.7 错误反馈

`lastError` 只存在属性里，**没有任何 UI 展示**，所有失败对用户都是静默的。Linux 版建议改为系统通知或 toast。

---

## 3. 冻结截屏（`S/Capture/`）

### 3.1 captureDisplays（`ScreenCaptureProvider.swift:29-93`）

1. 获取 `SCShareableContent`，在其中按 PID 找到本应用，找不到就抛 `ownApplicationUnavailable`。
2. 内容过滤器设为 `SCContentFilter(display:, excludingApplications:[自身])`，截图里不包含 ToolBox 自己的任何窗口，例如上一次打开的编辑器。
3. 显示器按 displayID 升序排列。点坐标 frame 来自 `NSScreen`，按 `NSScreenNumber` 对应到显示器。
4. `pixelSize = round(frame.size × pointPixelScale)`。例：1512×982 的屏幕在 2x 下为 3024×1964。
5. **截屏前先做预算校验**：`FrozenCaptureBudget.validate(所有屏的 pixelSize)`。
6. 逐屏截取，每屏之前检查一次是否已取消。参数为 `showsCursor=false`（不截光标）、`scalesToFit=false`。
7. **拓扑校验**：截完后再取一次显示器列表，比较每块屏的 (id, frame, width, height)。不一致就抛 `displayTopologyChanged`，用来防止截图过程中插拔显示器。

### 3.2 captureRegion（滚动截图专用）

只截单块屏幕的 ROI：先求 `region ∩ screen`，交集为空抛 `noIntersectingDisplays`；对结果尺寸做预算校验；把全局坐标转换为显示器局部坐标（`displayLocalSourceRect`）：

```
x = g.minX − s.minX
y = s.height − (g.minY − s.minY + g.height)   // 转成左上原点
```

返回的图像比请求的小时抛 `imageCropFailed`，比请求的大时裁掉多出来的部分。

### 3.3 几何：CaptureGeometry.fragments

- selection 必须是有限值且宽高都大于 0，否则抛 `invalidSelection`。每块屏的 frame 和 pixelSize 必须是有限正数，否则抛 `invalidDisplayGeometry`。
- 对每块屏求 `i = selection ∩ display.frame`，丢弃空交集。全部为空时抛 `noIntersectingDisplays`。
- 源像素矩形的计算（y 翻转成左上原点）：
  ```
  sx = px.w / pt.w ;  sy = px.h / pt.h
  minX = floor((i.minX − d.minX) · sx)
  minY = floor((d.maxY − i.maxY) · sy)
  maxX = ceil ((i.maxX − d.minX) · sx)
  maxY = ceil ((d.maxY − i.minY) · sy)
  ```
  min 向下取整、max 向上取整，即像素边界向外扩一点，最后钳制到 `[0, pixelSize]`。
- 片段排序依次按 `minX`、`minY`、`displayID` 升序。

### 3.4 跨屏合成 ScreenshotImageComposer.compose

1. 每帧图像尺寸必须严格等于该屏的 `pixelSize`，并通过预算校验。
2. **输出缩放比**取所有相交屏幕中 `max(px.w/pt.w, px.h/pt.h)` 的**最大值**。例如同时跨 1x 屏和 2x 屏时，整张图按 2x 输出，1x 屏那部分会被插值放大。
3. 输出尺寸为 `ceil(sel.w·s) × ceil(sel.h·s)`，并再做一次预算校验。
4. 画布使用 sRGB、RGBA8 premultipliedLast，初始清成**全透明**。
5. 每个片段先裁出源像素，再以高质量插值画到 `((i.minX−sel.minX)·s, (i.minY−sel.minY)·s, i.w·s, i.h·s)`。
6. **各屏之间没有覆盖的空隙保持透明** `(0,0,0,0)`。

### 3.5 内存预算 FrozenCaptureBudget

- 上限 **768 MiB**，按每像素 4 字节计算，累计值等于上限也算通过。
- 宽高必须是有限正整数；乘法或加法溢出时抛 `invalidImageDimensions`；超出上限抛 `frozenFrameBudgetExceeded`。
- 在三个地方调用：冻结前、合成时、captureRegion 时。
- 测试数据：12288×16384 正好通过，12288×16385 失败。

### 3.6 权限

- 屏幕录制权限：`CGPreflightScreenCaptureAccess`，失败后调用 `CGRequestScreenCaptureAccess`。用户拒绝后会打开系统设置。
- 辅助功能权限用于 AX 候选。事件投递权限 `CGPreflightPostEventAccess` 用于自动滚动。

---

## 4. 选择层（`S/Selection/`）

### 4.1 覆盖窗口（`ScreenshotSelectionOverlayManager.swift`）

- **每块显示器一个**无边框、非激活的 NSPanel，大小等于该屏 frame。frames 为空时抛 `emptyFrames`；displayID 重复时，先关闭已经建好的面板，再抛 `duplicateDisplay`。
- 窗口属性：
  - 层级 `.screenSaver`（1000）；
  - 透明背景，无阴影，无动画；
  - `canJoinAllSpaces + fullScreenAuxiliary + stationary`，即覆盖所有 Space 和全屏应用；
  - `acceptsMouseMovedEvents = true`。
- 焦点：
  - `canBecomeMain` 恒为 false；同一时刻只有一个面板可以成为 key。
  - `show()` 时先记录当时的前台应用，激活自己。然后**立即把键盘焦点交给鼠标所在的屏**；鼠标不在任何屏上时，交给 displayID 最小的屏。这样不用先点一下，Esc 就能生效。
  - 在哪块屏上 mouseDown，键盘焦点就转到哪块屏。
- 关闭：幂等。依次清理每个视图（关闭放大镜、清空手势状态），关闭所有面板。如果是取消，只恢复一次 **show 时**记录的前台应用。

### 4.2 选择状态与 Reducer（`SelectionModels.swift`、`SelectionReducer.swift`）

**SelectionCandidate**

| 字段 | 说明 |
|---|---|
| `providerIdentity` | `"ax"`、`"window"` 或 `"display"` |
| `source` | 候选来源 |
| `ownerPID`、`windowID`、`displayID`、`topologyGeneration` | 归属信息 |
| `role`、`title` | AX 角色和标题 |
| `hierarchyIndex` | 层级索引，0 表示最深的元素 |
| `globalRect` | 全局矩形 |

`candidateKey` 由 provider、pid、wid、role、hierarchyIndex 和矩形拼接而成，矩形先量化到 **0.25pt**。

**SelectionSessionState**

| 字段 | 说明 |
|---|---|
| `hoveredCandidate` | 当前悬停的候选 |
| `captureMode` | `staticCapture`（默认）或 `scrollCapture` |
| `selectedRegions` | 已选区域 |
| `manualRegion` | 手动选区 |
| `undoStack` | 撤销栈 |

`captureBounds` 等于 `selectedRegions` 的并集；没有已选区域时取 `manualRegion`。撤销快照只记录 selectedRegions、manualRegion 和 captureBounds，**不记录** captureMode 和 hover。判等时忽略 undoStack。

**矩形合法性**：坐标为有限值，且宽高都大于 0。

| Action | 行为 |
|---|---|
| `click(c, additive:false)` | 用 `[c]` 替换整个选择，清空 manual，记一次撤销 |
| `click(c, additive:true)` | 如果 c 已选中就移除，但移除后剩余区域必须**仍然连通**；如果未选中，c 必须与某个已选区域**相接或相交**（闭区间判断，贴边也算）。不满足时抛 `disconnectedRegion`，状态不变 |
| `deleteLast` | 删除最后一个区域并记撤销；没有区域时什么也不做 |
| `undo` | 弹出栈顶快照，没有 redo |
| `beginAdjustment` | 压入一条撤销记录，每个调整手势只压一次 |
| `manualDrag(r)` | 清空已选区域，`manual = r`，记撤销 |
| `adjustRegion(r)` | 同 manualDrag，但**不记撤销** |
| `setCaptureMode(m)` | 切换模式 |
| `confirm` | captureBounds 为空时抛 `emptySelection` |

连通性用 BFS 判断，判断依据是两两相接或相交。

### 4.3 鼠标交互（`ScreenshotSelectionView.swift`）

**mouseDown 按以下优先级处理**：

1. 通知 `onInteraction` 转移焦点，关闭放大镜。
2. 点中底部的模式按钮：派发 `setCaptureMode` 后返回，**不确认选区**。
3. 按住 **Shift 且在静态模式**：如果 hover 候选包含该点，派发 `click(additive:true)`，然后返回。**Shift 期间不开始拖拽**。滚动模式下 Shift 没有特殊作用。
4. 点中手柄：进入手柄调整，记录调整开始时的边界。
5. 双击（`clickCount == 2`）且已有选区：派发 `confirm`。
6. 点在 hover 候选内：记下待提交的候选，同时开始拖拽。
7. 其他情况：开始手动拖拽。

**mouseUp**：

- 手柄调整结束时，只清理手势状态。
- 其他情况计算 `rect = 归一化(起点, 终点)`：
  - 满足 `(w ≥ 3 || h ≥ 3) && w > 0 && h > 0` 时，派发 `manualDrag(rect)`；
  - 否则，如果有待提交的候选，派发 `click(additive:false)`；**点击候选是在 mouseUp 时才提交的**；
  - 否则什么也不做。宽或高为 0 的拖拽不会提交。

**手柄**：

- 只对候选型选区（selectedRegions）显示，**手动选区没有手柄**。
- 共 8 个（四角和四边中点），每个 8×8pt，命中区域向外扩 4pt，即 16×16。
- 拖拽时每次都用“手势开始时的边界 + 累计位移”重新计算，不会越拖越快。结果先标准化，允许翻转；宽高都 ≥ **4pt** 才派发。第一次有效调整前先派发一次 `beginAdjustment`。
- 第一次调整之后选区就变成手动选区，手柄当场消失，但当前这次拖拽仍然有效。
- 调整对象是整体的并集边界，不是单个区域。

**滚轮**（拖拽中忽略）：

- `deltaY < 0` 时派发 `cycleCandidate(+1)`，即走向更大的父元素；`deltaY > 0` 时派发 −1。
- 精确滚动（触控板）先累计，|累计值| ≥ **10** 才触发一次，然后清零；普通滚轮每格触发一次。
- 鼠标移动时累计值清零。

**右键、Tab、Space、⌘C/⌘S/⌘A**：都不处理。在选区内部按下拖动也不会移动选区。

### 4.4 键盘

| 键 | 行为 |
|---|---|
| Esc / cancelOperation | 取消 |
| Delete / ForwardDelete | `deleteLast` |
| ⌘Z | `undo` |
| Return / 小键盘 Enter | `confirm`（按住 Option 也一样，不会绕过当前模式） |
| 方向键 | captureBounds 整体平移 1pt（`adjustRegion`，**不记撤销**） |
| Ctrl + 方向键 | 朝该方向扩 1pt，每次按键都派发一次 `beginAdjustment`，并检查最小 4pt |
| Shift + 方向键 | 无效果，没有 10px 步进 |
| 松开 Shift | 如果处于静态模式且已有选区，自动 `confirm`，这就是“Shift 连点、松开提交”的流程 |

### 4.5 绘制

- 底图：每块屏把自己的冻结整屏图铺满视图，使用高质量插值。
- 压暗：
  - **只有存在 captureBounds 时才压暗**，单纯悬停或拖拽过程中都不压暗；
  - 先在全屏铺一层 `black α0.35`，再在每个已选区域内重绘原图；手动选区时就是 captureBounds 那一块。
- 边框：悬停候选、已选区域、拖拽中的矩形都画 **1pt systemBlue** 边框，路径内缩 0.5pt 以对齐像素。systemBlue 约为 `#007AFF`，深色模式下为 `#0A84FF`。
- 手柄：8×8pt，圆角 2，白色填充，1pt 蓝色描边。
- 尺寸标签：
  - 内容 `"W × H"`，**单位是点，不是像素**，数值截断取整；
  - 字体为 12pt medium 等宽，白色；
  - 背景宽为文字宽 + 24，高 28，圆角 6，`black α0.75`；
  - 水平居中于选区，位于选区**下边缘外 6pt**，不做屏幕边界钳制。
- 模式按钮：
  - 每块屏底部居中两个，各 40×34pt，底边距 18；静态按钮 x = `midX−43`，滚动按钮 x = `midX+3`，两者间距 6；
  - 选中时用强调色 α0.95 填充，未选中时用窗口背景色 α0.92；圆角 6；
  - 图标为 SF Symbols `camera` 和 `rectangle.and.arrow.up.right.and.arrow.down.left`；
  - 提示文字“截图”“滚动截图”是**硬编码中文**。
- 放大镜：
  - 是一个**独立窗口**，层级 `.screenSaver+1`，尺寸 100×100pt，圆角 6，有阴影；
  - 取源图中以光标为中心、半径 12.5 **像素**的区域（约 25×25 像素），用最近邻放大到 100pt（4 倍）；
  - 叠加网格，步长 4pt，线宽 0.5，separator α0.3；中心画白色十字，臂长 ±8pt，线宽 1；
  - 位置在光标右侧 20pt，窗口顶边对齐光标。超出**主屏** visibleFrame 的右边时翻到左侧 `x−w−20`，超出下边时改为 `y+20`。这里用主屏而不是当前屏是个 bug；
  - 鼠标移动时显示；光标在手柄上、按下、松开、移出、按 Esc 或 Enter、拖拽中都隐藏；
  - **没有颜色读数，也没有取色功能**；
  - Linux 建议直接画在覆盖层 surface 里，不要单独开窗口，因为 Wayland 不能任意摆放窗口。
- 光标：从不修改。

### 4.6 智能候选

**接线方式**（`AppDelegate.swift:80-112`）：

1. 先调用 `WindowRegionProvider.region(at:)` 找光标下的窗口。
2. 找到窗口，并且设置 `screenshot.smartElementCandidates`（默认 true）开启时，查询**该窗口所属 PID** 的 AX 树。AX 出错时只返回 `[window]`。
3. 没找到窗口时不查 AX。Coordinator 会退回到用**整块显示器**作为候选。
4. 每次鼠标移动都取消上一次查询，异步解析新位置。结果的层级索引重置为 0，也就是先选最深的元素。

**窗口候选**（`WindowRegionProvider.swift`）：

- 用 `CGWindowListCopyWindowInfo(onScreenOnly, excludeDesktopElements)` 取窗口列表，顺序为**从前到后**。
- 过滤规则：
  - 排除本进程；
  - **layer 只接受 0…3**，这样 Dock(20)、菜单栏(24/25) 和负 layer 的窗口都会被排除；
  - 宽高大于 0；
  - **不按** alpha、最小尺寸或标题过滤。
- 列表中第一个包含光标的窗口胜出。候选的 role 设为 `"AXWindow"`，`hierarchyIndex=0`。
- 不做缓存，每次实时查询。

**AX 元素候选**（`AXRegionProvider.swift`）：

1. 未获得 `AXIsProcessTrusted` 时返回 `permissionDenied`。
2. 根元素为 `AXUIElementCreateApplication(pid)`，消息超时 **0.10s**，只设置在应用元素上。
3. 在命中测试**之前**，先调用激活器（见下文）。
4. 用 `AXUIElementCopyElementAtPosition` 命中测试。失败时，`cannotComplete` 视为超时，其他错误视为不可用。
5. 从命中元素沿 `kAXParentAttribute` **向上**遍历，最多 **32 层**，总耗时上限 `max(timeout×5, 0.5s)`。每层一次性读取 Position、Size、Role、Title、Parent 五个属性。**不按 role 过滤**。
6. 过滤：排除本 PID；矩形必须为有限值且宽高大于 0；必须与某块屏幕相交。
7. 去重：x、y、w、h 都相差 ≤ **2pt** 的视为重复，保留较深的那个。
8. 与窗口合并：删除与窗口矩形相差 ≤ **1pt** 的 AX 候选，再把窗口候选**追加到末尾**。
9. 最终顺序为：最深元素 → 父元素 → … → 窗口。
10. 并发：所有请求在一个串行队列上执行，新请求会取消尚未开始的旧请求，相当于只处理最新的指针位置。结果返回后再校验 generation，过期就丢弃。

**AX 激活器**（`AXAccessibilityActivator.swift`）：

- 很多应用默认不暴露完整的 AX 树，例如 Chrome、Electron 应用（VS Code、微信）、按需构建子树的 AppKit 应用。为此对目标应用临时设置 `AXManualAccessibility`（Chromium/Electron 用）和 `AXEnhancedUserInterface`（AppKit 用）。
- 只有属性**可读且当前为 false** 时才写 true。属性不存在说明应用不支持；已经是 true 说明其他客户端（例如读屏软件）在用。这两种情况都不动。
- 只记录自己实际改过的标志，每个 PID 只激活一次。
- 选择会话结束时恢复：写回之前先重新读取，仍然是 true 才改回 false。整个过程幂等、加锁。

### 4.7 跨屏

- 选区和 hover 都用全局矩形表示，每块屏只画落在自己范围内的部分。
- 拖拽事件由 mouseDown 所在的面板接收，所以跨屏拖拽的数值是对的；但拖拽过程中，实时矩形**只画在起始屏上**，提交之后其他屏才同步显示。

---

## 5. 标注编辑器（`S/ScreenshotPreviewView.swift`、`S/Editor/`）

### 5.1 窗口

- 同一时间只有一个编辑器。`show(document:)` 会先关闭旧窗口，再打开新窗口。用 generation 丢弃过期的构建结果。
- 打开时先显示一个 320×180 的加载窗口，后台构建预览图（§5.5），完成后再换成编辑器视图。构建失败时显示红字“无法打开截图：…”。
- 标题“截图编辑”。窗口可关闭、最小化、调整大小，普通层级，**不置顶**。内容尺寸 1100×760，最小 820×540，居中显示，打开时激活应用。

### 5.2 布局（自上而下）

1. **工具栏**：
   - 8 个标注工具，依次为矩形、椭圆、箭头、画笔、高亮、文字、马赛克、序号。
   - 一条分隔线，然后是“抹除近似像素”“缩放”“识别文字”三个按钮。
   - 按钮规格：图标 17pt，按钮高 34，圆角 7。悬停时在图标右侧展开文字标签，动画 0.14s。选中时使用强调色，背景为强调色 13% 透明度。
   - 点工具按钮会选中该工具并展开设置行；再点一次已选中的工具会收起设置行。
   - 禁用规则：
     - 标注工具：在待应用抹除、导出中、OCR 中时禁用；
     - 抹除：在导出中、OCR 中时禁用；
     - 缩放：在待应用抹除时禁用；
     - OCR：在待应用抹除、导出中时禁用。
2. **设置行**（可收起）：
   - 颜色：ColorPicker，支持 alpha，默认 systemRed，约为 sRGB (1, 0.231, 0.188)。
   - 线宽：滑块 1…24，步长 1，**默认 4**。序号工具下这一项叫“大小”。
   - 文字工具附加提示“点击图片添加文字”；马赛克工具只显示提示“拖动框选以添加马赛克”。
   - 右侧有收起按钮。
3. **画布**：最小 640×300。有 OCR 结果时，右侧出现 260pt 宽的结果面板。
4. **操作栏**：撤销、重做、错误文本（红色，最多 2 行）、导出转圈、取消识别、复制、保存、关闭。按住 ⌘ 时，按钮上显示对应的快捷键提示。

### 5.3 快捷键

| 键 | 行为 |
|---|---|
| ⌘Z / ⇧⌘Z | 撤销 / 重做 |
| ⌘C | 复制，成功后**自动关闭窗口** |
| ⌘S | 保存，成功后**自动关闭窗口** |
| ⌘W | 关闭 |
| Esc | 有待应用的抹除时，取消抹除；否则关闭窗口 |
| Return | 抹除面板中为“应用”，文字输入框中为“添加” |

**不一致之处**：点击可见的“复制”“保存”按钮**不会**自动关窗，只有快捷键会。

### 5.4 缩放与平移

- zoom 范围 1.0–4.0，其中 1.0 表示适应窗口。内容尺寸为 `max(视口, 图像尺寸 × fitScale × zoom)`，放在双向 ScrollView 里，平移就是滚动。
- 普通鼠标滚轮（非精确滚动）每格 ±0.25 并吞掉事件；触控板的精确滚动照常平移。
- 捏合缩放：`clamp(起始 zoom × magnification)`。
- 缩放面板：−/+ 按钮各 ±0.25，滑块步长 0.25，显示 `Int(zoom×100)%`。非有限值一律置为 1。
- 画布按 aspect-fit 显示：`scale = min(vw/iw, vh/ih)`，居中，`contentRect = ((vw−fw)/2, (vh−fh)/2, fw, fh)`。

### 5.5 坐标与预览

- 文档中的坐标一律是**原图像素、左上原点**。
- 编辑器显示的是**缩略预览**：最长边不超过 **2048px**，`scale = min(1, 2048/max(w,h))`，sRGB RGBA8，中等质量插值，分带读取。
- 渲染预览时，所有几何量、线宽、箭头长度、字号都乘以 scale；马赛克块大小取 `max(1, round(12×scale))`。
- 每次 add、undo、redo 后都同步重渲染整张预览。

### 5.6 标注工具

所有工具的通用交互：

- 使用 `DragGesture(minimumDistance:0)`。**起点必须落在图像内**，落在留白区域时不开始草稿。之后的点会钳制到 `[0,w]×[0,h]`。
- 待应用抹除、导出中、OCR 中时不能开始绘制。
- 松手时生成数据。如果几何非法，**静默丢弃**，单击不算错误。
- 颜色和线宽在**创建时**写入标注，之后修改设置不影响已画的标注。opacity 固定为 1。

| 工具 | 数据 | 规则与常量 |
|---|---|---|
| 矩形 | `rectangle(rect)` | 宽高都 ≥ 1px，只描边 |
| 椭圆 | `ellipse(rect)` | 同矩形，在 rect 内描椭圆 |
| 箭头 | `arrow(start, end, headLength:16)` | 长度 ≥ 1px，箭头头部**固定 16 图像像素**，与线宽无关 |
| 画笔 | `stroke(points, highlighter:false)` | 距上一个点 ≥ 0.5px 才追加新点 |
| 高亮 | `stroke(points, highlighter:true)` | 采点同画笔，线宽也相同；渲染时 alpha 取 `min(opacity, 0.35)` |
| 文字 | `text(text, origin, "Helvetica", 24)` | 松手后弹出“添加文字”对话框，内容去掉首尾空白后为空时报“请输入文字”；字号**固定 24 图像像素**；单行，不换行 |
| 马赛克 | `mosaic(rect, blockSize:12, fill)` | 块大小**固定 12px**，忽略颜色和线宽；`fill` 在创建时从选区取样一次（调色板 + 随机种子） |
| 序号 | `numberedMarker(center, n)` | 单击即生成；编号从 1 开始，每成功生成一个加 1；**撤销不回退编号**，关窗后才重置 |

**草稿预览**（视图坐标）：

- 线宽为 `max(1, lineWidth×scale)`。
- 马赛克显示灰色 35% 填充。
- **箭头草稿只画直线，没有头部**。
- 序号草稿只画圆，不画数字。
- 文字没有草稿。

**校验规则**：

- 颜色各分量和 opacity 在 [0,1] 内；lineWidth > 0；transform 为有限值，且 |det| > ulp。
- 所有点和矩形在 transform 前后都必须位于图像 bounds 内。
- 文字内容和字体名非空，fontSize > 0；blockSize > 0；编号 > 0；headLength > 0。

**已知缺陷**：点的判断用 `CGRect.contains(point)`，这是半开区间。笔画拖到最右或最下边缘时，钳制后的点等于 w 或 h，校验失败，整笔被静默丢弃。矩形用 rect 包含 rect 判断，不受影响。Linux 版建议改成闭区间。

### 5.7 文档与撤销模型（`AnnotationCommandReducer.swift`）

- `ScreenshotDocument { baseImage(只读), annotations: [Annotation] }`。
- `Annotation { id: UUID, payload, style{color sRGB rgba, lineWidth, opacity}, transform(默认 identity) }`。
- payload 共 9 种：rectangle、ellipse、line（UI 未使用）、arrow、stroke、text、similarPixels、mosaic、numberedMarker。
- 命令：`setPixelEffect`、`add`、`update`、`delete`、`reorder`、`undo`、`redo`。UI 只用到 add、setPixelEffect、undo、redo。
- **快照式历史**：
  - 每条编辑命令执行前，把整个 annotations 数组压入 undo 栈，并清空 redo 栈；
  - 历史上限 **100** 条，超出时丢掉最旧的；
  - 命令执行失败时，文档和历史都不变，redo 栈也不清空。
- 错误：
  - add 遇到重复 id 抛 `duplicateAnnotation`；
  - update 或 delete 找不到 id 抛 `unknownAnnotation`；
  - reorder 越界抛 `invalidIndex`。
- `setPixelEffect` 会删除已有的 similarPixels，然后把新效果**插入到索引 0**，保证整图效果始终在矢量标注下面。
- **像素历史预算**：统计当前文档、新条目和最近 limit−1 个 undo 快照中所有 patch 的字节数，同一个 patch 只计一次，上限 **2 GiB**。超出时提示“整图调整历史已达到缓存上限，请保存后重新截图”。

### 5.8 渲染（`AnnotationRenderer.swift`）

- 分带渲染，每带不超过 **16 MiB**。先画底图（高质量插值），再把坐标系翻转为左上原点，然后**按数组顺序**逐个画标注。
- 每个标注的绘制流程：save → concat transform → 设置颜色、线宽、**round cap 和 round join**、alpha = opacity。
- 各类型画法：
  - 矩形：`stroke(rect)`，描边以几何线为中心。椭圆：`strokeEllipse`。
  - 箭头：先画主线。令 `θ = atan2(dy,dx)`，`spread = π/6`，两翼端点为 `end − 16·(cos(θ∓spread), sin(θ∓spread))`，按 翼1→end→翼2 画一条**开放的 V 形折线**，不填充。
  - 画笔：折线。只有一个点时补一个 +0.01px 的点，让圆形线帽画出一个点。
  - 文字：CoreText 单行，基线在 `origin.y + fontSize`，因此 origin 近似于文字左上角。
  - 序号：
    - 半径 `r = max(10, lineWidth×3)`，用样式颜色画实心圆；
    - 数字为白色 Helvetica-Bold，字号 `1.2r`，起点 `(cx − r/2, cy − 0.7r)`；
    - **多位数不会居中**。
  - 马赛克：
    - 创建时（`MosaicFill.sample`）：在选区内按最多 64×64 的稀疏网格**最近邻点采样**原始 baseImage（每行只读 1px 高的条带），把采到的颜色去重、按亮度排序后均匀抽取**最多 8 个**作为调色板，并生成一个 64 位系统随机种子。调色板不含位置和出现频率。
    - 渲染时：裁剪到 `rect.integral`（整像素，避免抗锯齿边缘透出原图），网格从该原点开始，步长为 blockSize，只处理可见范围内的块；
    - 每块颜色 = 两个随机调色板颜色按随机权重（0–255）混合，随机数由 `SplitMix64(种子, 列号, 行号)` 推出，**渲染阶段完全不读底图像素**；预览、分带导出、撤销重做因种子固定而一致；
    - 以 `.copy` 混合模式、alpha 1 直接覆盖，底图和之前的标注都不会透出。
    - 调色板取自**原始 baseImage**，不采样其他标注，也不采样抹除结果，所以盖在抹除区域上时，色块颜色来自抹除前的原图（内容本身不会露出）。
  - similarPixels：从 patch 中读取（缩放时外扩 1px，防止出现缝隙），以 `.copy` 混合模式、alpha 1 直接覆盖，裁剪到 rect。

### 5.9 抹除近似像素（`SimilarPixelEraser.swift`）

**UI 流程**：

- 点击按钮进入“待应用”状态。敏感度默认 **15**；如果文档里已有抹除效果，沿用它的敏感度。
- 每次修改敏感度：取消旧任务，**防抖 150ms**，在后台对整张原图计算并刷新预览。
- 进度条最多显示到 99%；完成后显示“预览已更新”。没有任何像素变化时显示“与原图像素一致”。
- “按住对比”：按下显示原图，松开显示处理结果。
- 取消：丢弃结果。应用：执行 `setPixelEffect`，rect 为整图。

**算法**：

1. 校验：敏感度 s 在 [0,100] 内；rect 为整数且在图像内；整图字节数 ≤ **512 MiB**。
2. 磁盘空间检查：所需空间为 `s==0 ? 2×bytes : 3×bytes + w×h`，另加 64 MiB 余量。缓冲区使用已 unlink 的 mmap 临时文件。
3. 按带读取（每带 ≤ 8 MiB），格式为 sRGB premultiplied RGBA8，并复制一份作为 output。
4. s == 0 时直接返回原像素，changed = 0。
5. 反预乘：alpha > 0 时 `c = min(255, (c×255 + a/2) / a)`。
6. 阈值 `T² = (s/100 × 255)² × 3`。距离用 RGB **欧氏距离的平方**，**不考虑 alpha**。
7. 按行主序遍历，每个未访问的像素作为种子：
   - alpha = 0 的像素标记为已访问后跳过，相当于屏障；
   - 从种子开始做 **BFS 4 邻接**洪水填充，对角不连通；
   - 邻居能否并入，比较的是它与**种子颜色**的距离，不是与相邻像素比较，所以渐变不会一路串联下去。
8. 每个区域计算整数四舍五入的均值 `(sum + n/2) / n`，写回时重新预乘 `(mean×alpha + 127) / 255`，alpha 保持不变。同时统计变化的像素数。
9. 输出 patch：全分辨率源、一张 2048 预览、敏感度。进度分配为：读取 0–15%，填充 15–85%，然后 90%，完成时 100%。

**测试数据**（一维 4 像素）：

| 输入 | 敏感度 | 输出 |
|---|---|---|
| `[100,110,240,250]` | 5 | `[105,105,245,245]` |
| 同上 | 100 | 全部为 175 |
| `[0,20,40,60]` | 10 | `[10,10,50,50]`（种子固定，不串联） |

### 5.10 导出

**PNG**（`ScreenshotPNGExporter.swift`）：

- 全分辨率，包含所有标注。
- 上限 `w×h×4 ≤ 512 MiB`，超出时提示“图片超过 512 MiB 导出上限”。
- 分带（每带 ≤ 16 MiB）渲染到临时 mmap 文件 `toolbox-screenshot-<UUID>.rgba`（权限 0600，以 O_EXCL 创建），再编码为 PNG。
- PNG 参数：sRGB、RGBA8、保留 alpha、非隔行，**不写 DPI**。写入失败时删除目标文件。

**复制**：

- 先导出到 `$TMPDIR/toolbox-copy-<UUID>.png`，读回内存后删除该文件。
- 剪贴板只写一个 item，**同时提供 PNG 和 TIFF 两种类型**，像素一致。
- 写入失败时恢复剪贴板原来的内容。

**保存**：

- 使用系统保存面板，只允许 png，默认文件名 **`ToolBox Screenshot.png`**，目录由系统决定。
- 打开面板前先检查是否正忙，防止重复弹出。

**通用限制**：导出中、OCR 中、待应用抹除时，复制和保存都不可用。

### 5.11 关闭

- 导出中或 OCR 中时拒绝关闭，并发出 beep 提示；标题栏关闭按钮在此期间也禁用。
- 关闭时先取消预览、抹除、OCR 等后台任务，**等这些任务真正结束后**再执行 cleanup，例如删除滚动截图的临时目录。
- 关闭时**不提示未保存**，标注直接丢弃。
- 已知问题：导出进行中调用 `show()` 时，`close()` 会被拒绝，但 `show()` 仍然会新建窗口，旧窗口从此脱离管理。

### 5.12 编辑器内 OCR

- 模型下拉框包括 PP-OCRv6 各规格、PP-StructureV3、PaddleOCR-VL、System OCR。所选模型保存在 `screenshot.ocr.settings.v1`。
- **识别对象是原始 baseImage，不包含标注**。
- 模型未安装时，弹出“下载本地 OCR 模型”确认框，显示模型大小；用户确认后先安装，再识别。
- 识别过程中可以取消，期间禁止关闭窗口。
- **结果面板**（宽 260）：
  - text 结果显示“共 N 行”，或在有选择时显示“已选 x / N 行”，下面是可选择的文本；
  - structured 结果逐块列出 kind、text、html；
  - document 结果用等宽字体显示 markdown；
  - 面板提供重置选区、关闭、复制结果三个操作。
- **画布叠加层**：
  - 按归一化多边形绘制；
  - 未选中时，text 行为黄色，structured 中表格为橙色、其他为蓝色，document 为 mint；填充透明度 8%，描边透明度 85%、线宽 1.5；
  - 选中时用强调色，填充 26%，描边线宽 2.5；
  - **叠加层不会写进导出的图片**。
- **选择逻辑**：
  - 存在 text 类型的结果时，画布上的拖拽**改为选择 OCR 行**，不能画标注，直到关闭结果为止。
  - 位移 < 4 视图点算单击：选中命中多边形（winding 规则）的最上层那一行；普通单击替换当前选择，点空白处得到“已筛选但为空”；Shift+单击切换该行的选中状态。
  - 框选：选中包围盒与选框相交的所有行。按住 Shift 时整批切换：这些行如果都已选中就全部取消，否则合并进选择。
  - 复制：text 结果复制选中的行，用 `\n` 连接；其他类型复制 plainText。
  - 行排序：两行中心 y 之差 ≤ 0.5 × 较高的行高时视为同一行，按 minX 排序；否则按 minY 排序。

---

## 6. 滚动长截图（`S/Scroll/`）

### 6.1 流程

1. 在选择层点击“滚动截图”按钮，切换到滚动模式。之后任意一个结束选择的动作都会进入 `beginLongCapture`。
2. 以选区中心查找所在窗口，生成 `ScrollCaptureTargetSnapshot`：
   - ROI = captureBounds，必须是有限值且宽高大于 0；
   - 所在窗口必须来自窗口候选，且 PID 和 windowID 都有值；
   - 窗口必须**完全包含 ROI**，否则报 `roiOutsideWindow`；
   - 所有已选区域的 PID、窗口、显示器、拓扑代次都必须一致，否则报 `ineligibleSelection`；
   - 手动框选时找不到所在窗口，报 `containingWindowUnavailable`。
3. 释放冻结帧，结束选择会话，关闭选择层，进入 `longCapturing`。
4. 激活目标应用，并记录原来的前台应用，用于之后恢复（恢复操作幂等）。
5. 读取设置：`automatic` 默认 true；`stepPixels` 默认 160，非有限值时回落到 160，再钳制到 **[40, 400]**。
6. 显示控制面板，开始捕获。
7. 成功后：关闭面板，恢复前台应用，以 `ScreenshotDocument(baseImage: 拼接结果)` 打开编辑器。cleanup 回调在编辑器关闭时删除会话目录。
8. 如果结果返回时会话已经过期，直接删除目录并恢复前台应用，不打开编辑器。
9. 取消时静默回到 idle；其他错误也回到 idle，并设置 `lastError = .longCaptureFailed`，具体错误分类不展示给用户。

### 6.2 控制面板（`ScrollCaptureControlView.swift`）

- 窗口：非激活浮动面板，尺寸 310×84，`.floating` 层级，隐藏标题，可以拖动背景，应用失去激活时不隐藏。
- 内容：上面一行状态文字，下面四个按钮：
  - **重试**：只在暂停时显示；
  - **手动**：只在自动模式下可用；
  - **完成**；
  - **取消**。
- 文案都是硬编码中文。

| 状态 | 文案 |
|---|---|
| 初始 | 准备滚动截图 |
| acquiringTarget | 正在确认目标 |
| capturingInitialFrame | 正在捕获首帧 |
| scrolling | 正在自动滚动 / 等待手动滚动 |
| waitingForStability | 正在等待画面稳定 |
| matchingOverlap、appending | 已捕获 N px |
| paused(lowConfidence) | 画面匹配不确定 |
| paused(reverseMovement) | 检测到反向滚动 |
| paused(unstableFrame) | 画面持续变化，等待稳定 |

- **位置**：在 ROI 中心所在屏幕的 visibleFrame 中，按右上、右下、左下、左上的顺序尝试四个角，边距 16。第一个“面板外扩 12 后不与 ROI 相交”的角胜出；四个角都相交时用右上；没有 ROI 时显示在第一块屏的中央。这样做是为了不挡住 ROI，也不拦截滚动事件。
- **按钮语义**：
  - “手动”通过 `resumePause(.switchToManual)` 生效，**只在暂停状态下有效**，自动滚动进行中点击没有反应。
  - “完成”会设置 finishRequested 标志。如果当前不在暂停状态，要等这一轮匹配和追加结束后才真正完成。

### 6.3 子协调器状态机（`ScrollCaptureCoordinator.swift`）

状态：`idle`、`acquiringTarget`、`capturingInitialFrame`、`scrolling`、`waitingForStability`、`matchingOverlap`、`appending`、`paused(lowConfidence | reverseMovement | unstableFrame)`、`completed(bottomReached | resourceLimit | userFinished)`、`cancelled`、`failed`。

```
capture():
  状态必须是 idle，否则抛 captureFailed
  acquiringTarget：validate()
  capturingInitialFrame：截首帧（不等待稳定）→ 新建 StripStore，progressHeight = 首帧高度
  loop:
    检查是否取消；如果 finishRequested → completed(userFinished)
    validate()；进入 scrolling；driver.scroll()
      返回 manualRequired → mode = manual，continue
    waitingForStability：captureStableFrame()
      抛 frameNeverStable：手动模式 continue；自动模式进入 paused(unstableFrame)
    当前帧尺寸 ≠ 上一帧 → 失败（frameDimensionsChanged）
    validate()；matchingOverlap：在后台线程做匹配
      forward(n)：n ≤ 0 → invalidStrip
                  appending：copyNewRows(n) → store.append
                     抛 resourceLimitReached → completed(resourceLimit)，本条 strip 丢弃
                  previous = current；noMovementCount = 0
      noMovement：previous = current；自动模式下 noMovementCount += 1，达到 3 → completed(bottomReached)
      lowConfidence / reverse：进入暂停，等待用户：
                  retry → continue（previous 不更新）
                  switchToManual → 切到手动后 continue
                  finish → completed(userFinished)
                  cancel → 取消
  CancellationError → 删除会话目录，进入 cancelled，抛 .cancelled
  其他错误 → 删除会话目录，进入 failed，原样抛出
```

- `noMovementCount` 只在 forward 时清零，暂停后不清零。
- `cancel()`：设置取消标志。如果正在暂停，以 `.cancel` 恢复；否则直接把状态设为 cancelled，循环会在下一个检查点退出。父协调器还会取消整个 Task，正在进行的 sleep 会立即抛出。

### 6.4 滚动驱动

**自动驱动**（`ScrollDriver.swift`），默认 step 160px，节奏 **180ms**：

1. 检查是否取消。
2. `CGPreflightPostEventAccess`。失败时返回 `.manualRequired`，**不弹授权请求**。
3. 执行 `validate()`。
4. 在 **ROI 中心**发送**一个**像素单位的滚轮事件，`deltaY = −step`。实现为 `CGEvent(scrollWheelEvent2Source: combinedSessionState, units:.pixel, wheelCount:1, wheel1:deltaY)`，`location` 设为 ROI 中心，经 HID tap 发出。
5. 等待 180ms，再检查一次是否取消。

整个过程没有平滑处理，也不模拟惯性。

**手动驱动**：只执行 validate，不发送任何事件，等待用户自己滚动。

### 6.5 目标守卫（`ScrollTargetGuard.swift`）

**校验时机**：开始时、每轮循环开头、发送事件前、拿到稳定帧之后。

**观察的内容**：

- 目标进程是否存活；
- 窗口列表里是否还有该 windowID 和 PID 的窗口，以及它的 bounds（换算成 AppKit 坐标）；
- 窗口中心落在哪块显示器上；
- 目标应用是否仍在前台；
- 在滚动点上，是否有同一应用的其他窗口挡在前面；
- 显示拓扑签名：对所有屏幕按 displayID 排序，取 (id, minX, minY, w, h, backingScale) 做 FNV-1a 64 哈希（offset `0xcbf29ce484222325`，prime `0x100000001b3`）。

**错误对应**（任何一条都会**直接失败**，不进入暂停）：

| 条件 | 错误 |
|---|---|
| 进程退出 | targetUnavailable |
| PID 或 windowID 不一致 / 失去前台 / 被同应用其他窗口遮挡 | targetChanged |
| 显示器或拓扑签名变化 | displayChanged |
| 窗口不再包含 ROI | roiOutsideWindow |
| 窗口 frame 任一分量偏差 > 0.5pt | targetChanged |

### 6.6 取帧与稳定性

- 每次采样调用一次 `captureRegion`（单帧截图，排除本应用的窗口，不截光标）。
- **luma 下采样**：
  - 宽度取 `min(128, 原宽)`，最小 16；高度为 `round(h × w′/w)`；
  - 转为灰度，中等插值。
- **稳定帧**：
  - 最多采 **30** 帧，每帧间隔 **120ms**；
  - 每采一帧就交给稳定性检测器，第一次判定稳定时返回该帧；
  - 30 帧全部采完仍不稳定，抛 `frameNeverStable`。
- **稳定性检测**：
  - 时间戳必须严格递增；
  - 相邻两帧的逐像素平均绝对差 ≤ **1.0**（0–255 刻度）记为一次“安静”，否则计数清零；
  - 连续 **2** 次安静判定为稳定，所以至少要采 3 帧。

### 6.7 重叠匹配（`OverlapMatcher.swift`，在 luma 帧上进行）

**配置默认值**：

| 参数 | 默认 |
|---|---|
| maximumOffsetRows | 16 |
| minimumOverlapRows | 8 |
| maximumNormalizedError | 0.08 |
| minimumConfidenceMargin | 0.01 |
| minimumTexture | 0.015 |
| outlierFraction | 0.05（钳制到 [0, 0.25]） |
| stableMeanDifferenceThreshold | 1 |
| requiredStableSamples | 2 |

**自动模式搜索范围**：

```
proj = |step| × 128 / roiWidth
maximumOffsetRows = max(16, ceil(proj × 1.25) + 4)
```

例：step 160、ROI 宽 600pt 时，maximumOffsetRows = 47。

**步骤**：

1. **固定内容掩码**（`StableContentMask`）：前后两帧中，同一行的行平均绝对差 ≤ 1 时，忽略该行。这样可以去掉固定的页眉、页脚等静态区域。掩码导致可比内容不足时，去掉掩码重试一次。
2. 两帧尺寸不同时报错。
3. **不动判定**：0 偏移下整帧（不用掩码）误差 ≤ 0.001 时，返回 `noMovement`。
4. **纹理检测**：对未被掩码的行，计算水平和垂直相邻像素差的平均值 /255。< 0.015 时返回 `lowConfidence`。
5. `maxOff = min(maximumOffsetRows, H − 8)`。< 1 时报 `insufficientComparableContent`，所以 luma 高度 ≤ 8 的 ROI 必然失败。
6. 对 offset 1…maxOff，分别计算两个方向的误差，只统计两侧行都未被掩码的像素：
   - forward：`prev[o + r]` 与 `cur[r]` 比较；
   - reverse：`prev[r]` 与 `cur[o + r]` 比较。
7. **误差函数**是截尾 SAD：
   - 收集所有像素对的绝对差，数量少于 `width × 8 / 2` 时报内容不足；
   - 排序后丢掉最大的 5%，对剩余部分取均值，再除以 255。
   - 没有做行哈希、金字塔搜索或子像素精化。
8. 每个方向分别找最优偏移，误差相同时取较小的偏移；两个方向之间取误差更小的，相同时取 forward。`second` 取**同一方向**的次优误差。满足 `best > 0.08` 或 `second − best < 0.01` 时返回 `lowConfidence`。
9. forward 时 `newRowCount = o`；reverse 时 `newRowCount = 0`，触发暂停。另外算出的 confidence 分数协调器没有使用。
10. **映射回原图**：`原图行数 = ceil(o × 原图高 / luma 高)`，钳制到 [1, 原图高]。精度只有一个 luma 行，ROI 越宽误差越大（宽 1200px 时约 9px），误差会逐步累积。

**到底判定**：自动模式下连续 3 次 noMovement。

### 6.8 行方向问题（疑似缺陷，需要真机确认）

子代理分析代码并在本机做了 CG 小实验，结论如下：

- `CGImage.cropping(to:)` 的原点实际在**左上**。
- luma 转换时先翻转再绘制，得到的第 0 行是**视觉底部**。

代码注释则假设裁剪原点在左下。两处方向错误相互抵消，整条管线内部是自洽的，但只对“新内容出现在视觉顶部”（向上滚动）的情况正确。自动驱动发送的是 `deltaY = −160`，按 CGEvent 惯例是向下滚动。按推导，此时 matcher 会判为 reverse，暂停在“检测到反向滚动”。

现有测试的合成帧都是按 CG y 向上的约定构造的，所以测不出这个问题。**这一点没有在真机上验证**。

**Linux 版**：全链路统一使用自上而下的行序：

- forward 定义为 `cur[r] == prev[r + o]`，即内容上移；
- 新行取**当前帧底部 o 行**，追加到结果的**下方**。

### 6.9 增量存储（`ScrollCaptureStripStore.swift`、`IncrementalImageComposer.swift`）

**预算**：

- 最大高度 **60 000** 行，最大 RGBA **512 MiB**；
- 计算时做溢出检查，超出时报 `resourceLimitReached`，**这一条 strip 整条丢弃**，不截断；
- 宽 2400px 时，字节上限先到，约 55 924 行。

**目录与文件**：

- 目录为 `~/Library/Caches/ToolBox/ScrollCapture/session-<UUID>/`，权限 0700。
- strip 文件为 `strip-%06d.rgba`，首帧编号 000000。内容是原始的 sRGB premultiplied RGBA8，`bytesPerRow = w × 4`。
- `metadata.json`：
  ```json
  {"version":2,"sessionID":"…","width":W,"height":H,"maximumHeight":60000,
   "maximumRGBABytes":536870912,"strips":[{"fileName":"strip-000000.rgba","startRow":0,"height":h,"byteCount":n}]}
  ```

**原子写入**（strip 和 metadata 都用）：

1. 在同目录创建 `.tmp-<UUID>`，权限 0600；
2. 写入数据并 fsync；
3. 替换目标文件；
4. fsync 目录。

每次追加时，strip 和元数据都写成功后，才更新逻辑高度。失败时删除这条 strip。

**常驻内存**：只有 previous、current 两帧原图和对应的 luma，加上正在写的那一条 strip。

**读取时的校验**（任何一项不符都报 `corruptMetadata`）：

- metadata 不是 symlink，大小 ≤ 1 MiB，version == 2；
- strips 连续，`byteCount == w × 4 × h`；
- 文件名格式为 `strip-*.rgba`，不包含 `..`，只有一级路径；
- strip 文件是普通文件，不是 symlink，实际大小与 byteCount 一致。

**`copyPixels(rect)`**：rect 必须是整数且在图像范围内。对每条相交的 strip 只做一次 seek 加 read，然后拼出所需区域。

**清理**：

- 启动时删除名称为 `session-<合法UUID>`、不是 symlink 的目录中，mtime 超过 **24 小时**的；
- 捕获失败或取消时删除本次会话目录；
- 编辑器关闭时也删除。

**Linux**：目录改为 `$XDG_CACHE_HOME/toolbox/scroll-capture/`；写入用 `O_CREAT|O_EXCL`、`O_NOFOLLOW`、fsync 加 rename，最后 fsync 目录。

---

## 7. 设置项

| 键 | 类型 / 默认 | 作用 |
|---|---|---|
| `screenshot.smartElementCandidates` | Bool / true | 是否查询 AX 元素候选；关闭后只有窗口和显示器候选 |
| `screenshot.scrollCapture.automatic` | Bool / true | 滚动截图的初始模式：自动或手动 |
| `screenshot.scrollCapture.stepPixels` | Double / 160 | 自动滚动步长；滑块范围 40…400，步进 20；读取时钳制到 [40,400] |
| `screenshot.ocr.settings.v1` | JSON（schemaVersion 2）/ `{selection: ppOCRv6 tiny, executionProvider: cpu, localOnly: true}` | OCR 模型选择；`localOnly` 必须为 true |
| `shortcuts.rules.v1` | JSON | 热键规则 |

**设置页**（`ScreenshotSettingsView.swift`）分四个分区：

1. **权限**：屏幕录制、辅助功能，各显示已授权或未授权状态，带“授权”按钮。
2. **选择**：“显示智能元素候选”开关。
3. **滚动截图**：“自动滚动”开关、“步长”滑块（显示 N px）。开启自动滚动但没有事件投递权限时，额外显示一行“事件投递”授权。
4. **本地文字识别**：解析管线、模型规格、模型状态、下载按钮（附确认框）。

---

## 8. 错误类型汇总

| 类型 | 取值 |
|---|---|
| `ScreenshotWorkflowState` | idle, preparing, selecting, longCapturing, previewing |
| `ScreenshotCoordinatorError` | permissionDenied, capture(E), overlay, selection(SelectionError), composition(E), longCaptureFailed |
| `ScreenshotCaptureError` | invalidSelection, invalidDisplayGeometry(id), invalidImageDimensions, frozenFrameBudgetExceeded, noIntersectingDisplays, missingDisplayFrame(id), imageCropFailed(id), bitmapContextUnavailable, ownApplicationUnavailable, displayGeometryUnavailable(id), displayCaptureFailed(id), shareableContentUnavailable, displayTopologyChanged |
| `SelectionError` | invalidRegion, emptySelection, disconnectedRegion |
| Scroll | cancelled, captureFailed, targetUnavailable, targetChanged, displayChanged, roiOutsideWindow, ineligibleSelection, containingWindowUnavailable, activationFailed, frameNeverStable, frameDimensionsChanged, insufficientComparableContent, invalidStrip, invalidLumaFrame, resourceLimitReached, corruptMetadata, eventCreationFailed, nonMonotonicTimestamp |
| Annotation | invalidGeometry, invalidStyle, duplicateAnnotation, unknownAnnotation, invalidIndex, historyUnavailable, historyTooLarge, imageTooLarge, storageUnavailable |

---

## 9. macOS API → Linux 对应表

| 能力 | macOS | Linux X11 | Linux Wayland |
|---|---|---|---|
| 全局热键 | Carbon `RegisterEventHotKey` | `XGrabKey`（xcb） | portal `GlobalShortcuts`；或 CLI / D-Bus 由桌面环境绑定 |
| 截屏权限 | `CGPreflight/RequestScreenCaptureAccess` | 无权限模型 | portal Screenshot / ScreenCast 授权，可用 restore_token 持久化 |
| 冻结整屏 | ScreenCaptureKit，排除自身 | XShm / `xcb_get_image` 截 root 窗口，按 XRandR 输出裁剪 | wlroots：`ext-image-copy-capture` / `wlr-screencopy`；GNOME/KDE：portal Screenshot（一张合成图，不能排除窗口）或 ScreenCast+PipeWire。**先截图再显示覆盖层**，自身窗口问题只剩旧编辑器，可在截屏前隐藏它 |
| 缩放比 | `pointPixelScale` | XRandR + `Xft.dpi` / GDK_SCALE | `wl_output.scale`、`wp_fractional_scale_v1`、xdg-output |
| 显示器拓扑 | NSScreen / 两次比较 | XRandR，`RRScreenChangeNotify` | `wl_output` / xdg-output 事件；`GdkDisplay::monitors-changed` |
| 覆盖层窗口 | NSPanel `.screenSaver`，每屏一个 | 每个输出一个 override-redirect 窗口，加 `XGrabPointer` / `XGrabKeyboard` | `wlr-layer-shell` overlay 层，`keyboard_interactivity=exclusive`，每个 `wl_output` 一个 surface（wlroots、KDE）；GNOME 只能每屏一个 fullscreen toplevel |
| 恢复焦点 | `NSRunningApplication.activate` | `_NET_ACTIVE_WINDOW` | 交给合成器处理，`xdg-activation` 只对自身有效 |
| 指针位置 | `NSEvent.mouseLocation` | `XQueryPointer` | 只有 surface 获得指针焦点后才知道 |
| 窗口候选 | `CGWindowListCopyWindowInfo` + layer 过滤 | `_NET_CLIENT_LIST_STACKING`（需反转为从前到后）、`_NET_WM_PID`、`XTranslateCoordinates`，扣掉 `_NET_FRAME_EXTENTS` / `_GTK_FRAME_EXTENTS`；按 `_NET_WM_WINDOW_TYPE` 排除 DOCK、DESKTOP、NOTIFICATION（对应 layer 过滤） | 没有通用接口：Sway 用 `swaymsg -t get_tree`，Hyprland 用 `hyprctl clients -j`，KWin 用脚本 / D-Bus，GNOME 需要 Shell 扩展；否则降级为只有显示器候选和手动框选 |
| 元素候选 | AXUIElement 命中测试 + parent 链 | AT-SPI2：`Component.GetAccessibleAtPoint(SCREEN)` → `GetExtents` → parent，沿用 32 层 / 0.5s 预算，D-Bus 超时 100ms | 同 X11，但 SCREEN 坐标常常不可靠，需要改用 WINDOW 坐标加窗口原点，或者禁用此功能 |
| 让 Chromium/Electron 暴露 AX 树 | `AXManualAccessibility` / `AXEnhancedUserInterface` | 会话总线 `org.a11y.Status.IsEnabled=true`（这是**全局开关**，恢复时同样要先读后写）；或启动参数 `--force-renderer-accessibility` | 同左 |
| 事件注入（自动滚动） | CGEvent 像素滚轮 + `CGPreflightPostEventAccess` | XTest：`XTestFakeMotionEvent`，再发按钮 4/5（只能离散滚动） | portal RemoteDesktop：先 `NotifyPointerMotionAbsolute`，再 `NotifyPointerAxis`（像素级）；或 libei；通用方案是 uinput `REL_WHEEL_HI_RES`（需要 /dev/uinput 权限）。全部失败时回落手动模式 |
| 滚动截图取帧 | 每次单帧 `captureImage` | XShm 截窗口或 ROI | ScreenCast + PipeWire 持续流（比反复调用 Screenshot portal 快很多） |
| 目标守卫 | 窗口列表、前台应用、拓扑 | EWMH 属性 + XRandR | 合成器专用接口；降级方案是监听 ScreenCast 窗口流的尺寸变化或流结束 |
| 控制面板 | 非激活浮动 NSPanel | `_NET_WM_WINDOW_TYPE_UTILITY` + above 状态 + `_NET_WM_USER_TIME=0` | layer-shell overlay；GNOME 另想办法 |
| 编辑器 UI | SwiftUI / NSWindow | GTK4（libadwaita）或 Qt6 | 同左 |
| 2D 渲染 | CoreGraphics | Cairo（`ARGB32` 是**预乘 BGRA**，注意与 RGBA premultipliedLast 的通道顺序不同）、Skia、tiny-skia | 同左 |
| 文字 | CoreText，Helvetica | Pango + PangoCairo（字体换成 Sans / DejaVu Sans Bold） | 同左 |
| PNG | ImageIO | libpng / `cairo_surface_write_to_png` / QImageWriter | 同左 |
| 剪贴板 | NSPasteboard，PNG+TIFF | GTK `GdkClipboard` / `QClipboard`，`xclip -t image/png`；**剪贴板内容需要持有者进程存活**，关窗后要交给剪贴板管理器或保持常驻 | `wl-copy --type image/png`，注意事项同左 |
| 保存对话框 | NSSavePanel | `GtkFileDialog` / `QFileDialog` | portal FileChooser |
| 颜色选择 | ColorPicker | `GtkColorDialogButton` / `QColorDialog` | 同左 |
| 滚轮来源 | `hasPreciseScrollingDeltas` | GDK scroll unit WHEEL 或 SURFACE；Qt 看 `pixelDelta` 是否为空 | `axis_source=finger`、`axis_value120` |
| 捏合 | MagnifyGesture | `GtkGestureZoom` / `QPinchGesture` | 同左 |
| 大缓冲 | mmap + unlink + F_PREALLOCATE | `memfd_create` / `O_TMPFILE` + `posix_fallocate`；剩余空间用 `statvfs` | 同左 |
| 后台任务 | Swift Task 与取消 | GTask + GCancellable / QtConcurrent / `std::jthread` | 同左 |
| 键码 | keyCode 53/36/76/51/117/123–126 | keysym：Escape、Return、KP_Enter、BackSpace、Delete、方向键；⌘ 改为 Ctrl | 同左 |
| beep | `NSSound.beep` | `gdk_display_beep` / `QApplication::beep` | 同左 |
| OCR | Vision / ONNX Runtime PaddleOCR | ONNX Runtime Linux 版可以直接复用 PaddleOCR；System OCR 可换成 Tesseract | 同左 |

---

## 10. 现有缺陷与迁移时需要决定的怪异行为

| # | 行为 | 位置 | 建议 |
|---|---|---|---|
| 1 | 滚动截图行方向疑似反了，自动向下滚动可能被判为反向（§6.8） | Scroll | Linux 版统一使用自上而下行序，按正确语义重写 |
| 2 | 所有失败只记在 `lastError`，用户看不到 | Coordinator | 加通知 |
| 3 | 笔画或箭头拖到图像右/下边缘时被静默丢弃 | Editor 校验 | 改成闭区间 |
| 4 | 撤销不回退序号编号；多位数编号不居中 | Editor | 酌情修正 |
| 5 | 马赛克调色板取自抹除前的原图（只影响色块颜色，不露出内容） | Renderer | 确认是否保留 |
| 6 | 箭头草稿没有头部 | Editor | 草稿直接复用最终渲染 |
| 7 | 可见的复制/保存按钮不自动关窗，⌘C/⌘S 会 | Editor | 统一行为 |
| 8 | 导出中调用 `show()` 会让旧窗口脱离管理 | Editor | 正忙时拒绝 show，或排队等待 |
| 9 | 手动选区没有手柄；方向键平移不记撤销 | Selection | 确认是否保留 |
| 10 | 尺寸标签单位是点，不是像素 | Selection | 建议改为显示像素 |
| 11 | 放大镜按主屏的 visibleFrame 钳制 | Selection | 改为当前屏，或直接画在覆盖层内 |
| 12 | “手动”按钮只在暂停时有效；“重试”不更新 previous，自动模式下会多滚一步 | Scroll | 修正语义 |
| 13 | 匹配精度只有一个 luma 行，误差会逐步累积 | Scroll | 在原分辨率 ±1 个 luma 行的范围内再做一次 SAD 精化 |
| 14 | 大量截图界面文案（选择层按钮、控制面板、编辑器、设置页）是硬编码中文，或在英文表里缺少条目 | 全局 | Linux 版从一开始就接入 i18n（gettext / Qt tr） |
| 15 | 关闭编辑器不提示未保存 | Editor | 可选：增加确认 |

---

## 11. 可直接复用的测试数据（迁移验收用）

以下数据都使用 AppKit 坐标（y 向上）。如果 Linux 版改用 y 向下，需要先翻转 y。

**几何与合成**：

- 选区 (0.25,0.25,0.5,0.5)，屏幕 100pt / 200px：`sourcePixels = (0,198,2,2)`。
- 混合缩放：屏 1 为 (0,0,100,100) pt、2x；屏 2 为 (150,0,100,100) pt、1x；选区 (0,0,250,100)。输出 500×200：(50,50) 为红，(250,50) 为透明 `(0,0,0,0)`，(450,50) 为蓝。
- 片段排序：三块屏 30@(100,0)、10@(0,100)、20@(0,0)，结果顺序为 [20,10,30]。
- `displayLocalSourceRect`：屏幕 (100,200,400,300) 上，全局 (100,470,50,30) 转为 (0,0,50,30)，全局 (450,200,50,30) 转为 (350,270,50,30)。

**选择层**：

- 在候选内拖拽 (20,70)→(70,90)，得到 manualDrag `{20,70,50,20}`。
- 两次手柄拖拽事件分别得到 `{10,15,35,25}` 和 `{10,20,40,20}`，只派发 1 次 beginAdjustment。
- 精确滚动 −9 不触发，再来 −1 触发，之后的 −1 不触发。
- 两个区域相距 1pt 时被判为不连通；贴边时连通。

**编辑器**：

- 1000×500 的图放进 800×800 视图：`contentRect = (0,200,800,400)`。
- 100×60000 的图预览为 33×2000，scale = 1/30。
- historyLimit = 2 时，连续添加 3 次只能撤销 2 次。
- 抹除数据见 §5.9。

**滚动**：

- 已知偏移 7 时：`newRowCount = 7`、`overlap = 25`、confidence > 0.9。
- 配置为宽 600、step 160 时，能匹配 96 行高帧中的偏移 34。
- 4 行固定页眉页脚在掩码下不影响偏移；每 97 个像素取反的稀疏动画不影响 forward 判定；纯色帧（40 对 41）判为 lowConfidence。
- 预算：59 999 和 60 000 行通过，60 001 行失败。
- 驱动：在 ROI 中心 (70,70) 发出 `deltaY = −120`；无权限时不发事件，也不请求授权。

**预算**：

- 冻结预算：12288×16384 通过，12288×16385 失败。
