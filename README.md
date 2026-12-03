# Allonsy

> Maximum quality through the time vortex.

Allonsy is a command-line video downloader written in Zig, with a persistent
queue, profiles, subscriptions, and a local library. It uses FFmpeg and
[`yt-dlp`](https://github.com/yt-dlp/yt-dlp).

Allonsy is not affiliated with or endorsed by YouTube, Google, the BBC,
Doctor Who, `yt-dlp`, or FFmpeg. The name is a playful use of the ordinary
French phrase *allons-y* ("let's go"); this project uses no third-party logos,
artwork, characters, or other brand assets.

```shell
allonsy VIDEO_ID
```

Files are saved to `~/Movies` by default.

## Why this exists

YouTube usually serves its highest-quality video and audio separately. By
default, Allonsy requests `bestvideo+bestaudio/best` and lets FFmpeg combine the
original streams without re-encoding them. MKV can hold combinations such as
VP9 video and Opus audio without forcing a lower-quality codec or a lossy
conversion.

If a site does not expose separate video-only and audio-only streams, Allonsy
falls back to that site's best combined stream and still remuxes without
transcoding. “Best” follows `yt-dlp`'s extractor-specific quality ranking; it is
not a claim that every source provides a lossless or high-resolution original.

Allonsy also:

- resumes interrupted downloads;
- refuses to overwrite an existing result;
- embeds available metadata and chapters;
- installs a supported JavaScript runtime for current YouTube extraction; and
- checks that the selected remote formats are downloadable before starting.

## Requirements

- macOS on Apple Silicon or Intel, or a Linux source build
- [Homebrew](https://brew.sh) for the macOS installer
- a terminal
- enough disk space for the original streams (4K files can exceed 1 GB)

For playback, use VLC, IINA, or another player that supports MKV/VP9/Opus.

The installer supplies the remaining dependencies:

- `yt-dlp` and a managed Python 3.13 runtime via `uv`
- FFmpeg and `ffprobe`
- Deno, used by `yt-dlp` for YouTube's JavaScript challenges

## Install on another Mac

```shell
git clone https://github.com/paulbalaji/allonsy.git
cd allonsy
./install.sh
```

The installer verifies the Zig 0.15.2 release archive, builds Allonsy, and
installs the executable in `~/.local/bin`.

When `~/.local/bin` is not already on `PATH`, the installer adds the required
export line to `.zprofile` or `.bash_profile` and reports that change.

Open a new terminal after installation and check the executable and its
dependencies.

```shell
allonsy --version
allonsy doctor
```

## Install with an LLM

Copy this prompt into Codex or another coding agent:

```text
Set up Allonsy on this Mac from https://github.com/paulbalaji/allonsy.

Please do the work, not just describe it. Read the repository's README,
SETUP_WITH_CODEX.md, and install.sh first. Clone or safely update the repository,
preserving local changes; run the installer; then verify Allonsy, yt-dlp,
yt-dlp-ejs, FFmpeg, Deno, and a fresh login shell. Do not download a test video
unless I provide a URL. Report installed paths, versions, checks performed, and
any remaining manual steps.
```

[`SETUP_WITH_CODEX.md`](SETUP_WITH_CODEX.md) contains the complete checklist the
agent will follow.

## Usage

Download one or more individual videos. `allonsy SOURCE` and `allonsy download
SOURCE` both add a job to the queue and start it immediately.

```shell
allonsy hHAziowW_Vg
allonsy https://youtu.be/hHAziowW_Vg
allonsy URL_ONE URL_TWO
```

A bare 11-character YouTube video ID or clean `youtu.be/VIDEO_ID` URL needs no
quotes. Shared URLs containing `?`, `&`, or other shell metacharacters must
still be quoted because zsh interprets them before Allonsy starts. The tracking
query is unnecessary, so copying only the video ID is the simplest option.
For a video ID beginning with `-`, use `allonsy -- -ABCDEFGHIJ`.

Choose another destination, inspect formats, or download a section.

```shell
allonsy --output-dir "$HOME/Desktop/Media" hHAziowW_Vg
allonsy formats hHAziowW_Vg
allonsy download --section 00:20-00:40 hHAziowW_Vg
```

Use `allonsy playlist URL` to inspect playlist entries as JSON lines. Enable
playlist downloads with `allonsy download --playlist URL` or choose specific
entries with `allonsy download --playlist-items 1,3 URL`.

`allonsy download --help` lists format selectors, container and audio-only
output, subtitle languages, thumbnails, metadata JSON, and rate limits.

### Queue and library

```shell
allonsy queue add hHAziowW_Vg
allonsy queue list
allonsy queue run
allonsy library list
```

`queue add` stages a job for later. `queue run` processes queued jobs serially
in the foreground, or accepts a job ID to run a single job. Use `queue log ID`
to inspect a failed job. After a failure or Ctrl-C, use `queue retry ID` and
`queue run ID` to resume available partial downloads. You can use `queue add`
while another worker is running. `queue remove ID` removes the job and its log.

`library list` accepts an optional search term. Use its item IDs with `library
open ID`, `library reveal ID`, or `library convert ID OUTPUT`. `library forget
ID` removes an entry and keeps its media file.

### Profiles and subscriptions

```shell
allonsy profile set audio --audio opus -o "$HOME/Music/Downloads"
allonsy download --profile audio hHAziowW_Vg
allonsy subscription add channel 'https://www.youtube.com/@CHANNEL/videos' --every 24 --profile audio
allonsy subscription run
```

`subscription run` checks due sources and uses a per-subscription archive to
skip media already downloaded. Pass a subscription name to check it immediately.
Failed jobs are retried at the next scheduled check for that subscription.
To check periodically, call the command from your system scheduler. For example,
add this line with `crontab -e`.

```cron
15 * * * * "$HOME/.local/bin/allonsy" subscription run
```

Allonsy stores the queue, library index, profiles, subscription archives, and
job logs in `$XDG_STATE_HOME/allonsy` or `~/.local/state/allonsy`. Set the same
`XDG_STATE_HOME` in the scheduler if you use a custom state directory.

## Update

```shell
cd /path/to/allonsy
git pull --ff-only
./install.sh
```

The installer replaces the v1 Python command with the v2 Zig binary at the
same path and upgrades `yt-dlp`. Your existing media files stay in place.

## Dependency and supply-chain model

The installer checks the Zig archive against a pinned SHA-256 digest from the
official release index. It installs current runtime dependencies from Homebrew
and PyPI. uv fetches a managed Python 3.13 runtime for `yt-dlp` from Astral's
`python-build-standalone` project. Current dependency releases keep extractors
working as sites change. Installs depend on the trust and availability of those
sources and their transitive dependencies.

## Build and test from source

With Zig 0.15.2 on your `PATH`, run the build and offline tests.

```shell
zig build -Doptimize=ReleaseSafe
zig build test --summary all
```

The binary is at `zig-out/bin/allonsy`. For a manual installation, put FFmpeg,
`ffprobe`, and a current `yt-dlp[default]` on `PATH`. Install Deno in
`/opt/homebrew/bin` on Apple Silicon or `/usr/local/bin` on Intel Macs. On Linux,
Allonsy can also find Deno on `PATH`.
On Linux, `library open` and `library reveal` use `xdg-open`. Run
`./zig-out/bin/allonsy doctor` to check the download dependencies.

If Zig 0.15.2 reports undefined system symbols while running `zig build` on a
newer macOS release, use the explicit deployment target used by the installer.

```shell
mkdir -p zig-out/bin
zig build-exe src/main.zig -target native-macos.11.0 -lc -O ReleaseSafe \
  -femit-bin=zig-out/bin/allonsy
zig test -target native-macos.11.0 -lc src/main.zig
bash tests/cli.sh "$PWD/zig-out/bin/allonsy"
```

## TODO for v3

- Build a desktop GUI for downloads, the queue, the library, profiles, and
  subscriptions.

## Playback

The output is designed to preserve source quality rather than maximize Apple
QuickTime compatibility. [VLC](https://www.videolan.org/vlc/) supports the MKV,
H.264, VP9, AAC, and Opus combinations normally returned by YouTube:

```shell
brew install --cask vlc
open -a VLC "$HOME/Movies/example.mkv"
```

## Troubleshooting

### `command not found: allonsy`

Open a new terminal. The installer adds `~/.local/bin` to the appropriate shell
profile when necessary.

### Downloads suddenly stop working

Video sites change frequently. Refresh everything:

```shell
cd /path/to/allonsy
git pull --ff-only
./install.sh
```

### A site requires login or age verification

Allonsy deliberately does not read browser cookies by default. Run `yt-dlp`
directly with the appropriate `--cookies-from-browser` option after reviewing
the [`yt-dlp` FAQ](https://github.com/yt-dlp/yt-dlp/wiki/FAQ).

Allonsy ignores external `yt-dlp` configuration files and plugins so its format,
cookie, hook, and post-processing behavior cannot be changed implicitly.

## Legal note

Allonsy is a general-purpose interoperability tool. Only download media when
the service permits it, you have permission from the relevant rights holders,
or applicable law otherwise allows it. You are responsible for complying with
site terms, copyright law, privacy rights, and other rules applicable to your
use. Allonsy does not bypass DRM and does not grant rights to downloaded media.

## License

Allonsy is available under the [MIT License](LICENSE). Its separately installed
dependencies have their own licenses and terms.

## Contributing and support

Focused issues and pull requests are welcome. This is a small personal project
maintained on a best-effort basis; there is no guaranteed support or response
time.

Use Conventional Commit format for pull request titles and commit subjects.
