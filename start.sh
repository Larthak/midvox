#!/bin/bash

# Report Python failures instead of tee's successful exit status.
set -o pipefail

cd "$(dirname "$0")" || exit 1

echo "=== Starting MidVox ==="

# Optional account workers must never gate the application bot or dashboard.
if [ -n "${TOKEN:-}" ]; then
  export TOKEN="${TOKEN#Bot }"
fi

# Railway changes the public hostname when this project is cloned to another
# account. Always prefer Railway's live hostname over a copied NEXTAUTH_URL so
# Discord OAuth cannot redirect to an older deployment.
if [ -n "${RAILWAY_PUBLIC_DOMAIN:-}" ]; then
  export NEXTAUTH_URL="https://${RAILWAY_PUBLIC_DOMAIN%/}"
  echo "Dashboard OAuth URL: $NEXTAUTH_URL"
fi

# A Discord bot token identifies its application in the token's first segment.
# Use that runtime identity for OAuth and invites so copied Railway variables
# cannot leave the dashboard connected to a previous bot application.
TOKEN_CLIENT_ID="$(python -c 'import base64, os; part=os.environ.get("TOKEN", "").split(".", 1)[0]; print(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)).decode() if part else "")' 2>/dev/null || true)"
if printf '%s' "$TOKEN_CLIENT_ID" | grep -Eq '^[0-9]+$'; then
  if [ -n "${DISCORD_CLIENT_ID:-}" ] && [ "$DISCORD_CLIENT_ID" != "$TOKEN_CLIENT_ID" ]; then
    echo "WARNING: DISCORD_CLIENT_ID did not match TOKEN; using the active bot application ID." >&2
  fi
  export DISCORD_CLIENT_ID="$TOKEN_CLIENT_ID"
  export NEXT_PUBLIC_DISCORD_CLIENT_ID="$TOKEN_CLIENT_ID"
  echo "Discord application ID: $DISCORD_CLIENT_ID"
fi

# Fail before starting long-lived sidecars when Railway is missing required
# runtime configuration. The dashboard proxy injects DASHBOARD_API_KEY
# server-side, so no NEXT_PUBLIC_ copy of the key is needed.
REQUIRED_ENV=(
  TOKEN OWNER_IDS DASHBOARD_API_KEY MONGO_URI
  NEXTAUTH_SECRET DISCORD_CLIENT_ID DISCORD_CLIENT_SECRET
)
MISSING_ENV=()
for variable in "${REQUIRED_ENV[@]}"; do
  if [ -z "${!variable:-}" ]; then
    MISSING_ENV+=("$variable")
  fi
done
if [ "${#MISSING_ENV[@]}" -gt 0 ]; then
  echo "FATAL: Missing required environment variables: ${MISSING_ENV[*]}" >&2
  exit 1
fi

# Fail deployment immediately when the image is missing required runtimes.
for runtime in python node; do
  if ! command -v "$runtime" >/dev/null 2>&1; then
    echo "FATAL: $runtime is missing. Build from the repository-root Dockerfile." >&2
    exit 1
  fi
done
if [ ! -f dashboard/.next/BUILD_ID ]; then
  echo "FATAL: Dashboard is not built. Build from the repository-root Dockerfile." >&2
  exit 1
fi
if [ ! -f dashboard/node_modules/next/dist/bin/next ]; then
  echo "FATAL: Dashboard runtime dependencies are missing." >&2
  exit 1
fi

export PORT="${PORT:-8080}"
export PYTHONUNBUFFERED=1

export API_ENABLED=true
export API_PORT=5001
ROOT="$(pwd)"

# Discord compares the browser UA that created a user token, the UA used for
# REST calls and the gateway IDENTIFY. Several fingerprints for one token from
# a datacenter IP look like a self-bot, so derive one UA from the installed
# Chrome and share it with every process.
if [ -z "${DISCORD_USER_AGENT:-}" ]; then
  CHROME_BIN_PATH="$(command -v google-chrome-stable || command -v chromium || command -v chromium-browser || true)"
  CHROME_VERSION=""
  if [ -n "$CHROME_BIN_PATH" ]; then
    CHROME_VERSION="$("$CHROME_BIN_PATH" --version 2>/dev/null | awk '{print $NF}' | tr -d '\r')"
  fi
  case "$CHROME_VERSION" in
    [0-9]*.[0-9]*.[0-9]*) ;;
    *) CHROME_VERSION="141.0.0.0" ;;
  esac
  export DISCORD_USER_AGENT="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/${CHROME_VERSION} Safari/537.36"
  export DISCORD_BROWSER_VERSION="$CHROME_VERSION"
fi
export DISCORD_CLIENT_BUILD_NUMBER="${DISCORD_CLIENT_BUILD_NUMBER:-223816}"
# The YouTube login browser, yt-dlp and the PoToken minter should look like the
# same client that created the cookies.
export MIDVOX_BROWSER_USER_AGENT="${MIDVOX_BROWSER_USER_AGENT:-$DISCORD_USER_AGENT}"
export MIDVOX_BROWSER_VERSION="${MIDVOX_BROWSER_VERSION:-${DISCORD_BROWSER_VERSION:-}}"
echo "Discord client fingerprint: ${DISCORD_USER_AGENT}"

# Reduced-memory mode for 512 MB instances. The resident local Cobalt runtime
# is the largest consumer, so low-memory mode leaves it off and lets yt-dlp (or
# a configured hosted Cobalt provider) handle downloads. Compression stays on,
# because refusing every file above Discord's limit fails most Reels, but it is
# narrowed to two height attempts on a single ffmpeg thread. The dashboard heap
# is capped and the heavy Discord desktop client is left off; the small
# aiohttp bump Gateway still runs unless BUMP_ENABLED=0.
LOW_MEMORY="${MIDVOX_LOW_MEMORY:-${LOW_MEMORY:-0}}"
export MIDVOX_LOW_MEMORY="$LOW_MEMORY"
if [ "$LOW_MEMORY" = "1" ]; then
  if [ "${COBALT_ENABLED:-0}" != "1" ]; then
    export COBALT_DISABLED=1
  fi
  # Allow a normal Reel to be fetched so it can be re-encoded to fit. A hard
  # 9.5 MB cap made Instagram refuse the download before ffmpeg could help.
  export MEDIA_SOURCE_MAX_BYTES="${MEDIA_SOURCE_MAX_BYTES:-25000000}"
  export MEDIA_COMPRESSION_HEIGHTS="${MEDIA_COMPRESSION_HEIGHTS:-480,360}"
  export MEDIA_COMPRESSION_THREADS="${MEDIA_COMPRESSION_THREADS:-1}"
  export MEDIA_COMPRESSION_TIMEOUT="${MEDIA_COMPRESSION_TIMEOUT:-240}"
  # Skip an encode that would push the 512 MB container over the edge. The
  # caller then reports "too large" instead of Render killing the bot.
  export MEDIA_COMPRESSION_MAX_CONTAINER_MB="${MEDIA_COMPRESSION_MAX_CONTAINER_MB:-380}"
  export MALLOC_ARENA_MAX="${MALLOC_ARENA_MAX:-2}"
  # Cap the Node runtime that yt-dlp can spawn for YouTube's JS challenges.
  # yt-dlp prefers the bundled QuickJS binary, which needs megabytes rather
  # than this cap; Node is only a fallback, and its challenge solver aborts
  # inside this cap, so keep it bounded to protect the 512 MB instance.
  export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=128}"
  export DASHBOARD_NODE_OPTIONS="${DASHBOARD_NODE_OPTIONS:---max-old-space-size=96}"
  echo "Low-memory mode: local Cobalt is off, the heavy Discord desktop client is off, and compression is bounded to 480p/360p."
fi

# One-time browser login mode. Keep only the dashboard and the login sidecar
# running so Chromium has the whole instance. Sign in once, press "Save
# session", then remove LOGIN_ONLY and redeploy; the session is restored from
# MongoDB at the next boot and the browser is never needed again.
#
# A .render-login-only marker in the image enabled this automatically on
# Render for the one-time login; the marker is gone now that the session is
# saved. Set LOGIN_ONLY=1 to use it again.
LOGIN_ONLY="${LOGIN_ONLY:-auto}"
if [ "$LOGIN_ONLY" = "auto" ]; then
  LOGIN_ONLY=0
  MARKER="no"
  if [ -f "$ROOT/.render-login-only" ]; then
    MARKER="yes"
    if [ "${RENDER:-}" = "true" ] || [ -n "${RENDER_EXTERNAL_URL:-}" ]; then
      LOGIN_ONLY=1
    fi
  fi
  echo "Login-only detection: marker=$MARKER RENDER=${RENDER:-unset} login_only=$LOGIN_ONLY"
fi
if [ "$LOGIN_ONLY" = "1" ]; then
  # With the bot off there is room for a real window under Xvfb. Google
  # rejects headless Chromium with "This browser or app may not be secure",
  # so login-only mode uses the headful browser.
  export LOGIN_HEADLESS="${LOGIN_HEADLESS:-0}"
  echo "Login-only mode: bot, bump worker, WARP, Cobalt and the YouTube session server are disabled."
fi

# Run the optional bump worker independently. Its own bounded validation and
# reconnect handling cannot delay the main bot, dashboard, or downloader.
export USER_DESKTOP_READY_FILE=/tmp/midvox-user-desktop-ready
export USER_GATEWAY_READY_FILE=/tmp/midvox-user-gateway-ready
rm -f "$USER_DESKTOP_READY_FILE" "$USER_GATEWAY_READY_FILE"
BUMP_PID=""
# Restore encrypted owner logins before starting the optional account worker.
export COOKIE_PATH=/tmp/midvox-youtube-cookies.json
timeout 90s python /opt/youtube-session/youtube_session_store.py || echo "WARNING: Login restore timed out; continuing startup."

# The account worker powers /bump and linked-account interactions. Its default
# Gateway path is a small aiohttp client (~40 MB), so it stays enabled in
# low-memory mode; only the heavy Electron desktop client is suppressed. Set
# BUMP_ENABLED=0 to turn the worker off completely.
RUN_BUMP=1
if [ "${BUMP_ENABLED:-1}" = "0" ] || [ "$LOGIN_ONLY" = "1" ]; then
  RUN_BUMP=0
fi
if [ "$LOW_MEMORY" = "1" ]; then
  export DISCORD_DESKTOP_ENABLED=false
fi
if [ "$RUN_BUMP" = "1" ]; then
  echo "Starting optional account supervisor in the background..."
  (
    cd "$ROOT/bot" || exit 1
    while true; do
      python bump_sidecar.py 2>&1 | tee "$ROOT/bump.log"
      sidecar_exit=${PIPESTATUS[0]}
      if [ "$sidecar_exit" = "77" ]; then
        # A deploy overlaps the old and new container. Only one may hold a
        # Discord gateway for the user token, so this worker waits its turn.
        echo "Another MidVox instance owns the bump lease (or MongoDB is unavailable); waiting 15s." >&2
        sleep 15
      elif [ "$sidecar_exit" = "78" ]; then
        echo "WARNING: Discord account login required; use Admin Panel > Discord login or update USER_TOKEN. Main services remain running." >&2
        sleep 60
      else
        echo "WARNING: Optional account worker exited ($sidecar_exit); retrying in 5s." >&2
        sleep 5
      fi
    done
  ) &
  BUMP_PID=$!
else
  echo "Optional account worker disabled (BUMP_ENABLED=0)."
fi

# A datacenter egress is often challenged by YouTube. Run a userspace Cloudflare
# WARP tunnel in the same container and expose it as an HTTP CONNECT proxy. It
# is a fallback: yt-dlp and Cobalt try the host's direct IP first, because
# WARP's shared, changing exit IP is slower and caused "Read timed out".
WARP_STATUS_FILE=/tmp/midvox-warp-status.txt

warp_note() {
  echo "$*" >> "$WARP_STATUS_FILE"
}

setup_warp() {
  local warp_dir="/tmp/midvox-warp"
  local proxy_port="33211"
  local attempt
  mkdir -p "$warp_dir" || return 1
  warp_note "setup_start"

  (
    cd "$warp_dir" || exit 1
    if [ ! -s wgcf-profile.conf ]; then
      # Registration is rate limited and sometimes returns a transient error,
      # and a missing profile used to disable the only working egress for the
      # rest of the boot.
      for attempt in 1 2 3; do
        if wgcf register --accept-tos; then
          warp_note "register=ok attempt=$attempt"
          break
        fi
        warp_note "register=retry attempt=$attempt"
        echo "WARP registration attempt $attempt failed; retrying." >&2
        sleep $((attempt * 4))
      done
      if ! wgcf generate; then
        warp_note "generate=failed"
        exit 1
      fi
    else
      warp_note "profile=reused"
    fi

    cat > wireproxy.conf <<EOF
WGConfig = $warp_dir/wgcf-profile.conf

[http]
BindAddress = 127.0.0.1:$proxy_port
EOF

    exec wireproxy -c wireproxy.conf
  ) > "$warp_dir/wireproxy.log" 2>&1 &
  WARP_PID=$!
  warp_note "wireproxy_started pid=$WARP_PID"

  for i in $(seq 1 30); do
    if python -c "import urllib.request; proxy='http://127.0.0.1:$proxy_port'; opener=urllib.request.build_opener(urllib.request.ProxyHandler({'https': proxy})); trace=opener.open('https://www.cloudflare.com/cdn-cgi/trace', timeout=8).read(); assert b'warp=on' in trace or b'warp=plus' in trace" >/dev/null 2>&1; then
      export COBALT_PROXY_URL="http://127.0.0.1:$proxy_port"
      warp_note "ready proxy_port=$proxy_port after=${i}s"
      echo "WARP egress ready for downloads on 127.0.0.1:$proxy_port."
      return 0
    fi
    if ! kill -0 "$WARP_PID" 2>/dev/null; then
      warp_note "wireproxy_exited"
      break
    fi
    sleep 1
  done

  warp_note "failed after=${i}s"
  while IFS= read -r line; do
    warp_note "log: ${line:0:160}"
  done < <(tail -n 5 "$warp_dir/wireproxy.log" 2>/dev/null)
  echo "WARNING: WARP egress failed; downloads will use the direct IP." >&2
  tail -n 20 "$warp_dir/wireproxy.log" 2>/dev/null || true
  kill "$WARP_PID" 2>/dev/null || true
  WARP_PID=""
  unset COBALT_PROXY_URL
  return 1
}

# A locally generated PoToken is bound to the egress that minted it. Keep the
# minter on the host's own IP so it matches yt-dlp's direct attempts. WARP is
# still available to yt-dlp and Cobalt as an explicit fallback, but it is no
# longer the default route: its shared, changing exit IP caused the slow
# "Read timed out" downloads.
if [ "$LOGIN_ONLY" = "1" ]; then
  unset COBALT_PROXY_URL
  : > "$WARP_STATUS_FILE"
  warp_note "login_only"
  echo "Login-only mode: the login browser uses the host's direct egress."
elif [ "${COBALT_WARP:-${WARP:-0}}" = "1" ]; then
  : > "$WARP_STATUS_FILE"
  # One retry: a transient registration or tunnel failure must not leave the
  # bot with only an egress YouTube bot-checks.
  setup_warp || setup_warp || true
else
  unset COBALT_PROXY_URL
  : > "$WARP_STATUS_FILE"
  warp_note "disabled"
  echo "Downloads use the host's direct IP (set YTDLP_PROXY for a better egress)."
fi

if [ "$LOGIN_ONLY" = "1" ]; then
  YT_SESSION_PID=""
  echo "Login-only mode: YouTube session generator is off."
else
# Generate YouTube's short-lived Proof-of-Origin token locally without account
# cookies or a second browser. The API is loopback-only and never logs tokens.
if [ ! -f /opt/youtube-session/server.py ] || ! command -v bgutil-pot >/dev/null 2>&1; then
  echo "FATAL: YouTube session generator is missing from the image." >&2
  exit 1
fi
if [ -z "${COBALT_PROXY_URL:-}" ]; then
  echo "YouTube session and Cobalt are using matching direct egress."
fi
export YT_SESSION_PORT="${YT_SESSION_PORT:-8081}"
export YT_SESSION_TTL="${YT_SESSION_TTL:-240}"
export YOUTUBE_SESSION_RELOAD_INTERVAL="${YOUTUBE_SESSION_RELOAD_INTERVAL:-300}"
export YOUTUBE_SESSION_SERVER="http://127.0.0.1:${YT_SESSION_PORT}/"
export YOUTUBE_SESSION_INNERTUBE_CLIENT="${YOUTUBE_SESSION_INNERTUBE_CLIENT:-WEB_EMBEDDED}"
echo "Starting local YouTube session generator on port $YT_SESSION_PORT..."
(
  cd /opt/youtube-session || exit 1
  set -o pipefail
  # yt-dlp sends the proxy of each attempt in the token request, so the
  # adapter mints a token on that exact egress. Keep this process off any
  # inherited HTTP proxy so a direct request cannot be silently rerouted.
  unset HTTP_PROXY HTTPS_PROXY GLOBAL_AGENT_HTTP_PROXY
  # The Rust minter runs on demand and exits after renewal. Only this small
  # adapter remains resident, leaving memory available for Cobalt downloads.
  COBALT_PROXY_URL="${COBALT_PROXY_URL:-}" \
    python server.py 2>&1 | tee "$ROOT/yt-session.log"
  generator_exit=${PIPESTATUS[0]}
  exit "$generator_exit"
) &
YT_SESSION_PID=$!

# Validate the JSON fields without logging either secret value.
YT_SESSION_READY=0
if [ "${COBALT_DISABLED:-0}" = "1" ]; then
  # Without local Cobalt the default token is unused. yt-dlp mints its own
  # content-bound token on demand, so only wait for the server version.
  for i in $(seq 1 30); do
    if python -c "import urllib.request; urllib.request.urlopen('${YOUTUBE_SESSION_SERVER}ping', timeout=1)" >/dev/null 2>&1; then
      echo "YouTube session server is ready."
      YT_SESSION_READY=1
      break
    fi
    if ! kill -0 "$YT_SESSION_PID" 2>/dev/null; then
      echo "WARNING: YouTube session generator exited; continuing startup." >&2
      tail -n 40 "$ROOT/yt-session.log" 2>/dev/null || true
      break
    fi
    sleep 1
  done
else
  for i in $(seq 1 90); do
    if python -c "import json, urllib.request; q=urllib.request.Request('${YOUTUBE_SESSION_SERVER}get_pot', method='POST'); d=json.load(urllib.request.urlopen(q, timeout=2)); assert len(d.get('poToken',d.get('potoken',''))) >= 160 and d.get('contentBinding',d.get('visitor_data'))" >/dev/null 2>&1; then
      echo "YouTube session token is ready."
      YT_SESSION_READY=1
      break
    fi
    if ! kill -0 "$YT_SESSION_PID" 2>/dev/null; then
      echo "WARNING: YouTube session generator exited before producing a token; continuing startup." >&2
      tail -n 40 "$ROOT/yt-session.log" 2>/dev/null || true
      break
    fi
    sleep 1
  done
fi
if [ "$YT_SESSION_READY" -ne 1 ]; then
  echo "WARNING: YouTube session token is not ready; it will be minted on the first download." >&2
  tail -n 40 "$ROOT/yt-session.log" 2>/dev/null || true
fi

fi

# Cobalt runs locally in this same Railway container. Its processing runtime
# stays private and the bot talks to it over loopback; no second Railway
# service or public Cobalt API key is needed.
export COBALT_API_URL="http://127.0.0.1:9000"
RUN_COBALT=1
if [ "$LOGIN_ONLY" = "1" ]; then
  RUN_COBALT=0
  export COBALT_DISABLED=1
  echo "Login-only mode: local Cobalt is off."
elif [ "${COBALT_DISABLED:-0}" = "1" ] && [ "${COBALT_ENABLED:-0}" != "1" ]; then
  RUN_COBALT=0
  # The API URL is only meaningful when the sidecar runs. Clearing it keeps
  # the bot's health output honest (Cobalt is disabled, not merely local).
  unset COBALT_API_URL
  echo "Local Cobalt disabled; YouTube uses yt-dlp and hosted Cobalt."
fi
if [ "$RUN_COBALT" = "1" ] && [ ! -f /opt/cobalt/src/cobalt.js ]; then
  echo "FATAL: Cobalt runtime is missing from the image. Railway must build the repository Dockerfile (builder=DOCKERFILE)." >&2
  exit 1
fi

# The owner may sign in through the private, on-demand Railway browser.
# No browser or account password is kept running in the background.
export COOKIE_PATH="/tmp/midvox-youtube-cookies.json"
if [ ! -f "$COOKIE_PATH" ]; then
  (umask 077; printf '{}' > "$COOKIE_PATH")
fi
if [ "$RUN_COBALT" = "1" ]; then
  # Cobalt reads cookies only at startup. Add the owner's Instagram session (if
  # configured) before the sidecar starts so Reels can use an authenticated
  # request instead of Instagram's anonymous rate limiter.
  timeout 20s python "$ROOT/bot/cobalt_cookies.py" || echo "WARNING: Instagram cookie handoff failed; continuing startup."
fi

# Keep the owner login sidecar under a supervisor. When it exited silently the
# dashboard could only report "service unavailable", so log the first failure
# and retry instead of leaving the login pages permanently broken.
export YT_LOGIN_PORT="${YT_LOGIN_PORT:-8082}"
: > "$ROOT/login.log"
(
  trap 'kill -TERM "${LOGIN_CHILD:-}" 2>/dev/null || true; exit 0' TERM INT
  while true; do
    echo "[login] starting on 127.0.0.1:${YT_LOGIN_PORT}" >> "$ROOT/login.log"
    python /opt/youtube-session/login.py >> "$ROOT/login.log" 2>&1 &
    LOGIN_CHILD=$!
    wait "$LOGIN_CHILD"
    LOGIN_EXIT=$?
    echo "WARNING: Owner login sidecar exited (code $LOGIN_EXIT); restarting in 5s. Last log lines:" >&2
    tail -n 8 "$ROOT/login.log" >&2 || true
    sleep 5
  done
) &
YT_LOGIN_PID=$!

LOGIN_READY=0
for i in $(seq 1 20); do
  if python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${YT_LOGIN_PORT}/healthz', timeout=1)" >/dev/null 2>&1; then
    echo "Owner login sidecar is ready on 127.0.0.1:${YT_LOGIN_PORT}."
    LOGIN_READY=1
    break
  fi
  sleep 1
done
if [ "$LOGIN_READY" -ne 1 ]; then
  echo "WARNING: Owner login sidecar did not become ready. Log tail:" >&2
  tail -n 40 "$ROOT/login.log" 2>/dev/null || true
fi
echo "Owner logins available at /dashboard/youtube-login and /dashboard/instagram-login."
export COBALT_YOUTUBE_CLIENT="${COBALT_YOUTUBE_CLIENT:-IOS}"
echo "Cobalt YouTube client: $COBALT_YOUTUBE_CLIENT"

if [ "$RUN_COBALT" = "1" ]; then
  echo "Starting local Cobalt sidecar on port 9000..."
  (
    while true; do
      cd /opt/cobalt || exit 1
      if [ -n "${COBALT_PROXY_URL:-}" ]; then
        export HTTP_PROXY="$COBALT_PROXY_URL"
        export HTTPS_PROXY="$COBALT_PROXY_URL"
        export NO_PROXY="127.0.0.1,localhost"
      fi
      # Player parsing can exceed 192 MiB; keep a bounded allowance within the
      # shared container's 1 GiB budget instead of aborting during extraction.
      NODE_OPTIONS="${COBALT_NODE_OPTIONS:---max-old-space-size=384}" \
        API_URL="${COBALT_PUBLIC_URL:-http://127.0.0.1:9000/}" \
        API_PORT=9000 API_LISTEN_ADDRESS=127.0.0.1 \
        API_INSTANCE_COUNT=1 API_AUTH_REQUIRED=0 \
        RATELIMIT_MAX=600 \
        CUSTOM_INNERTUBE_CLIENT="$COBALT_YOUTUBE_CLIENT" \
        YOUTUBE_SESSION_SERVER="$YOUTUBE_SESSION_SERVER" \
        YOUTUBE_SESSION_INNERTUBE_CLIENT="$YOUTUBE_SESSION_INNERTUBE_CLIENT" \
        bash -c 'echo "$BASHPID" > /tmp/midvox-cobalt.pid; exec node src/cobalt.js' 2>&1 | tee "$ROOT/cobalt.log"
      echo "WARNING: Cobalt exited (code $?). Restarting in 2s..." >&2
      sleep 2
    done
  ) &
  COBALT_PID=$!
  for i in $(seq 1 30); do
    if python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:9000/', timeout=1)" > /dev/null 2>&1; then
      echo "Cobalt sidecar is ready."
      break
    fi
    if ! kill -0 "$COBALT_PID" 2>/dev/null; then
      echo "FATAL: Cobalt sidecar exited. Log tail:"
      tail -n 30 "$ROOT/cobalt.log" 2>/dev/null || true
      exit 1
    fi
    sleep 1
  done
  if ! python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:9000/', timeout=2)" > /dev/null 2>&1; then
    echo "FATAL: Cobalt sidecar did not become ready. Log tail:"
    tail -n 30 "$ROOT/cobalt.log" 2>/dev/null || true
    exit 1
  fi
else
  COBALT_PID=""
fi

if [ -n "${TOKEN:-}" ] && [ "$LOGIN_ONLY" != "1" ]; then
  # â”€â”€ Application emoji sync â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€
  # Every Discord application owns its emoji IDs. Sync before importing cogs
  # so commands work immediately when the active bot credential changes.
  echo "Syncing MidVox application emojis..."
  (cd "$ROOT/bot" && timeout 180 python sync_emojis_once.py)
  EMOJI_SYNC_EXIT=$?
  if [ "$EMOJI_SYNC_EXIT" -eq 124 ]; then
    echo "WARNING: Emoji sync timed out; commands will use any icons synced so far." >&2
  elif [ "$EMOJI_SYNC_EXIT" -ne 0 ]; then
    echo "WARNING: Emoji sync failed (code $EMOJI_SYNC_EXIT); bot startup will continue." >&2
  fi

  # Run bot in a restart loop so if it crashes the API stays up.
  (
    ROOT="$(pwd)"
    while true; do
      cd "$ROOT/bot" || { echo "FATAL: bot/ directory not found at $ROOT/bot"; exit 1; }
      echo "Starting bot (API on port 5001)..."
      python midvox.py 2>&1 | tee "$ROOT/bot.log"
      bot_exit=${PIPESTATUS[0]}
      if grep -Eq '401 Unauthorized|Improper token has been passed' "$ROOT/bot.log" 2>/dev/null; then
        echo "ERROR: Discord rejected TOKEN. Bot restart loop stopped; replace TOKEN in Railway to bring MidVox online." >&2
        exit 0
      fi
      echo "WARNING: Bot exited (code $bot_exit). Restarting in 2s..." >&2
      cd "$ROOT"
      sleep 2
    done
  ) &
  BOT_PID=$!

  # Wait for bot API to be ready (just check port is open).
  echo "Waiting for bot API on port 5001..."
  for i in $(seq 1 30); do
    if python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5001/health')" > /dev/null 2>&1; then
      echo "Bot API is ready!"
      break
    fi
    echo "  Attempt $i/30..."
    sleep 2
  done
else
  if [ "$LOGIN_ONLY" = "1" ]; then
    echo "Login-only mode: MidVox bot is not running."
  else
    echo "WARNING: MidVox Discord client skipped because no valid bot credential is configured." >&2
  fi
  BOT_PID=""
fi

# Start Next.js dashboard on Railway/Render's public PORT.
cd dashboard
echo "Starting dashboard on port $PORT..."
NODE_OPTIONS="${DASHBOARD_NODE_OPTIONS:---max-old-space-size=128}" \
  node node_modules/next/dist/bin/next start -p "$PORT" -H 0.0.0.0 &
DASHBOARD_PID=$!

echo "=== MidVox running ==="
if [ "$LOGIN_ONLY" = "1" ]; then
  echo "LOGIN-ONLY MODE: open ${NEXTAUTH_URL:-http://localhost:$PORT}/dashboard/youtube-login"
  echo "After saving the session, remove LOGIN_ONLY and redeploy."
fi
echo "Bot PID: $BOT_PID"
echo "Dashboard PID: $DASHBOARD_PID"
echo "Cobalt PID: $COBALT_PID"
echo "YouTube session PID: $YT_SESSION_PID"
if [ -n "${BUMP_PID:-}" ]; then
  echo "Account worker PID: $BUMP_PID"
fi
if [ -n "${WARP_PID:-}" ]; then
  echo "WARP PID: $WARP_PID"
fi

# Keep the container attached to all top-level services and forward Railway's
# termination signal to the remaining processes during a deploy.
stop_services() {
  for pid in \
    "${COBALT_PID:-}" "${BOT_PID:-}" "${BUMP_PID:-}" \
    "${DASHBOARD_PID:-}" "${YT_SESSION_PID:-}" "${YT_LOGIN_PID:-}" "${WARP_PID:-}"; do
    if [ -n "$pid" ]; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  wait 2>/dev/null || true
}
trap 'stop_services; exit 0' TERM INT

# Keep the container attached to all long-running services. Individual bot and
# sidecar components already have their own restart loops; exiting on the first
# completed background job can incorrectly terminate a healthy deployment
# during process hand-off.
wait
