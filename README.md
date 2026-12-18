# SuperResVideoPlayer

SuperResVideoPlayer is a native macOS player with an on-device Metal
enhancement pipeline for local and streaming video.

- **Local and network playback** uses libmpv for demuxing, decoding,
  audio and playback timing. Open a file with ⌘O or a URL with ⇧⌘O or ⌘L.
  Format support depends on the installed or bundled mpv and FFmpeg builds.
- **AI Image Enhancer** — clean up and reconstruct detail *without changing
  resolution*, applied before Super Resolution.
  - **Classic** — one compute pass for edge-aware denoise and contrast-adaptive
    sharpening.
  - **Neural** uses MetalFX spatial scaling at 2x, area averaging back
    to the source resolution and adaptive sharpening. It falls back to
    Classic if the scaler is unavailable.
  - **Max** — Real-ESRGAN (`realesr-animevideov3`) via Core ML, **export
    only**. To install the model, run
    `bash convert-model.sh`.
- **Super Resolution** — real-time upscaling (1.3x / 1.5x / 2.0x) with
  Apple's **MetalFX Spatial Scaler**.
- **AI Frame Interpolation** — 2x/3x motion smoothing uses Vision optical
  flow to drive Apple's native **MTLFXFrameInterpolator** (2x midpoints) or a
  custom motion-compensated warp kernel (3x, and fallback).
- **Audio & subtitle track selection** — multi-track files (MKVs with
  several audio languages, commentary, or embedded subtitles) get pickers
  in the controls bar, in the video's right-click menu, and in the **Video**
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
  audio re-encoded to AAC. Unlike playback (which skips interpolation when
  optical flow can't keep up in real time), export computes flow for every
  frame pair.
- **.srt export** of the generated (or translated) subtitles.
- A live **pipeline stats** readout (input→output resolution, real vs.
  synthesized frames per second, which interpolation engine is active) so
  you can verify the enhancements are actually running.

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
Clear All History** removes saved entries. Private playback does not conceal
network activity from the servers you contact.

## Local builds

This branch contains development changes. Build from this checkout to test
them. The local package uses an ad-hoc signature and has no notarization.
Follow macOS security prompts and verify the source before running a build.

## Requirements

- Apple Silicon Mac (MetalFX requires an Apple-family GPU).
- The Swift deployment target is **macOS 26**. Each bundled dependency also
  has a minimum OS version. Some Homebrew binaries tested on the M3 Max
  declare macOS 27.2 even though they ran on 27.0.1. A macOS 26 distribution
  needs compatible library builds and testing on that system.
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
  `~/Library/Application Support/SuperResVideoPlayer/RealESRGAN.mlpackage`).
  Without it, Classic and Neural still work.

## Build & run

```sh
bash make-app.sh
```

This builds the Swift package, wraps it in a minimal `.app` bundle
(several macOS features — TCC permission prompts, model-download dialogs —
require a real bundle identity), ad-hoc signs it, and launches it with logs
in your terminal.

Use `SRV_BUILD_ONLY=1 bash make-app.sh` to build without launching.

To produce an **arm64 application and ZIP** (libmpv and its dependency
tree bundled into `Contents/Frameworks`, ffmpeg/ffprobe into
`Contents/Helpers`), run the distribution script.

```sh
bash make-dist.sh   # → dist/SuperResVideoPlayer.app + dist/SuperResVideoPlayer.zip
```

Packaging requires Python 3, Homebrew, jq and the Apple command-line tools.
The packager checks each Mach-O dependency and writes `MachO-Minimums.tsv`
to `Contents/Resources/Licenses`. Verify a copy with
`python3 script/bundle-libraries.py dist/SuperResVideoPlayer.app` and
`codesign --verify --deep --strict dist/SuperResVideoPlayer.app`. Website
resolution remains optional and external to the package.

## How it works

```
MediaSource → optional website resolution → MPVPlayer
libmpv (demux + decode + audio + A/V sync)
   └─ software render API → 16-bit RGBA CVPixelBuffer (MPVPlayer.swift, dedicated queue)
        └─ IOSurface → Metal texture              (PlaybackTextures.swift, MTKView draw loop)
             ├─ AI Frame Interpolation            (Vision optical flow → MetalFX / warp kernel)
             ├─ Image enhancement                (Classic / Neural)
             ├─ MetalFX Super Resolution          (spatial scaler)
             └─ draw to screen                    (full-screen triangle, Shaders.metal)
```

- `MPVPlayer` uses libmpv’s software render API on a dedicated queue.
  It writes frames to CPU-visible pixel buffers. `PlaybackTextures`
  binds their IOSurfaces directly as Metal textures. Color and Vision
  each keep at most four bindings. Command buffers retain the source
  pixels until GPU completion. A packed buffer without a usable IOSurface
  takes a copy path. This does not expose decoded VideoToolbox surfaces.
- `Renderer` keeps the last two real frames and the motion field for that
  pair. It reuses a generated picture when a later refresh asks for the
  same source pair and phase. Image enhancement and spatial scaling then
  process the selected picture. Closing or replacing media drops per-video
  texture allocations on the render thread. Seeking keeps reusable targets.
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
  The long side is capped at 640 pixels for nominal rates of at least
  48 fps and 960 pixels otherwise. Color textures keep their original
  dimensions. MetalFX receives full-size motion vectors. Warp fills the
  MetalFX warm-up interval and handles 3× interpolation. Export uses
  full-resolution motion estimation.
- Export preserves rotation metadata and works in 8-bit SDR. HDR export
  remains disabled pending a verified color conversion path.
- Cue grouping can split sentences. Translation quality depends on the
  on-device model. If its content filter rejects a cue, the app retains
  the source text and reports the number of skipped cues.
- The software video render path requests 16-bit RGBA with an 8-bit
  fallback. The display layer remains SDR. Source HDR metadata alone
  cannot establish the transfer function of software-rendered RGB.
  HDR highlights and colors may be inaccurate.

## File map

```
Package.swift                 — SPM manifest (Cmpv system library + executable)
Info.plist                    — bundle metadata + TCC usage strings
make-app.sh                   — debug build → minimal .app → run
make-dist.sh                  — release build → self-contained shareable .app/.zip
convert-model.sh              — one-time Real-ESRGAN → Core ML install (Max engine)
convert_model.py              — SRVGGNetCompact → .mlpackage conversion
Sources/Cmpv/                 — libmpv module map (pkg-config: mpv)
Sources/SuperResCore/         — media sources, history, headers, cache and state policies
script/test-network.py        — synthetic loopback media and integration tests
script/bundle-libraries.py    — embed and audit arm64 dylibs
Sources/SuperResVideoPlayer/
  OpenURLView.swift            — address sheet and optional resolver selection
  NetworkViews.swift           — cache options and playback metrics
  YTDLPService.swift           — bounded, cancellable website lookup
  SuperResVideoPlayerApp.swift — @main; foreground-app activation
  ContentView.swift            — UI: player, controls, subtitle overlay, status rows
  PlayerViewModel.swift        — app state; wires mpv/subtitles/translation/export
  MPVPlayer.swift              — libmpv embedding (render queue, event thread)
  MetalVideoView.swift         — NSViewRepresentable hosting the MTKView
  Renderer.swift               — frame history, interpolation routing, SR, stats, draw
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

SuperResVideoPlayer is free and open-source software licensed under the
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

[Phase 1 validation on M3 Max](Validation/Phase1/README.md) includes measured
playback, display and continuous-run data with the conditions of each test.

```sh
bash run-tests.sh
python3 script/test-network.py
python3 script/test-network.py --soak 1800
python3 script/test-network.py --matrix full
python3 script/test-network.py --matrix motion
python3 script/test-network.py --displays
python3 script/test-network.py --fullscreen
```

The loopback suite uses Python 3, ffmpeg with H.264 encoding and OpenSSL
with `req -addext` support. The test certificates live in a temporary
directory outside the served files and never enter the system trust store.

The second command generates silent FFmpeg media and starts temporary
loopback servers. It runs the full suite with real libmpv decoding, Metal,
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
  'PlaybackTextureTests|InterpolationPixelTests|NetworkPlaybackTests.test(DirectPlaybackCapabilities|LiveHLS|ReleaseWorkingSet|NetworkRenderer|ReplaceStalled|OnlyLatestPaused|WebsiteSwitches|DefaultTLS|HTTPS|TrustedTLS|UntrustedTLS)|RegressionTests.test(LocalInterpolation|GPUExport)'
```

The matrix compares a local file with the same file over HTTP at 720p24,
1080p24/30/60, 1440p30/60 and 2160p24/30/60. It uses a 5120×2880
offscreen drawable at a nominal 60 submissions per second. After a one-second
warm-up, each row samples three seconds. Omit `full` for a shorter comparison
of the original and combined modes. Use `motion` to compare interpolation
alone and combined effects at 120 scheduled draws per second, including
60 fps sources. Run the benchmarks separately to avoid GPU contention.

The display commands opt into visible tests on attached displays.
`--displays` moves a non-activating 800 × 450 pt window between screens.
`--fullscreen` temporarily enters and leaves native fullscreen on each
display. Both play silent local and HTTP samples and count nonzero Metal
presentation timestamps separately from generated frames. The tests do
not change display settings, system volume or power state.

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
