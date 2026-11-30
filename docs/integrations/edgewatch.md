# Edgewatch: Arrify now-playing API

Arrify exposes a read-only integration for **all approved, unfrozen users** with current sessions. It includes local music, channels using local tracks, online Arrify audiobook playback, and Arrify-hosted Apple Music/Spotify party playback. It does not report unrelated Plex/provider-app activity or offline device playback that has not reached Arrify.

## Connection

- Production base URL: `https://arrify.robnets.com`
- Same-LAN alternative: `http://192.168.1.60:8792` (private network only; HTTPS is preferred).
- `GET /api/v1/integrations/edgewatch/now-playing`
- Header: `Authorization: Bearer <dedicated Edgewatch token>`
- Poll every **5 seconds**, with a 10-second request timeout. Back off on 429/503 and connection errors.
- The token is independent of Arrify account sessions, grants no playback control or account-management access, and does not expire automatically. Store it in Edgewatch's backend secret configuration, never browser JavaScript or a query string.

```sh
curl --fail --silent --show-error \
  -H "Authorization: Bearer $ARRIFY_EDGEWATCH_TOKEN" \
  "$ARRIFY_BASE_URL/api/v1/integrations/edgewatch/now-playing"
```

Example response (illustrative):

```json
{
  "schema_version": 1,
  "server_time": 1795974000.0,
  "poll_after_seconds": 5,
  "sessions": [{
    "session_id": "d778748fa8e157187bba7164",
    "user": {"id": 1, "username": "listener", "display_name": "Listener"},
    "media_type": "music",
    "source": "library",
    "media_id": "123",
    "title": "Hearts",
    "creator": "Marty Balin",
    "album": "Balin",
    "device": "iPhone",
    "output": "AirPlay",
    "state": "playing",
    "playing": true,
    "position_seconds": 42.0,
    "duration_seconds": 258.0,
    "last_seen_at": 1795973997.0,
    "expires_at": 1795974017.0,
    "cover_url": "/api/v1/integrations/edgewatch/artwork/1/music/123",
    "cover_requires_auth": true,
    "client_ip": "203.0.113.25",
    "client_ip_source": "forwarded_for",
    "encoding": "FLAC",
    "encoding_source": "source_metadata",
    "bitrate_kbps": 932,
    "bitrate_source": "source_metadata",
    "bandwidth_bps": 800000,
    "bandwidth_bytes": 1000000,
    "bandwidth_window_seconds": 10,
    "bandwidth_scope": "arrify_audio_egress"
  }],
  "summary": {"sessions": 1, "playing": 1}
}
```

## Edgewatch implementation

1. Poll from the **Edgewatch backend**. Replace its Arrify session collection with each successful response; an empty `sessions` array means nobody has fresh playback telemetry. Do not retain stale entries as playing.
2. Identify users by `user.id`, label by `display_name`, and identify a playback occurrence by `session_id`. There is at most one current output per Arrify user. Multiple users can play simultaneously.
3. Display `title`, `creator` (artist or author), optional `album`, `device`, and `output`. `media_type` is `music` or `audiobook`; `source` is `library`, `audiobookshelf`, `apple_music`, or `spotify`.
4. Treat only `playing: true` as confirmed playing. Fresh paused/buffering/interrupted/recovering/failed/needs-gesture sessions may also be returned. External provider error state may be `error`. Playback intent that has not been acknowledged is buffering, not playing.
5. Positions and durations are **seconds**, timestamps are **Unix seconds**. `position_seconds` is the last client-reported position, not server-interpolated. Unknown duration is 0. Avoid a progress bar when duration is unknown. For audiobook speed changes, use reported positions rather than assuming 1x playback.
6. Music/provider heartbeats expire after 20 seconds; audiobook reports expire after 60 seconds. `expires_at` is authoritative for each item. Use the response's `server_time` to compute remaining freshness if machine clocks differ. On polling failure, mark the source unavailable and expire sessions locally; do not keep showing old playback indefinitely.
7. Fetch artwork on the Edgewatch backend and serve/cache it to the UI. If `cover_requires_auth` is true, resolve the relative URL against the configured Arrify origin and send the **same bearer header**. Only send this header to that origin, never forward it to redirects or external hosts. For `cover_requires_auth: false`, a non-null URL is an HTTPS provider CDN image; fetch it **without** the Arrify token. A null URL means no cover is available.
8. Cache successful artwork per `(source, media_id, cover_url)` for up to five minutes within Edgewatch, and clear the corresponding displayed cover on a media change. Cover requests can return 404 after playback changes; refresh the snapshot. A 204 means temporarily unavailable cover; use a placeholder and retry on a later poll. Music without its own art may return Arrify's branding image. An image failure must not hide the playback card.

Authentication failures are 401, unknown/no-longer-current covers are 404, the shared integration request limit is 120 requests/minute (429), and an unconfigured integration is 503. JSON is not cacheable. The response deliberately excludes stream URLs, playback grants, filesystem paths, account tokens, listening history, and queues.

## Playback IP, encoding, bitrate and Arrify bandwidth

These are additive fields on every session in schema version 1. The endpoint,
authentication token and existing fields are unchanged. Older clients may ignore
the additional fields. New clients should also handle these fields being absent
when connecting to an older Arrify server.

| Field | Meaning |
| --- | --- |
| `client_ip` | IPv4/IPv6 address of the device submitting authenticated playback reports, or `null` until observed. This is the reporting device, which may control an AirPlay/Sonos receiver. |
| `client_ip_source` | `forwarded_for` when resolved through explicitly trusted proxies; otherwise `socket_peer`. `null` when unknown. |
| `encoding` | Current audio encoding, such as `FLAC`, `MP3`, `AAC`, `ALAC`, `PCM`, `Opus` or `Vorbis`; otherwise `null`. Reflects the playback rendition, not just the source filename. |
| `encoding_source` | `source_metadata`, `catalog_mime`, `transcode_profile`, `provider_metadata`, or `null`. Ambiguous containers such as MP4/M4A or WAV without codec metadata remain unknown. |
| `bitrate_kbps` | Encoded bitrate of the current media/rendition in decimal kilobits per second, or `null`. It is not a network transfer rate. Available for fresh playing and paused sessions. |
| `bitrate_source` | `source_metadata` for cached original-file bitrate, `transcode_target` for Arrify AAC/MP3 (192 kbps nominal), `pcm_format` for stereo 44.1 kHz/16-bit PCM (1411.2 kbps), `file_average` for original music or an audiobook part's bytes/duration estimate, or `null`. |
| `bandwidth_bps` | Actual Arrify audio response body bytes successfully written for this user, converted to **bits per second**, averaged over the last ten completed one-second buckets. `0` is a valid measured idle/buffered rate; `null` means unavailable. |
| `bandwidth_bytes` | Total audio response body bytes in that same measurement window, or `null`. |
| `bandwidth_window_seconds` | `10` when Arrify audio measurement is supported; otherwise `null`. |
| `bandwidth_scope` | `arrify_audio_egress` for local music/channels and Arrify audiobook delivery; otherwise `null`. |

Bandwidth includes original and transcoded music, byte-range responses, read-ahead,
retries and audiobook audio/downloads for that user across devices. It excludes
artwork, API traffic, HTTP/TLS overhead, inbound traffic, unrelated applications,
and audio delivered directly by Apple Music or Spotify. It measures Arrify's
writes to its client/proxy socket, not delivery acknowledgments at a remote device.
A buffered player can be playing at 932 kbps while its current network usage is
zero, or fetch ahead much faster than 932 kbps. Do not replace a measured zero with
the media bitrate. The window can lag by up to one second; bytes from transfers
completed between polls remain included until they age out. Metrics do not depend
on polling frequency and are not cumulative since login.

The first 10–11 seconds after server startup have `null` bandwidth while the
measurement window fills. IP observations are memory-only, expire after 60 seconds,
and are fenced by playback owner and epoch/revision. They appear after the next
accepted playback report and are never taken from an Edgewatch poll or another
user's request. Existing playback expiry rules still apply. Missing source metadata falls back to original file size / confirmed playback
duration (including container overhead); missing size/duration, unconfirmed new-track renditions, live FLAC transcodes, and external-provider
bitrates are `null`; the API does not guess or run media probes during polling.

For Edgewatch, show `client_ip` alongside the device and `encoding` as “Encoding”; show `bitrate_kbps` as
“Track bitrate” and `bandwidth_bps / 1000000` as “Arrify bandwidth (Mbps, 10s avg)”.
Use an unavailable placeholder for null/missing values. Keep the existing
five-second backend polling, session replacement, expiry and token handling.

### Trusted proxy configuration (Arrify operator)

`ARRIFY_TRUSTED_PROXIES` is a comma-separated list of exact proxy addresses/CIDRs;
it defaults to empty. Forwarded headers from other peers are ignored. Only include
proxies that replace or append the real connecting client's address. Arrify walks
`X-Forwarded-For` right to left past trusted hops and selects the first untrusted
address; invalid or oversized chains fall back to the TCP peer. This setting is
used only for playback telemetry, never to authorize setup or account access.

## Provisioning and rotation (Arrify operator)

The integration is disabled until a token is installed at `$ARRIFY_DATA/secrets/edgewatch-token` (default `/data/secrets/edgewatch-token`). Generate a cryptographically random token of at least 32 characters, keep the file mode 0600 and owned by the Arrify runtime user (UID/GID 21012 in the standard image). On this deployment the host path is `/srv/arrify/data/arrify/secrets/edgewatch-token`.

The file is reread on each request. Atomically replace it to rotate the credential, then update Edgewatch's secret. Remove it to disable the integration immediately. No container restart is needed for rotation or revocation. Do not commit the token, include it in URLs, or attach it to an issue/PR.

## Validation

`tests/test_edgewatch.py` exercises account restrictions, heartbeat fencing/expiry, parked music during audiobook playback, metadata privacy, token rotation/revocation, provider artwork allowlisting, current-cover access, and the HTTP GET dispatch. The existing artwork route and integration share the same bounded artwork fallback implementation.
