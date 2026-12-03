# Paste this into Codex on a new Mac

```text
Set up the public Allonsy video downloader from GitHub on this Mac.

Repository: https://github.com/paulbalaji/allonsy

Please do the work rather than only giving me instructions:

1. Confirm this is macOS and check whether Homebrew and Git are installed.
2. Install missing Homebrew and Git prerequisites if safe to do so.
3. Clone the public `https://github.com/paulbalaji/allonsy` repository into a
   sensible directory, or fast-forward it if it is
   already cloned. Preserve any local changes rather than overwriting them.
4. Read its README and `install.sh`, then run the installer. It downloads and
   verifies Zig 0.15.2 and builds the native Allonsy executable.
5. Verify `allonsy --version` and run `allonsy doctor` to check `yt-dlp`, FFmpeg,
   and Deno.
6. Confirm `yt-dlp-ejs` is installed in the `yt-dlp` uv tool environment.
7. Confirm `~/.local/bin` is available in a fresh login shell. Use
   `allonsy --help` and `allonsy queue list` as offline CLI checks.
8. If I ask for the desktop app, follow the README's desktop build steps and
   verify that Allonsy.app opens.
9. Do not download a test video unless I provide a URL. Report the installed
   paths and any remaining manual step.

By default Allonsy selects `bestvideo+bestaudio/best`, losslessly muxes into MKV,
saves to `~/Movies`, resumes partial downloads, and avoids overwriting completed
files.
```
