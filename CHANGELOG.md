# Changelog

## 1.4

### Settings, language and appearance

- Open Settings with ⌘, to choose English or Simplified Chinese and Light
  or Dark appearance. Both follow macOS by default. The menu bar, About
  panel, player controls and performance readouts update during playback.
- Adjust volume, picture preset, super resolution, HDR output and private
  playback in Settings or from the player. Language changes preserve media
  titles, edited filenames and subtitle language choices.

### Resolution and seeking

- Auto fits the picture to the window or native display up to 5K, subject
  to playback load. Select 4K or 5K manually for playback or video export.
- Keep the last displayed frame visible during a seek until a replacement
  arrives. Discard stale frames and motion history across consecutive seeks.

### CinePier

- Renamed the macOS app, Swift package, executable and local archives to
  CinePier. The new app uses `com.heisenberg2024.cinepier` and keeps its
  own settings and history. Previously installed Max models remain available.
- Added a wave-shaped **C** and play symbol to the Dock icon and the welcome
  screen. The tagline and About panel description follow the preferred language.

### Playback stability and local packaging

- Invalidate the active video surface across display and system sleep.
  The view waits for both wake events when the two overlap, even if it
  temporarily leaves its window. Late presentations cannot restore old
  HDR status.
- Recover a recent original after a short interruption to high-rate
  interpolation. Keep the lookahead check separate from overdue frames.
  A long variable-rate pair now ends when the clocked original is due.
- Added local and HTTP audio-clock markers using silent output, optical
  flow checks against known motion and occlusion, repeated SDR/HDR
  replacement and shutdown tests, and allocation samples after close.
  Test resolver startup timeouts separately from active helper cleanup.
- Added private arm64 playback dependencies, optional Tahoe bottles,
  per-image deployment checks, file-to-formula hashes and license notices.
  Local builds produce an app, ZIP, checksums and an optional DMG. Tests
  exercise the extracted libmpv and FFmpeg helpers and cover rollback on
  interruption. Release builds exclude the linker's source and object paths.
  Development builds now require explicit helper selection.

### Player controls, picture presets and playlists

- The video fills the playback area. Floating controls hide during playback.
  Picture, audio, subtitle, export and timing tools open from the control bar.
- Added Original, Auto, Balanced, Quality, Smooth Motion, Low Power and a
  saved Custom preset. Manual settings from previous versions are preserved.
  Preset changes use the current playback session and respect HDR bypass.
- Added a performance HUD (⌘I). It distinguishes source rate, target,
  newly generated pictures, distinct presentations and repeated frames.
- Added multi-file open and drop, session playlists with per-item network
  options, repeat one/all, previous/next and a history panel (⇧⌘P). Each
  playlist action menu names its video for accessibility. Forgetting
  items or entering Private Playback revokes pending saves. Exporting SRT
  captures the selected cues before the next movie can replace them.
- Added a `cinepier://open` link handler and browser bookmark.
  A single HTTP(S) target opens a confirmation sheet without starting playback
  or invoking a resolver. External file selections are checked again when
  they reach the front of the queue.
- The queued HDR regression test now uses input serials to distinguish
  delayed SDR completions from interpolation of an HDR frame.

### Playback surfaces and experimental HDR

- Reduced RGB storage for identified 8-bit SDR, capped the shared buffer
  pool, and fused Neural area averaging into the sharpening pass. The
  timing panel reports surface traffic, CPU fallback uploads, owned
  intermediate textures and skipped updates at color changes.
- Synchronized the handoff to GPU timing, completion and presentation
  callbacks. Late samples can no longer fill or drain the active picture
  window after a seek, media change or visibility change. Switching
  screens resets presentation timing even at identical refresh rates.
- Adjusted drawable buffering and timing using presentation callbacks.
  A late drawable can still use an available midpoint until its real
  playback deadline. Matching 60 fps source and draw rates keep timed
  prefetch when HDR bypasses a saved interpolation setting.
- Moved playback setup of the MetalFX interpolator off the draw thread.
  Warp can supply intermediate frames while the native effect starts or
  recovers. A seek or new video retires the old preparation request.
- Stopped unchanged subtitles from redrawing the whole player on every
  video frame. The transport updates its slider less often during playback
  while preserving exact seek positions and subtitle timing. Added a
  4K60 presentation test with the SwiftUI controls on screen and an
  optional long playback test in a separate app on an external 5K display.
- Suspended presentation and headroom polling in fully covered windows.
  Resuming starts fresh timing samples. Replacing a video releases its
  textures even while the player stays hidden.
- Added experimental PQ and HLG tone mapping, BT.709, BT.2020 and
  Display P3 handling, and automatic linear EDR on eligible screens.
  The HDR selector also offers SDR output. Both comparison views use
  the same final color transform. Export remains SDR.
- Disabled video export for known HDR sources across output changes
  and later SDR sections. The exporter checks all available video formats
  and frame transfer tags before applying SDR effects. Local export also
  checks the original before FFmpeg can discard later HDR tags. An HDR
  refusal disables further export for that playback request only.
- Added lossless HEVC color bars, mixed-transfer playback, Metal pixel
  readback and opt-in window and fullscreen tests. A color change no
  longer invalidates a pending seek completion.

### Adaptive motion and frame timing

- Added Auto and 48/60/90/120 fps motion targets alongside Off, 2× and 3×.
  The player adapts to the active screen, speed, GPU deadlines, optical
  flow, source gaps and system pressure. Existing motion settings migrate.
- Added a three-frame timed input window, early Vision preparation,
  bounded queueing and one-frame audio compensation while drawing.
  Stale results are retired at seeks and source changes. At matching
  rates, timed Metal presentation protects source frames against jitter.
  Paused seeks and rapid file switches keep the correct first picture.
- Added hard-cut protection to playback and export, motion-confidence
  checks and static caption protection. High-rate UHD can use a compact
  MetalFX motion grid. Repeated native overruns switch to Warp.
- Added a frame timing popover and tests distinguishing real, generated,
  presented and repeated pictures, plus loopback stress and display checks.

### Adaptive picture and comparison

- Added independent Auto choices for image enhancement and MetalFX scaling.
  The player considers display pixels, video size, frame rate, actual GPU
  time, missed frames and system pressure. Existing manual choices survive
  the update. Auto export fixes the scale once from source dimensions.
- Made strength blend the entire Classic or Neural result and reduced
  sharpening around high-contrast lines and before a second scaling pass.
  Max remains a local export option with the optional Core ML model.
- Added hold-V preview, draggable left/right and top/bottom comparison
  and a single control to disable the three picture and motion effects.
  Both sides share one motion phase and color path.
- Guarded rendering against stale loads, repeat-frame overcounting and
  failed GPU commands. Motion textures are released on disable and seek.
  HDR and pending color information bypass spatial enhancements.
- Added GPU pixel checks, resource recovery cases, fixed-size export tests,
  Retina display transitions and a continuous Auto playback test.

### Network playback

- Added a common media source model for local files, mounted files, direct URLs,
  live streams and public website pages. Network URLs retain encoded paths,
  repeated query keys and signatures for playback.
- Added **File → Open URL…** with ⇧⌘O and ⌘L, paste, validation, recent items
  and private playback. New network history entries require an explicit opt-in.
  Local and eligible network movies can resume from saved positions.
- Added source-scoped request headers, TLS verification, four bounded packet
  cache profiles, download and buffer statistics, cancel, retry and recovery
  from interrupted transfers. Explicit live streams have no fixed timeline.
  Use the system `/etc/ssl/cert.pem` file for HTTPS verification with
  the bundled OpenSSL build.
- Added optional user-initiated yt-dlp resolution with executable selection,
  version checks, real quality choices, video/audio pairing and temporary-link
  refresh. The resolver uses bounded pipes and a separate process group.
- Routed network playback through the existing Metal renderer. Local-only
  video export and AI transcription are disabled for remote media.

### Playback fixes

- Filter late mpv events by playlist entry and load generation. Publish the
  initial track list before the first frame. Serialize pending exact seeks
  and reset renderer, optical-flow and subtitle history on source changes.
- Restore paused images after a quality change even if libmpv has already
  cleared its update flag when playback restarts.
- Verify moving-edge positions in MetalFX and Warp. Preserve MetalFX
  history for consecutive pairs and use motion warping during warm-up.
  Reduce only the inputs to realtime Vision flow and convert displacement
  back to source-pixel units. Keep export flow at full resolution.
- Publish motion results and mark the estimator available in one lock
  operation. Release video-specific textures on close and replacement.
- Bind the existing playback IOSurfaces directly to avoid a crash while
  Core Video evicted texture cache entries. Keep at most four bindings
  per producer. Match frame serials before reusing interpolation history.
- Reuse enhanced images for repeated draws of the same interpolation
  phase. Bound Vision inputs for high-rate video without scaling down
  the displayed source frames.
- Use nominal source frame timing where available for interpolation audio
  compensation. Prefer Vision revision 1 on the realtime path when supported.
- Bound software frame dimensions and discard superseded drag-and-drop,
  resolution, connection and file metadata work.

### Development and packaging

- Added a loopback suite for HTTP, HTTPS, HLS, RTSP, RTMP, signed
  URLs, untrusted and wrong-host TLS, split audio, interrupted transfers,
  frame readback after seeks and actual Metal processing. Optional runs
  cover endurance, format combinations and on-screen presentation on
  multiple displays. See the [test results](Validation/Phase1/README.md).
- Package the arm64 dependency graph including relative dylib references.
  Check signatures, linked libraries and helper execution. Record installed
  source checksums or Git revisions and per-image minimum macOS versions.
- The tested Homebrew FFmpeg 9.1 build rejects DASH. The UI reports the
  failure. The Swift deployment target remains macOS 26, while this particular
  original installed dependency set declares minimum versions up to 27.2.
