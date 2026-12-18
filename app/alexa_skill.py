"""AudioPlayer skill responses over revocable, personal-server access."""
from html import escape
import re
from urllib.parse import urlsplit
from . import alexa_transport as transport

INTENTS = {
    'AMAZON.PauseIntent': 'pause', 'AMAZON.StopIntent': 'stop', 'AMAZON.CancelIntent': 'stop',
    'AMAZON.ResumeIntent': 'resume', 'AMAZON.NextIntent': 'next', 'AMAZON.PreviousIntent': 'previous',
    'AMAZON.StartOverIntent': 'start_over', 'AMAZON.RepeatIntent': 'repeat',
    'AMAZON.ShuffleOnIntent': 'shuffle_on', 'AMAZON.ShuffleOffIntent': 'shuffle_off',
    'AMAZON.LoopOnIntent': 'loop_on', 'AMAZON.LoopOffIntent': 'loop_off',
}
EVENTS = {'PlaybackStarted': 'started', 'PlaybackStopped': 'stopped', 'PlaybackFinished': 'finished',
          'PlaybackNearlyFinished': 'nearly_finished', 'PlaybackFailed': 'failed'}
HELP = 'Say play, followed by a song name; play music by an artist; play the album and its name; play my playlist and its name; or play channel and its name.'


def speech_output(message):
    if not re.search(r'\bArrify\b', message):
        return {'type': 'PlainText', 'text': message}
    # Substitute only the brand's spoken form; library names remain literal text.
    spoken = re.sub(r'\bArrify\b', '<sub alias="are if eye">Arrify</sub>', escape(message))
    return {'type': 'SSML', 'ssml': '<speak>' + spoken + '</speak>'}


def response(speech=None, *, directives=None, link=False, end=True):
    result = {}
    if speech:
        result['outputSpeech'] = speech_output(speech[:600])
        result['shouldEndSession'] = end
        if not end:
            result['reprompt'] = {'outputSpeech': speech_output(HELP)}
    if directives:
        result['directives'] = directives
    if link:
        result['card'] = {'type': 'LinkAccount'}
    return {'version': '1.0', 'response': result}


def directive(reply, server):
    result = []
    if reply.get('clear_enqueued'):
        result.append({'type': 'AudioPlayer.ClearQueue', 'clearBehavior': 'CLEAR_ENQUEUED'})
    if reply.get('stop'):
        result.append({'type': 'AudioPlayer.Stop'})
    item = reply.get('play')
    if item:
        audio = urlsplit(item['url'])
        art = urlsplit(item['artwork'])
        for parsed, role in [(audio, 'audio'), (art, 'artwork')]:
            if (parsed.scheme != 'https' or transport.origin(parsed.scheme + '://' + parsed.netloc) != server
                    or not re.fullmatch(r'/api/v1/alexa/' + role + r'/[0-9]+' + (r'\.mp3' if role == 'audio' else ''), parsed.path)
                    or parsed.fragment):
                raise ValueError('The server returned an invalid media URL.')
        stream = {key: item[key] for key in ['url', 'token', 'offsetInMilliseconds']}
        behavior = reply.get('behavior')
        if behavior == 'ENQUEUE' and 'expectedPreviousToken' in item:
            stream['expectedPreviousToken'] = item['expectedPreviousToken']
        if behavior not in ('REPLACE_ALL', 'ENQUEUE', 'REPLACE_ENQUEUED') or (behavior == 'ENQUEUE' and 'expectedPreviousToken' not in stream):
            raise ValueError('The server returned an invalid playback directive.')
        result.append({'type': 'AudioPlayer.Play', 'playBehavior': behavior,
            'audioItem': {'stream': stream, 'metadata': {'title': str(item['title'])[:200],
                'subtitle': str(item['subtitle'])[:200],
                'art': {'sources': [{'url': item['artwork']}]},
                'backgroundImage': {'sources': [{'url': item['artwork']}]}}}})
    return result


def routine_selection(task, context):
    application = context.get('System', {}).get('application', {}).get('applicationId')
    if (not application or not isinstance(task, dict) or task.get('version') != '1'
            or task.get('name') != application + '.PlayChannel'):
        raise ValueError('Unsupported routine action.')
    values = task.get('input')
    query = values.get('channel') if isinstance(values, dict) else None
    if (not isinstance(query, str) or not 1 <= len(query.strip()) <= 100
            or any(ord(char) < 32 for char in query) or set(values) != {'channel'}):
        raise ValueError('Enter a channel name in the routine action.')
    return {'action': 'play', 'kind': 'channel', 'query': query.strip(), 'shuffle': False}


def handle(event, perform=transport.request):
    request = event.get('request', {})
    kind = request.get('type', '')
    context = event.get('context', {})
    audio_event = kind.startswith(('AudioPlayer.', 'PlaybackController.'))
    routine = kind == 'LaunchRequest' and 'task' in request

    def answer(speech=None, *, code='200', **kwargs):
        result = response(speech, **kwargs)
        if routine:
            # Completing a task and starting AudioPlayer cannot share a reply.
            # Long-form playback uses the ordinary Play directive; a locally
            # completed Sonos command or an error returns task status instead.
            result['response'].pop('shouldEndSession', None)
            result['response'].pop('reprompt', None)
            result['response']['directives'] = [{'type': 'Tasks.CompleteTask',
                'status': {'code': code, 'message': 'Playback requested.' if code == '200' else 'Playback could not be started.'}}]
        return result

    if kind == 'SessionEndedRequest':
        return response()
    access = context.get('System', {}).get('user', {}).get('accessToken') or event.get('session', {}).get('user', {}).get('accessToken')
    if kind == 'IntentRequest' and request.get('intent', {}).get('name') in ('AMAZON.HelpIntent', 'AMAZON.FallbackIntent'):
        help_text = HELP if access else HELP + ' Link your Arrify server and account in the Alexa app first.'
        return response(help_text, link=not access, end=False)
    if not access:
        return response() if audio_event else answer('Link your Arrify server and account in the Alexa app first.', link=True, code='401')
    try:
        server, token = transport.unpack(access)
        if kind == 'LaunchRequest' and not routine:
            return response('Welcome to Arrify. ' + HELP, end=False)
        device = context.get('System', {}).get('device', {})
        if not audio_event and 'AudioPlayer' not in device.get('supportedInterfaces', {}):
            return answer('Please ask Arrify on an Echo or another Alexa device that supports music playback.', code='400')
        player = context.get('AudioPlayer', {})
        data = {'device_id': device.get('deviceId'),
                'request_id': request.get('requestId'), 'token': player.get('token'),
                'offset_ms': player.get('offsetInMilliseconds', 0)}
        if routine:
            try:
                data.update(routine_selection(request['task'], context))
            except ValueError:
                return answer('Choose the Arrify Play channel action and enter a channel name.', code='400')
        elif kind.startswith('AudioPlayer.'):
            data.update(action=EVENTS.get(kind.split('.', 1)[1]), token=request.get('token'),
                        offset_ms=request.get('offsetInMilliseconds', 0))
        elif kind.startswith('PlaybackController.'):
            data['action'] = {'PlayCommandIssued': 'resume', 'PauseCommandIssued': 'pause',
                              'NextCommandIssued': 'next', 'PreviousCommandIssued': 'previous'}.get(kind.split('.', 1)[1])
        elif kind == 'IntentRequest':
            intent = request.get('intent', {})
            name = intent.get('name')
            data['action'] = INTENTS.get(name)
            searches = {'PlaySongIntent': ('song', False), 'PlayArtistIntent': ('artist', False),
                'PlayAlbumIntent': ('album', False), 'PlayPlaylistIntent': ('playlist', False),
                'ShuffleArtistIntent': ('artist', True), 'ShuffleAlbumIntent': ('album', True),
                'ShufflePlaylistIntent': ('playlist', True), 'PlaySongByArtistIntent': ('song', False),
                'PlayChannelIntent': ('channel', False)}
            if name in searches:
                selection, shuffled = searches[name]
                slots = intent.get('slots', {})
                query = slots.get(selection, {}).get('value') or slots.get('query', {}).get('value', '')
                data.update(action='play', kind=selection, query=query, shuffle=shuffled)
                if name == 'PlaySongByArtistIntent':
                    data.update(query=slots.get('song', {}).get('value', ''), artist=slots.get('artist', {}).get('value', ''))
        if not data.get('action'):
            return response() if audio_event else response(HELP, end=False)
        status, reply = perform(server, '/api/v1/alexa/playback', data=data, bearer=token)
        if status in (401, 403):
            return response() if audio_event else answer('Link your Arrify account again in the Alexa app.', link=True, code='401')
        if status != 200:
            message = reply.get('error')
            if not isinstance(message, str) or status >= 500:
                message = 'Your Arrify server is unavailable. Please try again shortly.'
            return response() if audio_event else answer(message, end=False, code='500' if status >= 500 else '400')
        directives = directive(reply, server)
        # AudioPlayer event responses cannot include speech, cards or session flags.
        if audio_event:
            return response(directives=directives)
        if reply.get('play') or reply.get('stop'):
            result = response(directives=directives)
            # Audio tasks follow Amazon's long-form task example: let Alexa
            # manage the task's background session when starting AudioPlayer.
            if not routine:
                result['response']['shouldEndSession'] = True
            return result
        return answer(reply.get('message', 'Okay.'), directives=directives,
                      code='500' if reply.get('control_unconfirmed') else '200')
    except (ValueError, TypeError, KeyError, AttributeError, OSError):
        return response() if audio_event else answer('I could not reach your Arrify server. Please try again.', end=False, code='500')
