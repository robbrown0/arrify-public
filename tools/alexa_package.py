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
        'PlaySongIntent': ['play {query}', 'play the song {query}', 'play a song called {query}'],
        'PlayArtistIntent': ['play music by {query}', 'play songs by {query}', 'play the artist {query}'],
        'PlayAlbumIntent': ['play the album {query}', 'play my album {query}'],
        'PlayPlaylistIntent': ['play my playlist {query}', 'play the playlist {query}', 'play playlist {query}'],
        'ShuffleArtistIntent': ['shuffle music by {query}', 'shuffle songs by {query}'],
        'ShuffleAlbumIntent': ['shuffle the album {query}', 'shuffle my album {query}'],
        'ShufflePlaylistIntent': ['shuffle my playlist {query}', 'shuffle the playlist {query}'],
        'PlayChannelIntent': ['play channel {query}', 'play the channel {query}',
            'play station {query}', 'play the station {query}', 'tune in to {query}',
            'listen to channel {query}', 'shuffle channel {query}', 'shuffle the channel {query}'],
    }
    for name, phrases in samples.items():
        intents.append({'name': name, 'slots': [{'name': 'query', 'type': 'AMAZON.SearchQuery'}], 'samples': phrases})
    # Keep song-by-artist requests in the free-form song query. A separate
    # MusicRecording/Musician intent steals common "play music by ..." requests.
    # The server already resolves the artist suffix from the complete query.
    for name in ['Pause', 'Resume', 'Stop', 'Cancel', 'Next', 'Previous', 'StartOver', 'Repeat',
                 'ShuffleOn', 'ShuffleOff', 'LoopOn', 'LoopOff', 'Help', 'Fallback']:
        intents.append({'name': 'AMAZON.' + name + 'Intent', 'samples': []})
    return {'interactionModel': {'languageModel': {'invocationName': 'r. f. i.', 'intents': intents, 'types': []}}}


def manifest(public):
    origin = public['origin']
    return {'manifest': {
        'manifestVersion': '1.0',
        'publishingInformation': {'locales': {'en-US': {
            'name': 'Arrify',
            'summary': 'Play songs, artists, albums, playlists and channels from your Arrify server.',
            'description': (
                'Arrify (said like R. F. I.) lets you play songs, artists, albums, playlists and channels from your personal Arrify server on Alexa. Link your public HTTPS Arrify server and approved account in the Alexa app.\n'
                '\n'
                'DIRECT VOICE COMMANDS\n'
                '"Alexa, ask R. F. I. to play my playlist Road Trip."\n'
                '"Alexa, ask R. F. I. to play the song Gravity by John Mayer."\n'
                '"Alexa, ask R. F. I. to play music by John Mayer."\n'
                '"Alexa, ask R. F. I. to play the album Continuum."\n'
                '"Alexa, ask R. F. I. to tune in to The Spectrum."\n'
                '\n'
                'Replace the examples with playlist, song, artist, album and channel names available to your linked account. For example, replace Road Trip with your own playlist name.\n'
                '\n'
                'ALEXA ROUTINES\n'
                'In a routine\'s Custom text action, enter the direct command without the wake word "Alexa". For example:\n'
                'ask r. f. i. to play my playlist Rain\n'
                'ask r. f. i. to tune in to The Spectrum\n'
                'Choose the Alexa device that should run the routine. You can also select Skills > Your Skills > Arrify > Play channel and enter a channel name.\n'
                '\n'
                'IF A DIRECT REQUEST IS NOT RECOGNIZED\n'
                'Say "Alexa, open R. F. I. skill", wait for the prompt, then say your request, such as "play my playlist Road Trip" or "tune in to The Spectrum". For help, say "Alexa, ask R. F. I. for help."\n'
                '\n'
                'Use familiar Alexa controls to pause, resume, skip, shuffle and repeat. Channels continue playing with the same music rotation as your Arrify app. Alexa uses its own queue, separate from iPhone, iPad and web playback.\n'
                '\n'
                'This skill requires an Arrify server with Alexa enabled and music you have permission to stream. Your server must be reachable through public HTTPS.'
            ),
            'examplePhrases': ['Alexa, open R. F. I. skill', 'Alexa, ask R. F. I. for help',
                'Alexa, ask R. F. I. to help me'],
            'keywords': ['music', 'playlists', 'personal library', 'arrify'],
            'smallIconUri': origin + '/alexa-assets/en-US_smallIcon.png',
            'largeIconUri': origin + '/alexa-assets/en-US_largeIcon.png'}},
            'isAvailableWorldwide': True, 'distributionCountries': [], 'category': 'STREAMING_SERVICE',
            'testingInstructions': 'Development package: inject the dedicated review server and test-account credentials from private publisher configuration before certification. Do not submit this development description unchanged.'},
        'apis': {'custom': {'endpoint': {'uri': origin + '/api/v1/alexa/skill', 'sslCertificateType': 'Trusted'},
                            'interfaces': [{'type': 'AUDIO_PLAYER'}],
                            'tasks': [{'name': 'PlayChannel', 'version': '1'}]}},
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
            '. This account contains generated test audio only. Say "Alexa, open R. F. I. skill", wait for the prompt, '
            'then say "play my playlist Review Mix". Use this two-step flow for music requests. '
            'Also say "play channel Review Channel" to test continuous channel playback. '
            'Test pause, resume, next, previous, shuffle, artist, album and channel requests. Credentials are for Amazon certification only.')
    args.output.mkdir(parents=True, exist_ok=True)
    if args.publisher_secret_file or args.review_account_file:
        args.output.chmod(0o700)
    write(args.output/'skill-package/interactionModels/custom/en-US.json', model())
    write(args.output/'skill-package/skill.json', development, bool(args.review_account_file))
    for task in (ROOT/'alexa/skill-package/tasks').glob('*.json'):
        write(args.output/'skill-package/tasks'/task.name, json.loads(task.read_text()))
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
