# Security Policy

## Supported versions

Security fixes are made on the latest `main` branch. The packaged macOS app
can update yt-dlp from **Downloads** → **Download engine**. Update the app to
receive changes to bundled FFmpeg, ffprobe, and Deno. For the source CLI,
rerun `./install.sh` to update its dependencies.

## Reporting a vulnerability

Please do not open a public issue for a suspected vulnerability. Use GitHub's
private vulnerability reporting from the repository's **Security** tab:

<https://github.com/paulbalaji/allonsy/security/advisories/new>

Include the affected version or commit, operating system, reproduction steps,
impact, and any suggested remediation. Reports concerning `yt-dlp`, FFmpeg,
Deno, Homebrew, or uv themselves should be sent to the relevant upstream
project; please still report an Allonsy-specific unsafe integration or default.
Please allow time for a fix before publishing details.
