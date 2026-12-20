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
    "cover_requires_auth": true
  }],
  "summary": {"sessions": 1, "playing": 1}
}
```

## Edgewatch implementation

1. Poll from the **Edgewatch backend**. Replace its Arrify session collection with each successful response; an empty `sessions` array means nobody has fresh playback telemetry. Do not retain stale entries as playing.
2. Identify users by `user.id`, label by `display_name`, and identify a playback occurrence by `session_id`. App playback has one current output per user. Alexa and native Sonos have independent queues, so the same user may have app and speaker sessions simultaneously; do not collapse them by user ID. A grouped Sonos output is one session keyed by its stable coordinator identity, with a group label such as `Bedroom + 1`.
3. Display `title`, `creator` (artist or author), optional `album`, `device`, and `output`. `media_type` is `music` or `audiobook`; `source` is `library`, `audiobookshelf`, `apple_music`, `spotify`, `alexa`, or `sonos`. Observed Alexa sessions use `client_type: "alexa"`; playback started within Sonos uses `source: "sonos"` and `client_type: "sonos"`. Both use the room/group name as `device` and `Sonos` as `output`.
4. Treat only `playing: true` as confirmed playing. Fresh paused/buffering/interrupted/recovering/failed/needs-gesture sessions may also be returned. External provider error state may be `error`. Playback intent that has not been acknowledged is buffering, not playing.
5. Positions and durations are **seconds**, timestamps are **Unix seconds**. `position_seconds` is the last client-reported position, not server-interpolated. Unknown duration is 0. Avoid a progress bar when duration is unknown. For audiobook speed changes, use reported positions rather than assuming 1x playback.
6. Music/provider heartbeats and Sonos observations expire after 20 seconds; audiobook reports expire after 60 seconds. `expires_at` is authoritative for each item. Use the response's `server_time` to compute remaining freshness if machine clocks differ. On polling failure, mark the source unavailable and expire sessions locally; do not keep showing old playback indefinitely.
7. Fetch artwork on the Edgewatch backend and serve/cache it to the UI. If `cover_requires_auth` is true, resolve the relative URL against the configured Arrify origin and send the **same bearer header**. Only send this header to that origin, never forward it to redirects or external hosts. For `cover_requires_auth: false`, a non-null URL is an HTTPS provider CDN image; fetch it **without** the Arrify token. A null URL means no cover is available.
8. Cache successful artwork per `(source, media_id, cover_url)` for up to five minutes within Edgewatch, and clear the corresponding displayed cover on a media change. Cover requests can return 404 after playback changes; refresh the snapshot. A 204 means temporarily unavailable cover; use a placeholder and retry on a later poll. Music without its own art may return Arrify's branding image. An image failure must not hide the playback card.

Authentication failures are 401, unknown/no-longer-current covers are 404, the shared integration request limit is 120 requests/minute (429), and an unconfigured integration is 503. JSON is not cacheable. The response deliberately excludes stream URLs, playback grants, filesystem paths, account tokens, listening history, and queues.

Alexa/Sonos reporting requires the optional administrator-configured LAN observer
described in [Alexa integration](alexa.md#optional-sonos-playback-reporting). It
uses actual player status, not playback intent or the number of open HTTP
transfers. Buffered Sonos audio may keep playing with `active_streams: 0`.
Unconfigured speakers and Echo devices are not inferred to be playing from a
stored Alexa queue.

Native Sonos shares existing LAN coordinator discovery, or starts its own bounded
read-only discovery when native Sonos is enabled and Alexa is disabled. A background
observer reads actual transport state and current-item metadata every five
seconds; integration HTTP requests only read its cache. The current track must
belong to this server's Sonos object namespace and carry a matching signed media
link for a live linked account. Group changes, source changes, revocation and
20-second observation expiry remove stale records. A buffered track can remain
playing while Arrify has no open audio transfer. Usage receipts and radio
prefetch do not establish current playback. Native Sonos `client_ip` identifies
the observed group coordinator; unavailable bandwidth remains unknown.

## Provisioning and rotation (Arrify operator)

The integration is disabled until a token is installed at `$ARRIFY_DATA/secrets/edgewatch-token` (default `/data/secrets/edgewatch-token`). Generate a cryptographically random token of at least 32 characters, keep the file mode 0600 and owned by the Arrify runtime user (UID/GID 21012 in the standard image). On this deployment the host path is `/srv/arrify/data/arrify/secrets/edgewatch-token`.

The file is reread on each request. Atomically replace it to rotate the credential, then update Edgewatch's secret. Remove it to disable the integration immediately. No container restart is needed for rotation or revocation. Do not commit the token, include it in URLs, or attach it to an issue/PR.

## Validation

`tests/test_edgewatch.py` exercises account restrictions, heartbeat fencing/expiry, parked music during audiobook playback, metadata privacy, token rotation/revocation, provider artwork allowlisting, current-cover access, and the HTTP GET dispatch. The existing artwork route and integration share the same bounded artwork fallback implementation.
