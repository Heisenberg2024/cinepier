# Third-party software notices

SuperResVideoPlayer binary distributions include Homebrew-built
copies of mpv/libmpv, FFmpeg, and their dynamically linked dependencies.
The local packager rewrites their Mach-O install names and applies ad-hoc signatures.
Those components remain the property of their respective authors and are
distributed under their own licenses.

SuperResVideoPlayer itself is licensed under the GNU General Public License,
version 3 or (at your option) any later version. Its license text is included
in the application bundle and in the public source repository linked below.

The Homebrew FFmpeg build used by `make-dist.sh` is GPL-enabled. The exact
versions and build configuration can be inspected from a packaged app with:

```sh
SuperResVideoPlayer.app/Contents/Helpers/ffmpeg -version
SuperResVideoPlayer.app/Contents/Helpers/ffmpeg -buildconf
```

Project and source locations:

- mpv: https://mpv.io and https://github.com/mpv-player/mpv
- FFmpeg: https://ffmpeg.org and https://ffmpeg.org/download.html
- Homebrew build recipes: https://github.com/Homebrew/homebrew-core
- SuperResVideoPlayer source: https://github.com/ken8303/SuperResVideoPlayer

The build uses installed kegs or, when selected, Homebrew's arm64 Tahoe
bottles. The app carries these records under `Contents/Resources/Licenses/`.

- `Homebrew-Formulae.tsv` records the version, declared license, homepage,
  source URL, source checksum or revision, recipe hash and, for downloaded
  bottles, the archive hash.
- `Homebrew/<formula>-<version>/` contains the keg's build recipe as
  `formula.rb.txt` and the license, notice and author files supplied at the
  top of that keg. The primary mpv and FFmpeg license files also have
  named copies beside the manifest.
- `Runtime-Files.tsv` maps the relocated playback libraries, helpers,
  recipes and accompanying notices to the exact formula version and
  records SHA-256 for each file. `MachO-Minimums.tsv` lists the minimum
  macOS version declared by each shipped image.

Anyone publishing a binary release must also make the complete corresponding
source for the exact distributed
build available as required by the applicable licenses. Upstream download
links alone may not represent Homebrew patches or this application's source
state, so release source archives should be published alongside the binary.

## Optional website resolver

[yt-dlp](https://github.com/yt-dlp/yt-dlp) is a separately installed executable.
It and its optional JavaScript runtime are excluded from the app, ZIP and DMG.
The app invokes the selected executable for website playback or version
checks. Users manage installation and updates themselves. See the
[yt-dlp licensing information](https://github.com/yt-dlp/yt-dlp#license)
for the project and the additional components in its binary distributions.

This notice is informational and is not a substitute for legal advice or for
the terms in the included license files.
