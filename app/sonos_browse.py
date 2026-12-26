"""REST root views over the same authenticated SMAPI library objects."""

MAX_ITEMS = 100
DISPLAY_TYPE = 'arrifyGrid'


def _item(row, image=None):
    ident = {'objectId': row['id']}
    program = row.get('itemType') == 'program'
    kind = row.get('itemType')
    kind = kind if kind in ('album', 'artist', 'playlist', 'program') else 'container'
    container = {'name': row['title'], 'type': kind, 'id': dict(ident)}
    image = image or row.get('albumArtURI') or row.get('streamMetadata', {}).get('logo')
    if image:
        container['imageUrl'] = image
    policies = {'canPlay': True if program else bool(row.get('canPlay', False)),
                'canEnumerate': False if program else bool(row.get('canEnumerate', True))}
    for key in ('canAddToFavorites', 'canResume', 'isFavorite', 'isEphemeral'):
        if key in row:
            policies[key] = bool(row[key])
    return {'id': ident, 'content': {'container': container}, 'browsePolicies': policies}


def _view(ident, title, items, *, can_enumerate=True):
    return {'id': {'objectId': ident}, 'displayType': DISPLAY_TYPE,
            'content': {'container': {'name': title, 'type': 'container'}},
            'total': len(items), 'items': items,
            'browsePolicies': {'canPlay': False, 'canEnumerate': can_enumerate, 'canAddToFavorites': False}}


def page(service, user):
    """A bounded root page; selections continue through existing SMAPI paths.

    Authentication belongs to the HTTP adapter. This function neither starts
    playback nor manufactures listening history or personalized suggestions.
    """
    folders = service.browse(user, 'root', count=MAX_ITEMS)['mediaCollection']
    library = [_item(row, service.auth.origin + '/sonos-assets/category-' + row['id'] + '.png?v=browse-v1')
               for row in folders[:MAX_ITEMS]]
    views = [_view('root', 'Your Library', library)]
    channels = service.browse(user, 'channels', count=MAX_ITEMS)['mediaMetadata']
    if channels:
        views.append(_view('channels', 'Channels', [_item(row) for row in channels[:MAX_ITEMS]]))
    curated = service.curated_collections()
    for section, title, ident in (('playlists', 'Curated Playlists', 'playlists'),
                                  ('moods', 'Moods', 'arrify:view:moods')):
        selected = [row for row in curated if row.get('section', 'playlists') == section][:MAX_ITEMS]
        if not selected:
            continue
        entries = service.present_collections(user, [service.curated_entry(user, row) for row in selected])
        # The existing Playlists folder is a valid SMAPI destination. Moods
        # currently has no separate folder; its individual collection IDs do.
        views.append(_view(ident, title, [_item(row) for row in entries], can_enumerate=section != 'moods'))
    return {'id': {'objectId': 'root'}, 'total': len(views), 'views': views}
