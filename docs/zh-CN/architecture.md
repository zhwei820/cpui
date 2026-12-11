# 架构

写给要改 CPUI 本身的人：代码怎么分层、一帧从输入到像素经过哪些步骤、各部分之间靠什么约定配合。设计目标和接口原则见[设计](design.md)，这里不再重复。

文中用符号名（`Context::run_passes`、`Tree::layout_widths`）指向代码，不写行号；常量也写名字，具体数值以代码为准。

## 代码地图

工作区分两部分：`crates/` 是发布到 crates.io 的框架，`tools/` 是不发布的开发工具。

| Crate | 职责 | 依赖 |
|---|---|---|
| `cpui-icons` | 图标集：24 × 24 网格上的线条图标，以纯几何数据（直线、圆、圆弧）给出。`no_std`，无依赖 | 无 |
| `cpui-render` | 渲染层：字体发现与回退、文字排版、字形光栅化、CPU 合成、局部重绘、把像素交给系统显示 | `winit`、`harfrust`、`skrifa`、`zeno` 等 |
| `cpui` | 框架本体：帧模型、组件、布局、输入、主题、窗口、无障碍、平台集成 | `cpui-render`、`cpui-icons`、`winit`、`accesskit` |
| `cpui-desktop` | 单实例：后启动的进程把参数转交给已在运行的实例 | `cpui` |
| `cpui-notify` | 系统通知：发送、替换、移除，以及得知用户点了哪一条 | `cpui` |

| 工具 | 用途 |
|---|---|
| `tools/cpui-bench` | 离屏帧耗时，以及 macOS 上真实窗口的内存、CPU 和可执行文件大小，与[性能预算](performance.md)对比，超出则失败 |
| `tools/snapshots` | 把示例界面画成 `target/snapshots/*.png` 供目测；也为文档站测量组件目录的尺寸 |
| `tools/site-live` | 编译成 WebAssembly 的组件目录，作为文档站上的实时示例 |
| `tools/mobile-gallery` | 组件画廊的 iOS 和 Android 应用，以及打包它们的工程 |

依赖只朝一个方向：`cpui-icons` ← `cpui-render` ← `cpui` ← `cpui-desktop` / `cpui-notify`。`cpui-render` 不知道组件和布局的存在，只接受“在这里画这个”的调用；`cpui` 把 `cpui-render` 的部分类型（`Color`、`Rect`、`Frame`、`Font` 等）重新导出，应用一般不直接依赖 `cpui-render`。

`cpui` 的公开 API 分两层：

- **应用层**：`App`、`Ui`、各个组件、`Style`、`Theme`。写界面只需要这些。
- **宿主层**：`Context`、`Input`、`FrameOutput`、`Offscreen`。用于在测试里驱动帧，或接入自己的事件循环。`cpui::run` 内部的事件循环也只通过这一层驱动 `Context`。

### `cpui` 内部模块

| 模块 | 内容 |
|---|---|
| `app`（`app/runner.rs`、`app/view.rs`、`app/touch.rs`） | 入口 `run`、`Options`、事件循环 `Runner`、单个窗口 `View`、触摸手势 |
| `context`（及 `context/*`） | `Context`：界面状态和帧流水线。子模块按主题拆分：`damage`（局部重绘）、`focus`（键盘焦点）、`pointer`（悬停、点击、拖动、滚动路由）、`text`（标签文字的换行与选择）、`labels`（跨遍缓存的已换行标签）、`images`（缩小图片的缓存）、`snap`（滚动吸附）、`settings`（主题、外观、语言等设置）、`touch`（触摸文字选择） |
| `ui`（及 `ui/*`） | `Ui` 构建句柄，每个组件一个文件；`ui/widget.rs` 定义 `Response`、`Widget` trait 和 `Element` |
| `element` | `Content`：布局节点画什么；`Cmd`：`Ui::canvas` 录下的绘制命令 |
| `layout` | 弹性布局 `Tree` |
| `paint` | 按前序遍历把布局树画进 `Frame` |
| `style`、`theme` | `Style`（布局和外观）与 `Theme`（设计令牌） |
| `id` | `Id` 的派生和不分配内存的 `FxHasher` |
| `input`、`action` | 一帧的输入 `Input`；动作 `Action` 与快捷键表 `Keymap` |
| `edit`、`wrap`、`rich` | 按字素簇编辑与撤销历史；不分配内存的换行（含中日文禁则）；多样式段落 |
| `motion`、`inertia` | 过渡的时长与缓动；触摸甩动和滚轮的惯性 |
| `access` | 把界面描述成 AccessKit 树，执行辅助技术发来的动作 |
| `window`、`clipboard`、`file_dialog`、`date`、`locale`、`i18n` | 窗口标识与请求、剪贴板图片、文件对话框、日期、框架内置文字、Fluent 翻译（`i18n` 特性） |
| `platform`（及 `platform/*`） | winit 没有提供的系统功能，按平台分目录 |
| `offscreen`、`doctest` | 无窗口绘制；文档示例的离屏运行器 |

## 一帧的生命周期

```text
系统事件 (winit)
  │  View::input：转成 Input，累积到 ctx.input，请求重绘
  ▼
Runner::window_event(RedrawRequested) → Runner::frame → View::frame
  │
  ▼
Context::draw
  ├─ run_passes            构建 → 布局，最多 MAX_PASSES 遍，直到稳定
  │    └─ pass
  │         ├─ build               调用 App::ui，生成布局树和各种登记表
  │         ├─ Tree::layout_widths 宽度：先自底向上求内容，再自顶向下分配
  │         ├─ wrap_texts          按得到的宽度给文字换行，写回高度
  │         ├─ Tree::layout_heights 高度，然后放置（含滚动偏移）
  │         └─ after_layout        裁剪区、图层、不透明度，清理不再声明的状态
  ├─ declare_hints         告诉渲染器哪些区域是不透明的纯色底，可以省掉背景填充
  ├─ declare_damage        与上一帧逐节点比较，声明变化区域
  └─ Renderer::draw(paint) 只在变化区域里重画
  ▼
FrameOutput
  │  View 应用：光标、输入法、剪贴板、标题、窗口尺寸、打开/关闭窗口……
  │  有辅助技术时：Adapter::update_if_active(Context::accessibility)
  ▼
Runner::about_to_wait：取所有窗口最早的唤醒时间；没有就 ControlFlow::Wait（空闲时不占 CPU）
```

下面按这个顺序展开。

## 构建：`App::ui` 和 `Ui`

### 声明即放置

每个组件方法（`ui.button(…)`、`ui.text(…)`）返回一个构建器，通常是 `Element<W: Widget>`。链式调用只改构建器里的设置；读取结果（`.clicked()`、`.response()`）或语句结束时 `Element` 被 drop，这时才真正放置组件（`Element::place`）。容器（`Container`）同理：传入子组件闭包（`.children(…)`）或 drop 时放置。构建器都在栈上，不分配内存。

放置做两件事：

1. 往布局树里加节点（`Ui::open` / `Ui::leaf` → `Tree::open` / `Tree::leaf`），同时往 `Context::elements` 推一个同下标的 `Content`，说明这个节点画什么（盒子、文字、输入框、复选框、canvas 命令、图片、自定义区域等）。
2. 往 `Context` 的各种按帧登记表里登记：可交互组件（`widgets`）、可聚焦组件（`focusables`）、滚动区（`scrollers`）、无障碍记录（`access`）等。这些表在 `Context::build` 开头整体 `clear()`，容量保留。

### 交互结果为什么当场可用

组件的位置用的是**上一遍**布局的结果。`Response` 里的 `hovered`、`clicked` 等，是用上一遍记下的矩形（`Context::rects`）和本帧输入算出来的，所以在声明那一行就能返回。代价是：如果点击改变了状态，而状态影响了此前已经声明过的组件，本遍的界面就过时了——这由下面的多遍构建解决。

### 组件 Id

`Id` 是一个 64 位哈希，由**父 Id + 组件种类 + 该种类在同一父级下的序号**派生（`Ui::next_id`，种类见 `ui.rs` 里的 `Kind`）。每进入一个容器（`Ui::nested`）序号清零。因此：

- 同样的界面结构，每帧得到同样的 Id，框架据此跨帧保留状态。
- 只按种类计数，所以条件显示的一段文字不会改变它后面按钮的 Id。
- 增删项的列表要用 `ui.key(k, …)` 给每项一个显式键，否则状态会跟着序号错位。

### 框架持有的状态

应用数据由应用持有，通过 `&mut` 绑定；界面状态（展开、打开、滚动位置、焦点、动画进度、输入框的撤销历史等）由 `Context` 按 `Id` 保存在 `IdMap` 里。大多数这类表记录“最后一次被声明的帧号”，`Context::after_layout` 里用 `retain(|…, seen| seen == frame)` 清掉本帧没声明的项：组件不再出现，它的状态就随之释放。对话框例外，会多留一帧，因为它可能在打开的那一帧还没被声明。

`Ui::local` 让应用的自定义组件也能用同一机制保存状态。

### 主题作用域

`Ui::with_theme` 让一段子树使用另一个主题。构建时记录这段子树的节点区间（`ThemeScope`），`Context::scope_nodes` 再给每个节点标上所属作用域。绘制时只需读主题里的少数颜色（`paint::Ink`），其余在构建时已经写进了 `Style`。

## 多遍构建与收敛

`Context::run_passes` 先构建一遍，然后只要还“没稳定”就再来一遍，最多 `MAX_PASSES` 遍。没稳定（`Context::unsettled`）指：

- 本遍有输入或动作改变了状态（`settle`）；
- 某个容器得到的宽度与构建时假设的不同、canvas 的尺寸变了等需要重新布局的情况（`relayout`）；
- 指针下的组件变了（`hover_changed`）；
- 刚触发了动作（`triggering`）——动作在下一遍才对按钮报告为已点击，所以常见的是三遍。

后续各遍（`Context::resume`）不再重复消费输入，过渡动画也不再前进（`dt = 0`），只重新计算悬停并重建界面。到达上限仍不稳定，或主题还在渐变，就设置 `repaint`，在下一帧继续。

结果是：呈现出来的画面总与当前状态一致，点击造成的变化不会晚一帧出现。

某些输入必须在一个按键生效之后才处理（`Input::hold_later` / `release_held`），辅助技术的请求每遍只执行一个（`apply_access_request`），它们都会推动额外的遍数。

## 布局

`layout::Tree` 是一棵按**前序**存储在 `Vec<Node>` 里的树：子节点紧跟父节点，一棵子树占一段连续下标（`Node::end` 是子树末尾）。这让“跳过整棵子树”“自底向上遍历”（倒序遍历即可）都很便宜，缓冲区也能跨帧复用。

算法是简化的 flex 布局，每个轴分两步：

1. **fit**（倒序，自底向上）：根据内容和子节点求每个节点的固有尺寸。
2. **grow**（正序，自顶向下）：按 `Sizing`（`Fit` 适应内容、`Grow` 按权重分剩余空间、`Fixed`、`Percent`）把剩余空间分给子节点，处理最小/最大值冲突（`frozen`）和可收缩的文字（`shrink`）。

宽度先算（`Tree::layout_widths`）；然后 `Context::wrap_texts` 按得到的宽度给文字换行，得出高度；再算高度并放置（`Tree::layout_heights` → `place`）。放置时应用滚动偏移，滚动偏移是**整物理像素**（`Node::scroll`），这样滚动后内容覆盖的仍是同一组像素，渲染器可以直接搬移像素。

节点还可以是：

- **浮层**（`Node::float`，`Place::Below`/`Anchored`/`Center`/……）：不占父级空间，相对锚点或窗口定位，放不下时翻到另一侧。弹出框、菜单、提示都是浮层。
- **钉住**（`Node::pin`）：不占空间、不随内容滚动，比如滚动条。
- **换行**：可换行的行容器会断成多行（`break_lines`、`place_lines`）。

换行本身（`wrap` 模块）实现 Unicode 断行算法和中日文禁则，不分配内存。测量和断行一段文字比布局本身贵得多，所以 `context::labels` 把上一遍已换行的标签按字体和文字缓存起来，跨遍、跨帧复用。

虚拟列表（`Ui::list`、表格主体）只构建可见的行：用上一帧的滚动位置和行高算出可见范围，只为这些行调用应用的闭包；行高不一时，`ui/list/rows.rs` 记住各行高度，并在上方的行变化时让视口里的行保持不动。

## 绘制

`paint::paint` 先把不透明的纯色底（base rects）交给渲染器，然后按图层从低到高绘制。图层在 `Context::after_layout` 里分配：

- 根和普通节点继承父节点的图层和裁剪区；
- 每个浮层新开一个图层，按声明顺序叠加，并且不受父级裁剪；
- `Style::clip` 的节点把裁剪区收窄到自己的矩形（同时算出物理像素的裁剪区 `clips_px`）；
- 不透明度沿树相乘（`opacities`）。

`paint_range` 在一个图层内前序遍历：不可见的节点跳过，不可见的裁剪容器连同子树一起跳过；圆角裁剪容器走 `paint_rounded_clip`；其他节点由 `paint_node` 按 `Content` 画出背景、边框、阴影、文字、控件形状、canvas 命令等。滚动区里的节点通过 `Frame::shifted` 画在“未滚动的位置 + 整像素偏移”处，以便和搬移的像素对齐。

`Ui::canvas` 在构建时把绘制命令录成 `Cmd`，到绘制阶段重放；命令参与下面的比较，没变就不重画。`Ui::custom_area` 则在绘制阶段回调 `App::paint`，直接拿到 `Frame`——它可能因为局部重绘而在一帧里被调用多次，所以只能画，不能改状态。

## 局部重绘

这是 CPUI 空闲时不占资源、变化时只付出局部代价的关键，分两侧实现。

**框架侧**（`context/damage.rs`）：

- `Context::declare_damage` 为每个节点算一个 `Paint`：它画在哪（`ink`）、画了什么的哈希（`look`）、以及“画了什么 + 在哪”的哈希（`hash`）。与上一帧的同下标节点比较，`hash` 不同就把新旧两个矩形声明为损坏区（`Renderer::damage_next_frame`）。主题、窗口尺寸或缩放变化时整窗重画。
- 如果只是某个滚动区的内容整像素移动了，并且搬像素比重画划算（例如内容里有大量阴影），就只声明一次搬移（`moved_area` / `declare_moved` → `Renderer::scroll_next_frame`），渲染器复制像素、只补画露出的条带。
- `Context::declare_hints` 找出不透明、无圆角、无边框的纯色背景，作为 base rects 与窗口背景一起填充（`base_next_frame`）；或找出最大的不透明 canvas，告诉渲染器这块不用填背景（`cover_next_frame`）。

**渲染器侧**（`cpui-render` 的 `renderer`）：

- 声明的损坏区合并进 `Region`，它最多保存 `region::MAX` 个不相交矩形，用固定数组，不分配内存；超出时合并成面积增长最小的组合。
- 交换链里的缓冲区有“年龄”：一块缓冲区可能错过了最近几帧。`Renderer` 保存最近 `HISTORY` 帧的变化，`plan` 把这块缓冲区错过的变化合并起来一起补画。年龄未知或太老、变化区域超过窗口的 `PARTIAL_LIMIT` 成、尺寸/缩放/背景/字体等变了，都整帧重画。
- 局部重画时，绘制闭包对每个损坏矩形各运行一次，画布被限制在该矩形内，并先填好背景。
- 声明为空、没有失效、显示端保留着上一帧时，整帧跳过，什么都不画。

## 渲染层 `cpui-render`

渲染器是立即模式的：没有场景图，也没有图层树。调用方每帧给 `Renderer::draw` 一个闭包，在里面对 `Frame` 依次调用绘制方法，像素按调用顺序直接写进目标缓冲区。

| 模块 | 内容 |
|---|---|
| `renderer` | `Renderer`、`FontSystem`、`Snapshot`；帧循环、损坏规划、离屏目标 |
| `draw/frame` | 公开的 `Frame`：逻辑像素到物理像素的换算，裁剪/不透明度/平移栈（`within`、`within_rounded`、`with_opacity`、`shifted`），矩形、路径、渐变、描边、阴影、文字 |
| `draw/frame/effects` | 截取与恢复像素（`Capture`）、淡入淡出、壁纸层 |
| `draw/frame/cells` | 等宽网格里的文字（终端类界面），含 emoji 序列和连字 |
| `draw/canvas` | `Canvas`：物理像素缓冲区及各种填充、混合、阴影、字形贴图；`wide` 是带运行时 AVX2 选择的跨度循环 |
| `region`、`cache`、`parallel` | 损坏区域；两代缓存 `Generations` 与描边遮罩缓存；行带线程池 |
| `vector`、`gradient`、`geometry`、`color` | 路径（经 `zeno` 光栅化）、渐变、`Rect`/`Corners`、`Color` |
| `png` | 自带的 PNG 解码（emoji 位图、图片）和编码（剪贴板） |
| `present` | 把缓冲区交给系统显示，按平台分后端 |
| `text` | 字体、排版、光栅化，见下节 |

几个要点：

- **颜色和坐标**：颜色是非预乘的 sRGB `0xAARRGGBB`；`Frame` 接受逻辑像素，乘以 `Renderer::scale`（系统缩放 × 应用缩放）得到物理像素。
- **阴影**不做模糊，而是对圆角矩形的有符号距离做平滑衰减，解析地算出来，可跳过被不透明内容覆盖的像素（`Covered`）。
- **多线程**：进程级线程池（`parallel`）懒创建，最多 `MAX_THREADS` 个线程（调用线程算一个），一次只运行一个任务，按行带切分缓冲区。只有重画面积达到 `PARALLEL_PIXELS` 时才用。字形混合会先排队（`Pending`），到 `Frame::flush`、队列满或要画与之重叠的东西前（`settle`）再分带并行混合，以保持绘制顺序。
- **不分配内存**：`Region` 用固定数组，`Scratch`、`VectorScratch`、图层缓冲区等长到够用后复用。

### 文字

- **字体发现与回退**（`text/font`、`font_path`、`font/candidates/*`）：字体文件按需 mmap。每个字体槽是一个字体的一个字重；一个字族的回退链是主字体、它后面列出的字体、相关字体类别，最后是平台回退。链上都没有的字符再问系统：macOS/iOS 用 CoreText，Linux 用 fontconfig（dlopen 加载，缺失时退回固定路径），Android 解析系统的 `fonts.xml`，Windows 按 Unicode 区段选字体。对同一区块反复找不到时不再问系统。中日韩字形按应用的语言、再按用户的区域设置选择。
- **排版**（`text/line`、`shaper`）：复杂文字（双向、需要整形的文字）先用 `unicode-bidi` 分段，再用 harfrust 整形；简单的从左到右文字（数字、标点、中日韩、emoji）逐字符排，走前进宽度缓存和 ASCII 快速路径。`squeeze` 处理中日文标点挤压。
- **光栅化**（`text/glyphs`）：skrifa 取轮廓（可选自动微调，只移动垂直方向），zeno 光栅化成遮罩。水平位置按四分之一像素对齐，全角字符和 emoji 对齐整像素。次像素抗锯齿以 3 倍分辨率光栅化再做 LCD 滤波。缺失的粗体/斜体由加粗描边和倾斜合成。彩色字形来自 COLR v0 图层或 sbix/CBDT 位图。
- **缓存**：字形位图、整行排版结果、单词排版结果等都用两代缓存（`cache::Generations`）：新一代超过上限时在帧开始轮换，旧一代里被再次用到的条目搬回新一代。这样常用的留下，不用的在两次轮换后自然淘汰，且不需要逐条记录访问时间。
- **线程**：`FontSystem` 内部是 `Rc<RefCell<…>>`，只能留在创建它的线程；同一线程上的多个窗口共享它。

### 呈现

每个后端模块提供同名的 `Presenter` 类型，由 `present.rs` 按 `cfg` 选用一个，方法一致（`frame`、`resize`、`retains`、`purgeable_at`、`make_idle_purgeable`、`set_occluded` 等），报告每块缓冲区的年龄供损坏规划使用。

| 平台 | 后端 |
|---|---|
| macOS、iOS | 直接画进 `IOSurface`，作为专用 `CALayer` 的内容显示，无额外拷贝；最多 `MAX_SURFACES` 块，全忙时短暂等待，仍没有就跳过这一帧（`FrameOutput::drawn` 为假） |
| Android | 自持缓冲区，锁定 `ANativeWindow` 时带脏区，只拷贝变化部分 |
| Windows、Linux 等 | `softbuffer`，系统保留窗口其余内容时用 `present_with_damage`；透明窗口在 Windows 上走分层窗口（`UpdateLayeredWindow`），在 Wayland 上走自己的 `wl_shm` 缓冲区 |
| 浏览器 | 只把画过的矩形 `putImageData` 到 canvas |

空闲一段时间后，显示缓冲区会被释放或标记为可清除（`purgeable_at` / `make_idle_purgeable`，由 `View::poll` 在不画帧时也按时触发）；窗口被遮挡或进入后台时更早释放。这是空闲内存接近空窗口的原因。

## 事件循环与多窗口

`cpui::run` 创建 winit 事件循环，`app::runner::Runner` 实现 `ApplicationHandler`：

- 每个窗口是一个 `app::view::View`，持有自己的 `Context`（界面状态各自独立）和 `Surface`（winit 窗口、`Renderer`、平台附加状态 `Native`、AccessKit 适配器）。移动端挂起时 `Surface` 被销毁，恢复时重建。
- 应用对象 `A: App` 只有一个，所有窗口共享；字形缓存（`FontSystem`）也共享。
- `View::input` 把 winit 事件转成 `Input` 字段（指针、按键、文字、输入法、滚轮、捏合、拖入文件等），并请求重绘。
- `Runner::frame` 画完一个窗口后，把会影响其他窗口的输出统一处理：主题/外观/语言/文字大小/缩放同步到所有窗口；本窗口有输入时重绘其他窗口（应用状态可能变了）；打开、关闭、隐藏窗口的请求交给 `Runner::apply`，之后调用 `App::update`。
- `App::update` 在启动、`Waker` 唤醒、窗口关闭后运行，即使没有窗口也会运行，供托盘类应用读取其他线程发来的消息。`Waker` 通过 `EventLoopProxy` 发送 `Event::Wake`。
- `Runner::about_to_wait` 从各窗口的 `View::poll` 取最早的唤醒时间（动画、提示延迟、缓冲区释放、触摸长按等）；都没有就 `ControlFlow::Wait`，进程彻底睡眠。
- 有平台帧时钟（`platform::FrameClock`：Apple 的 `CADisplayLink`、Android 的 Choreographer、Windows 的 `DwmFlush` 线程）时，动画按显示刷新节奏驱动；否则按定时器。

环境变量 `CPUI_TRACE` 会把事件和每帧的绘制、损坏面积、是否需要重绘打到 stderr，用来找不必要的重绘。

## 平台层

`platform` 模块补上 winit 没有的系统功能。它不是 trait，而是一组 `pub(crate)` 自由函数，函数体内用 `#[cfg]` 选择后端（`platform/apple`、`windows`、`linux`、`android`、`web`），事件循环只调用这一层。主要内容：

| 功能 | 实现 |
|---|---|
| 浅色/深色外观 | Linux 读 XDG 桌面门户的 `color-scheme` 并监听变化；Windows 读注册表并监听；Android 经 JNI；Apple 和浏览器用 winit |
| 文字大小、字体设置 | Wayland 用门户（GNOME 键），X11 用 XSETTINGS 和 `Xft.*` 资源，Windows 读注册表和 `SPI_GETFONTSMOOTHING*`，Android、iOS 读系统字号 |
| 剪贴板 | Apple 用 `NSPasteboard`/`UIPasteboard`；Windows 用 Win32；Linux 只用 X11 `CLIPBOARD`（Wayland 下经 XWayland），由后台线程服务；Android 和浏览器只支持文字 |
| 文件对话框 | macOS 用 `NSOpenPanel`/`NSSavePanel`；Windows 在单独线程调用通用对话框；Linux 先用门户的 `FileChooser`，没有则用 `zenity`/`kdialog`。结果经事件循环代理回到窗口，应用在之后的帧读取 |
| 标题栏 | macOS 一体化标题栏的按钮位置和双击行为；Windows 自绘标题栏的最大化按钮命中测试（让 Snap Layouts 生效）和无边框窗口的缩放边框 |
| 其他 | Windows 精确触控板（Direct Manipulation）、应用角标（Dock、任务栏覆盖图标）、屏幕布局、本地日期 |

Linux 上的 D-Bus 是手写的最小客户端（`platform/linux/dbus.rs`），因为只需要门户的少数调用和信号，不值得引入一个库。

## 无障碍

组件在构建时把角色、标签、状态、数值等推入 `Context::access`（字符串放在共享的 `strings` 缓冲区里，只记区间）。只有当辅助技术处于活动状态时，`View::frame` 才会通过 `accesskit_winit::Adapter::update_if_active` 调用 `Context::accessibility`，把这些记录组装成完整的 AccessKit 树：父节点取布局树上最近的、有记录的祖先；模态对话框下层的内容被隐藏；为子节点代言的角色（如按钮）不再暴露子节点。

辅助技术发来的动作（点击、聚焦、设值、增减）排入 `access_requests`，在构建遍中逐个执行。

集成测试也借助这棵树：测试驱动器按角色和标签查找组件，再点击它的中心。

## 附属 crate

- **`cpui-desktop`**：Unix 上是锁文件 + Unix 域套接字（放在私有的 `XDG_RUNTIME_DIR` 或权限 0700 的临时目录），Windows 上是按用户区分、拒绝远程客户端的命名管道；移动端和浏览器总是视为已持有。后启动的进程把工作目录和参数按自定义的长度前缀格式发过去，等对方确认后退出；运行中的实例由后台线程收下，通过 `cpui::Waker` 唤醒应用，应用在 `App::update` 里取出。
- **`cpui-notify`**：Apple 用 `UNUserNotificationCenter`（需要应用包），Windows 用 WinRT toast（注册 AUMID），Linux 经 zbus 调用 `org.freedesktop.Notifications`。点击都经同一个共享队列唤醒 `Waker`，应用调用 `clicked()` 取出。
- **`cpui-icons`**：图标是纯几何数据，由 `icons!` 宏生成 `IconName` 及其关键词和分类；`std` 特性只多出 SVG 输出。`cpui` 用描边把它们画出来，并按像素网格对齐。

## 测试与工具

- **单元测试**放在模块旁的 `module/tests.rs`。
- **行为测试**在 `crates/cpui/tests/integration/`，编译成一个测试程序。`common.rs` 的 `Driver` 用 `Offscreen` 和 `Context` 离屏驱动应用（关闭动画），通过无障碍树找组件，直接写 `ctx.input` 来点击、按键、输入文字。
- **影响整个进程的测试**单独成文件：`tests/i18n.rs`（翻译是进程级的）、`tests/zero_alloc.rs`（用计数分配器断言稳定帧不分配内存）。
- **文档示例**都作为测试运行：接口示例用 `cpui::doctest::show` 离屏跑两帧；`docs/` 里的指南通过 `lib.rs` 的 `guides` 模块以 `include_str!` 编译成文档测试。
- 绘制和布局改动跑 `cargo run -p cpui-snapshots` 看图；每帧都会执行的代码跑 `cpui-bench`。完整的检查命令见[贡献说明](../../.github/CONTRIBUTING.zh-CN.md)，`Makefile` 有常用入口。

## 改代码时要守住的约定

- **稳定帧不分配内存。** 每帧用到的集合在 `Context` 里长期持有，每帧 `clear()` 复用；文字写进复用的 `strings` 缓冲区，用 `Range<u32>` 引用；哈希用不分配的 `FxHasher`。新加的按帧数据照此处理，`tests/zero_alloc.rs` 会发现违例。
- **节点下标对齐。** `Context::elements`、`clips`、`layers`、`opacities`、`paints` 等与 `tree.nodes` 一一对应。加节点必须经过 `Ui::open` / `Ui::leaf`。
- **构建可以重复。** `App::ui` 一帧里可能运行多遍；有副作用的请求（打开窗口、复制、标题等）只记录在 `Context` 里，帧结束时经 `FrameOutput` 统一发出，并且只在变化时发出（如 `Shown`）。
- **状态以声明为准。** 按 `Id` 保存的状态，在不再被声明的那一帧结束时清理；新加的状态表要加入 `after_layout` 的清理。
- **画什么要能比较。** 影响像素的东西都必须进入 `Paint` 的哈希（`context/damage.rs`），否则改了不会重画。
- **滚动按整物理像素。** 这样滚动可以搬像素，裁剪也随内容整像素移动。
- **`unsafe` 默认禁止。** 需要的平台模块在顶部 `#![allow(unsafe_code)]` 并写明理由，每个 `unsafe` 块带 `// SAFETY:` 注释。
- **依赖有成本。** 可执行文件大小是预算的一部分，新依赖需要理由，版本统一在根 `Cargo.toml` 的 `[workspace.dependencies]` 声明。
