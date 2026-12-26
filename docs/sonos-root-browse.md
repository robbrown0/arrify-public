# Sonos browse presentation

Deploy the HTTP token and browse adapters before changing the sandbox portal.

In the Arrify integration on the Sonos developer portal, set:

| Upload block or setting | Value |
| --- | --- |
| Sonos Music API → Browse endpoint URI | `https://arrify.robnets.com/api/v1/sonos/browse` |
| Browse API version | `0.0` |
| Integration Capabilities → Enable Authentication in Request Header | Enabled |
| Browse Options → Container Display → Name | `arrifyGrid` |
| Container Display → Type | Grid |
| Container Display → Item Adornment | Image |
| Item text title | Title |

Save the sandbox configuration. Sonos renders the service header itself. The
root response supplies large rows for Your Library, Channels, Curated Playlists,
and Moods when those collections exist. It uses the same account visibility and
object IDs as SMAPI. It does not invent listening history or recommendations.
The maximum is 100 cards per row. Songs remain a track list; the other library
folders advertise `arrifyGrid` for their child page.

The new REST request uses the existing Sonos access token. Invalid or expired
credentials return HTTP 401, after which Sonos requests `refreshAuthToken` over
SMAPI. The adapter supports both the original SOAP token transport and the HTTP
header transport. When both are supplied, they must authorize the same family
and user; any supplied household must match exactly. Refresh keeps the same
revocable family, stable user ID hash and nickname. It does not add a Sonos music
account or change the user's chosen Sonos nickname.

Repeated Add Account operations create separate registrations in Sonos. Remove
unused registrations through Sonos' Content Services account management; deleting
server-side families does not remove their picker entries. Preserve the working
registration and its favorites during cleanup.

## Search

SMAPI song search shares the published local search index used by Arrify's native
and web players. Apostrophes, parentheses, case and accents are normalized;
existing token/prefix matching and bounded typo tolerance apply. Displayed release
years do not alter canonical titles or search identity. Search requires no external
catalog lookup or media-file read and creates no playback queue or history.

The advertised categories are `all`, `artists`, `albums`, `tracks`, `playlists`
and `stations`. The `all` response mixes those existing content types with stable
combined pagination. Personal/shared playlist access, curated visibility and
selected/hidden stations use the same policies as browse. Artwork grants are
created only for the returned page.

For integrations configured in the Sonos developer portal, verify Search
Capabilities lists the supported category IDs. Enable category **All** with mapped
ID `all` to use Sonos's recommended combined search. Existing individual category
IDs remain supported. Deploy the backend and updated presentation map before
saving or submitting a portal change. Existing account links need not be recreated.

Sources:

- [Add root browse](https://docs.sonos.com/docs/add-root-browse)
- [Browse API object model](https://docs.sonos.com/docs/browse-api-object-model)
- [Configure display types](https://docs.sonos.com/docs/configure-display-types)
- [Root browse errors and token refresh](https://docs.sonos.com/docs/root-browse-errors-and-token-refresh)
- [Remove a content service account](https://support.sonos.com/en-gb/article/remove-a-content-service-account-from-sonos)
- [Sonos search categories and Universal Search](https://docs.sonos.com/docs/add-search)
