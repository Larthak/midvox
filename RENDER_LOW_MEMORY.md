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
- disables ffmpeg compression,
- caps the dashboard Node heap at 96 MB,
- skips the optional bump worker,
- limits media downloads to a source that already fits Discord's upload limit,
- caps YouTube at 480p, stepping down to 360p/240p when a larger file will not
  fit, so the download usually needs no re-encode.

YouTube then downloads with `yt-dlp` using the local PoToken server and, when
`WARP=1`, the WARP egress. Instagram uses its own API/embed routes.

## Trade-offs

- YouTube is capped at 480p. Raise it with
  `MIDVOX_LOW_MEMORY_MAX_HEIGHT=720` (more memory is used).
- Videos that cannot fit Discord's upload limit without compression fail with a
  clear "too large" message instead of spawning ffmpeg.
- Auto-bump is off. Set `BUMP_ENABLED=1` to run it; it may still run out of
  memory on a 512 MB instance.
- Local Cobalt is off. Set `COBALT_ENABLED=1` to force it on; it may still run
  out of memory.

## Optional hosted fallback

If `yt-dlp` is rejected by YouTube from the Render IP, add a Cobalt endpoint
you control:

```env
COBALT_HOSTED_PROVIDERS=[{"url":"https://cobalt.example.com","api_key":"optional"}]
```

## Restoring the full feature set

Upgrade the Render service to an always-on instance with at least **2 GB of
RAM** (Render Standard or higher), then remove `MIDVOX_LOW_MEMORY`. Local
Cobalt, compression, 1080p YouTube, and the bump worker come back automatically.
