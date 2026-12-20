<p align="center">
  <img src="AppIcon.png" width="132" height="132" alt="CinePier">
</p>
<h1 align="center">CinePier</h1>
<p align="center">
  <strong>Every Frame, Enhanced.</strong> · <strong>每一帧，皆不凡。</strong><br>
  Native AI Video Player for macOS<br>
  专为 Apple Silicon 打造的原生 AI 视频播放器
</p>

CinePier plays local files and streams on Apple Silicon. Its on-device Metal
pipeline can clean up detail, upscale a picture and smooth motion during playback.

**[Download CinePier 1.4 · 下载 DMG](https://github.com/Heisenberg2024/cinepier/releases/download/v1.4/CinePier.dmg)** · Apple Silicon · macOS 26+

Open the disk image and drag CinePier to Applications. This build is ad-hoc
signed and has not been notarized by Apple. Check the
[release notes, checksums and source](https://github.com/Heisenberg2024/cinepier/releases/tag/v1.4)
before installing.

打开磁盘映像，将 CinePier 拖入“应用程序”。此版本使用本地临时签名，未经 Apple 公证。
安装前请查看[发布说明、校验和与源码](https://github.com/Heisenberg2024/cinepier/releases/tag/v1.4)。

## Features

- **Local and network playback** uses libmpv for demuxing, decoding,
  audio and playback timing. Open a file with ⌘O or a URL with ⇧⌘O or ⌘L.
  Format support depends on the installed or bundled mpv and FFmpeg builds.
- **AI Image Enhancer** — clean up and reconstruct detail *without changing
  resolution*, applied before Super Resolution.
  - **Auto** picks Classic, Neural or a bypass and caps the selected
    strength according to content and workload.
  - **Classic** — one compute pass for edge-aware denoise and contrast-adaptive
    sharpening.
  - **Neural** uses MetalFX spatial scaling at 2x, area averaging back
    to the source resolution and adaptive sharpening. It falls back to
    Classic if the scaler is unavailable.
  - **Max** — Real-ESRGAN (`realesr-animevideov3`) via Core ML, **export
    only**. To install the model, run
    `bash convert-model.sh`.
- **Super Resolution** uses Apple's **MetalFX Spatial Scaler**. Auto follows
  the window and native display resolution up to 5K. Manual choices include
  4K, 5K, 1.3×, 1.5× and 2×.
- **Compare** the original and enhanced picture with the **V** key or a
  draggable horizontal or vertical divider. See [Picture controls](#picture-controls).
- **AI Frame Interpolation** supports Auto, 2×, 3× and target rates of
  48, 60, 90 and 120 fps. Vision optical flow drives MetalFX midpoints
  and a motion-compensated Warp kernel. See [Motion controls](#motion-controls).
- **Experimental HDR playback** uses available EDR headroom for eligible
  PQ and HLG sources, with an SDR tone mapping option. See [Color output](#color-output).
- **Audio & subtitle track selection** — multi-track files (MKVs with
  several audio languages, commentary, or embedded subtitles) get pickers
  under **Audio & Subtitles**, in the video's right-click menu and in the **Video**
  menu. Local transcription and export use the selected audio track.
- **AI Subtitles** — on-device transcription with the
  **SpeechAnalyzer/SpeechTranscriber** API introduced in macOS 26
  (long-form audio, per-word timestamps), with legacy `SFSpeechRecognizer`
  as a fallback for extra languages. Language models download on demand;
  installed ones show "(downloaded)" in the picker.
- **AI Subtitle Translation** — translate the generated subtitles (e.g.
  Japanese audio → Traditional Chinese subtitles) fully on-device with the
  **Apple Intelligence** foundation model (`FoundationModels` framework),
  batch by batch, with a permissive content-transformation guardrail
  profile suited to translating existing media.
- **Enhanced video export** — re-render the whole file offline with Super
  Resolution and frame interpolation applied, encoded to HEVC `.mp4` with
  audio re-encoded to AAC. Export computes flow for scheduled phases
  offline and leaves detected hard cuts intact.
- **.srt export** of the generated (or translated) subtitles.
- **Performance HUD** (⌘I) shows what the GPU generated and which frames
  reached the display. **More → Frame timing** has the detailed counters.

## Settings

Open **CinePier → Settings…** with **⌘,** (Command–Comma). Appearance and
interface language follow macOS by default. Choose **Light** or **Dark** and
**简体中文** or **English** independently. Changes take effect immediately
and persist across launches. Choose **System** to follow macOS again.
If none of the preferred languages is supported, CinePier uses English.

Settings shares volume, picture preset, super resolution, HDR output and private playback
with the player controls. The theme applies to the controls and comparison labels.
Video colors and subtitle styling stay the same.

Changing the language updates **File**, **Edit**, **View**, **Window**, **Help**,
the performance HUD, **About CinePier** and the player’s labels in open and save
panels. It preserves filenames, track titles and subtitle language choices.
macOS controls the Help search field, third-party services and built-in dialog text.

按 **⌘,**（Command 加英文逗号）打开 **CinePier → 设置…**。外观和界面语言默认跟随系统，
也可以分别选择浅色或深色、简体中文或 English。更改立即生效，重启后保留。
设置中的音量、画质预设、超分辨率、HDR 输出和无痕播放与播放器同步。更改界面语言不会改变字幕识别或翻译语言。
在“超分辨率”中选择“自动”，全屏时会匹配显示器原生像素，最高 5K。也可手动选择 4K、5K 或固定倍率。按 **⌘I** 可查看实际处理尺寸。
切换外观会更新播放控件和画面对比标签，视频色彩和字幕样式保持不变。

切换语言时，顶部的“文件”“编辑”“显示”“窗口”“帮助”等菜单、性能监视器、“关于 CinePier”及打开和保存面板中的播放器文案会同步更新。
文件名和媒体自带的轨道标题会保留原文。帮助搜索框、第三方服务和系统对话框的内置文案仍由 macOS 决定语言。

## Player and playlist

Move the pointer to reveal the floating controls. They stay available while
paused, scrubbing or adjusting a setting. Use **Audio & Subtitles** for tracks
and local subtitle tools, **Picture Settings** for detailed controls and
**More** for export. Website quality appears when the resolver finds choices.
When you drag the timeline or skip within a video, CinePier keeps the last
picture visible until the new position is ready.

| Shortcut | Action |
| --- | --- |
| ⌘, | Settings |
| ⌘O / ⌘L | Open files / Open URL |
| Space / ← / → | Play or pause / seek 10 seconds |
| ↑ / ↓ / M | Change volume / mute |
| ⌘[ / ⌘] | Previous / next playlist item |
| ⇧⌘P | Playlist & History |
| ⌘I | Performance HUD |
| F / hold V | Fullscreen / preview the original picture |

Open multiple files or drop them into the player to start a new playlist.
Open **Playlist & History** first to append a drop, or use **Add Files…**.
In Open URL, **Add to Playlist** keeps the current movie running. Select
**Queue with yt-dlp** to authorize resolution when that item plays. The
playlist lives in memory and closes with the media.

- Choose **Repeat Off** for normal order, **One** for the current movie or
  **All** to wrap around. Manual skips still work in Repeat One. A row's
  menu lets you move or remove it.
- The **History** tab shows resume positions and lets you forget an item.
  The player resumes seekable recordings from five seconds in until five
  seconds before the end. A finished movie starts over.
- **Private Playback** hides history and stops recording the current queue,
  including pending additions. Turning it off applies to new requests.
  Clearing history also revokes saving for the existing queue. See
  [network privacy](#network-controls-and-privacy) for address filtering.

### Open from a browser

Launch `CinePier.app`, then add a bookmark with the following line
as its address. On an HTTP or HTTPS page, choose the bookmark and review
the address in **Open URL** before playing or queuing it.

```javascript
javascript:(()=>{if(/^https?:$/.test(location.protocol)){location.href="cinepier://open?url="+encodeURIComponent(location.href)}})()
```

The same link format works with a browser's external-app prompt. Browsers
and sites can restrict bookmark scripts or external links. Use ⌘L to paste
a link manually when needed. Only send public addresses you intend to share
with the app. The scheme carries a single percent-encoded HTTP(S) target.
Local paths, URL credentials, additional parameters and launch options are
rejected. No browser cookies are imported. The sheet requires a user action
before playback, website resolution or adding an item to the queue.

## Picture controls

Choose a preset in **Picture Settings** or **Video → Picture Preset**.
Switching presets keeps the current movie, clock and output color preference.
Hardware, source color and frame budget can limit the active effects.

| Preset | Image | Super resolution | Motion |
| --- | --- | --- | --- |
| Original | Off | Off | Off |
| Auto | Auto, up to 65% | Auto | Auto |
| Balanced | Neural 75% | Auto | Auto |
| Quality | Neural 90% | Auto | Off |
| Smooth Motion | Classic 45% | Off | Auto |
| Low Power | Classic 30% | Off | Off |
| Custom | Last manual values | Last manual values | Last manual values |

New installations use **Auto**. Existing manual settings are preserved as
**Custom**, including an earlier default of motion off. Editing a picture
or motion setting saves Custom. **Restore Defaults** clears it and selects
Auto. Use the sparkles button to switch all effects off and back on.

- **Off** bypasses the selected stage. **Auto** chooses an available engine
  and treats **Strength limit** as a ceiling. **Strength** in manual mode blends the
  complete enhancement with the original, including Neural reconstruction.
  Zero bypasses image enhancement. Super Resolution can still be enabled.
- Auto uses gentle Classic cleanup on low-resolution sources. For HD it can
  use Neural. A sparse GPU check for flat regions with strong edges favors
  lighter Classic settings on line drawings. This is a texture heuristic.
  UHD normally skips image cleanup. The readout shows the active engine,
  actual strength and processed size.
- **Super Resolution → Auto** fits the video to the window in backing pixels,
  capped at the display's native resolution. Fullscreen targets the native
  panel directly. If macOS reports no native mode, CinePier uses the active
  mode's pixel size. Auto waits for a stable size when moving or resizing
  the window. Processing targets also depend on source rate and playback speed.
  Sustained missed input frames, slow GPU commands and thermal or memory
  pressure reduce automatic processing. Recovery requires sustained headroom.
- Choose **4K** (3840×2160) or **5K** (5120×2880) for a fixed processing
  target independent of window size. Both preserve the aspect ratio, rotate
  the target for portrait video and leave larger sources at their original
  size. Manual targets also apply to exports. **⌘I** shows the actual input
  and processed dimensions. The visible detail still depends on the display.
- **Max (Export)** uses the optional Core ML model for local exports. Playback
  previews Neural, with Classic fallback. Offline Auto freezes its choice for
  the whole export. Automatic upscale targets fit within 3840×2160 or the
  portrait equivalent. Larger originals keep their dimensions.

For a **5120×2880** fullscreen drawable, these are the initial targets for
16:9 sources with MetalFX and processing headroom. The final pass scales the
processed image to fit the screen.

| Source | Auto super resolution | Processed pixels |
| --- | --- | --- |
| 720p | 4× | 5120×2880 |
| 1080p | 2⅔× | 5120×2880 |
| 1440p30 | 2× | 5120×2880 |
| 1440p60 | 1.5× | 3840×2160 |
| 2160p24 / 30 | 1⅓× | 5120×2880 |
| 2160p60 | Native | 3840×2160 |

### Compare the same frame

Hold **V** in the playback window for the original picture. Release it to
return to the current comparison. **Compare** offers Enhanced, Original,
Left / Right and Top / Bottom. Drag the divider across the picture. The
original is on the left or above. Black bars stay outside the comparison.
The Video menu and the picture's context menu also offer these modes.

Both sides share the same decoded frame or motion-interpolated instant,
viewport and color path. Original previews the picture before spatial
processing. Motion continues and the enhanced result stays warm. Comparing
does not alter saved choices or exported pixels. **Turn Off All AI Effects** switches off
enhancement, scaling and interpolation together and saves those choices.

### Motion controls

Choose **AI Frame Interpolation** in Picture Settings or the Video menu.
Adjusting motion changes the preset to Custom and keeps your picture and
scaling choices.

- **Auto** prefers one generated midpoint between real frames. For example,
  24 fps can target 48 on a 60 Hz display, 30 can target 60 and 60 can
  target 120 on a sufficiently fast display. A 60 fps source on a 60 Hz
  display needs no motion work.
- **2×** prefers native MetalFX when available. Playback prepares the
  effect on a background queue. Warp covers startup, discontinuities in
  MetalFX history and native overload. **3×** uses Warp
  at one third and two thirds of the interval. Detected hard cuts bypass
  generation. Both paths preserve the original color texture dimensions.
- **Target** settings are limited by source cadence, playback speed, the
  active display mode, the 120 Hz draw ceiling and two generated phases per
  source interval. For example, 24→60 alternates two and three positions
  per pair, aligned to available refresh slots. NTSC near-integer multiples
  retain their cadence. The menu disables out-of-range requests. Changing
  screens or speed can reduce the effective rate of a saved selection.
- Real frames get priority. Under load the scheduler can skip late work,
  reduce the cost of motion estimation, switch from MetalFX to Warp, lower
  the target or temporarily stop interpolation. Sustained pressure can
  also reduce automatic scaling and enhancement. Recovery requires several
  light windows. The app keeps manual picture settings.
- Open **More → Frame timing** to see the effective
  target, actual engine, distinct source inputs, generated frames, repeats,
  cuts, timing and nonzero presentation callbacks. A target is a request.
  The most recent sample has its own target and load level, so changing
  quality cannot relabel older results. Counts for MetalFX and Warp include
  only new successful outputs. GPU stage samples include marker and
  dependency costs. Decoder completion, unavailable counters and absent
  presentation timestamps show **N/A**.
  Presentation error compares unique callback timestamps with the scheduled
  video clock including motion compensation. The separate mpv A/V reading
  cannot verify physical speaker-to-screen synchronization.

Offline export uses the same phase choices without live load or display
changes. It preserves explicit 2× and 3× exports. Fractional targets space
samples within each source interval and keep the original frame timestamps.
No filler sample is inserted at a detected cut.

### Reading the HUD

The HUD reads the last completed measurement window about once a second
while visible. The heading shows the interval. On pause or with missing or
stale samples, unavailable rates and timing counters show **N/A**.

- **Source** is the video's nominal frame rate. **Target** is the effective
  scheduled rate. **Shown** counts distinct presentations with a nonzero
  display timestamp. **Shown real / AI** separates the two contributions.
- **Input / Generated** counts distinct input frames and completed synthetic
  frames. AI fps here measures completed GPU work. An output might miss its
  presentation. **Gap / Drop / Repeat** separates input sequence gaps,
  reported mpv drops and repeated presentations. No refresh rate is counted
  as an AI output.
- **Flow / FI / SR** reports mean flow computation time and sampled GPU time
  for interpolation and scaling. **GPU / Present** shows GPU command time
  and submission-to-presentation latency. App RAM is the process footprint.
  System RAM is installed capacity. Network sources include packet cache,
  buffer duration and transfer speed when reported.

### Color output

For a recognized HDR source, open **Picture Settings** and choose
**Auto** or **SDR Tone Mapping**. Auto requests extended linear Display P3 on a screen with EDR
potential when the source is at least 10-bit, the software target is
high precision and the signal is recognized. The player checks actual
headroom while paused and during playback. The status reports EDR only
after a frame with that output configuration reaches the compositor.
SDR keeps the signal within standard range. Moving a window updates the
output without changing the media, system brightness or display mode.

libmpv converts YUV matrix and range to RGB. A metadata-only format
filter prevents the tested software converter from clipping highlights
before Metal. The player compares source and output properties and uses
the original transfer function and primaries for the final shader.
BT.709, BT.2020 and Display P3 are handled separately. The shader maps
PQ or HLG highlights to available headroom, then encodes for the selected
layer. Both sides of a split comparison share this transform.

**Frame timing** shows source metadata and the presented layer. Playback
bypasses the SDR enhancement, scaling and interpolation engines for HDR
or an unknown transfer, keeping the user's settings for the next SDR
video. Export stays disabled once the current media has signaled HDR,
even during a later SDR segment. Selecting SDR for the display does not
convert the source for export. Local subtitle generation is independent
of this restriction.

## Open a stream

Choose **File → Open URL…**, enter a link or click **Paste**, and pick a source.

- **Auto** recognizes YouTube, Bilibili, Vimeo and Twitch page hosts. An
  unambiguous bare domain gets HTTPS. Use **Direct** for a media link on a
  recognized website, or **Website** for a page on another supported site.
- **Direct** passes the encoded URL and query to libmpv. Local tests with mpv
  0.42 and FFmpeg 9.1 cover HTTP MP4, MKV, WebM and HLS, HTTPS MP4 and HLS,
  RTSP over TCP and RTMP. The tested FFmpeg build lacks a DASH demuxer. Opening
  an MPD on this build produces a playback error.
- **Live** treats a stream as having no fixed timeline. RTSP and RTMP use
  this mode automatically. Choose Live explicitly for live HTTP/HLS when
  the source does not identify itself. Pause remains available. Seeking
  requires a known duration and a seekable source.
- **Website** needs a separately installed [yt-dlp](https://github.com/yt-dlp/yt-dlp).
  Install or update it yourself with `brew install yt-dlp` or `brew upgrade yt-dlp`.
  The sheet detects Homebrew and offers **Choose…** and **Check Version**.
  **Resolve & Play with yt-dlp** launches the tool without browser cookies,
  external configuration or plugins. Cancel from the playback row. The
  resolver has a 30-second timeout and an 8 MiB metadata limit. Availability
  depends on the public page, extractor and required local helpers. There is
  no login, DRM handling or automatic installation.

A resolved page can supply a title and a **View Cover…** link. Opening
the link contacts the image host. The player keeps this URL in memory.
For website playback, **Auto** prefers formats up to 1080p. **Best Available**
uses the highest compatible resolution. The quality menu lists only available
480p, 720p, 1080p, 1440p and 2160p variants. A video-only stream needs a
compatible separate audio stream. The player checks that the audio track is
selected. Changing quality and retrying use the original page so temporary
links can be renewed. Some sites, segmented formats and private videos will
not resolve. The automated website tests use a local HTML video page. Public-page
metadata checks also returned formats for YouTube, Bilibili and Twitch.
The Vimeo example required sign-in. These checks did not test playback
from the public sites.

All playback sources feed the same renderer. Audio/subtitle tracks, playback
speed, Classic/Neural, MetalFX upscaling and motion smoothing remain available
as the source and hardware allow. For local files, use **Open File…** or drop
a file. Mount network shares in Finder first. Only local files enable video
export and AI transcription. Playback has no full-file download prerequisite.

### Network controls and privacy

The network status button opens measured download, packet cache, bitrate
and mpv A/V statistics. Missing measurements show **N/A**. A/V offsets
describe mpv timing and do not measure physical panel or speaker latency.

In **Advanced network options**, Auto chooses Low Latency for known live
streams and Balanced for on-demand video. These are initial settings.

| Profile | Packet budget | Read ahead | Approx. back buffer | Timeout | Retries |
| --- | ---: | ---: | ---: | ---: | ---: |
| Low Latency | 24 MiB | 2 s | 0 s | 6 s | 1 |
| Balanced | 96 MiB | 20 s | 6 s | 12 s | 2 |
| Large | 256 MiB | 60 s | 15 s | 20 s | 2 |

The memory budget is split between forward and backward demuxer packets.
Actual duration varies with bitrate and keyframes. Decoders, separate
tracks, the renderer and GPU allocations consume additional memory. Disk
caching is opt-in for on-demand streams and can grow until the video closes.
Reconnection uses bounded exponential backoff. Use **Retry** to restart
manually. TLS certificate verification stays enabled. The player points
libmpv at `/etc/ssl/cert.pem` for the public certificate authorities
provided by macOS. A custom Keychain trust entry might not appear in this
PEM file.

Only add public headers. A server can redirect or use different hosts for
segments and split audio. Cookies, authorization and transport-control
headers are unavailable. Recent history holds up to 20 original addresses
or files. New network addresses require opting in. The player excludes live
streams, requests with custom headers, fragments, most queries and common
signed path patterns. A plain public YouTube watch ID is allowed. Keep
history off for any sensitive address. **File → Private Playback** suppresses
history and progress restoration for newly opened media. **Open Recent →
Clear All History** removes saved entries. Private Playback covers the player's own history.
Your browser, macOS and the servers you contact may keep separate records.

## Local builds

The [Heisenberg2024/cinepier](https://github.com/Heisenberg2024/cinepier)
repository uses `CinePier` for both the Swift package and the executable.
Build from this checkout to test development changes.
The local package uses an ad-hoc signature and has no notarization.
Follow macOS security prompts and verify the source before running a build.

**Upgrading from SuperResVideoPlayer** — The new bundle identifier
`com.heisenberg2024.cinepier` gives CinePier its own preferences, playback
history and macOS permissions. The previous app and its data can stay in
place. Re-enable Private Playback before opening media if you used it in
the previous app. Replace old browser bookmarks with the
[CinePier bookmark](#open-from-a-browser).

## Requirements

- Apple Silicon Mac (MetalFX requires an Apple-family GPU).
- The Swift deployment target is **macOS 26**. Use the arm64 Tahoe
  packaging option below to check the minimum version of every image.
  The local macOS 27.0.1 Homebrew installation includes images declaring
  27.2. Running the Tahoe build on macOS 26 remains a separate device test.
- Xcode 27+ / a Swift 6.4+ toolchain to build.
- Developers can install the playback and media dependencies with
  `brew install mpv ffmpeg`. libmpv uses the FFmpeg libraries for playback.
  The ffmpeg and ffprobe command-line tools help extract temporary 16 kHz
  audio for transcription and prepare unsupported containers for export.
  A build from `make-dist.sh` includes the libraries and both helpers.
  Playing local files and direct streams from that build requires no
  separate Homebrew installation.
- Subtitle translation requires **Apple Intelligence** to be enabled
  (System Settings > Apple Intelligence & Siri).
- The **Max** image-enhancer engine requires the Real-ESRGAN Core ML model.
  Use `bash convert-model.sh` (requires `python3` and downloads
  the ~2.4 MB weights and converts them into
  `~/Library/Application Support/CinePier/RealESRGAN.mlpackage`).
  If the new folder has no model, CinePier checks the previous app's
  model directory. Without a model, Classic and Neural still work.

## Build & run

```sh
bash make-app.sh
```

This builds the Swift package, wraps it in a minimal `.app` bundle
(several macOS features — TCC permission prompts, model-download dialogs —
require a real bundle identity), ad-hoc signs it, and launches it with logs
in your terminal.

Use `SRV_BUILD_ONLY=1 bash make-app.sh` to build without launching.
`SRV_APP_OUTPUT` accepts a separate development `.app` path. The script
checks the copy before replacing a previous test app and refuses to
overwrite a distribution. To include trusted, standalone ffmpeg and
ffprobe helpers in a test app, set `SRV_HELPERS_DIR` explicitly on each build.

### Self-contained Apple Silicon build

Run from a trusted checkout with Xcode 27, Python 3.10+ and Homebrew.
Only the developer needs these build tools. The app includes libmpv and
its libraries under `Contents/Frameworks`, plus ffmpeg and ffprobe under
`Contents/Helpers`. Website playback uses an optional external yt-dlp.

```sh
bash make-dist.sh --tahoe --require-macos 26 --dmg
python3 -B script/verify_dist.py dist --require-macos 26 --dmg
(cd dist && shasum -a 256 -c CinePier.sha256)
```

`--tahoe` asks Homebrew to fetch and verify arm64 macOS 26 bottles and
stages the reachable files in a private directory. It leaves the installed
kegs and links alone. A missing bottle or a minimum above 26 fails the build.
A plain `bash make-dist.sh` uses the locally installed versions and reports
the highest minimum. Use `--require-macos 26` to enforce that limit with
either source. The version check cannot certify compatibility on its own.

The default products are `CinePier.app`, `CinePier.zip` and
`CinePier.sha256` in `dist/`.
`--output DIRECTORY` selects another destination. `--dmg` adds a read-only
`CinePier.dmg` with an Applications shortcut. The release linker omits the debug
map that can expose local checkout paths. The packaging script checks
this, the signature, file contents, architecture, load paths, license
inventory and optional disk image before replacing those products. A failed final
check restores the previous copies. It uses local ad-hoc signatures only.

For repeated development, testing and packaging with the exact same files,
prepare the private runtime once in a new temporary folder.

```sh
work="$(mktemp -d)"
export SRV_PLAYBACK_PREFIX="$work/playback"
python3 -B script/prepare_runtime.py --tahoe "$SRV_PLAYBACK_PREFIX"
python3 script/test-network.py --release
bash make-dist.sh --require-macos 26 --dmg
```

Keep this directory while running development builds linked to it.
Distribution builds copy the libraries into the app and remove its
temporary search path. Every package build runs a silent test of the
extracted ZIP under a system-only PATH. It generates and probes H.264,
then checks red pixels rendered by libmpv from a file and loopback HTTP.
For a trusted build you can repeat the executable probes by adding
`--smoke --mpv-headers "$SRV_PLAYBACK_PREFIX/include"` to the verification
command. Without matching headers, `--smoke` runs only the two FFmpeg tools.

## How it works

```
Playlist item → original MediaSource → optional website resolution → MPVPlayer
libmpv (demux + decode + audio + A/V sync)
   └─ software render API → BGRA8 or RGBA16 CVPixelBuffer (MPVPlayer.swift, dedicated queue)
        └─ IOSurface → Metal texture              (PlaybackTextures.swift, MTKView draw loop)
             ├─ AI Frame Interpolation            (Vision optical flow → MetalFX / warp kernel)
             ├─ keep original for comparison     (same temporal phase)
             ├─ Image enhancement                (Classic / Neural)
             ├─ MetalFX Super Resolution          (spatial scaler)
             └─ compare, color map and draw       (one viewport in Shaders.metal)
```

- `MPVPlayer` uses libmpv’s software render API on a dedicated queue.
  It writes known 8-bit SDR to BGRA and requests 16-bit RGBA for higher
  depths, wide gamut and unknown formats. The compatibility fallback
  uses bgr0. Each aligned pixel buffer pool has a limit of five to eight
  outstanding surfaces. `PlaybackTextures`
  binds their IOSurfaces directly as Metal textures. Color and Vision
  each keep at most four bindings. Command buffers retain the source
  pixels until GPU completion. A packed buffer without a usable IOSurface
  takes a copy path. This does not expose decoded VideoToolbox surfaces.
- `PlaybackFrames` holds at most three recent and upcoming inputs.
  Playback maps nearby mpv deadlines to host time. At matching source
  and draw rates, early source pictures use a timed Metal presentation.
  With interpolation active, Vision may start before the display deadline.
  The renderer keeps one source interval of delay, compensated in mpv
  while the surface draws. Pausing holds the last due input. A new file
  waits for its own playback restart before publishing video geometry.
  After a short stall during high-rate interpolation, the next draw can
  recover one recent original if the display has two refreshes per input.
  This extra recovery requires matching cadence and clocked pictures
  less than two intervals and 1/30 second old. A missed midpoint cannot
  block an already due original. A longer stall can still skip inputs.
  Measured presentation delay can advance acquisition of a clocked pair
  by up to 6 ms. At 180 Hz or higher the view uses two drawables for
  sources with at least 3840×2160 pixels. Other cases use three. The
  Neural pass combines area averaging and sharpening to save a texture.
- `Renderer` keeps the last two real frames and the motion field for that
  pair. It reuses a generated picture when a later refresh asks for the
  same source pair and phase. Image enhancement and spatial scaling then
  process the selected picture. A fully covered window suspends drawing
  and starts fresh timing samples when visible again. The playback clock
  continues. Closing or replacing media retires old textures even if
  drawing stays suspended. During seeks, the layer holds its last presentation
  until a replacement is ready. The new generation starts with fresh motion
  history and depth targets while keeping compatible spatial scalers. The renderer
  checks the media load before accepting a frame. Redraws and new inputs
  have separate counters.
- Auto measures GPU command duration for new work, skips cached draws
  in its average and responds to missed frames and pressure. It waits for
  a sustained change and applies a cooldown before recovery. The GPU number
  includes presentation work on those commands. It does not measure power
  or overall GPU utilization.
- For local subtitles, FFmpeg extracts the selected audio track to a
  temporary mono 16 kHz WAV file. The app groups transcribed words into
  cues using pauses and line length. Translation processes eight cues
  per batch and retries individual lines when needed.
- Offline export uses `AVAssetReader`, synchronous per-pair flow and
  `AVAssetWriter` with concurrent audio and video providers.

## Known limitations

- Fast motion and disocclusions can cause ghosting, especially at 3×.
  Video has no depth buffer, so the interpolator uses a flat depth field.
  Playback skips interpolation when Vision misses a deadline. To reduce
  latency, VideoToolbox prepares two BGRA images for motion estimation.
  The long side is capped at 640 pixels for rates of at least
  47 fps after playback speed adjustment, or under pressure, and 960
  pixels otherwise. High-rate UHD uses a compact motion and flat depth
  grid when supported. Color textures keep their original dimensions.
  Export uses full-resolution motion estimation. Detection of cuts and
  stationary caption strokes is heuristic. Occlusions, rapid camera motion
  and changing bitmap subtitles can still produce artifacts.
- Export preserves rotation metadata and works in 8-bit SDR. The exporter
  checks the video track's format descriptions and decoded frame tags
  before enhancement. When a local file needs repackaging or a compatibility
  transcode, ffprobe checks the original video frames before conversion
  can lose HDR tags. This first pass can take time even for a short test
  export. Playback never waits for it. Missing or incorrect source tags
  can limit detection.
- Cue grouping can split sentences. Translation quality depends on the
  on-device model. If its content filter rejects a cue, the app retains
  the source text and reports the number of skipped cues.
- HDR is experimental. The tone curve uses a 203 cd/m² reference white
  and a 1,000 cd/m² HLG reference display. macOS controls available EDR.
  Unknown or unsupported signals fall back to SDR and may look incorrect.
  The software API has no per-frame color tags. An in-stream encoding
  change may briefly hold the last picture while ambiguous updates retire.
  Composited bitmap subtitles can be affected by the tone curve. There is
  no Dolby Vision passthrough or display calibration claim.

## Brand assets

The wave forms the **C** in CinePier. A warm play button sits in its opening.
The [transparent mark](Sources/CinePier/CinePier.svg) appears in the player.
Both build scripts use the [1024 px app icon](AppIcon.png) for Finder and the Dock.

## File map

```
Package.swift                 — SPM manifest (Cmpv system library + executable)
Info.plist                    — bundle metadata, browser scheme and privacy descriptions
make-app.sh                   — debug build → minimal .app → run
make-dist.sh                  — arm64 .app, ZIP, checksums and optional DMG
script/package-resources.sh   — stage the SwiftPM resource bundle and build AppIcon.icns
convert-model.sh              — one-time Real-ESRGAN → Core ML install (Max engine)
convert_model.py              — SRVGGNetCompact → .mlpackage conversion
Sources/Cmpv/                 — libmpv module map (pkg-config: mpv)
Sources/CinePierCore/         — media sources, playlist, browser links, history and playback policies
script/test-network.py        — synthetic loopback media and integration tests
script/test-window-soak.py    — temporary Release app for the 5K display test
script/ScreenPlaybackStudy.swift — window sampling for that test only
script/prepare_runtime.py     — stage installed kegs or arm64 Tahoe bottles
script/bundle-libraries.py    — embed and audit arm64 dylibs with macho.py
script/verify_dist.py         — verify local build products and update the output
Tests/ReleaseTests/           — packaging, rollback and playback probe tests
Sources/CinePier/
  OpenURLView.swift            — address sheet and optional resolver selection
  NetworkViews.swift           — cache options and playback metrics
  YTDLPService.swift           — bounded, cancellable website lookup
  CinePierApp.swift            — app entry, About panel, commands and Open With events
  InterfacePreferences.swift   — appearance, interface language and SwiftPM string lookup
  MenuBarLocalization.swift    — standard menu titles and commands, including items added by macOS
  PlayerSettings.swift         — Settings, About CinePier and shared HDR output picker
  PlayerMessages.swift         — localizable playback, subtitle and export messages
  Localization/                — English and Simplified Chinese interface resources
  CinePier.svg                 — scalable welcome mark in the SwiftPM resource bundle
  MediaIntake.swift            — batched Finder files, drops and external links
  ContentView.swift            — player surface and auto-hiding overlays
  PlaybackControls.swift       — transport and popovers
  PlaylistPanel.swift          — queue, repeat and history
  QualityPreset.swift          — named presets and manual choices
  PerformanceHUD.swift         — measured presentation, processing and system data
  PlayerViewModel.swift        — app state; wires mpv/subtitles/translation/export
  MPVPlayer.swift              — libmpv embedding (render queue, event thread)
  PipelineFormat.swift         — pixel formats and bounded software frame pool
  MetalVideoView.swift         — MTKView, screen changes and EDR headroom
  DisplayColor.swift           — source signal, output policy and layer revisions
  Renderer.swift               — frame history, interpolation routing, SR, stats, draw
  PlaybackFrames.swift         — timed source window and source cadence
  MotionScheduler.swift        — live use of CinePierCore/MotionPolicy.swift
  MotionFeedback.swift         — generation, presentation and in-flight limits
  GPUStageTimer.swift          — sparse Metal counter samples
  MetalCallback.swift          — one-time handoff to completion and presentation threads
  MotionControls.swift         — available targets and timing popover
  SceneChange.swift            — cut detection shared with local export
  AdaptivePicture.swift        — live decisions using CinePierCore/PicturePolicy.swift
  PictureFeedback.swift        — GPU completion timing, pressure and edge samples
  SpatialPass.swift            — validated MetalFX scaler and target texture
  VideoPresentation.swift      — comparison, aspect fit and display color transforms
  PictureControls.swift        — shared menu choices and native segments
  ComparisonControls.swift     — accessible divider and comparison labels
  PlaybackTextures.swift       — bounded IOSurface bindings and GPU source lifetime
  FrameInterpolator.swift      — MTLFXFrameInterpolator wrapper (2x midpoints)
  OpticalFlow.swift            — Vision optical flow → Metal motion texture (playback)
  Shaders.metal                — blit shaders + enhance/clear-depth/warp-blend kernels
  EnhancementProcessor.swift   — Image Enhancer: Classic + Neural (MetalFX) engines
  NeuralEnhancer.swift         — Image Enhancer: Max engine (Real-ESRGAN via Core ML)
  SubtitleGenerator.swift      — SpeechAnalyzer (+ legacy fallback) → cues
  SubtitleTranslator.swift     — Apple Intelligence batch translation
  MediaImporter.swift          — ffmpeg helpers: audio extraction / export remux
  VideoExporter.swift          — offline enhance-and-encode pipeline
```

## Licenses

CinePier is free and open-source software licensed under the
[GNU General Public License v3.0 or later](LICENSE). You may use, study,
modify, and redistribute it under those terms.

Binary distributions built with `make-dist.sh` bundle [mpv/libmpv](https://mpv.io) and
[FFmpeg](https://ffmpeg.org) (Homebrew builds, GPL-enabled) — if you
redistribute the bundled app, GPL obligations apply to those components.
The package includes their primary license texts and
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md). A public binary release
must also provide matching corresponding source.

The **Max** engine uses the [Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN)
`realesr-animevideov3` model (BSD-3-Clause, Xintao Wang et al.). The model
is downloaded/converted locally by `convert-model.sh` and is **not**
included in this repository or in `make-dist.sh` bundles.

## Regression checks

[Release and stability checks on M3 Max](Validation/Phase6/README.md)
cover the dependency graph, media and surface lifetime, timed color and
audio markers, and sustained playback. Run the packaging tests with
`python3 -B -m unittest discover -s Tests/ReleaseTests`.

[Player, playlist and HUD checks on M3 Max](Validation/Phase5/README.md)
cover the packaged app, browser confirmation, history, picture presets,
4K60 playback and HDR across the built-in and 5K displays.
[View the player with both overlays](Validation/Phase5/player.jpg).

[Metal and HDR tests on M3 Max](Validation/Phase4/README.md) compare
4K60 presentation delay, buffer use and interpolation with the previous
version on the built-in and 5K displays. The report separates offscreen
GPU completions from display callbacks and includes PQ and HLG pixel
readback. Earlier results cover [motion and frame timing](Validation/Phase3/README.md),
[picture enhancement and comparison](Validation/Phase2/README.md) and
[network playback](Validation/Phase1/README.md).

```sh
bash run-tests.sh
python3 script/test-network.py
python3 script/test-network.py --soak 1800
python3 script/test-network.py --matrix full
python3 script/test-network.py --matrix motion
python3 script/test-network.py --matrix targets
python3 script/test-network.py --release --motion-load 55
python3 script/test-network.py --release --motion-soak 1800
python3 script/test-network.py --displays
python3 script/test-network.py --fullscreen
python3 script/test-network.py --matrix auto
python3 script/test-network.py --auto-displays 1080
python3 script/test-network.py --auto-fullscreen 1440 60
python3 script/test-network.py --auto-soak 1800
python3 script/test-network.py --release --player-window
python3 script/test-network.py --release --player-window-hud
python3 script/test-network.py --release --player-window-queue
python3 script/test-network.py --color-displays
python3 script/test-network.py --color-fullscreen
python3 script/test-network.py --release --marker-display
```

The loopback suite uses Python 3, ffmpeg with libx264 and 10-bit libx265, ffprobe and OpenSSL
with `req -addext` support. The test certificates live in a temporary
directory outside the served files and never enter the system trust store.

The second command generates silent FFmpeg playback clips and starts
temporary loopback servers. An offline-only clip pairs bright frames
with short audio bursts to verify sync after fractional-rate export.
That test reads decoded pixels and PCM without playing the sound.
`--marker-display` compares presented pixel timestamps with the mpv
audio clock at four decoded pulse positions. It requires a clocked null
audio output. The comparison excludes panel and speaker latency.
The full suite covers real libmpv decoding, Metal,
trusted TLS, untrusted and mismatched certificates, live HLS manifest
refresh, starvation, interruptions, stale callbacks, split audio, timeouts
and seek pixel checks across quality changes. Install yt-dlp for the
optional local website cases. The third command streams a continuous
720p24 movie through Neural, 1.5× SR and 2× interpolation for 30 minutes.
It reports unique input frames, generated frames, completed GPU commands,
GPU time, process footprint, Metal allocations, mpv drops, A/V and cache.
The offscreen MTKView cannot certify physical display presentation or
visible lip sync.

To repeat the focused Release checks for the player, Metal and export, run

```sh
python3 script/test-network.py --configuration release --filter \
  'MotionPolicyTests|MotionPipelineTests|PlaybackTextureTests|InterpolationPixelTests|EnhancementStrengthTests|PicturePolicyTests|PictureSettingsTests|AutoQualityTests|ComparisonTests|NetworkPlaybackTests.test(Motion|AutomaticScale|Comparison|ClassicWarp|FailedMotion|TurningMotion|NetworkHDR|PausedProcessing|DirectPlaybackCapabilities|LiveHLS|ReleaseWorkingSet|NetworkRenderer|ReplaceStalled|OnlyLatestPaused|WebsiteSwitches|DefaultTLS|HTTPS|TrustedTLS|UntrustedTLS)|RegressionTests.test(Motion|AutomaticLocal|LocalInterpolation|GPUExport|MPVFrameClock)'
```

The matrix compares a local file with the same file over HTTP at 720p24,
1080p24/30/60, 1440p30/60 and 2160p24/30/60. It uses a 5120×2880
offscreen drawable at a nominal 60 submissions per second. After a one-second
warm-up, each row samples three seconds. Omit `full` for a shorter comparison
of the original and combined modes. Use `motion` to compare interpolation
alone and combined effects at 120 scheduled draws per second, including
60 fps sources. The targets matrix checks fractional and fixed cadences
with 50, 60, 64, 90, 100 and 120 scheduled draws per second. Append a
height and a frame rate to focus on one profile, for example
`--matrix auto 2160 60`. The motion soak uses
4K60 HTTP, a 5K offscreen target, Auto for all three stages and 120
scheduled draws per second. The load test starts with Neural and 1.5×
scaling, then switches both back to Auto. Use the `--release` prefix to
benchmark an optimized test host. Set `SRV_MOTION_SAMPLES=1` on the 4K
motion soak command to print every completed timing window, including
expired requests, instead of just changes to the load level. Run the
tests separately to avoid GPU contention.

The display commands opt into visible tests on attached displays.
`--release --player-window` hosts the complete SwiftUI view in a nonactivating
panel on each display and plays a silent 4K60 clip from disk and over loopback
HTTP. Add the `-hud` suffix for the HUD or `-queue` for both the HUD and playlist.
It checks for redundant subtitle updates and counts actual presentations
of source and interpolated frames over eight timing windows. Keep that
window visible during the test.

For a longer run in the app's own window, connect an external display
running at 5120 × 2880. Run `python3 script/test-window-soak.py 18` first.
For 30 minutes use `caffeinate -di python3 script/test-window-soak.py 1800`
and allow 8 GiB for temporary files. This builds a Release copy with a
unique bundle ID and a sampling hook in a temporary directory. It moves
the window to the 5K screen, plays a synthetic local 4K60 clip and prints
a record per timing window. Add `--hud` for the overlay and `--http` for
loopback streaming. Use `--packaged` to build a temporary distribution
and verify the loaded libmpv path with the development search paths
removed. If another Space hides the test window, add
`--across-spaces` to float the test copy in the lower right and let clicks
pass through it. Its final rates use actual presentations. The study
rejects missing sample intervals, hidden windows, refresh-rate changes
and growth of at least 128 MiB between the warm and final three-minute
windows in runs lasting ten minutes or longer. The heap, VM and Metal
allocation counters overlap.

Add `--restore` to minimize and restore only the test window. For an
attended system sleep test use `--wake 20` without caffeinate, wait for
`READY`, then put the Mac to sleep, wake it and unlock it. The study
requires an actual sleep interval on the host clocks and fresh presentations
on the same media load. A screen lock alone does not qualify.
The player distributed by `make-dist.sh` contains no test hook.

`--color-displays` moves a paused window with lossless HEVC test bars,
checks a continuous stream that changes transfer functions, and plays
4K60 PQ over loopback. `--color-fullscreen` checks 4K60 PQ in native
fullscreen. Both read a row of the test window's own drawable and
require a positive presentation timestamp. The player uses framebuffer-only
drawables in normal operation.

`--displays` moves a non-activating 800 × 450 pt window between screens.
`--fullscreen` temporarily enters and leaves native fullscreen on each
display. Both play silent local and HTTP samples and count nonzero Metal
presentation timestamps separately from generated frames. The tests do
not change display settings, system volume or power state.

Use `--matrix auto` for Auto alone at 60 scheduled draws per second and
Auto with automatic motion at 120. This uses the same flat, high-contrast test
pattern as the manual runs. The visible `--auto-displays` and
`--auto-fullscreen` variants take a height and optional source frame
rate from the same nine profiles. Defaults are 720p24 or 30 fps at other
heights, with 1080p30 if neither argument is provided. They add fine
texture, automatic motion and split comparison. For 60 fps sources on
displays running at 60 Hz or higher, each test checks Auto and then
disables interpolation to measure source-only presentation at a requested
draw rate of 60. Both samples must pick up over 55 inputs and present
over 54 original pictures per second. If Auto supports interpolation at
this refresh rate, generated pictures must also reach the screen. The
fullscreen test checks V press, release and cancellation in
its own window. `--auto-soak 1800` uses
1080p30, Auto enhancement and SR, 2× motion and a 5K offscreen drawable
at 60 scheduled draws per second. It checks both media and wall time.

The test script sets the Homebrew libarchive search path. The suite covers
transactional export replacement, cancellation, container sniffing, unknown-duration
FFmpeg pipe handling, subtitle cancellation, GPU strength blending, and a small
HEVC export that verifies decoded frame count and rotation metadata.
The loopback suite also checks timestamps and audio in 2× and 3× local
exports. A one-buffer pool test blocks a Metal read until cache eviction,
then checks the bytes and reuse of the original surface. GPU tests
require a Metal device. The real Core ML model and speech downloads are not
required by these tests.

Playback reuses processed output for a repeated source frame or a repeated
interpolation phase while the settings stay the same. The two phases of
3× interpolation remain distinct even when they use the same texture.
Drawing still follows the display clock.

### Playback review follow-up

- Interpolation runs one frame behind using host-clock arrivals and mpv's
  next-frame target time. Audio receives a matching one-frame delay.
- Embedded text subtitles use the final SwiftUI overlay, outside enhancement
  and optical flow. ASS positioning/style is reduced to plain text. Bitmap
  subtitles remain burned into mpv frames and can still be distorted by flow.
- Export preserves source SDR colour tags (BT.709 defaults when absent) and
  pixel aspect ratio, and trims audio preceding the first video frame.
- Translation includes the preceding three source cues as read-only context.
- Export still waits for each GPU frame. Overlapping work requires separate
  output/intermediate textures per in-flight frame and measured profiling.
