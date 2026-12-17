#!/usr/bin/env bash
set -euo pipefail

allonsy=${1:?expected path to the compiled Allonsy executable}
fixture=$(mktemp -d "${TMPDIR:-/tmp}/allonsy-test.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
export HOME="$fixture/home" XDG_STATE_HOME="$fixture/state"
mkdir -p "$HOME"

expect_status() {
  local expected=$1 actual=0
  shift
  "$@" >"$fixture/stdout" 2>"$fixture/stderr" || actual=$?
  if [[ $actual != "$expected" ]]; then
    cat "$fixture/stdout" "$fixture/stderr" >&2
    echo "Expected exit $expected, got $actual from $*" >&2
    exit 1
  fi
}

bash -n install.sh
version=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)",$/\1/p' build.zig.zon)
[[ -n $version && $("$allonsy" --version) == "Allonsy $version" ]]
"$allonsy" --help >"$fixture/help"
grep -Fq ' > >      ###' "$fixture/help"
grep -Fq 'subscription' "$fixture/help"
[[ ! -e "$XDG_STATE_HOME" ]]
expect_status 2 "$allonsy" --unrecognized-option
grep -Fq 'allonsy: error:' "$fixture/stderr"

"$allonsy" profile set Music --audio opus --subtitles en --output-dir '~/Favorite Albums' >/dev/null
[[ $("$allonsy" profile list) == Music ]]
"$allonsy" profile show Music >"$fixture/profile"
grep -Fq '"audio_format": "opus"' "$fixture/profile"
grep -Fq 'Favorite Albums' "$fixture/profile"

"$allonsy" subscription add Channel https://example.com/uploads --profile Music --every 12 >/dev/null
"$allonsy" subscription list >"$fixture/subscriptions"
grep -Fq 'every 12h' "$fixture/subscriptions"
expect_status 1 "$allonsy" profile remove Music
grep -Fq "used by subscription 'Channel'" "$fixture/stderr"

"$allonsy" queue add --profile Music -- --literal-url >/dev/null
"$allonsy" queue list >"$fixture/queue"
grep -Fq 'queued' "$fixture/queue"
grep -Fq -- '--literal-url' "$fixture/queue"
[[ ! -e "$HOME/Favorite Albums" ]]
expect_status 1 "$allonsy" queue run 999

"$allonsy" queue remove 1
[[ -z $("$allonsy" queue list) ]]

# A scheduled job survives missing dependencies and the next check reuses it.
expect_status 1 env PATH="$fixture/no-tools" "$allonsy" subscription run
grep -Fq 'Missing required program: yt-dlp' "$fixture/stderr"
expect_status 1 env PATH="$fixture/no-tools" "$allonsy" subscription run
[[ $("$allonsy" queue list | wc -l | tr -d ' ') == 1 ]]
"$allonsy" queue remove 2
expect_status 1 env PATH="$fixture/no-tools" "$allonsy" subscription reconcile Channel
grep -Fq 'Missing required program: yt-dlp' "$fixture/stderr"
[[ -z $("$allonsy" queue list) ]]

"$allonsy" subscription remove Channel
"$allonsy" profile remove Music
[[ -z $("$allonsy" profile list) ]]
[[ -z $("$allonsy" library list) ]]

# A stalled reader must not block queue controls or other users of state.lock.
XDG_STATE_HOME="$fixture/slow-reader" python3 - "$allonsy" <<'PY'
import fcntl, json, os, pathlib, select, subprocess, sys

store = pathlib.Path(os.environ["XDG_STATE_HOME"], "allonsy")
store.mkdir(parents=True)
large = "x" * (512 * 1024)
state = dict(version=1, next_id=3, jobs=[dict(id=1, sources=[large], options={})],
             media=[dict(id=2, path=large)], subscriptions=[dict(name="feed", source=large)],
             profiles=[dict(name=large, options={}), dict(name="test", options=dict(format=large))])
(store / "state.json").write_text(json.dumps(state))
for command in ("queue list", "library list", "subscription list", "profile list", "profile show test"):
    with subprocess.Popen([sys.argv[1], *command.split()], stdout=subprocess.PIPE) as listing:
        assert select.select([listing.stdout], [], [], 10)[0], command
        assert listing.poll() is None, command
        with (store / "state.lock").open() as guard:
            fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        output, _ = listing.communicate(timeout=10)
        assert listing.returncode == 0 and large.encode() in output, command
PY

# Linux can find all the stub dependencies on PATH without a system install.
if [[ $(uname -s) == Linux ]]; then
  export XDG_STATE_HOME="$fixture/download-state"
  mkdir -p "$HOME/.local/bin"
  ln -s /bin/true "$HOME/.local/bin/ffmpeg"
  ln -s /bin/true "$HOME/.local/bin/deno"
  cat >"$HOME/.local/bin/yt-dlp" <<'EOF'
#!/bin/sh
while [ "$#" -gt 2 ] && [ "$1" != --print-to-file ]; do shift; done
[ "$1" = --print-to-file ] || exit 90
results=$3
while [ "$#" -gt 1 ] && [ "$1" != -- ]; do shift; done
[ "$2" = https://youtu.be/-ABCDEFGHIJ ] || exit 91
media="$HOME/Movies/Example video.mkv"
printf 'fixture' > "$media" || exit 92
printf '"%s"\n' "$media" >> "$results" || exit 93
printf 'fixture download\n'
EOF
  chmod +x "$HOME/.local/bin/yt-dlp"
  PATH="$HOME/.local/bin:$PATH" "$allonsy" -- -ABCDEFGHIJ >"$fixture/download"
  grep -Fq 'fixture download' "$fixture/download"
  "$allonsy" queue list >"$fixture/queue"
  grep -Fq 'complete (0)' "$fixture/queue"
  "$allonsy" queue log 1 >"$fixture/log"
  grep -Fq 'fixture download' "$fixture/log"
  "$allonsy" library list video >"$fixture/library"
  grep -Fq 'Example video.mkv' "$fixture/library"
  "$allonsy" library forget 2
  [[ -f "$HOME/Movies/Example video.mkv" ]]
  [[ -z $("$allonsy" library list) ]]

  # Reconcile an exact saved name, retaining its profile and original archive
  # while allowing yt-dlp to check entries already recorded there.
  cat >"$HOME/.local/bin/yt-dlp" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >"$HOME/reconcile-args"
EOF
  "$allonsy" profile set Reconcile --audio opus >/dev/null
  "$allonsy" subscription add ' Feed ' https://example.com/feed --profile Reconcile >/dev/null
  "$allonsy" subscription add Feed https://example.com/other >/dev/null
  archive_name=$(python3 -c 'import hashlib; print("archive-" + hashlib.sha256(b" Feed \0https://example.com/feed").hexdigest() + ".txt")')
  archive="$XDG_STATE_HOME/allonsy/$archive_name"
  printf 'youtube archived-id\n' >"$archive"
  PATH="$HOME/.local/bin:$PATH" "$allonsy" subscription reconcile ' Feed '
  grep -Fxq -- '--no-overwrites' "$HOME/reconcile-args"
  grep -Fxq -- '--no-post-overwrites' "$HOME/reconcile-args"
  grep -Fxq -- '--yes-playlist' "$HOME/reconcile-args"
  grep -Fxq 'opus' "$HOME/reconcile-args"
  grep -Fxq 'https://example.com/feed' "$HOME/reconcile-args"
  if grep -Fxq -- '--download-archive' "$HOME/reconcile-args"; then exit 1; fi
  [[ $(cat "$archive") == 'youtube archived-id' ]]
fi
echo 'CLI smoke tests passed'
