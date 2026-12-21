# Alexa integration

The first version is a custom Alexa AudioPlayer skill named **Arrify**.
Users link their own public HTTPS Arrify server, sign in on that server, and
request songs, artists, albums, personal or accessible shared playlists, and channels.
Its queue is independent of the iPhone, iPad and web playback queue.

The skill uses Arrify's own HTTPS endpoint. Choose **Other → Custom → Provision
your own → Start from Scratch** in Amazon's creation wizard. No Lambda ARN or
AWS account is needed for this version. Amazon stopped accepting new Alexa-hosted
skills on December 8, 2026; the existing web service is the hosting option here.

## Account and trust boundaries

The publisher must create an Amazon Developer account, accept Amazon's agreement,
create the skill, authorize publishing access and complete Amazon certification.
This work must not claim publication or physical Echo qualification before those
steps actually succeed. Native default-music-provider integration is a separate
Amazon program; it is not claimed by this custom skill.

Account linking uses the authorization-code grant with mandatory S256 PKCE. The
central linking page selects a server; login and consent happen on that server.
The fixed publisher token endpoint unwraps the selected server's single-use code
and forwards the PKCE exchange. It authenticates Amazon's OAuth client before
forwarding and never forwards the publisher client secret to personal servers.
Access/refresh token envelopes carry the public server origin and its opaque
credential; they do not confer authority without that server validating the
credential. Never log token envelopes, authorization headers or grant URLs.

All personal-server requests resolve DNS once, reject private/non-global results,
connect to a checked address with hostname/SNI certificate verification, refuse
redirects and bound request/response sizes and timeouts. Echo stream URLs use
public HTTPS on port 443. Local-only servers need a separately secured public
HTTPS route before they can work with Amazon AudioPlayer.

OAuth access tokens are Alexa-only and cannot authenticate to native/admin APIs.
An Alexa refresh anchor appears in existing device sessions as **Alexa**. Existing
device revocation, account freeze, password recovery and deletion revoke it.
Refresh credentials are stored as digests and expire after 30 days of inactivity;
hourly access tokens expire after one hour. Codes are single-use and expire after
five minutes. Stream grants are scoped to one account, family, device, queue item,
track and expiry, and recheck revocation while transmitting.

## Voice and playback behavior

The skill is **Arrify (said like R. F. I.)**. Direct commands include:

- “Alexa, ask R. F. I. to play my playlist Road Trip.”
- “Alexa, ask R. F. I. to play the song Gravity by John Mayer.”
- “Alexa, ask R. F. I. to play music by John Mayer.”
- “Alexa, ask R. F. I. to play the album Continuum.”
- “Alexa, ask R. F. I. to tune in to The Spectrum.”

Replace the example names with music available to the linked account. For a
routine's Custom text action, omit the wake word: **`ask r. f. i. to tune in to
The Spectrum`** or **`ask r. f. i. to play my playlist Rain`**. The listener
confirmed the typed Spectrum command worked after skill version 3 went live;
the Rain playlist routine was also reported working.

If Alexa does not recognize a direct request, say **“Alexa, open R. F. I.
skill”**, wait for the prompt, then make the music request. Alexa+ has sometimes
routed complete playback requests to a different skill even when launch and the
in-session request both succeed. The final word “skill” disambiguates the custom
launch in Amazon's simulator; “Alexa, ask R. F. I. for help” is another entry
phrase. The display name remains Arrify.

For channels, say **“play channel The Spectrum”**, **“play channel 80s on 8”**,
or **“tune in to The Bridge”** after opening the skill. “Station” can also be
used instead of “channel”. Spoken names such as “eighties on eight” and
“first wave” resolve to their channel names. The available channel list follows
the linked account's saved channel choices, including hidden and preparing
channels. Preparing or empty channels return a retry message.

Channels use the app's existing weighted radio rotation and keep reserving the
next song as playback advances. Reservations read committed membership without
waiting for catalog publication, retain an ordered Previous history, and fence
duplicate/stale events. Their rolling history is bounded for overnight use.
Shuffle and loop commands preserve the existing channel reservation because
channels already mix songs continuously. Alexa's channel queue is independent
of the phone, iPad and web queues.

Pause, resume, next, previous, start over, shuffle and repeat/loop commands are
implemented. Physical qualification must cover playback controls and automatic
track transitions on each required device before publication. Record listener
observations separately from automated protocol checks.

Playlist requests preserve order unless shuffle is requested. Ambiguous names
prompt for a clearer request rather than choosing another account's private
playlist. PlaybackNearlyFinished queues the following item; PlaybackStarted
commits the transition. Duplicate/stale events must not skip or replay tracks.

Music requests use free-form query slots, preserving private library names as
spoken. Amazon's music entity slots can replace a title with a normalized
catalog entity, including a different artist's recording. Keep the full song
query and resolve its artist suffix against the linked server's own library.
Qualify both intent selection and captured slot values using Amazon's profiler,
then test complete invocations and playback on a real Echo.

The display name is **Arrify**. The registered invocation is **`r. f. i.`**, matching
the actual Alexa voice transcript of **ar-if-eye**. This registration fixed
physical Sonos launch; it is not an additional alias. Spoken responses use an
SSML substitution for the brand name while escaping library text. A standard
custom skill exposes one invocation name; extra name-free launch phrases have
separate Amazon eligibility requirements. Test alternate spellings as recognition
variants, rather than claiming they are registered aliases.

## Server configuration

The feature is disabled by default. Set `ARRIFY_ALEXA_CONFIG` to a regular JSON
file readable only by the Arrify service account (mode `0600`). Personal servers
use the public client ID and exact redirects from `alexa/publisher-public.json`:

```json
{
  "enabled": true,
  "client_id": "arrify-alexa-v1",
  "redirect_uris": [
    "https://layla.amazon.com/api/skill/link/M1PYF66PJ37CJG",
    "https://pitangui.amazon.com/api/skill/link/M1PYF66PJ37CJG",
    "https://alexa.amazon.co.jp/api/skill/link/M1PYF66PJ37CJG"
  ]
}
```

The publisher alone also supplies `skill_id` and `broker_secret_file`. The latter
points to a separate `0600` file containing a random 43–128 character base64url
secret. Never distribute that secret to personal servers. The configured public
origin must be a public HTTPS hostname on port 443. Integration requests require
TLS, or HTTPS forwarding headers from the existing explicitly trusted proxy.
All Amazon webhook requests require the documented SHA-256 signature, trusted
certificate chain, current timestamp and the configured skill ID.

### Optional Sonos playback reporting

Alexa/Sonos queues are independent of native playback. An open HTTP audio
transfer is not a listening heartbeat: the speaker can continue playing buffered
audio after it closes the transfer. Do not infer an entire-file download or a
stopped speaker from `active_streams` alone.

For an Arrify server on the same LAN as Sonos, an administrator can add this
optional block to its private Alexa configuration:

```json
"sonos_players": [{"address": "192.168.1.50", "name": "Bedroom"}]
```

After deployment, the EdgeWatch feed can query those players' read-only transport
and position status. Configure at most four fixed RFC1918 IPv4 addresses; port
1400 and the two status actions are fixed. No discovery or player controls are
used. Each player has a 1.5 second overall network deadline and a bounded XML
response. Polls are cached for five seconds and observations expire after twenty
seconds; a failed refresh removes that player's entry. Invalid optional observer
configuration leaves Alexa playback enabled.

Only a playing or paused URI from this exact Arrify origin with a verified Alexa
audio grant and current authorized queue item is reported. Buffered playback can
outlive the URL's initial expiry, but account revocation and item replacement are
checked on every feed read. Signed URLs are never exported or retained in the
observation cache. This reports actual Sonos status without modifying Alexa
callback state, native ownership, listening history or playback queues.

### Optional Sonos queue continuity

The separate experimental `"sonos_owned_queues": true` option uses account-owned,
non-default Sonos queues for the first track and subsequent metadata. It implies
coordinator discovery and replaces the next-URI compatibility controller. See
[owned queue behavior and qualification](alexa-sonos-owned-queues.md) before
enabling it. It remains off by default pending actual spoken-path acceptance.

For name-independent coverage on the server's LAN, use:

```json
"sonos_discovery": true,
"sonos_continuity": true
```

No room name or IP list is required in this mode. Read-only SSDP discovery finds
Sonos players, verifies their device description and reads household topology.
Only the current coordinator of each group is observed. Names are display labels;
renaming a room does not select or authorize playback. Topology refreshes every
30 seconds and expires after 90 seconds without a successful refresh. Up to 32
groups are supported, with four concurrent observation workers and a shared
three-second observation deadline. Optional `sonos_players` entries act as
discovery seeds when multicast is unavailable. Keep discovery disabled to retain
an explicit player allowlist instead.

Multicast must reach the speaker LAN for zero-seed discovery. Some Docker bridge
networks block SSDP responses; the primary deployment exhibited this behavior.
A single reachable household seed still discovers all of its rooms and groups.
This networking limitation is another reason the native public integration must
use authorized Sonos household discovery rather than depend on a server's LAN.

Discovery never starts playback. A handoff still requires this server's signed
current item, a valid linked account, an unambiguous destination and fresh finish
evidence. Discovery does not extend control to other sources or users' queues.
This is a LAN compatibility path; an internet-hosted server cannot discover a
customer's private network. A native Sonos service is needed for that experience.

Local continuity handoffs include parser-confirmed track duration in native
metadata when available. One bounded metadata worker reads only authorized queue
occurrences, and controls wait at most 150 ms for it. A delayed result refreshes
the upcoming item's metadata without advancing the queue or recording listening.
Source and account authorization are checked again after metadata work. Missing
or invalid duration is omitted. This does not change the first AudioPlayer track's
handoff eligibility, establish the Sonos app's Now Playing display, or supply a
registered-service provider badge.

Some Sonos Alexa renderers acknowledge track completion but do not fetch the
next `AudioPlayer.ENQUEUE` item. This differs from an Echo playing through its
own speaker or a Bluetooth/line-out connection. A preferred Sonos output can
also report a different renderer device ID from the voice request. Queue lookup
therefore uses an exact, live item within the same linked family.

For a server on the Sonos LAN, an administrator can separately opt into local
handoffs by adding `"sonos_continuity": true` alongside `sonos_players` in its
private Alexa configuration. Reporting alone remains read-only and does not
enable controls. This fallback uses only those configured players, fixed port
1400, bounded SOAP messages and deadlines. It does not discover or control
arbitrary devices supplied in a voice request.

The first local handoff requires a fresh finished event, a stopped/paused Sonos,
and an exact signed current URI. If standard Alexa queuing succeeds, no takeover
occurs. After takeover, Sonos's next-URI slot advances audio, and authenticated
URI observations update the existing queue and history. Voice controls use that
actual item and offset. Pauses, replaced sources, ambiguous grouped renderers,
revocation and stale callbacks cannot start a takeover. Upcoming links refresh
periodically for long tracks. Unconfigured and remote-only servers retain
standard Alexa queuing. Qualify grouping and every advertised hardware path
separately; local continuity does not establish universal Sonos/Alexa support.

Local handoff metadata includes title, artist, album, artwork and known duration.
The initial Alexa-owned item can still show generic metadata before a local
handoff. Complete Alexa screen metadata alone does not qualify Sonos or iOS
remote Control Center. See the [speaker experience audit](speaker-experience-20261219.md)
for the native integration design, hardware evidence and remaining requirements.

A SOAP timeout can occur after Sonos has applied a control. Route eligibility is
therefore persisted before the first local transfer, while only an authenticated
playing URI advances the queue. A lost reply must not strand a playing second
song, replay an AudioPlayer directive, or cause an automatic Play retry. An
unconfirmed voice control performs a read-only confirmation with a shared
750 ms deadline. Only the expected, authorized signed item in the requested
transport state confirms success. If Play was transmitted but its HTTP reply
was lost, the response can instead say **Playback requested** while Sonos is
starting or status is temporarily unavailable. This acknowledges transmission,
not physical playback. A changed source, revocation, or a definite connection or
SOAP failure retains the warning. Starting audio does not appear in observed
listening sessions or history until an authenticated PLAYING observation.
An unavailable preflight reports that the speaker is busy and keeps the route;
it never sends a duplicate AudioPlayer fallback. A paused or stopped renderer
stays that way until an explicit control or the normal player transition.

The protected EdgeWatch `now-playing` response also has an additive
`alexa_activity` array. It reports each linked queue's opaque `activity_id`,
`user_id`, `selection_kind`, `selection_label`, `control_count`, `last_control`,
`last_control_at`, `last_event` and `last_event_at`. Controls are authenticated
playback commands, not a count of all webhook or media HTTP requests. Cached
request retries do not increment the count. Activity is retained for at most
24 hours in this feed, capped at 64 queues, and removed after revocation. It is
separate from `sessions`: a requested song is not proof that audio is playing.
Consumers must use independently observed sessions for current listening and
must not merge a user's simultaneous native and Alexa sessions by username.

See [speaker compatibility](speakers.md) for platform paths and qualification
limits.

## Developer console and publication

### Channel actions in routines

The `PlayChannel` version 1 custom task accepts one channel name (1–100
characters). After Amazon publishes the task, users can choose **Add action >
Skills > Your Skills > Arrify > Play channel**, enter a name such as **The
Spectrum**, and select the Alexa device for the routine. An Echo Show using a
preferred Sonos speaker remains an Echo-to-Sonos route; the output speaker is
not the device interpreting the routine action.

This task starts the ordinary linked account's continuous channel queue. It
uses the same request deduplication, media grants, revocation and source fences
as a spoken channel request. The default **Open Arrify** action still opens
the welcome prompt and does not pick a channel. A typed custom action is a
separate Alexa invocation path and can fail before contacting Arrify.

The generated skill package includes both the task registration and its
definition. Import the full package to deploy tasks; updating only the voice
interaction model does not register them. Tasks require Amazon certification
and publication before appearing for all users. The development account can
test them before publication.

Long-form task playback returns `AudioPlayer.Play` without a simultaneous
`Tasks.CompleteTask` or an explicit `shouldEndSession`, following Amazon's
audio-task sample. When an existing
opted-in Sonos route handles the command locally, the reply instead completes
the task, with an error status if speaker control remains unconfirmed.

See [Amazon's routine task integration](https://developer.amazon.com/en-US/docs/alexa/custom-skills/integrate-custom-task-with-alexa-routines.html)
and [Amazon's audio task sample](https://github.com/alexa-labs/skill-sample-nodejs-task-buddy).

### Package and account linking

Generate the development package with:

```sh
python3 tools/alexa_package.py --output /private/alexa-development
```

Import `skill-package/interactionModels/custom/en-US.json` into the Custom
interaction model's JSON editor, save and build. Enable **AudioPlayer** under
Interfaces. Set the HTTPS Endpoint to
`https://arrify.robnets.com/api/v1/alexa/skill`, using a trusted public certificate.

Account linking uses the authorization URL `https://arrify.robnets.com/alexa/link`
and token URL `https://arrify.robnets.com/api/v1/alexa/broker/token`. Select
authorization code, enable PKCE S256, use client ID `arrify-alexa-v1`, HTTP Basic
client authentication, scope `music:play` and a 3600 second token lifetime. The
publisher secret must match its private server configuration. Leave app-to-app
and voice linking disabled for this version. Users may enable the skill without
linking to hear help; playback asks them to link first.

For certification on the separate demo server, include `arrify-demo.robnets.com`
in the account-linking **Domain List**. The private package generator includes the
review server's hostname automatically. Pages load their scripts, styles, images
and APIs from their own origin. Test server-to-server navigation inside the real
Alexa app as well as in a browser before claiming support for additional server
domains; Amazon documents domain-list requirements for external login content.

Before certification, create a dedicated review account with generated or
otherwise licensed test audio and a playlist named **Review Mix**. Supply its
server, username and password in a `0600` JSON file. Regenerate the package with
`--review-account-file` and optionally `--publisher-secret-file`; private output
must be outside the repository. Only the private manifest contains review login
instructions. Do not submit the development placeholder instructions.

Qualify the real Amazon model build, account linking and playback on a supported
Alexa device, including Sonos One when advertising Sonos support, before
submission. Synthetic signed-request tests do not prove Amazon has
accepted the configuration. Submit through the owning Amazon developer account;
publication depends on Amazon certification. An owner-authorized ASK CLI profile
or console access is needed to change and submit that draft.

## Primary guidance

- [Amazon AudioPlayer](https://developer.amazon.com/en-US/docs/alexa/custom-skills/use-long-form-audio.html)
- [AudioPlayer events and directives](https://developer.amazon.com/en-US/docs/alexa/custom-skills/audioplayer-interface-reference.html)
- [Account linking with PKCE](https://developer.amazon.com/docs/alexaplus/account-linking/configure-authorization-code-grant)
- [Account-linking requirements](https://developer.amazon.com/docs/alexaplus/account-linking/requirements-account-linking)
- [Music-provider program](https://developer.amazon.com/en-US/docs/alexa/music-skills/understand-the-music-skill-api.html)
- [Host a Custom Skill as a Web Service](https://developer.amazon.com/en-US/docs/alexa/custom-skills/host-a-custom-skill-as-a-web-service.html)
- [Deprecated Alexa features](https://www.developer.amazon.com/en-US/docs/alexa/ask-overviews/deprecated-features.html)
- [Apple Music commands](https://support.apple.com/en-us/119922)
- [Spotify Alexa commands](https://community.spotify.com/forum/en/kb/articles/940-how-to-play-music-with-alexa)

Deployment, account-linking configuration and certification assets are generated
from the tested skill package; client secrets belong only in private configuration.
The integration stays disabled until its publisher/client configuration is installed.

### Native Sonos handoff for finite music

With the existing opted-in native Sonos handoff enabled and an authenticated
account/household receipt available, a fresh custom-skill Play for a song,
artist, album or playlist can now use the same native source as a channel.
The custom skill still sends its initial AudioPlayer response; the server must
observe that exact item actually playing on the verified receiver before it
can spend the one-use handoff permission. Missing proof preserves ordinary
Alexa playback. Restart, polling, stale Started events and ambiguous control
replies never authorize a fresh takeover or a retransmission.

A finite handoff snapshots the already-authorized Alexa selection, including
its original order, initial shuffle intent and any repeated recordings. An
initially shuffled selection starts on the exact already-selected occurrence
in the original order, with renderer shuffle enabled; disabling shuffle
therefore restores natural ordering. Ordered starts clear a previous repeat
or shuffle mode. Initial mode writes also consume a durable one-use intent. Each occurrence has a
different stable ID. Finite windows end explicitly; stations continue extending.
The original track and observed position are used for the initial native load.
Track title, artist, album, artwork and confirmed duration travel in the native
Cloud Queue metadata. Existing account and household security checks apply to
every request. Both the originating Alexa family and native Sonos family must
remain valid.

Alexa Next, Previous, Pause, Resume, Stop and Start Over control the verified
native source after takeover. Finite shuffle and loop commands read the actual
renderer mode, preserve the other mode, consume a durable intent before sending
SetPlayMode, and confirm by observation. The Sonos player owns these modes;
Arrify does not also shuffle or loop a separate Alexa queue. Channels disable
finite shuffle/repeat policies. Unknown modes or a changed source fail closed.
The existing Alexa `repeat` action restarts the current song; `loop_on/off`
controls queue repetition. Sonos-app seeking and repeat-one are permitted by
finite playback policies, subject to actual renderer/UI qualification.

Queue visibility and controls depend on the Sonos app and renderer. This change
supplies finite Cloud Queue windows and skip-to-item policy; it does not add
Sonos queue-editing APIs or claim that every app exposes an editable queue for
this source. Arrify's personal-playlist editor still prevents duplicate track
entries; the playback path preserves repeats already present in a resolved
collection. Metadata/software tests do not establish physical UI acceptance.

This path is independent of the native Alexa Music Lambda relay. It requires
no AWS deployment, native-provider speech routing or uploaded Amazon catalog.
