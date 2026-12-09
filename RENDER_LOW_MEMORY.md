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
Instagram. MidVox now tries the direct IP first (with a PoToken minted on that
same IP), then any proxy configured below, then WARP. The cheap direct route is
no longer blocked by WARP's slow, changing exit IP.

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

`The page needs to be reloaded` means YouTube rejected the player client,
not that the Short is unavailable. Keep `yt-dlp` current (the pin in
`bot/requirements.txt`), and public Shorts now try the cookie-free BotGuard
session before the saved owner cookies so a stale login cannot block them.
The client list starts from yt-dlp's maintained `default` set plus
`web_embedded`; forcing `tv` or `web` explicitly breaks on current YouTube.

- `Sign in to confirm you're not a bot` / `The page needs to be reloaded` → the
  saved YouTube session expired, or every egress (direct, proxy, WARP) was
  rejected. Refresh the session without the browser: open **Admin Panel →
  YouTube login**, paste the `Cookie` request header from a signed-in
  youtube.com tab (or a Netscape `cookies.txt`), and save. Then set
  `YTDLP_PROXY` to a different IP if you have one. The same form exists for
  Instagram. `YOUTUBE_COOKIES` remains an alternative.
- Instagram "blocking anonymous Reel downloads" → save an Instagram login from
  the dashboard, paste its cookies, or add `INSTAGRAM_COOKIES`.
- `all download routes failed ... container: 480 MB` → you are at the memory
  ceiling; reduce `MEDIA_SOURCE_MAX_BYTES` or disable compression.
- If Render restarts instead of logging a failure, the container ran out of
  memory.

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
