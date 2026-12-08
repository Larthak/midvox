# Audit trail channel

MidVox mirrors every notable action to one channel so the owner can see exactly
what the bot and the server did, including messages **the bot itself deletes**.

Default channel: `1531581881928384532`

## Configuration

```env
# optional; defaults to the channel above
AUDIT_LOG_CHANNEL_ID=1531581881928384532

# optional; comma-separated guild IDs to report (default: every guild)
AUDIT_LOG_GUILD_IDS=

# optional; set to 1 to hide actions from other bots (default: shown by name)
AUDIT_LOG_SKIP_OTHER_BOTS=0

# optional; set to 0 to disable the audit trail
AUDIT_LOG_ENABLED=1
```

The bot needs **View Channel**, **Send Messages**, and **Embed Links** in that
channel. **View Audit Log** is optional but lets it name the moderator for bans,
kicks, and message deletions. Without it, delete entries say the actor is
unknown instead of guessing.

## What is logged

- Message deletions, including uncached messages and **bot-authored messages**
  (the regular logging cog skips bots, this one does not)
- Bulk message deletes with a preview
- Message edits (before/after content)
- Member joins, leaves, kicks, bans, unbans
- Nickname, role, and timeout changes
- Channel create/delete and name/topic/slowmode changes
- Role create/delete and name/colour/permission changes
- Command usage (prefix and slash), with the invoking message or channel

Every embed includes the guild name and ID, and a timestamp. Deletes include the
author, channel, message ID, content, attachments, a jump link, and — when the
bot has View Audit Log — the **account that deleted it**. People and bots are
shown by **username** with their ID, so another bot like OwO appears as
`OwO (408785106942164992)` even when a raw mention would not resolve. A blank
actor means the author deleted their own message or Discord AutoMod removed it,
not that MidVox did.

## Rate limits

Events are queued and sent about two per second, below Discord's per-channel
limit. If the audit channel is unavailable, the cog logs one console warning and
keeps the rest of the bot running.
