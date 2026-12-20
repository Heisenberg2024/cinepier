# CinePier

## 项目与基线

- 品牌 CinePier，专为 Apple Silicon 打造的原生 AI 视频播放器。GitHub 仓库 [Heisenberg2024/cinepier](https://github.com/Heisenberg2024/cinepier)，简介为 `Native AI Video Player for macOS`。本地 `origin` 使用 `https://github.com/Heisenberg2024/cinepier.git`。
- Swift 包、可执行程序和本地发行文件用 `CinePier`。应用标识 `com.heisenberg2024.cinepier`，只注册 `cinepier://`。偏好、历史和系统授权独立，Max 模型优先从 `Application Support/CinePier` 读取，缺失时只读兼容旧位置。
- `script/package-resources.sh` 从 1024 像素 `AppIcon.png` 生成开发和发行用的 AppIcon.icns，在副本中固定资源包标识为主应用标识加 `.resources` 并重新签名。欢迎页载入 `Sources/CinePier/CinePier.svg`，中英文界面资源在 `Sources/CinePier/Localization/`，与着色器同在 `CinePier_CinePier.bundle`。构建和测试保留 `SRV_*` 参数，早期验收归档保留当时的产物名和哈希。
- GPL-3.0-or-later。SwiftPM tools 6.4，Swift 5 模式，macOS 26+。开发机 macOS 27.0.1 arm64、M3 Max、36 GiB。2026-12-18 从干净的 `2599bca` 开始。最初缺少 mpv 开发头文件，`bash run-tests.sh` 在 Cmpv 编译时报错。
- 应用是 SwiftUI / AppKit，入口 `CinePierApp` 共享 `PlayerViewModel`。播放时钟独立刷新，菜单订阅 MenuState。纯逻辑和测试分别在 CinePierCore 和 CinePierCoreTests，播放器集成测试在 CinePierTests。
- 基线仅处理本地路径。libmpv 用 vo=libmpv、hwdec=auto-copy，事件线程通知主队列，独立 renderQueue 将软件 RGB 写入 IOSurface 像素缓冲池。16 位 rgba64le 失败回退 bgr0；这一步需要 CPU 可见内存，非解码表面直出。基线用 CVMetalTextureCache 包装，命令完成前保留源缓冲。
- Renderer 保留两帧和光流，按主机时钟延迟一个源帧，mpv 负责同步并补偿 audio-delay。Vision 光流异步丢弃过期结果。2x 优先 MetalFX 中点，3x 或回退使用 Warp。随后 Classic 或 Neural（MetalFX 2x、降采样、锐化），再做独立超分和等比绘制。主要开销是软件拷贝、Vision 延迟、重复处理和大尺寸中间纹理。文字字幕后置，位图字幕随画面处理。
- 开发前的 HDR 仅识别元数据，图层为 SDR。第四阶段的播放变化见下文。Max 的 Real-ESRGAN 只用于离线导出，播放预览 Neural。MediaImporter 调用 FFmpeg，字幕用 Speech 和 FoundationModels，VideoExporter 独立走 AVFoundation、Metal、HEVC，禁止 HDR 导出。
- 开发用 `bash run-tests.sh`、`SRV_BUILD_ONLY=1 bash make-app.sh`，构建缓存放在系统临时目录。`bash make-dist.sh` 用 Homebrew 依赖打包、附许可证、本地签名并生成 zip。不自动发布。

## 界面偏好

- 2026-12-20，`CinePierApp` 的 SwiftUI `Settings` 场景注册 ⌘,，播放中也可从“更多”进入。自定义 `.appSettings` 命令放在同一场景，放在播放器场景会出现两个入口。空格、方向键、M 和 F 只在播放器获得焦点且未打开网址表单时生效。
- `PlayerViewModel.interface` 单独发布 `appAppearance` 和 `interfaceLanguage`，默认均为 `system`。外观通过 `NSApp.appearance` 在跟随系统、浅色、深色间切换。设置与现有播放器共享音量、画质预设、超分辨率、HDR 输出和无痕状态，切换外观或语言不重建 Metal 视图。
- `PlayerStrings` 按 macOS 语言优先级从 SwiftPM 资源包选 `zh-Hans` 或 `en`，缺省回退英文。应用界面与字幕识别、翻译语言独立。进度和错误在显示时本地化。打包时另将简体中文 `InfoPlist.strings` 放入主包。`InterfacePreferencesTests` 核验偏好、语言匹配、文案与格式参数，`PlayerInterfaceTests` 核验切换时的画面身份与尺寸。
- `MenuBarLocalization` 在语言切换、窗口聚焦和菜单重建时更新“文件、编辑、显示、窗口、帮助”等标题与已知命令，保留原响应链和快捷键。AppKit 按启动语言识别“显示”，改名后原生全屏命令可能移到“窗口”，此时由 SwiftUI 在“显示”补上 ⌃⌘F。帮助搜索框、第三方服务和系统对话框仍由 macOS 管理。`MenuBarLocalizationTests` 覆盖双向切换、原生命令、动态菜单与用户内容隔离。
- `PlayerAbout` 和打开、保存面板的应用文案订阅同一语言设置，面板打开后不重写文件名。轨道语言、性能数据、mpv 已知错误按界面语言显示，媒体标题和外部诊断保留原文。对比控件、警告及错误使用 `InterfacePreferences.swift` 的动态颜色，视频和字幕样式独立。`InterfacePreferencesTests` 还检查两套配色的文字对比度、轨道名与导出建议名。

## 跳转与超分辨率（2026-12-20）

- 同一条目拖动进度条或前后跳转时，`MPVPlayer.seek` 立即作废旧帧和插帧历史。已有画面时 `holdForSeek` 让 `frameForDisplay` 返回 `.hold`，Metal 图层保留已呈现的画面。连续跳转沿用此状态，当前代次发布首帧或换片、关闭时解除。不能只等 `PLAYBACK_RESTART`，新帧可能还在渲染。
- `VideoSurface` 在主线程按屏幕缓存 Core Graphics 原生模式像素，屏幕参数变化时更新，缺少原生标志则用当前模式。播放 Auto 全屏用面板像素，窗口还受 drawable 和窗口 backing 尺寸限制。按片源比例适配，最高 5120×2880。保留高帧率和负载降档，1440p60 上限 1.5×，4K60 默认原尺寸。HDR 继续旁路。
- `ScaleMode` 增加 4K、5K，设置、画质面板、视频菜单与 Custom 共用。手动目标独立于窗口和自动降档，竖片交换宽高，超过目标不缩小。原有 1.3×、1.5×、2× 固定倍率保留。`VideoExporter.Configuration` 按首帧解析同一选项，手动可选 5K，离线 Auto 仍在 4K 内选固定倍率。用 `python3 script/test-network.py --filter 'testScrubAndStepsHold|testFiveKAndFourKReach|testManualFiveKExport|PicturePolicyTests|PictureSettingsTests'` 回归。

## TODO

1. 待验证 macOS 26 实机、真实广域网播放、物理显示器热拔插和整机睡眠。公开站点仅获元数据查询授权。数字声画测试不涵盖扬声器和面板的物理延迟。
2. 后续正式签名需可用的 Developer ID Application 身份与 Apple 公证。仅在用户明确授权时推送和发布。

## GitHub 发行

- CinePier 1.4（构建 5）对应 `v1.4`，目标为 Apple Silicon / macOS 26+。本地 ad-hoc 签名，未经 Apple 公证。主包和二进制内嵌版本由同一份 `Info.plist` 提供。更新版本时同步检查 README、CHANGELOG 和 RELEASE_NOTES。
- 在物理绝对路径下运行 `python3 -B script/prepare_runtime.py --tahoe <新目录>`，用同一 `SRV_PLAYBACK_PREFIX` 执行 `python3 -B script/test-network.py --release` 和 `bash make-dist.sh --require-macos 26 --dmg`。发布资产包括 `CinePier.dmg`、`SHA256SUMS` 和含应用源码、依赖源码、配方及补丁的源码包。依赖版本和摘要以该构建的 `Homebrew-Formulae.tsv` 为准。公开前核对标签、安装包版本、签名、校验和以及草稿附件。

## 复现基线

Homebrew mpv 0.42.0（client API 2.6）、FFmpeg 9.1、yt-dlp 2026.12.12。原代码 `SRV_BUILD_ONLY=1 bash make-app.sh` 成功。原测试目标缺少独立 Cmpv 搜索路径，设置 `PKG_CONFIG_PATH=/opt/homebrew/opt/libarchive/lib/pkgconfig` 后，指定 `SRV_TEST_PLAYBACK_FILE` 为自生成的 H.264/AAC/默认 mov_text（Overlay test）样片，65 项中通过 64、按设计跳过需单独启用的本机翻译测试 1 项。当前 Homebrew libmpv 链接器报告以 27.2 为最低系统，不能据此确认 26 兼容。

## 网络播放

- MediaSource 区分本地、已挂载的网络文件、直链、直播、网站。仅 localFile 可进入抽音轨、转写和导出。MPVPlayer 用后台队列、mpv_command_node 与单项选项加载，按条目 ID 和加载序号过滤旧事件；渲染独立按帧代次作废。播放端 Vision 使用实测可赶上时限的 revision 1，音频延迟优先按 container-fps 补偿，离线导出不变。
- `python3 script/test-network.py` 在临时目录生成静音样片、本地 HTTP Range、TLS、RTSP、RTMP 服务，运行完整 SwiftPM 测试。当前构建 MP4/MKV/WebM/HLS、HTTPS MP4/HLS 指定测试 CA、拒绝不可信及域名不匹配证书、RTSP TCP、RTMP、切换、断流恢复、360p Neural+1.5x+2x、Classic+3x Warp 通过。FFmpeg 9.1 此构建无 dash 解复用器，真实 MPD 打开失败并明确提示。
- OpenURLView 使用 SwiftUI sheet，⌘L / ⌘⇧O，File 菜单提供最近播放、无痕和关闭。PlaybackHistory 最多 20 条，按原始地址保存，新网络地址默认不记录。排除请求头、直播和不安全地址；HTTPHeaders 只通过单个 mpv 条目的选项传递。实测快捷键、非法地址、查询隐私提示和请求头跨源隔离。
- 网站经用户在 Open URL 明确选择后调用 YTDLPService。独立进程组、stdin 传地址、限制时间与输出，禁用配置、插件、远程组件和 Cookie。WebsiteMedia 仅接受 HTTP(S) 直链和原生 HLS，按真实格式选择，Auto 优先 ≤1080p。分离音频用条目级 audio-files-append 和 aid=1，并检查选中状态。重试和切换清晰度用原始网页重新解析。真实 yt-dlp 已在回环 HTML 页验证，第三方站点可用性取决于提取器、站点和地区。

- PlaybackStateMachine 分离暂停意图、缓冲、跳转、结束及失败。引擎按条目 ID、请求代次、画面代次过滤回调。Seek 只允许一个未完成命令，在 PLAYBACK_RESTART 后放行或执行最后一个待发目标。首帧在已交付音轨快照后开放。暂停切换分离音视频时若重启后更新标志已经清空，仅对当前代次的空帧槽补绘一次。用带请求头、签名参数及红蓝标记的 480p/720p 样本核验。文件卷属性检查在后台。
- NetworkConfiguration 按条目设置自动、低延迟、均衡和大缓存。点播默认为 96 MiB、前读 20 秒、重试 2 次，显式直播为 24 MiB、2 秒、1 次；后向时间按字节估算，磁盘默认关。网络统计从 mpv 取值，缓存量读取 demuxer-cache-state 节点。网址、请求头都通过匿名管道送入 yt-dlp，进程组退出清理先发信号再回收 PID。
- 2026-12-18 首轮测试发现原实现每对图像都重置 MetalFX 历史，能得到回调但输出可与后一帧相同。修正为从同一源帧连续提交才保留历史，首次 2 次和再次重置后 3 次由 Warp 输出。InterpolationPixelTests 校验移动条纹实际位移。MotionInputs 在 Vision 原串行队列复用两张 BGRA 小图，标称 ≥48 fps 长边上限 640，其他 960。按代次和时间判定复用。色彩图仍为源尺寸，MetalFX 用 MPS 扩展矢量，Warp 在采样时换算。离线导出继续使用原分辨率光流。
- 反复切换时曾在 1440p60 触发 Core Video 回收异常。播放侧改用 `PlaybackTextures` 将已有 IOSurface 直接绑定 Metal。色彩和 Vision 各至多 4 项，非共享缓冲按需复制。命令完成前保留 CVPixelBuffer，插帧连续性同时比较纹理和帧序号。发布光流结果与清除忙碌状态在同一锁中完成。重复绘制只复用相同帧序号、相位和参数的增强结果。切换和关闭由绘制和异步清理共享互斥锁，按最新加载代次释放旧资源，Seek 释放运动/深度纹理并保留可复用的空间超分资源。导出仍用独立的同步 CVMetalTextureCache 路径。
- TLS 验证常开，明确将 `/etc/ssl/cert.pem` 交给 mpv，避免随包 OpenSSL 依赖 Homebrew 的证书目录。测试 CA 仅传给回环测试实例。
- 经授权对四个免费页面匿名获取元数据。YouTube 和 Bilibili 分离音轨、Twitch 一路音视频返回可选项。Vimeo 示例要求登录。均未尝试外站音视频播放，无凭证或临时地址落盘。
- 长测命令为 python3 script/test-network.py --soak 1800。回环 720p24、静音 AAC、Neural 60%、1.5x、2x、离屏 60 Hz 目标。完成回调统计源帧、实际生成帧、GPU 时间，独立记录 mpv A/V、丢帧、缓存、进程物理内存及 Metal 分配。GPU 提交数不能代替屏幕呈现数。

## 本地包与回归

- 构建脚本给 keg-only libarchive 补充 pkg-config 路径。make-dist.sh 用 script/bundle-libraries.py 从原始 keg 解析相对依赖，重写后验证 arm64、LC_RPATH 与动态库闭包。许可证目录内 MachO-Minimums.tsv 和 Homebrew-Formulae.tsv 记录最低系统和安装配方来源。发布前需准备对应源码。
- 2026-12-18 本地 ZIP 解包签名及 ffprobe/ffmpeg 通过，53 个 Mach-O、42 个配方。移除 Brotli 依赖的隔离副本会被拒绝。临时解压版实测 ⌘L、⇧⌘O、直链、缓存统计、yt-dlp 本机页和暂停切清晰度。DYLD 日志无 Homebrew 库。系统 FoundationModels 返回 deviceNotEligible，日语翻译实测待验证。
- 本机内屏面板为 3456×2234，当前渲染模式 4112×2658 / 120 Hz，全屏 drawable 4112×2580。外接屏 5120×2880 / 180 Hz，两屏均为 2× backing。逻辑尺寸不直接用于超分目标。`python3 script/test-network.py --matrix full` 使用固定离屏 5K 目标、60 次/秒调度。`--matrix motion` 用 120 次/秒，对比仅插帧与组合增强。`--displays` 和 `--fullscreen` 是需要显式启用的可见测试，跨屏统计非零 presentedTime。

## 第一阶段验收

- 2026-12-18 的构建与代码对应 `cc420e1`。[验收记录](Validation/Phase1/README.md) 附三份 CSV 和本地 ZIP 摘要。`python3 script/test-network.py` 常规 119 项，115 通过、0 失败。矩阵、显示器、长测单独通过，系统翻译未实测。Release 另测 19 项全过。独立只读复核覆盖跨线程事件、进程退出、重试隔离和纹理生命周期。
- 144 组离屏与 8 组窗口/全屏均完成。HTTP 1080p30 组合增强在 60 次/秒调度下每秒生成 29.99 帧。120 次/秒调度下 4K60 仅生成 5.32 帧/秒。720p24 回环 30 分钟生成 42,352 帧，无 GPU 错误或重连，mpv 解码/输出丢帧 0/6，时钟偏差峰值 10.59 ms。物理占用 686–727 MiB，末段中位数较第 3–5 分钟增加 1 MiB。
- 本地 `dist` 使用 ad-hoc 签名，未公证。10 个依赖含 libmpv 声明最低系统 27.2。本地或直链无需外装 Homebrew。网站模式依赖用户选定的外部 yt-dlp，DASH 在当前依赖中不可用。

## 第二阶段画质

- `PicturePolicy` 根据源帧、Drawable、屏幕像素、倍率和系统负载选档。`VideoSurface` 只在主线程读取屏幕与 backing，`Renderer` 通过加锁快照接收。`AdaptivePicture` 在绘制线程决策，每 0.8 秒检查真实 GPU 命令时间、输入缺帧、mpv 丢帧和热/内存压力。换源和 Seek 重置 `RenderFeedback` 的统计代次并替换 `CommandHealth`，丢弃旧代次回调。低频 GPU 采样平坦区与硬边比例，连续命中才用线稿参数。
- `SpatialPass` 统一校验 MetalFX 设备、尺寸、格式和实际分配，播放按稳定倍率复用。强度在 CAS 末端混合完整重建结果，零强度旁路。新用户默认两项 Auto，保留已有手动偏好。色彩信息未就绪或识别到 HDR 时跳过图像增强与超分。Auto 导出按首帧尺寸选择固定档，目标不超过 4K，原始高分辨率不缩小。Max 仍仅用于有模型的本地导出。
- 对比用 `VideoPresentation` 的同一视口与片元着色器，对比插帧之后、图像处理之前和处理之后的纹理。左右或上下分屏支持拖动；按住 V 临时查看原画，失焦释放；一键关闭同时停用插帧。对比状态不持久化、不参与缓存键和离线导出。
- `MPVPlayer.FrameSequence` 独立统计真实输入和纹理发布，避免将重复帧和字幕重绘视为漏帧。画面只接纳与渲染设置同一加载代次的图像。暂停时也观察 GPU 处理失败，下一次绘制丢弃插帧深度与缓存并短暂回到原图。关闭插帧释放光流与中间纹理。`RendererStore` 弱持有协调器，末个画面销毁后无需再等绘制。
- `PictureOptions` 同时为菜单和 `NSSegmentedControl` 提供可用性快照。已复现 SwiftUI 分段选择器无法对 Max 单独禁用且仅传模型引用会显示过时值。拖动、菜单跟踪、切换窗口及弹窗都会退出临时原画。
- M3 Max 的 1440p30 纹理样片在 2× 插帧下，首级降档优先从 Neural 切到 Classic，保留当前超分。在 5K 外屏实际从 3328×1872 提升至 5120×2880；HTTP 三秒采样分别生成 29.94、29.98 帧/秒。压力继续增加可旁路自动缩放。

## 第二阶段验收

- 2026-12-18，播放器代码 `774db1d`，测试更新至 `28d53e5`。[验收记录](Validation/Phase2/README.md) 附 180 组 5K 离屏、72 组双屏及 30 个长测样本。常规 145 项，141 项通过、4 项按需跳过、0 失败。三项独立实测均通过，日语翻译仍待可用设备。Release 47 项全部通过。解压应用的依赖、签名、回环播放和拖动均已验证。最低系统限制同第一阶段。
- `python3 script/test-network.py --matrix auto` 对比自动档与 2× 插帧。`--auto-displays 1080 60`、`--auto-fullscreen 2160 60` 依次指定高度与帧率，使用本机窗口及原生全屏，核对非零呈现时间戳。5K 全屏 HTTP 1440p30 和 1440p60 分别处理至 5120×2880 和 3840×2160。4K60 保持原尺寸，全屏每秒消费 59.92 个不同源帧、生成 48.94 帧、呈现 119.84 次（含重复）。部分离屏调度仍漏取 60 fps 源帧。
- `python3 script/test-network.py --auto-soak 1800` 用 1080p30 回环流、Neural 65%、自动 2× 超分及 2× 插帧。30 分钟共生成 53,258 帧，GPU 错误和重连 0，mpv 解码/输出丢帧 0/6，A/V 峰值 6.86 ms。末三分钟进程物理占用中位数比第 3–5 分钟高 36 MiB，末五个读数均为 1219 MiB。更长播放时的占用仍需关注。

## 第三阶段插帧

- `MotionPlan` 依据源帧率、速度、屏幕刷新率、120 Hz 绘制上限及每对至多两个中间相位选档。Auto 优先 2×。连续中点优先使用 MetalFX，历史预热、非整数倍率、3× 与性能回退使用 Warp。离线导出按独立时间戳调度，硬切处只保留源帧。
- `MPVPlayer` 在事件队列读尺寸，播放队列写音频延迟。渲染线程把可验证的目标时间映射到主机时钟，开启插帧时可提早送 Vision。`PlaybackFrames` 仅留三个输入，按期取帧。光流串行运行，待处理只保留最新一对；硬切、过期及旧代次不参与合成。
- 同频源帧可按 mpv 目标时刻提前准备并交给 Metal 定时展示，实际显示回调单独计数。暂停意图在状态锁内冻结已到期画面，Seek 与换片废弃旧代次。mpv 0.42 的 FILE_LOADED 仍可返回上一条内容的显示尺寸和重绘请求，当前条目首次 PLAYBACK_RESTART 后才发布尺寸。暂停时若无待更新标志，重绘已就绪的首帧。
- `MotionScheduler` 在绘制线程调整光流与生成预算。`MotionFeedback` 分开统计输入、GPU 实际生成、重复、有效呈现及命令耗时。阶段 GPU 耗时来自可选计数器采样，解码完成时间不可见。测试入口 `python3 script/test-network.py --matrix targets`、`--motion-load 55`、`--motion-soak 1800`。

## 第三阶段验收

- 2026-12-18，代码 `3808cee`。[实机记录](Validation/Phase3/README.md) 附 214 组离屏、72 组双屏、24 组 60 fps 原帧专项和负载恢复数据。Debug 193 项有 4 项按需跳过，Release 定向 95 项，另增音画标记测试在两种构建均通过。Thread Sanitizer 17 项无报告。日语翻译与系统依赖版本的边界同第二阶段。
- 5K 外屏 4K60 全屏 HTTP 三秒样本每秒上屏 60.00 个原帧和 60.00 个生成帧。原帧专项中位数 59.99 帧/秒。首次 1440p60 内屏全屏缺失时间戳且退出失败，切回 60 Hz 后也检查可见性和独立回调，再测 24 组通过。V 键和分屏仍共享插值相位。
- 离线 `offline/markers.mp4` 只交给导出与读回测试，切勿作为静音播放样片。RIFE 仅有独立的 Metal 网格采样验证，未接入模型。解压、ad-hoc 签名、依赖闭包与回环 GUI 播放通过。
- `SRV_MOTION_SAMPLES=1 python3 script/test-network.py --release --motion-soak 1800` 在 5K 离屏画布连续播放 4K60 回环流，108,000 个输入、107,832 帧生成。记录 107,942 次光流请求、43 次过期。约第 25 分钟转 Warp 并按冷却重试。mpv 解码/输出丢帧 0/2，A/V 峰值 0.87 ms。末段物理占用中位数比第 3–5 分钟高 9 MiB。长测未验证实体声画同步。

## 第四阶段渲染

- 在第三阶段的同一条 libmpv 软件渲染链路上，确认是普通 8 位 SDR 的输入使用 BGRA8，其余优先 RGBA16。MPVPlayer 在事件线程读 video-params 的原生节点，尺寸、色彩和格式跟随帧发布。PlaybackSurfacePool 用 64 字节行对齐和 5–8 张硬上限，满时先清理过期调度历史，再让 VO 跳过一次更新。保持 IOSurface 直接绑定和 GPU 完成前保活。
- Neural 将准确的 2×2 块均值合入锐化，省去一张纹理。MotionTimings 核算已绑定的 RGB 缓冲字节、上传回退、池满和自有中间纹理，不估算解码器、MetalFX 内部分配。
- `MetalCallback` 在注册时和回调线程之间用独立的单次交接传递闭包，取出后解锁再调用。完成、呈现、GPU 计时共用此边界。画质统计按代次隔离，旧副本不能写入或消费新窗口。只用于延长 CVPixelBuffer 生命周期的回调不读写共享状态。
- VideoSurface 在屏幕至少 180 Hz 且源图像至少 3840×2160 像素时用两张 drawable，其余用三张。DisplayTiming 只为有真实呈现时间及媒体目标的稳定样本提供至多 6 ms 提前量。原帧按目标时刻定时提交，插帧按显示节拍提交。DisplayTiming.pairElapsed 限制提前量，只有真实时间到期才能结束一对输入。内屏双缓冲和逐个定时提交生成帧的原型都出现实测呈现缺失。
- 完全遮挡时停止请求 drawable 和余量轮询，音频继续。恢复可见或切到其他屏幕时 visibilityID 重启插帧与画质采样，包括两屏刷新率相同的情况。同屏 EDR 余量修订不影响采样。隐藏换片可无后续绘制，Renderer.sync 在工作队列内获取 drawGate 后核对最新媒体与加载代次，合并并释放旧资源。禁止主线程持 settingsLock 等待 drawGate。
- 播放时 Renderer 的串行队列按尺寸、格式和设备准备 MetalFX 插帧器及深度、输出纹理。请求不持有视频帧，切换媒体或尺寸后丢弃，绘制端只取一次准备结果并在首个命令中写入深度。未就绪或创建失败时 Warp 继续插帧，同规格失败冷却 5 秒，规格变化可重试。导出仍同步准备。这台机器的冷启动曾因在主线程创建插帧器堵塞约 462 ms。
- SwiftUI 完整窗口需单独验证。原先用 NONE 观察 sub-text 会让整套控件反复响应空字幕，4K60 插帧严重下降。现在 mpv 事件线程立即复制 STRING，主线程只发布变化值。MPVPlayer 在事件接收和交付时核对跳转代次，完成后重读一次字幕，避免菜单积压时闪回旧文字或丢失仍有效的同一句字幕。PlaybackClock 保存最新时间，播放中进度条通常每秒刷新约 12 次，暂停、跳转、跨整秒、拖动、生成及翻译字幕使用即时通知。用 `python3 script/test-network.py --release --player-window` 验证带控件的固定窗口。在 5K 外屏运行 `python3 script/test-window-soak.py 1800` 可测真实 WindowGroup，临时 Release 副本有独立标识，保留约 8 GiB 可用空间并保持窗口可见。

## 第四阶段色彩

- 本机 libmpv 0.42 的软件 RGB 在默认 zimg 下可先转换并截断 PQ。MPVPlayer 在滤镜链后段只重标原色与传递函数，保留 YUV 矩阵和范围，核对处理前后的节点。禁用 zimg 的独立原型在本机 4K60 只有约 19 帧/秒，未采用。
- VideoPresentation 在同一显示片元函数中处理传递函数、D65 线性色域变换、亮部压缩与编码。VideoSurface 在主线程跟踪屏幕、当前与潜在 EDR 余量。已识别 PQ/HLG 在符合条件时使用线性 P3 FP16，其他显示器或用户选择 SDR 时映射到标准范围。HDR 在实验阶段，不运行 SDR 增强、插帧或导出。只有已呈现的当前图层回调可以报告输出。
- 本次播放出现过 HDR 后保持视频导出禁用，换片时清除。用户选择 SDR 只影响呈现。字幕生成沿用原有判定。VideoExporter 检查轨道的全部格式描述、样本和像素缓冲上的传递函数，在 SDR 处理前拒绝 PQ 与 HLG。实测转 hvc1 可丢失后续 SPS 色彩变化。MediaImporter 对重封装和兼容转码在生成 sdr1 缓存前用本地 ffprobe 流式检查原片全部帧，取消时终止。包括短片预览在内的首次准备会变慢，播放不做预扫描。拒绝原因按 requestID 回写。转换前在主执行器捕获 ExportRequest，扫描和转换后核对设备、文件号、大小和修改时间，缓存回收按进程内引用计数排除导出用的输入与中间文件。
- 本机测试入口为 `python3 script/test-network.py --color-displays`。小面积无声灰阶与色条，双屏窗口实际呈现与 drawable 像素读回，不能推断面板实测亮度。普通回归还覆盖 10 位 HEVC 本地及回环、软件码值、Metal 灰阶和色域、暂停与跳转。

## 第四阶段验收

- 2026-12-18 至 19 日，播放代码 `70c6fd1`。见[双屏、负载与色彩记录](Validation/Phase4/README.md)。干净副本 Debug / Release 各通过 236 项，5 项为按需测试，日语翻译未启用。Thread Sanitizer 通过 93 项和独立的双屏色彩测试，未报告数据竞争。214 个画质组合分别跑过中间版 Debug 和最终 Release。
- 4K60 首个实窗统计区间曾因创建 MetalFX 缺 26 帧，改为后台准备后两次分别取得 59 和 60 个输入，序号缺口均为 0，mpv 各有 2 个启动输出丢帧。同机交替 5K 离屏 Debug，Auto 加插帧 GPU 中位数 3.66 → 3.20 ms、Metal 分配 1046 → 446 MiB，生成约 60 帧/秒。双屏 Release 对照中，两版都走 MetalFX 的那一轮，外屏平均提交至呈现时间中位数 14.24 → 12.62 ms，外屏本地全屏略升，媒体目标偏差也未普遍降低。
- 4K60 PQ 全屏回环样片在内屏线性 P3 FP16 上屏 59.98、外屏 P3 SDR 上屏 59.89 帧/秒。ZIP 解压副本验证 Auto、强制 SDR 与跨屏切换，包内 53 个 arm64 Mach-O 依赖闭合。当前库的最低版本警告仍在。未做仪器亮度、实物声画、热插拔与休眠唤醒验收。
- 以同一脚本在 5K 外屏 1100×900 点的完整应用窗口各跑 30 分钟本地 4K60。第三阶段上屏原帧 59.934、生成 9.452 帧/秒，未通过生成速率断言。第四阶段上屏 59.983 和 58.683 帧/秒，主要靠 Warp，重复每秒由 18.093 降至 0.056。无 GPU 报错。离屏 GPU 完成不能替代实窗上屏，复测用 `caffeinate -di python3 -u script/test-window-soak.py 1800`。
- 5K 离屏 4K60 HTTP 两轮各 30 分钟。第四阶段每秒完成生成 59.853 和 59.911，第三阶段同机复测为 59.966。不同轮次的 MetalFX 占比和回退次数不同。第四阶段 Metal 分配中位数 504、558 MiB，第三阶段复测 1227.5 MiB。第二轮第 1761 秒出现 2 个输入缺口，下一窗口恢复。详见验收记录内的调度事件和版本对照。

## 第五阶段交互与播放队列

- SwiftUI 单个 `Window` 共享 PlayerViewModel。ContentView 保持 MetalVideoView 身份与尺寸，控制栏、列表和 HUD 浮在视频之上。播放时避免在活动视频上叠加两片动态模糊。⌘I 切换 PerformanceHUD，仅显示时每秒读取已完成的 MotionReadout。区分输出目标、GPU 完成、实际呈现的不同原帧与生成帧、重复呈现，缺失或过期显示 N/A。
- QualityPreset 保存预设和上一次 Custom。全新安装为三项 Auto，有旧画质值时保留原档位。预设不重开媒体，不改变 HDR 偏好。HDR 仍走第四阶段的旁路和显示策略。
- ⇧⌘P 切换列表与历史。Playlist 按出现顺序保存会话内原始请求，仅在播放到网站条目时解析，凭据和临时地址不进历史。上下一项用 ⌘[ 和 ⌘]。无痕、清空或移除记录会撤回相关队列条目和未完成导入的记录许可。手动选择覆盖未完成的导入，重试和正常连播不抢占新选择。历史用 historyID 归并 macOS 系统路径别名，不改播放路径。
- 注册 `cinepier://open?url=...`，BrowserLink 只放行单个 HTTP(S) 地址到确认框。保留主场景 onOpenURL 与 AppKit 委托，两路会分批传递同一次 Finder 多选。FileIntake 在第一次接收时保留撤销和隐私状态，异步校验外部文件，实际播放前再查一次。不要把外部参数作为本地路径、mpv 选项或工具参数。

### 第五阶段验证

- 应用 `64554f2` 的 Debug 和 Release 各通过 273 项。队列切换时旧 SDR 命令可能晚于 PQ 切换完成，`b5d5e66` 只修正测试按输入序号计数。再跑 Metal 验证 23 项、线程检测与 Debug 各 8 项通过。214 组 5K 离屏矩阵、96 组双屏播放和 28 项色彩检查通过。系统日语翻译模型本机不可用，第三方库的最低系统限制不变。
- [M3 Max 实测与复测命令](Validation/Phase5/README.md)。5K 外屏实窗 4K60 各 30 分钟，本地每秒上屏原帧 59.986、生成 59.943，回环 HTTP 与 HUD 59.987、59.899。主要使用 Warp。旧版同尺寸本地为 59.966、58.548。提交至呈现从 8.93 增至 11.51 ms，交替短测增加 0.32 ms。HTTP 进程物理占用前后上移 9 MiB，均需跟踪。
- 同机 5K 离屏 4K60 HTTP 各 30 分钟，第五阶段两轮每秒生成 59.762、59.899，第四阶段复测 59.544。三轮无输入缺口或 GPU 错误。光流拥塞时目标可回退到 90 fps。进程物理占用前后升幅 44–83 MiB，需用分配跟踪进一步确认。
- `script/test-window-soak.py` 的 `--across-spaces` 选项只在测试副本启用跨桌面浮窗并让点击穿透。`--hud --http` 测试真实 HUD 与回环网络。窗口被完全遮住会使系统暂停呈现，请保留失败记录并在窗口可见时核对。打包版无采样入口。

## 第六阶段

- VideoSurface 独立跟踪屏幕和系统的休眠通知，立即废弃呈现代次，所有阻塞解除后再读取当前屏幕。重叠顺序有单测和暂停 PQ 窗口测试。试验机有锁屏恢复记录，但连续时钟与活动时钟差没有增加，不能计作整机睡眠。
- 高帧率插帧中，PlaybackFrames.due 把提前接收一对画面与补取已经到期的原帧分开。仅在刷新余量充足、两帧标称间隔相同且时间戳间距有效时扩展补取，帧龄小于两个原帧周期且小于 1/30 秒。DisplayTiming 按未加提前量的主机时钟判定变间隔画面的原帧是否已到期。
- `--marker-display` 用独立解码的 AAC 脉冲、画面边缘呈现时刻及 mpv 空音频输出的 audio-pts 比较同步。OcclusionTests 覆盖双向运动与遮挡。长测 ALLOC 中 Metal、VM 标记与堆有重叠，不能求和。
- `script/prepare_runtime.py --tahoe` 经 brew fetch 取 arm64_tahoe 到私有目录，开发时可设 `SRV_PLAYBACK_PREFIX` 统一头文件和动态库。运行 `bash make-dist.sh --tahoe --require-macos 26 --dmg` 生成本地 ad-hoc 包。仅使用私有运行库时去掉 `--tahoe`。链接器去除调试路径，`script/verify_dist.py` 校验依赖、许可清单、签名、ZIP、DMG，打包时还会用解压后的 libmpv 回读本地和回环 HTTP 像素。
- 交付版 53 个 arm64 映像最高声明 macOS 26.0。默认本机 Homebrew 构建仍会带入 27.2 依赖。开发版只在显式给出 `SRV_HELPERS_DIR` 时附带独立工具。使用 `python3 -B -m unittest discover -s Tests/ReleaseTests` 回归打包和长测校验。
- [第六阶段验收](Validation/Phase6/README.md)记录交付源码、复测方法和计数口径。以 `e3e6de1` 的源码和同一组 Tahoe 依赖测得 Debug 和 Release 各通过 284 项，线程检测 135 项，Metal API 验证 57 项，Python 发布脚本 29 项。双屏实窗与全屏共 96 组，色彩 28 组。16 个数字声画标记最大绝对偏差 21.52 ms。译文实测仍受本机模型不可用限制。
- 5K 外屏实际窗口各 30 分钟。4K60 本地每秒上屏原帧 59.985、生成 59.905，回环 HTTP 与 HUD 为 59.990、59.930。两轮主要用 Warp，没有原帧序号缺口或 GPU 错误，物理占用中位数变化 0、+4 MiB。最初本地长测有 194 个缺口，带停顿注入的交替实测每版 80 次，修复前后缺口 78、27，停顿后的时钟偏差峰值中位数增加约 4 ms。
- 提交至呈现均值与第五阶段历史长测相比，本地与 HTTP 分别增加 1.12、1.56 ms。再用同一套库在外屏交替测 8 轮各 120 秒，交付版分别低约 0.25、0.42 ms。后续比较时固定依赖、窗口、采样时长并记录 MetalFX 与 Warp 比例。
- 5K 离屏 4K60 HTTP 各 30 分钟，同依赖的第五阶段与交付版每秒生成 59.790、59.403 帧，交付版 6 个原帧序号缺口，进程物理占用中位数上升 5.94 MiB。另做四轮各十分钟交替复测，两版分别为 59.662、59.880 帧，无原帧缺口。OpticalFlow 的 late 只表示晚于首个理论插值时刻，expired 才是已错过截止时间或因余量不足放弃。
- 另测回环 HTTP 离屏 60 分钟，216,001 个输入、215,869 个合成帧，每秒生成 59.963 帧，无原帧缺口或 GPU 错误。预热后到末段的物理占用中位数下降 11.17 MiB，释放渲染器后 Metal 分配约 1.16 MiB。各轮负载、引擎分配与实际 EDR 余量可能变化。
