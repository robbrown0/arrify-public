#!/usr/bin/env python3
"""Generate public development assets; inject review credentials only privately."""
import argparse
import json
from pathlib import Path
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parent.parent


def model():
    intents = []
    samples = {
        'PlaySongIntent': ('song', 'AMAZON.MusicRecording', [
            'play {song}', 'play the song {song}', 'play a song called {song}', 'listen to {song}']),
        'PlayArtistIntent': ('artist', 'AMAZON.Musician', [
            'play music by {artist}', 'play songs by {artist}', 'play the artist {artist}',
            'listen to music by {artist}']),
        'PlayAlbumIntent': ('album', 'AMAZON.MusicAlbum', [
            'play the album {album}', 'play my album {album}', 'listen to the album {album}']),
        'PlayPlaylistIntent': ('playlist', 'AMAZON.MusicPlaylist', [
            'play my playlist {playlist}', 'play the playlist {playlist}', 'play playlist {playlist}',
            'listen to my playlist {playlist}', 'start my playlist {playlist}']),
        'ShuffleArtistIntent': ('artist', 'AMAZON.Musician', [
            'shuffle music by {artist}', 'shuffle songs by {artist}']),
        'ShuffleAlbumIntent': ('album', 'AMAZON.MusicAlbum', [
            'shuffle the album {album}', 'shuffle my album {album}']),
        'ShufflePlaylistIntent': ('playlist', 'AMAZON.MusicPlaylist', [
            'shuffle my playlist {playlist}', 'shuffle the playlist {playlist}']),
    }
    for name, (slot, slot_type, phrases) in samples.items():
        intents.append({'name': name, 'slots': [{'name': slot, 'type': slot_type}], 'samples': phrases})
    intents.append({'name': 'PlaySongByArtistIntent', 'slots': [
        {'name': 'song', 'type': 'AMAZON.MusicRecording'},
        {'name': 'artist', 'type': 'AMAZON.Musician'}],
        'samples': ['play {song} by {artist}', 'play the song {song} by {artist}',
                    'listen to {song} by {artist}']})
    for name in ['Pause', 'Resume', 'Stop', 'Cancel', 'Next', 'Previous', 'StartOver', 'Repeat',
                 'ShuffleOn', 'ShuffleOff', 'LoopOn', 'LoopOff', 'Help', 'Fallback']:
        intents.append({'name': 'AMAZON.' + name + 'Intent', 'samples': []})
    return {'interactionModel': {'languageModel': {'invocationName': 'arrify', 'intents': intents, 'types': []}}}


def manifest(public):
    origin = public['origin']
    return {'manifest': {
        'manifestVersion': '1.0',
        'publishingInformation': {'locales': {'en-US': {
            'name': 'Arrify',
            'summary': 'Play songs, artists, albums and playlists from your own Arrify server.',
            'description': 'Bring your personal Arrify music library to your Echo. Link your public HTTPS Arrify server and approved account in the Alexa app, then ask Arrify for a song, an artist, an album, or one of your playlists. Pause, resume, skip, shuffle, and repeat using familiar Alexa controls. The skill requires an Arrify server with Alexa enabled and music you have permission to stream. It does not include a commercial music catalog or control the native iPhone/iPad playback queue.',
            'examplePhrases': ['Alexa, ask Arrify to play my playlist Road Trip',
                'Alexa, ask Arrify to play music by John Mayer',
                'Alexa, ask Arrify to play the album Continuum'],
            'keywords': ['music', 'playlists', 'personal library', 'arrify'],
            'smallIconUri': origin + '/alexa-assets/en-US_smallIcon.png',
            'largeIconUri': origin + '/alexa-assets/en-US_largeIcon.png'}},
            'isAvailableWorldwide': True, 'distributionCountries': [], 'category': 'STREAMING_SERVICE',
            'testingInstructions': 'Development package: inject the dedicated review server and test-account credentials from private publisher configuration before certification. Do not submit this development description unchanged.'},
        'apis': {'custom': {'endpoint': {'uri': origin + '/api/v1/alexa/skill', 'sslCertificateType': 'Trusted'},
                            'interfaces': [{'type': 'AUDIO_PLAYER'}]}},
        'privacyAndCompliance': {'allowsPurchases': False, 'usesPersonalInfo': True,
            'isChildDirected': False, 'isExportCompliant': True, 'containsAds': False,
            'locales': {'en-US': {'privacyPolicyUrl': origin + '/privacy'}}}
    }}


def linking(public, secret, domains=()):
    return {'accountLinkingRequest': {'type': 'AUTH_CODE',
        'authorizationUrl': public['origin'] + '/alexa/link',
        'accessTokenUrl': public['origin'] + '/api/v1/alexa/broker/token',
        'clientId': public['client_id'], 'clientSecret': secret,
        'accessTokenScheme': 'HTTP_BASIC', 'scopes': ['music:play'], 'domains': list(domains),
        'defaultTokenExpirationInSeconds': 3600, 'skipOnEnablement': True,
        'voiceForwardAccountLinking': 'DISABLED',
        'pkceConfiguration': {'status': 'ENABLED', 'codeChallengeMethod': 'S256'}}}


def write(path, value, private=False):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2) + '\n')
    if private:
        path.chmod(0o600)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--publisher-secret-file', type=Path)
    parser.add_argument('--review-account-file', type=Path)
    args = parser.parse_args()
    if args.publisher_secret_file or args.review_account_file:
        if args.output.resolve().is_relative_to(ROOT):
            parser.error('Write private publisher assets outside the repository.')
    public = json.loads((ROOT/'alexa/publisher-public.json').read_text())
    development = manifest(public)
    domains = []
    if args.review_account_file:
        if args.review_account_file.stat().st_mode & 0o077:
            parser.error('Review account configuration must be private.')
        review = json.loads(args.review_account_file.read_text())
        if not all(isinstance(review.get(key), str) and review[key] for key in ['server', 'username', 'password']):
            parser.error('Supply server, username and password in the private review file.')
        review_url = urlsplit(review['server'])
        if (review_url.scheme != 'https' or not review_url.hostname or review_url.username
                or review_url.password or review_url.port not in (None, 443)
                or review_url.path not in ('', '/') or review_url.query or review_url.fragment):
            parser.error('The review server must be a public HTTPS origin on port 443.')
        if review_url.hostname != urlsplit(public['origin']).hostname:
            domains.append(review_url.hostname)
        development['manifest']['publishingInformation']['testingInstructions'] = (
            'Link the skill using this dedicated test server and account. Server: '+review['server']+
            '; username: '+review['username']+'; password: '+review['password']+
            '. This account contains generated test audio only. Ask Arrify to play my playlist Review Mix. '
            'Test pause, resume, next, previous, shuffle, artist and album requests. Credentials are for Amazon certification only.')
    args.output.mkdir(parents=True, exist_ok=True)
    if args.publisher_secret_file or args.review_account_file:
        args.output.chmod(0o700)
    write(args.output/'skill-package/interactionModels/custom/en-US.json', model())
    write(args.output/'skill-package/skill.json', development, bool(args.review_account_file))
    if args.publisher_secret_file:
        if args.publisher_secret_file.stat().st_mode & 0o077:
            parser.error('Publisher secret must be private.')
        secret = args.publisher_secret_file.read_text().strip()
        import re
        if not re.fullmatch(r'[A-Za-z0-9_-]{43,128}', secret):
            parser.error('Invalid publisher secret.')
        write(args.output/'account-linking.private.json', linking(public, secret, domains), True)
    print(json.dumps({'package': str(args.output), 'skillId': public['skill_id'],
                      'containsPrivateReviewInstructions': bool(args.review_account_file)}))


if __name__ == '__main__':
    main()
