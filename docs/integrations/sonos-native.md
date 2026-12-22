# Native Sonos content service

This opt-in development service uses Sonos SMAPI for browsing, linking and
on-demand media, and Sonos Cloud Queue for generated channels. It does not
require Lambda. The existing Alexa custom skill is independent. A content
service registration alone does not connect an Alexa custom-skill request to a
native Sonos session; that voice path remains a separate acceptance gate.

## Enable an instance

Set `ARRIFY_SONOS_CONFIG=/data/secrets/sonos-config.json` with this private file:

```json
{"enabled": true}
```

Use the same private-file permissions as the Alexa configuration. The server's
existing public origin must be an accessible HTTPS origin. Disabling this
optional service preserves existing Alexa and app playback. The database changes
are additive and use separate Sonos sessions, media grants and queue tables.

## Register a Sandbox

Create a Content Integration **Sandbox** in the Sonos Developer portal. Use an
integration ID owned by the operator, for example `com.example.arrify`, and a
configuration label such as `Arrify Sandbox 1.0`. This identifier is not the
numeric Sonos service ID and must not be substituted for one in playback APIs.

For an enabled server at `https://music.example.com`, use:

| Field | Value |
| --- | --- |
| Service name | Arrify |
| Home page | `https://music.example.com` |
| SMAPI endpoint | `https://music.example.com/api/v1/sonos/smapi` |
| Secure SMAPI endpoint, if separate | The same HTTPS SMAPI URL |
| SMAPI endpoint version | 1.1 |
| Authentication | OAuth / browser account linking |
| Redirect | `https://music.example.com/sonos/link` |
| Auth token time to life | 3600 seconds |
| Browse/search page size | 100 |
| Polling interval | 120 seconds |
| Radio endpoint | `https://music.example.com/api/v1/sonos/radio/v2.1` |
| Reporting endpoint | `https://music.example.com/api/v1/sonos/reporting/v2.1` |
| Radio and reporting endpoint versions | 2.1 |
| Presentation map | `https://music.example.com/sonos-assets/presentation.xml` |
| Localization | `https://music.example.com/sonos-assets/localization.json` |
| Android and iOS URL schemes | Blank; linking uses the browser |

The radio endpoint receives `/<containerId>/context`, `/version`, `/itemWindow`
and `/timePlayed`. The reporting endpoint accepts a direct POST and a
`/timePlayed` suffix. Keep the endpoint version fields consistent with the URLs.
Do not enter
a specific container ID, signed media URL or browser link code in the portal.

Enable Extended Metadata, Extended Metadata for Playlists, and Extended Metadata
for Streams. The current portal does not expose separate manifest or `userInfo`
switches on this page. Configure Search Capabilities using the standard search
categories `artists`, `albums`, `tracks`, `playlists` and `stations`, each mapped
to the same identifier in this service. Use the Personal catalog for the linked
user's Arrify library. Stations searches the user's visible Arrify channels and
returns the same playable programs as Channels browsing. Hidden, removed and
unavailable channels are excluded; searching does not start playback or request
new station recordings. Enable **Authentication in Request Header** when using
the [root Browse API](../sonos-root-browse.md). SMAPI accepts both its original
SOAP login token and the HTTP bearer token, requiring the same account family
when both are supplied. Cloud Queue and reporting use HTTP bearer tokens.
Do not advertise playlist
editing, ratings, DRM, content filtering or other unimplemented capabilities.
Universal Search requires Sonos Preview qualification; a Sandbox cannot establish
that it works in the mobile app.

The supplied Sonos assets are available under `/sonos-assets/`:

- `service-logo-20.png`, `service-logo-40.png`, `service-logo-80.png`,
  `service-logo-112.png`, `service-logo-200.png` and `service-logo-400.png`:
  full-color service icons using the actual Arrify A/music-note/cutlass artwork
  on a solid square background, at 72 DPI. Use these for the colored service
  listing. Remove older service SVG uploads if Sonos prefers them over the PNGs.
- `service-logo-40.svg` and `service-logo-400.svg`: monochrome service-icon
  alternatives using the same recognizable mark.
- `full-logo.svg`: the white mark and Arrify name, 20 px high.
- `badge.svg`: the white mark, 40 by 40 px, on transparency.

Download `/sonos-assets/arrify-brand-assets.zip` for these files, the localization
and presentation resources, and their source/license information. The redirect
without a linking code shows instructions; actual linking starts in Sonos and
uses the short-lived URL returned by `getAppLink`.

The localization file includes `common.service-summary` (up to 160 characters),
`common.service-description` and `common.service-promo`, plus integration labels.
`Error5Message` and `Error6Message` cover the required linking retry/failure
responses. Keep them with the linking label and audio-format label when updating
the uploaded file; missing error strings can turn normal polling into a generic
Sonos setup error.
The portal currently requires the summary even though the public documentation's
example omits it. Reupload the corrected file when replacing an older bundle,
save Localization Resources, then Refresh and Send Service Configuration so
the portal submits the updated strings.

For a localization-only replacement, download the
[localization ZIP](assets/arrify-sonos-localization-fix.zip) and upload its
`arrify-sonos-localization-fix.json` file in Localization Resources. After Save
and Service Configuration Refresh/Send, use Object Storage **Refresh** to verify
that `string-resources.en-US.integration` contains `Error5Message` and
`Error6Message` before retrying account setup. The archive is generated from the
canonical JSON by `python3 tools/package_sonos_localization.py`.

Sonos's native quality badge is intended for qualifying lossless/Atmos content;
the app removes it for lossy audio. Configure its text as **Lossless** for
qualifying streams. The current media path delivers MP3, so it does not earn that
badge. Track and channel Info views expose **Audio format**, based on the
delivered MIME type, with MP3, AAC and Lossless labels. This includes scoped
Alexa-started programmes, whose access remains bound to the original account
families. It never labels a transcoded MP3 as
lossless because the original file was FLAC. Bitrate is intentionally omitted.
[Sonos audio badging](https://docs.sonos.com/docs/high-definition-audio-badging),
[related text actions](https://docs.sonos.com/docs/related-text).

The SVGs use the canonical `web/assets/arrify-mark.svg` Bezier curves; raster
edges are never traced. The name uses the repository's licensed Outfit typeface.
The full logo has no outside padding and a four-pixel mark-to-name gap; the
40-pixel badge has a 38-pixel ink footprint. Service tiles have a solid background
and no inner rounded frame. The same vector master supplies the default Arrify
app icons. Existing administrator-uploaded app branding is independent. See
`tools/export_sonos_brand.py`, the asset `SOURCES.txt` and the Outfit license.

Channel artwork is separate from service attribution. The service uses each
instance's existing `/spectrum-channel/artwork/<slug>.webp` channel logo when
available, with public, versioned PNG derivatives under
`/sonos-assets/channels/<slug>.png`. Those URLs contain no account credentials.
They are used for program browsing and the playback container; Arrify remains
the supplying service. Conversion is bounded and cached. Channel images are
instance data and are not bundled in the public source. Missing images use the
Arrify service tile; song artwork continues to use the track's own cover.

Save each section. Add the **Sonos ID** from the test controller to Service
Deployment Settings, save, then use Service Configuration **Refresh** and **Send**.
Allow up to ten minutes for activation. The service is visible only to the
selected test controllers. Keep the integration in Sandbox until acceptance is
complete; do not convert an unqualified draft to Production.

## Account and queue ownership

New browser link codes fit Sonos's 32-character limit. Hidden device proofs,
access credentials and refresh credentials remain separate. In-flight codes from
the earlier version can complete within their original seven-minute expiry.
SOAP retry/failure details use the Sonos namespace; fault diagnostics log only
the allowlisted operation, fault code and internal reason, without credentials
or browser-link URLs.
Startup diagnostics also distinguish newly issued credentials from a repeated
player request. They record the response status, a bounded client category and,
when supplied in a recognized callback, only the numeric service ID. Raw headers,
callbacks, household IDs and tokens are excluded. Client categories are diagnostic
hints and never affect authorization. Pending polling and successful browsing
remain quiet. Browser consent alone does not establish successful Sonos setup;
the user must return to Sonos to finish adding the account.
For successful startup calls, an additional diagnostic is emitted only after the
HTTP response write completes; socket failures use fixed error labels without
exception text or payloads. This confirms the local response write completed,
not that the Sonos app received or accepted it. Account-added notifications are
acknowledged with the WSDL's empty response. These optional, credential-free
notifications do not grant access, mark an account installed or count listening.

The browser signs into this Arrify instance and obtains explicit consent. The
hidden device proof stays with the requesting Sonos player. Access tokens are bound to that household and Arrify account and expire after
one hour. The separately stored refresh credential keeps the household linked
until explicit session revocation or an account security action. It has no
inactivity or calendar cutoff. Automatic refresh must work after long absences,
browser logout, server restarts and credential propagation between controllers
and players. Password changes, account freeze and session revocation still
invalidate linked media.

Ordinary HTTP bearer authentication failures return HTTP 401, including tokens
pruned after a different player refreshed. Sonos calls `refreshAuthToken` with
its private key, then retries the resource request once. SOAP credentials retain
the `TokenRefreshRequired` flow with replacement credentials in the fault detail.
A failed private-key refresh returns `Client.AuthTokenExpired` to request manual
reauthorization. SOAP requests whose old access rows were pruned can still use
their household-bound private key to obtain `TokenRefreshRequired`; an invalid
private key remains a terminal SOAP fault even when a bearer header is present.

Tests exercise concurrent controller/player refresh, lost replies across a token
window boundary, database close/reopen, actual freeze/unfreeze and password reset,
and renewal/retry across Browse and all four Cloud Queue endpoints. Retrying
resource requests preserves occurrences and deduplicates usage reports. These
checks do not establish physical Sonos app acceptance.

An irrecoverable link requires manual
authorization. Transient resource failures must not be misreported as revoked
credentials.

Existing links that are still valid migrate to the durable policy on service
startup. Already expired links and deleted anchors are never restored. The
existing non-null expiry columns represent a durable link with the year-9999
timestamp; ordinary account login cleanup therefore preserves the Sonos anchor.
The link retains the same account/family and stable user identity, so renewal
does not create another Sonos account registration.

Protocol acceptance must exercise repeated expiry/refresh/retry, a controller
using stale credentials after another player refreshed, more than a year of
inactivity, browser session cleanup, restart, and explicit revocation. On the
registered service, verify browse and Next recover without restarting Sonos or
creating a second account. A Next error after an observed track advance must
be investigated without blindly replaying Next.

Main and demo instances have separate accounts, content IDs, tokens and queues.
Use separate configurations and relink when testing another origin. This service
does not merge libraries, forward a household token to another server, or create
a publisher-funded relay for independent installations.

Sonos owns finite playlist and album queues. Generated channels keep durable
bounded windows with unique occurrence IDs, retain previous items, and expand
when Sonos requests more. Prefetch retries do not advance the cursor. Media URLs
stay stable across seek and coordinator changes, renew on authenticated requests,
support HEAD/ranges, and check live revocation while streaming. Browsing and
media downloads do not count as listening.

Sonos can reuse one playback ID when switching channels. A versionless context
request prepares a durable load ticket and reserves its exact start; an explicit
`reason=load` request with an empty item ID consumes that ticket once. Returning
from a different active channel reserves a fresh start through the existing
Arrify picker in the same durable queue, without pruning previous occurrences.
An initial HTTP channel context request allows up to three seconds of bounded
worker waiting for that recording's duration before returning HTTP 503 with
`Retry-After: 5`. User-initiated starts can fail immediately rather than retry;
the documented background retry behavior is not an initial-start guarantee.
The same reserved occurrence is retained throughout preparation, which does
not change the active queue or listening
history. Scoped Alexa programmes retain their separate first-song readiness gate
and original admission deadline. Retried context/window requests reuse their saved start, while
refresh, resume and nonempty-item requests preserve their occurrence. A repeat
selection of the already active channel remains conservative because Sonos does
not supply a distinct operation ID. Delayed paired versionless requests cannot
be distinguished from a new user selection. No elapsed-time heuristic resets a
queue, and earlier retained occurrences remain valid.

Radio windows include durations already committed to the current-file metadata
cache. A bounded asynchronous worker prepares the selected recording and
lookahead outside account transactions. Windows publish only a contiguous set
with known durations; cold edges return the documented retry response without
skipping reservations or declaring the channel finished. Removed recordings
remain tombstones. Duration changes update queue versions so a receiver can
refresh its timeline. Track metadata also links artist/album objects and permits Sonos's own
Favorites, without advertising service-side ratings or playlist editing.

Usage receipts are asynchronous and can arrive after a source change. They are
stored separately from current-playback monitoring, controls and listening
history. A receipt or HTTP request must not make EdgeWatch report an active
speaker; current status requires an authorized receiver/session signal.

## Qualification gates

The selected-window duration worker prepares technical-cache entries directly
from audio content, without unrelated source-quality reads. This includes
MP3 audio stored under a `.m4a` suffix. Recovery checks the file and catalog
revision before updating the existing cache; valid durations are retained.
It never fabricates a duration or skips the reserved radio occurrence. File
reads remain outside request/account/catalog locks, with the existing bounded
background wait, deduplication and failure backoff. Initial HTTP context
preparation reuses that worker for at most four waits within a three-second
deadline, then revalidates the account and exact load before publication. It
does not repeat any receiver command. One additional current-item reader can
bypass an already-running background read, sharing the same 16-job cap. Both
readers drain before shutdown. Duration deferrals, successful recoveries and
slow preparation queue/read times are logged without credentials or media URLs.

Protocol tests cover linking, refresh, revocation, household/account fences,
private playlist visibility, album order, metadata, bounded paging, native media
ranges, stable seek URIs, delayed reporting and more than two channel items.
Responses must also validate against the official Sonos WSDL.

Before release, verify real registered-service browsing, linking, native metadata,
title/artist/album/art/timeline in the Sonos app and Apple remote controls,
multi-track playback, playlist endings, channels, Next/Previous/Seek/Pause/Resume,
source takeover, coordinator/group changes, server restart and token renewal.
Then qualify the spoken Alexa and routine paths against the same native sessions.
An isolated SOAP queue probe or successful audio GET does not satisfy these gates.

Sources: [Sandbox testing](https://docs.sonos.com/docs/test-your-service),
[browser linking](https://docs.sonos.com/docs/add-browser-authentication),
[token refresh](https://docs.sonos.com/docs/use-authentication-tokens),
[stable media URIs](https://docs.sonos.com/docs/getmediauri),
[programmed radio](https://docs.sonos.com/docs/add-programmed-radio),
[reporting](https://docs.sonos.com/docs/add-reporting),
[capabilities](https://docs.sonos.com/docs/add-capabilities),
[logos](https://docs.sonos.com/docs/add-logos).

### Finite Alexa-originated Cloud Queues

Scoped `alexa-program` containers may now resolve an immutable finite song,
album, artist or playlist selection in addition to a channel. Finite selections
are private to the original Alexa/native account families and household. They
retain all occurrences (up to 10,000), return an explicit end and use bounded
metadata windows. Context/version reads cannot advance a finite selection.
Initial loads retain the existing bounded readiness and idempotent receipt
protocol. Removed recordings remain occurrence tombstones.

Finite context enables the documented shuffle, repeat and repeat-one policies;
channels explicitly disable these finite modes. Both use the existing metadata,
authorization, reporting and refresh protocol. Native queue editing is not
implemented. Renderer mode support and visible UI behavior require physical
acceptance in addition to protocol testing.

The change uses existing tables and additive JSON fields. Older images retain
account/database compatibility but cannot resolve new finite scoped selections;
an image rollback can interrupt those sessions. Preserve the current database
and credentials. Never restore an old database to remove newer handoff records.

Alexa-origin programmes include ` · via Alexa` in the playlist/station name.
Track titles retain the recording's title, without duplicating that attribution.
This applies to finite songs, artists, albums and playlists as well as channels.
Canonical metadata, object IDs, occurrence IDs and direct Sonos playback are
unchanged. A queue-scoped presentation revision refreshes previously cached
track titles without replacing or reordering playback. Sonos may show different
source fields on different app surfaces.

### Native queue playback in the monitoring feed

Sonos can replace a queued track's signed artwork URL with a relative
`/getaa?s=1&u=<current-track-reference>` URL. That proxy reference is not an
access credential. For this exact form, the read-only observer separately
verifies the receiver's physical household and current Arrify service endpoint,
then requires a unique previously authenticated account receipt matching the
service/account serial and an existing artwork grant for that account and track.
The fresh receiver state and current track must agree across both position reads.
Missing or ambiguous receipts, another server/household, revoked families,
changed account bindings, missing grants and expired observations remain excluded.

This fallback supplies monitoring attribution only. It creates no receipts,
fetches no artwork/audio, sends no transport controls and cannot satisfy the
signed-media proof used to establish a new native handoff. A stopped receiver
is omitted even when its queue retains the last track's metadata.
