# Native Alexa Music development

The native Music Skill adapter is opt-in development infrastructure. The public
custom skill continues to use its existing HTTPS endpoint. This is not a native
music-provider publication, a Sonos content service, or a cross-platform hardware
qualification.

The Lambda function only authenticates and forwards Music Skill requests to the
operator's fixed Arrify server. That server retains accounts, catalog
resolution, queues, artwork and audio. A deployment needs Northern Virginia,
a dedicated relay secret, and an invocation permission pinned to the exact native
skill ID. There is no public function URL or music hosting in AWS.

## Hosting and independent installations

Amazon requires `music.endpoint.uri` to be a Lambda ARN for its native Music
Skill API. This does not require moving Arrify into AWS. The adapter is only a
small request relay; accounts, search, queues, artwork and audio stay on the
operator's existing compute. Speakers fetch media directly from that server.
The existing custom skill supports an HTTPS endpoint without Lambda.

Basic Alexa remains included through the existing HTTPS custom-skill integration;
it does not depend on AWS or the optional native adapter. For native Music, each
independent self-hosted operator supplies their own Alexa Music skill, AWS account
and relay, pointing at their own Arrify HTTPS endpoint. The adapter source and
CloudFormation renderer ship with Arrify so operators can deploy them in their
own accounts. This project does not provision a shared native provider funded by the
original developer's AWS account. The adapter and server reject token envelopes
for unapproved server origins. By default only the configured server is approved.
An operator can explicitly add its own main/demo servers; requests then use the
selected server's scoped account token. The envelope alone does not grant access,
and the relay secret is never forwarded to another server.

The current native provider remains a development-only integration for its
operator's authorized test account. Publishing one skill for everybody would
require a separately funded shared backend and an explicit distribution plan.
Do not publish a native provider backed by a personal AWS account as a free
shared service. The existing live custom skill is separate from this native
rollout.

## Implemented protocol

`Alexa.Media.Search.GetPlayableContent`, `Alexa.Media.Playback.Initiate`,
`Alexa.Audio.PlayQueue.GetNextItem`, `GetPreviousItem`, and
`Alexa.Media.PlayQueue.GetItem` and `GetView` are implemented. Refreshed item and
queue-view responses use the documented `Alexa.Audio.PlayQueue` namespace.
`GetItem` accepts the documented `targetItemReference` wrapper.
`GetView` accepts the documented `currentItemReference` wrapper and returns the
current occurrence followed by at most nine upcoming occurrences. Opening or
refreshing the view preserves occurrence IDs, queue order and listening history.
Unsupported shuffle/loop controls are omitted. Queue initiation includes the
required queue `rules` object with feedback unsupported.

Each selection belongs to a linked family. Every queue occurrence has its own
stable ID, including repeated tracks. Retried requests retain the same occurrence;
prefetch does not advance listening history. Finite playlists end explicitly.
Channels extend a bounded window and retain a limited history for Previous.
Revocation, freeze, account deletion and session closure invalidate media grants.
Audio/artwork grants are separate from custom Alexa and native phone credentials.

Title, artist, album and artwork are supplied for each native item. Duration is
included only when confirmed in library metadata. Expired audio links can be
refreshed without changing the queue occurrence. Existing bounded audio rendering,
HEAD and byte-range behavior are reused.

Native music search uses approved entity mappings. No catalog is uploaded, no
personal playlist names are enumerated to Amazon, and no private library is
implicitly made a global voice catalog. Amazon catalog ingestion and tenant-aware
voice modeling remain release dependencies.

## Server configuration

In the existing private Alexa configuration, add `music_enabled: true`. An
optional `music_catalog_file` names a private JSON mapping, for example:

```json
{
  "approved-track-entity": {"kind": "song", "query": "Song title", "artist": "Artist name"},
  "approved-channel-entity": {"kind": "channel", "query": "Channel name"}
}
```

The identifiers must match the approved Amazon catalog. This local mapping does
not train Alexa. Supported kinds are `song`, `artist`, `album`, `playlist` and
`channel`. A publisher also sets `music_relay_secret_file` to a private file
containing a dedicated 43–128 character URL-safe secret, distinct from the OAuth
broker secret. Invalid optional music configuration leaves the custom skill
enabled and disables the native endpoints.

The operator's fixed endpoint is `POST /api/v1/alexa/music`; it requires a valid
single-use relay signature with a short clock window. The local
`POST /api/v1/alexa/music/playback` endpoint requires the owning server's scoped
OAuth access token. Relay secrets belong only to that server and its adapter.

For two operator-owned servers, add the secondary HTTPS origin to
`music_allowed_servers` on the gateway server:

```json
{"music_allowed_servers": ["https://demo.example.com"]}
```

Supply the same additional origins as a JSON list in the deployment template's
`AllowedServerOrigins` parameter. The configured gateway origin is always
included. Wildcards, private IPs, HTTP URLs and URL paths are rejected. The
secondary server enables its native backend and validates its own user tokens;
accounts, queues and media remain on the server selected during account linking.
This allows an operator's main/demo pair without funding independent installs.

Render the reviewable AWS template with:

```sh
python3 tools/alexa_music_lambda.py --standby --output /private/path/native-music-stack.json
```

The standalone function source is `app/alexa_music_adapter.py`; the rendered
template embeds it as `index.handler`, with no third-party Python dependencies.
Creating an AWS account, skill and deployment is optional for basic Alexa users.
The template contains no built-in developer account, skill ID or server hostname.
Operators supply their own values during deployment and keep the relay secret
private. Do not publish credentials or share a populated deployment parameter file.

Use `--existing-account-budget` when an account/organization budget is already
configured. The template uses a 128 MB on-demand function, bounded concurrency,
short timeout, seven-day logs, a skill-pinned invocation policy and a log-only
execution role. Budget alerts account for applied credits. They are not a hard
spending cap. `--standby` sets concurrency to zero, so the function cannot execute
while its settings are being prepared. Omitting that flag reserves two concurrent
executions; this is an execution limit, not provisioned concurrency or a monthly
compute reservation.

Check the account's concurrency quota before enabling the adapter. A newly created
AWS account can have a quota of ten with a minimum of ten unreserved executions,
so reserving two is rejected. A private live API qualification confirmed zero
concurrency is accepted and the budget stop role can set it. Keep such an
installation in standby until a suitable quota is available; do not silently
request a large quota or remove the execution limit to get deployment working.

## Remaining release gates

Native shuffle/loop/repeat, playback reporting, resume semantics,
catalog ingestion and native Sonos content/household authorization still need
implementation and qualification. Unimplemented controls are not advertised.
Do not publish this provider or replace the working custom skill based on the
protocol tests. Amazon's required search/initiate latency needs measurement
through the actual Lambda-to-publisher route.

Office receiver tests with an isolated native Sonos queue demonstrated natural
progression and complete receiver metadata, including duration, for 12 generated
items. This device SOAP experiment did not exercise the Music Skill API or a
registered Sonos content service, and does not prove the Sonos or iPhone UI.

References: [Music Skill build requirements](https://developer.amazon.com/en-US/docs/alexa/music-skills/steps-to-create-a-music-skill.html),
[queue item refresh](https://developer.amazon.com/en-US/docs/alexa/device-apis/alexa-media-playqueue.html),
[queue rules](https://developer.amazon.com/en-US/docs/alexa/music-skills/api-components-reference.html#queuerules),
[queue progression](https://developer.amazon.com/en-US/docs/alexa/device-apis/alexa-audio-playqueue.html),
[catalog ingestion](https://developer.amazon.com/en-US/docs/alexa/music-skills/upload-catalogs.html).
