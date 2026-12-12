# Running MidVox on a 512 MB Render instance

Render's free instance and the Starter plan both have **512 MB of RAM**. The
full MidVox stack (bot + dashboard + local Cobalt + PoToken server + WARP)
needs more than that, so Render kills the container with:

```
Ran out of memory (used over 512MB) while running your code.
```

Set these variables in the Render service:

```env
MIDVOX_LOW_MEMORY=1
WARP=1
```

`WARP=1` matters: Render's datacenter IP is often challenged by YouTube and
Instagram. For anonymous YouTube downloads MidVox tries WARP first because the
direct Render IP receives "Sign in to confirm you're not a bot". Direct and any
configured proxy stay as fallbacks. WARP is supervised and restarted if its
tunnel stops passing traffic.

### Better egress (optional)

Set at least one `http://` or `https://` proxy to be tried after the direct IP
fails:

```env
YTDLP_PROXY=http://user:pass@host:port
# comma separated, tried in order:
# YTDLP_PROXY=http://a:1,http://b:2
```

`MEDIA_PROXY_URL` is accepted as an alias. Each attempt sends its proxy to the
PoToken minter, so the token is minted on the same egress that downloads the
media. Set `YTDLP_DISABLE_WARP=1` to skip the WARP fallback entirely.

Low-memory mode:

- disables the resident local Cobalt sidecar (the largest consumer),
- keeps ffmpeg compression, but narrows it to 480p → 360p on one thread,
- skips an encode when the container is already near 512 MB,
- allows a source up to 25 MB so a Reel can be fetched and re-encoded,
- caps the dashboard Node heap at 96 MB,
- keeps the lightweight account/bump worker but never the Electron desktop app,
- caps YouTube at 720p, stepping down to 480p/360p/240p only when the file
  would exceed the server's upload limit,
- in normal low-memory mode, runs the login browser headless with
  single-process Chromium (no Xvfb) and a 150 s startup budget, because headful
  Chromium cannot fit next to the bot in 512 MB. Slow page actions wait up to
  30 s (`LOGIN_COMMAND_TIMEOUT`) instead of closing the browser,
- in `LOGIN_ONLY` mode, runs a real headful Google Chrome under Xvfb because
  Google rejects headless Chromium and bare Chromium builds with "This browser
  or app may not be secure". The bot is off, so the window fits. If it still
  cannot start, use **Paste cookies**. Force either mode with `LOGIN_HEADLESS=1`
  or `0`; override the binary with `LOGIN_CHROME_BIN`; tune the wait with
  `LOGIN_BROWSER_START_TIMEOUT`.

## One-time browser login on 512 MB

Chromium cannot share the free instance with the bot. For the single login that
saves the cookies:

1. Add `LOGIN_ONLY=1` to the Render service environment and let it redeploy.
   In this mode the bot, bump worker, WARP, Cobalt and YouTube session server
   stay off; only the dashboard and the login sidecar run.
2. Open `https://<service>.onrender.com/dashboard/youtube-login`
   (or `/dashboard/instagram-login`).
3. Open the browser, sign in, then press **Save session and close**.
4. Remove `LOGIN_ONLY` and redeploy. The saved session is restored from MongoDB
   at boot and the bot downloads with it; the browser is not needed again.

Keep the same `MONGO_URI`, `NEXTAUTH_SECRET`, and primary `OWNER_IDS` entry so
the encrypted session can be decrypted after the redeploy.

## Quality and upload limits

The bot reads each server's real upload limit (`10 MB`, `25 MB`, `50 MB`,
`100 MB`, depending on boosts). So on a boosted server a 720p Short is kept
when it fits, and only steps down when it is too large. Nothing is clamped to
the old 9.5 MB default.

Set `DISCORD_UPLOAD_LIMIT` only if you want a hard ceiling lower than the
server limit. Set `MIDVOX_LOW_MEMORY_MAX_HEIGHT=1080` to allow 1080p (more
memory and CPU).

## Trade-offs

- Compression is slower on a low-CPU instance. The default budget is 480p/360p
  on one thread with a 240 s timeout. Tune it with
  `MEDIA_COMPRESSION_HEIGHTS`, `MEDIA_COMPRESSION_THREADS`, and
  `MEDIA_COMPRESSION_TIMEOUT`.
- The container memory guard (`MEDIA_COMPRESSION_MAX_CONTAINER_MB`, default
  `380`) refuses an encode that would risk an out-of-memory kill. The user then
  gets a "too large" message instead of a restart.
- If compression itself runs out of memory, set
  `MEDIA_DISABLE_COMPRESSION=1`. Media larger than the server limit will then
  fail with a "too large" message instead of being encoded.
- Auto-bump runs through the lightweight account Gateway (~40 MB). It needs a
  saved Discord login (Admin Panel → Discord login) or `USER_TOKEN`, plus
  `BUMP_CHANNEL_ID`. Set `BUMP_ENABLED=0` to turn it off. The heavy Electron
  desktop client is always disabled in low-memory mode.
- Only one container may hold a Discord Gateway for the account. A MongoDB
  lease (`bump_leases`) makes the first worker the owner; during a deploy the
  second worker exits 77 and retries until the old container releases it. This
  prevents Discord from revoking the token as a duplicate session.
- The Discord login browser is closed and its profile purged as soon as the
  token is captured or pasted, so it cannot keep a second Gateway open. All
  Discord REST and Gateway calls use `DISCORD_USER_AGENT`, derived from the
  installed Chrome at startup.
- Local Cobalt is off. Set `COBALT_ENABLED=1` to force it on; it may still run
  out of memory.

## Diagnosing a failed download

The bot logs the route, the server budget, and the final reason:

```
[InstaDL] youtube upload budget 49.0 MB (guild limit 50000000)
[InstaDL] yt-dlp returned no media for youtube (Sign in to confirm you're not a bot)
[InstaDL] all download routes failed for <url> (yt-dlp: ..., cobalt: not tried, container: 372 MB)
[InstaDL] compressing 27s video at [480, 360] with 1 thread(s); RSS before: 312 MB
```

`/api/health` reports what is actually running: `runtime.commit`, the yt-dlp /
`yt-dlp-ejs` / Node versions, `runtime.warp_proxy` and `runtime.warp_status`
(the WARP boot log), `runtime.container_anon_mb` plus `runtime.top_processes`,
and `runtime.container_oom_kills`.

**YouTube and the saved login.** A signed-in YouTube request requires yt-dlp's
JavaScript challenge solver, and that solver needs roughly 250 MB (Node aborts
against the 128 MB cap; QuickJS measured ~257 MB). With the bot's own ~140 MB
and the dashboard's ~96 MB, the solver cannot run inside 512 MB: allocating
more made the container get OOM-killed. Low-memory mode therefore skips the
cookie route and downloads anonymously through WARP, which is the only egress
YouTube serves formats to from a datacenter IP. Set `YTDLP_YOUTUBE_COOKIES=1`
only on a larger instance.

**Fast PoTokens.** The Rust `bgutil-pot` provider runs in its long-lived server
mode behind the loopback adapter, which keeps the version handshake compatible
with yt-dlp. The server keeps one initialised BotGuard VM and caches tokens, so
only the first token after a boot pays the full challenge (about 15 seconds);
later Shorts normally need a fast content-bound mint (about 1–2 seconds). The
adapter primes the provider at boot, after WARP publishes its proxy in
low-memory mode.

WARP is the critical egress here, so `start.sh` supervises it instead of trying
once at boot. The tunnel profile is saved in MongoDB (`warp_profiles`) and
restored after a Render restart, so a cold start reuses the same WireGuard
identity. The runtime profile pins an IPv4 Cloudflare endpoint and uses only
IPv4 DNS, because this container has no usable IPv6 route. A watchdog checks the
tunnel every 20 seconds and restarts it on failure; the bot reads the live proxy
from `/tmp/midvox-warp-proxy.txt`, so a recovery needs no bot restart. If
`runtime.warp_proxy` is `false`, read `runtime.warp_status` for the failing
stage (`try endpoint=`, `register=`, `generate=`, `watchdog=`, or the last tunnel
log lines). Set `WARP_REFRESH_PROFILE=1` once if a saved identity is no longer
accepted, then remove it.

- `Sign in to confirm you're not a bot` on the direct route is expected; the
  WARP route is tried first for anonymous YouTube downloads.
- `Requested format is not available` with cookies means the JS challenge
  failed, which is why low-memory mode does not use cookies.
- Instagram downloads normally succeed through WARP; the direct route often
  returns nothing playable.
- `all download routes failed ... container: 480 MB` → you are at the memory
  ceiling; reduce `MEDIA_SOURCE_MAX_BYTES` or disable compression.
- If Render restarts instead of logging a failure, the container ran out of
  memory.

## Operator probe

`POST /api/diag/media` runs one link through the exact downloader inside the
deployed container and returns every attempt with its elapsed time:

```bash
curl -sS https://<app>.onrender.com/api/diag/media \
  -H "x-midvox-diag: $DASHBOARD_API_KEY" \
  -H "content-type: application/json" \
  -d '{"url":"https://www.youtube.com/shorts/ID","mode":"extract"}'
```

`mode` is `extract` (list formats, seconds) or `download` (fetch and delete the
file). `cookies: false` forces the anonymous route and `clients` picks the
yt-dlp player clients. One probe is allowed per 20 seconds.

## Optional hosted fallback

If `yt-dlp` is rejected from the Render IP, add a Cobalt endpoint you control:

```env
COBALT_HOSTED_PROVIDERS=[{"url":"https://cobalt.example.com","api_key":"optional"}]
```

## Restoring the full feature set

Upgrade the Render service to an always-on instance with at least **2 GB of
RAM** (Render Standard or higher), then remove `MIDVOX_LOW_MEMORY`. Local
Cobalt, full compression, 1080p YouTube, and the desktop client come back
automatically.
