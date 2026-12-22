# Allonsy

Download the best available video and audio and save the original streams as
MKV. The desktop app and Zig CLI share one queue, library, and set of download
profiles on macOS, Linux, and Windows. Allonsy uses FFmpeg and [yt-dlp](https://github.com/yt-dlp/yt-dlp).
See the [Allonsy website](https://allonsy.download/) for the desktop and CLI walkthrough.

[![Allonsy Downloads view with a queued job, a retryable failure, and completed files](docs/downloads.png)](#quick-start)

## Quick start

### Open the desktop app

Download Allonsy for your computer. The [release page](https://github.com/paulbalaji/allonsy/releases/tag/v3.5.2)
also has portable desktop and CLI archives and SHA-256 checksums.

| Platform | Download | Install |
| --- | --- | --- |
| macOS Apple Silicon | [Disk image](https://github.com/paulbalaji/allonsy/releases/download/v3.5.2/allonsy-macos-arm64.dmg) | Open the disk image and drag Allonsy into Applications |
| macOS Intel | [Disk image](https://github.com/paulbalaji/allonsy/releases/download/v3.5.2/allonsy-macos-x86_64.dmg) | Open the disk image and drag Allonsy into Applications |
| Windows x64 | [Installer](https://github.com/paulbalaji/allonsy/releases/download/v3.5.2/allonsy-windows-x86_64-setup.exe) | Run Setup, then open Allonsy from Start. Setup installs WebView2 when needed |
| Linux x86-64 | [Archive](https://github.com/paulbalaji/allonsy/releases/download/v3.5.2/allonsy-linux-x86_64.tar.gz) | Extract the archive, install WebKitGTK 4.1 (2.40 or later), then open `Allonsy/Allonsy` |

Allonsy 3.5 for macOS 11 or later includes yt-dlp, FFmpeg, ffprobe, and Deno.
Open the app and paste a URL to get started. To pick up extractor fixes between
Allonsy releases, open **Download engine** in **Downloads** and select **Check
for yt-dlp update**. If an update fails, Allonsy continues using the previous
engine. **Use bundled yt-dlp** restores the copy included in the app.

On Windows, **Install download tools** uses [WinGet](https://learn.microsoft.com/windows/package-manager/winget/).
On Linux, install yt-dlp, FFmpeg with ffprobe, and Deno through your package
manager or from their publishers, then select **Check again** in Allonsy.

The public macOS builds lack Developer ID signing and notarization. Windows
builds lack Authenticode signing. Your system may prompt for approval before
opening a download. Verify the release checksum first. On macOS, follow Apple's
[Open Anyway instructions](https://support.apple.com/en-us/102445) if prompted.

Paste a video URL into **Downloads**, add it to the queue, then select **Run queue**.
Completed files appear in **Library**. Use the CLI and desktop app from the same
release. They open existing Allonsy 3.x state directly.

### Install the CLI on macOS

On Apple Silicon or Intel, install [Homebrew](https://brew.sh), then run the
installer from the checkout. Linux users can [build the CLI from source](#build-and-test-from-source).

```shell
git clone https://github.com/paulbalaji/allonsy.git
cd allonsy
./install.sh
```

The installer puts the CLI in `~/.local/bin` and installs yt-dlp, FFmpeg,
and Deno. It adds `~/.local/bin` to your shell profile when needed. Open a new
terminal, check the dependencies, and replace `VIDEO_ID` with a YouTube ID or
a quoted URL.

```shell
allonsy doctor
allonsy VIDEO_ID
```

Files go to `~/Movies` by default. Allonsy resumes partial downloads, skips
existing results, and embeds available metadata and chapters. Use VLC, IINA,
or another MKV player to open the files.

### Build the macOS desktop app

Extract Zig 0.15.2 and put
the directory containing `zig` on `PATH`. Install the Xcode Command Line Tools
with `xcode-select --install` if needed. [Zig for Apple Silicon](https://ziglang.org/download/0.15.2/zig-aarch64-macos-0.15.2.tar.xz) · [Zig for Intel](https://ziglang.org/download/0.15.2/zig-x86_64-macos-0.15.2.tar.xz)

From the Allonsy checkout on macOS, build and open the app.

```shell
bash desktop/build.sh --bundle-tools
open zig-out/Allonsy.app
```

The bundled build downloads pinned tools and compiles FFmpeg from pinned source.
For a quicker development build using tools from your environment, run the CLI
installer above and use `bash desktop/build.sh`.

## Desktop workflow

![Allonsy Library showing subtitle and bookmark search, playback controls, and Send to phone](docs/library.png)

The screenshots use sample data.

1. In **Downloads**, use your usual paste shortcut, select **Paste links**, or
   drop links onto the page. Review a batch before adding one queue job per link.
2. Use **Inspect formats** to pick a format or set clip ranges. Use **Choose
   playlist items** to select individual entries.
3. Add jobs and select **Run queue**. Pause, resume, or cancel a running job.
   Requeue failed jobs together and open individual logs.
4. In **Library**, select **Play** to preview a video or audio file in the app.
   Playback resumes at the last saved position. Hover over the preview timeline
   for a frame, or save a timestamp under **Bookmarks**. **Search bookmarks**
   opens the saved moment across the library. Group files by folder, first tag,
   download source, or file date. **Scan usage** finds missing files and
   byte-for-byte duplicates.
5. **Search subtitles** opens matching cues from nearby VTT and SRT files.
   Use a language code such as `en-GB` or `eng` to narrow the search. Enable
   **Include embedded text subtitles** to scan tracks with FFmpeg and ffprobe.
   Allonsy caches extracted text locally and rescans modified files. Cold track
   probing has a 30-second budget and can return partial results. Use the
   library search field to narrow which files it scans.
6. Choose **Send to phone** on a library file, then start the share and scan
   the QR code from your phone on the same private network. The link is valid
   for ten minutes. Select **Stop sharing** to end it early. Anyone with the
   active link on that network can download the selected file over local HTTP.

**Profiles** save format, destination, and sign-in settings. Use a hostname or
an HTTP(S) URL with `*` in its path to apply settings automatically. **Subscriptions**
checks saved sources on demand or periodically while the app is open.

Enable **Keep running in tray** to hide the window when you close it and
keep automatic checks enabled while Allonsy is running. Your desktop can
throttle background checks. The tray menu shows queue status and offers basic
queue controls. On Linux, the option appears once a compatible tray is
available. Quit from the tray to exit the app.

The macOS, GTK, and Windows hosts use the same HTML interface and Zig
engine. Jobs added from the terminal appear in the desktop queue. Set
`XDG_STATE_HOME` in both launch environments to share a custom state directory.

## CLI examples

| Task | Command |
| --- | --- |
| Download a video | `allonsy VIDEO_ID` |
| Inspect available formats | `allonsy formats VIDEO_ID` |
| Download selected playlist entries | `allonsy download --playlist-items 1,3 'PLAYLIST_URL'` |
| Download a clip | `allonsy download --section 00:20-00:40 VIDEO_ID` |
| Download two clips | `allonsy download --section 00:20-00:40 --section 02:00-02:20 VIDEO_ID` |
| Queue a job for later | `allonsy queue add VIDEO_ID` |
| Run queued jobs | `allonsy queue run` |
| Pause and resume a job | `allonsy queue pause ID`, then `allonsy queue resume ID` and `allonsy queue run ID` |
| Find a downloaded file | `allonsy library list 'SEARCH TERM'` |
| See commands and download options | `allonsy --help` |

The default format selector is `bestvideo+bestaudio/best`. FFmpeg combines the
original streams into MKV and remuxes combined streams when needed. Allonsy
checks the selected formats before downloading. The quality ranking comes
from the site's yt-dlp extractor.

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

If I ask for the desktop app, follow the desktop build steps in the README and
verify that Allonsy.app opens.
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
Set a filename template with `--filename`. Use `--cookies-file` or
`--cookies-from-browser` for sign-in, and `--header`, `--extractor-args`, or
`--postprocessor-args` for advanced downloads.

### Queue and library

```shell
allonsy queue add hHAziowW_Vg
allonsy queue list
allonsy queue run
allonsy library list
```

`queue add` stages a job for later. `queue run` processes queued jobs serially
in the foreground, or accepts a job ID to run a single job. Use `queue log ID`
to inspect a failed job. Use `queue retry ID` or `queue retry-failed` to
requeue failures. Use `queue pause ID` during a run, then `queue resume ID`
and `queue run ID` to continue available partial downloads. Use
`queue cancel ID` to stop or cancel a queued job. You can use `queue add`
while another worker is running. `queue remove ID` removes the job and its log.

`library list` accepts an optional search term. Use its item IDs with `library
open ID`, `library reveal ID`, or `library convert ID OUTPUT`. `library forget
ID` removes an entry and keeps its media file. Use `library import FILE` to add
an existing file, `library tags ID 'tag one,tag two'` to replace its tags, and
`library favorite ID on` to mark it as a favorite. `library export` writes the
file index and its tags and favorites as JSON.

`library metadata ID` reads codecs, duration, and embedded tags with ffprobe.
`library metrics` scans the indexed paths for current sizes, missing files, and
byte-for-byte duplicate groups. `library search-subtitles 'PHRASE'` finds the
first matching cue per indexed file in nearby VTT or SRT tracks. Run
`library search-embedded-subtitles 'PHRASE'` to include embedded text tracks.
To narrow the files, add a language (or `'*'` for any language) and a library
search term. Its JSON response reports whether the scan reached the time limit.
`library bookmarks [QUERY]` finds saved timestamps by label.

Playback positions and bookmarks live in `playback.json` in the state directory.
Allonsy can use hardware encoding for compatible H.264 MP4 previews and library
conversions. It probes for a working encoder and falls back to FFmpeg's software
path when hardware encoding is unavailable or fails.

### Profiles and subscriptions

```shell
allonsy profile set audio --audio opus -o "$HOME/Music/Downloads"
allonsy profile set talks --container mp4 --match-host conference.example
allonsy profile set talks-audio --audio opus --match-url 'https://conference.example/audio/*'
allonsy download --profile audio hHAziowW_Vg
allonsy subscription add channel 'https://www.youtube.com/@CHANNEL/videos' --every 24 --profile audio
allonsy subscription run
```

`subscription run` checks due sources and uses a per-subscription archive to
skip media already downloaded. Pass a subscription name to check it immediately.
Failed jobs are retried at the next scheduled check for that subscription.
`subscription reconcile NAME` checks the source again outside its archive to
recover missing files. Existing outputs are kept. The desktop offers the same
action through **Reconcile** on enabled subscriptions.
To check periodically, call the command from your system scheduler. For example,
add this line with `crontab -e`.

```cron
15 * * * * "$HOME/.local/bin/allonsy" subscription run
```

Allonsy stores the queue, library index, profiles, subscription archives, and
job logs in `$XDG_STATE_HOME/allonsy`, `~/.local/state/allonsy` on macOS/Linux,
or `%LOCALAPPDATA%\Allonsy` on Windows. Set the same
`XDG_STATE_HOME` in the scheduler if you use a custom state directory.

### Hooks and backups

Use `--before-download FILE`, `--after-download FILE`, or
`--on-failure FILE` to run a local executable for a job. Each executable
receives the source links as separate arguments. `ALLONSY_RESULTS` points to
the job's output index while the hook runs. Make hooks safe to run again
when a job is retried or resumed.

```shell
allonsy backup save allonsy-backup.json
allonsy backup save-portable allonsy-portable.json
allonsy backup restore allonsy-backup.json
allonsy backup restore-moved allonsy-portable.json /old/library /new/library
```

Backups include profiles, subscriptions and archives, and the library index.
Restore adds missing profiles, subscriptions, and file entries. Enable
checks on restored subscriptions and reattach any local executables.
Check **Include playback and bookmarks** before saving a desktop backup to
include them. Media files travel separately. Use **Files moved to a different
folder** during restore to rebase their paths. Existing playback positions take
precedence when restoring into a library with saved progress.
Keep backup files private if your profiles include sign-in settings.

## Update

For desktop, get the latest installer or archive from the [download page](https://allonsy.download/)
and replace the existing app. Your queue and media files stay in place.

For a CLI installed from source, update the checkout and run the installer again.

```shell
cd /path/to/allonsy
git pull --ff-only
./install.sh
```

The installer replaces the CLI at the same path and upgrades yt-dlp. The app
and CLI keep using your existing queue and media files. Run `bash desktop/build.sh`
again to update the desktop build.

## Dependency and supply-chain model

The macOS desktop build verifies SHA-256 pins for the standalone yt-dlp and
Deno release artifacts and for the FFmpeg source and its build dependencies.
The desktop yt-dlp updater verifies the published digest of the upstream
immutable release and launches the candidate before selecting it. Updates live
in user state outside the app bundle.

The source CLI installer checks the Zig archive against a pinned SHA-256 digest from the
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

For the desktop integration check on macOS, build the app and run the offline
state-sharing test against the CLI and app engine.

```shell
bash desktop/build.sh
python3 tests/desktop.py zig-out/bin/allonsy zig-out/Allonsy.app/Contents/MacOS/allonsy-engine
```

On Ubuntu, install `libwebkit2gtk-4.1-dev` and run `bash desktop/build.sh`.
On Windows x64, install the .NET 10 SDK and Zig, then run
`pwsh -File desktop/build.ps1`. Both builds write a desktop bundle in `zig-out/Allonsy`.

### Windows release signing

The Windows signing job uses Microsoft Artifact Signing with an identity-validated
Public Trust certificate profile. Assign the federated Azure principal the
Certificate Profile Signer role for that profile. In the GitHub
`windows-signing` environment, restrict deployments to the default branch
before granting the Azure role. Use the OIDC subject
`repo:paulbalaji/allonsy:environment:windows-signing`. [Microsoft setup guide](https://learn.microsoft.com/en-us/azure/artifact-signing/quickstart)

Set these GitHub environment variables.

| Variable | Value |
| --- | --- |
| `AZURE_CLIENT_ID` | Federated principal’s application ID |
| `AZURE_TENANT_ID` | Azure tenant ID |
| `AZURE_SUBSCRIPTION_ID` | Azure subscription ID |
| `ARTIFACT_SIGNING_ENDPOINT` | Artifact Signing endpoint for the account’s region |
| `ARTIFACT_SIGNING_ACCOUNT` | Signing account name |
| `ARTIFACT_SIGNING_PROFILE` | Public Trust certificate profile name |

Run the CI workflow on the default branch with `sign_windows` enabled. The
signing job takes the tested Windows package from that run, signs and verifies
the desktop launcher and assembly, engine, CLI, and setup script, then uploads
`allonsy-windows-x86_64-signed.zip`.

### macOS release signing

Use the GitHub `macos-signing` environment and restrict deployments to the
default branch. Set `MACOS_CERTIFICATE_P12` to a base64-encoded Developer ID
Application certificate export and `MACOS_CERTIFICATE_PASSWORD` to its password.
Set `MACOS_NOTARY_KEY` to the base64-encoded App Store Connect team API key.
Keep those values in environment secrets. Set `MACOS_SIGNING_IDENTITY`,
`MACOS_NOTARY_KEY_ID`, and `MACOS_NOTARY_ISSUER` as environment variables.
[Apple notarization guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

Dispatch CI on the default branch with `sign_macos` enabled. The job downloads
the tested Apple Silicon and Intel archives from that run. It signs the app,
helpers, CLI, and disk image, then verifies the notarization tickets on the app
and disk image. The signed disk image runs the same download and playback test
as the unsigned image.

Publish `allonsy-macos-ffmpeg-source.tar.gz` from the same CI run alongside the
macOS disk images and archives. Include its SHA-256 in `SHA256SUMS.txt` with
the binary assets. The source archive contains the inputs and build script
for both architectures.

### Desktop UI testing

The headless WebKit suite exercises the desktop UI with a simulated native
bridge and checks the packaged landing page. Run it on macOS or supported Linux
distributions with Node.js 24.

```shell
npm ci --prefix tests/ui
npm exec --prefix tests/ui -- playwright install webkit
npm test --prefix tests/ui
```

On Linux, add `--with-deps` to the Playwright install command if you need the
WebKit system libraries.

To build and preview the landing page, run these commands from the checkout.
The site build copies the same brand assets used by the desktop bundle.

```shell
bash site/build.sh
python3 -m http.server 8765 --bind 127.0.0.1 --directory site/dist
```

Open `http://127.0.0.1:8765` in a browser.

### Website redirect

`allonsy.pbio.xyz` permanently redirects to `https://allonsy.download` and
preserves the path and query string. The redirect deploys separately from
the landing page. To update it with an authenticated Cloudflare CLI, run

```shell
cd site/redirect
npx cf@1.1.0 deploy public
bash check.sh
```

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

Allonsy is an independent project. Its name comes from the French phrase
*allons-y* ("let's go"). The Allonsy artwork is original.

Allonsy is a general-purpose interoperability tool. Only download media when
the service permits it, you have permission from the relevant rights holders,
or applicable law otherwise allows it. You are responsible for complying with
site terms, copyright law, privacy rights, and other rules applicable to your
use. Allonsy does not bypass DRM and does not grant rights to downloaded media.

## License

Allonsy is available under the [MIT License](LICENSE). The desktop app bundles
[Doto](desktop/assets/doto-OFL.txt) and [Space Mono](desktop/assets/space-mono-OFL.txt)
under the SIL Open Font License.

The macOS app runs separate yt-dlp (GPL v3 or later standalone build), FFmpeg
and ffprobe (GPL v2 or later build), and Deno (MIT) executables. Their license
texts, component notices, and source references are in
`Allonsy.app/Contents/Resources/ThirdParty`. The macOS release also provides the
corresponding FFmpeg source and build script.

## Contributing and support

Focused issues and pull requests are welcome. This is a small personal project
maintained on a best-effort basis; there is no guaranteed support or response
time.

Use Conventional Commit format for pull request titles.
