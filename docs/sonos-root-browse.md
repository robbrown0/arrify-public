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

Sources:

- [Add root browse](https://docs.sonos.com/docs/add-root-browse)
- [Browse API object model](https://docs.sonos.com/docs/browse-api-object-model)
- [Configure display types](https://docs.sonos.com/docs/configure-display-types)
- [Root browse errors and token refresh](https://docs.sonos.com/docs/root-browse-errors-and-token-refresh)
- [Remove a content service account](https://support.sonos.com/en-gb/article/remove-a-content-service-account-from-sonos)
