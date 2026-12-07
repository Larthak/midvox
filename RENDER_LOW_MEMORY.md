# Running MidVox on a 512 MB Render instance

Render's free instance and the Starter plan both have **512 MB of RAM**. The
full MidVox stack (bot + dashboard + local Cobalt + PoToken server + WARP)
needs more than that, so Render kills the container with:

```
Ran out of memory (used over 512MB) while running your code.
```

Set this variable in the Render service to switch to the reduced-memory mode:

```env
MIDVOX_LOW_MEMORY=1
```

Low-memory mode:

- disables the resident local Cobalt sidecar (the largest consumer),
- keeps ffmpeg compression, but narrows it to 480p → 360p on one thread,
- allows a source up to 25 MB so a Reel can be fetched and re-encoded,
- caps the dashboard Node heap at 96 MB,
- keeps the lightweight account/bump worker but never the Electron desktop app,
- caps YouTube at 480p, stepping down to 360p/240p when a larger file will not
  fit, so YouTube usually needs no re-encode.

YouTube then downloads with `yt-dlp` using the local PoToken server and, when
`WARP=1`, the WARP egress. Instagram uses its own API/embed routes.

## Trade-offs

- YouTube is capped at 480p. Raise it with
  `MIDVOX_LOW_MEMORY_MAX_HEIGHT=720` (more memory is used).
- Compression is slower on a low-CPU instance. The default budget is 480p/360p
  on one thread with a 240 s timeout. Tune it with
  `MEDIA_COMPRESSION_HEIGHTS`, `MEDIA_COMPRESSION_THREADS`, and
  `MEDIA_COMPRESSION_TIMEOUT`.
- If compression itself runs out of memory, set
  `MEDIA_DISABLE_COMPRESSION=1`. Media larger than Discord's limit will then
  fail with a "too large" message instead of being encoded.
- Auto-bump runs through the lightweight account Gateway (~40 MB). It needs a
  saved Discord login (Admin Panel → Discord login) or `USER_TOKEN`, plus
  `BUMP_CHANNEL_ID`. Set `BUMP_ENABLED=0` to turn it off. The heavy Electron
  desktop client is always disabled in low-memory mode.
- Local Cobalt is off. Set `COBALT_ENABLED=1` to force it on; it may still run
  out of memory.

## Diagnosing a failed download

The bot logs one line per route and a final line with the reason, for example:

```
[InstaDL] yt-dlp returned no media for youtube (Sign in to confirm you're not a bot)
[InstaDL] all download routes failed for <url> (yt-dlp: ..., cobalt: not tried)
[InstaDL] compressing 27s video at [480, 360] with 1 thread(s); RSS before: 312 MB
```

If Render restarts instead of logging a failure, the container ran out of
memory. Lower `MEDIA_SOURCE_MAX_BYTES` or set `MEDIA_DISABLE_COMPRESSION=1`.

## Optional hosted fallback

If `yt-dlp` is rejected by YouTube from the Render IP, add a Cobalt endpoint
you control:

```env
COBALT_HOSTED_PROVIDERS=[{"url":"https://cobalt.example.com","api_key":"optional"}]
```

## Restoring the full feature set

Upgrade the Render service to an always-on instance with at least **2 GB of
RAM** (Render Standard or higher), then remove `MIDVOX_LOW_MEMORY`. Local
Cobalt, full compression, 1080p YouTube, and the bump worker come back
automatically.
