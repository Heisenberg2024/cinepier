# SuperResVideoPlayer

## 项目与基线

- GPL-3.0-or-later。SwiftPM tools 6.4，Swift 5 模式，macOS 26+。开发机 macOS 27.0.1 arm64、M3 Max、36 GiB。2026-12-18 从干净的 `2599bca` 开始。最初缺少 mpv 开发头文件，`bash run-tests.sh` 在 Cmpv 编译时报错。
- 应用是 SwiftUI / AppKit，入口 `SuperResVideoPlayerApp` 共享 `PlayerViewModel`。播放时钟独立刷新，菜单订阅 MenuState。纯逻辑和测试分别在 SuperResCore 和 SuperResCoreTests，播放器集成测试在 SuperResVideoPlayerTests。
- 基线仅处理本地路径。libmpv 用 vo=libmpv、hwdec=auto-copy，事件线程通知主队列，独立 renderQueue 将软件 RGB 写入 IOSurface 像素缓冲池。16 位 rgba64le 失败回退 bgr0；这一步需要 CPU 可见内存，非解码表面直出。Metal 用 CVMetalTextureCache 包装，命令完成前保留源缓冲。
- Renderer 保留两帧和光流，按主机时钟延迟一个源帧，mpv 负责同步并补偿 audio-delay。Vision 光流异步丢弃过期结果。2x 优先 MetalFX 中点，3x 或回退使用 Warp。随后 Classic 或 Neural（MetalFX 2x、降采样、锐化），再做独立超分和等比绘制。主要开销是软件拷贝、Vision 延迟、重复处理和大尺寸中间纹理。文字字幕后置，位图字幕随画面处理。
- HDR 仅识别元数据，图层是 SDR，未验证色调映射。Max 的 Real-ESRGAN 只用于离线导出，播放预览 Neural。MediaImporter 调用 FFmpeg，字幕用 Speech 和 FoundationModels，VideoExporter 独立走 AVFoundation、Metal、HEVC，禁止 HDR 导出。
- 开发用 `bash run-tests.sh`、`SRV_BUILD_ONLY=1 bash make-app.sh`，构建缓存放在系统临时目录。`bash make-dist.sh` 用 Homebrew 依赖打包、附许可证、本地签名并生成 zip。不自动发布。

## TODO

1. 完成网络阶段验收。核实 30 分钟连续播放、不同显示器、第三方公开站点与目标系统版本，记录未测边界。
2. 网络阶段通过后，依次评估自动增强与对比、自适应插帧、渲染与 HDR、交互预设及播放列表、长测与打包。各阶段独立构建和回归。

## 复现基线

Homebrew mpv 0.42.0（client API 2.6）、FFmpeg 9.1、yt-dlp 2026.12.12。原代码 `SRV_BUILD_ONLY=1 bash make-app.sh` 成功。原测试目标缺少独立 Cmpv 搜索路径，设置 `PKG_CONFIG_PATH=/opt/homebrew/opt/libarchive/lib/pkgconfig` 后，指定 `SRV_TEST_PLAYBACK_FILE` 为自生成的 H.264/AAC/默认 mov_text（Overlay test）样片，65 项中通过 64、按设计跳过需单独启用的本机翻译测试 1 项。当前 Homebrew libmpv 链接器报告以 27.2 为最低系统，不能据此确认 26 兼容。

## 网络播放

- MediaSource 区分本地、已挂载的网络文件、直链、直播、网站。仅 localFile 可进入抽音轨、转写和导出。MPVPlayer 用后台队列、mpv_command_node 与单项选项加载，按条目 ID 和加载序号过滤旧事件；渲染独立按帧代次作废。播放端 Vision 使用实测可赶上时限的 revision 1，音频延迟优先按 container-fps 补偿，离线导出不变。
- `python3 script/test-network.py` 在临时目录生成静音样片、本地 HTTP Range、TLS、RTSP、RTMP 服务，运行完整 SwiftPM 测试。当前构建 MP4/MKV/WebM/HLS、HTTPS 指定测试 CA、拒绝不可信证书、RTSP TCP、RTMP、切换、断流恢复、360p Neural+1.5x+2x、Classic+3x Warp 通过。FFmpeg 9.1 此构建无 dash 解复用器，真实 MPD 打开失败并明确提示。
- OpenURLView 使用 SwiftUI sheet，⌘L / ⌘⇧O，File 菜单提供最近播放、无痕和关闭。PlaybackHistory 最多 20 条，按原始地址保存，新网络地址默认不记录。排除请求头、直播和不安全地址；HTTPHeaders 只通过单个 mpv 条目的选项传递。实测快捷键、非法地址、查询隐私提示和请求头跨源隔离。
- 网站经用户在 Open URL 明确选择后调用 YTDLPService。独立进程组、stdin 传地址、限制时间与输出，禁用配置、插件、远程组件和 Cookie。WebsiteMedia 仅接受 HTTP(S) 直链和原生 HLS，按真实格式选择，Auto 优先 ≤1080p。分离音频用条目级 audio-files-append 和 aid=1，并检查选中状态。重试和切换清晰度用原始网页重新解析。真实 yt-dlp 已在回环 HTML 页验证，第三方站点可用性取决于提取器、站点和地区。

- PlaybackStateMachine 分离暂停意图、缓冲、跳转、结束及失败。引擎按条目 ID、请求代次、画面代次过滤回调。Seek 只允许一个未完成命令，在 PLAYBACK_RESTART 后放行或执行最后一个待发目标。首帧在已交付音轨快照后开放。文件卷属性检查在后台。
- NetworkConfiguration 按条目设置自动、低延迟、均衡和大缓存。点播默认为 96 MiB、前读 20 秒、重试 2 次，显式直播为 24 MiB、2 秒、1 次；后向时间按字节估算，磁盘默认关。网络统计从 mpv 取值，缓存量读取 demuxer-cache-state 节点。网址、请求头都通过匿名管道送入 yt-dlp，进程组退出清理先发信号再回收 PID。
- 长测命令为 python3 script/test-network.py --soak 1800。回环 720p24、静音 AAC、Neural 60%、1.5x、2x、离屏 60 Hz 目标。完成回调统计源帧、实际生成帧、GPU 时间，独立记录 mpv A/V、丢帧、缓存、进程物理内存及 Metal 分配。GPU 提交数不能代替屏幕呈现数。
