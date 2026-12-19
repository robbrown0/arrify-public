# Speaker compatibility and qualification

Reviewed against platform documentation on 2026-12-19. Compatibility follows the
playback protocol and output path, not just the speaker brand. A code review or
simulator does not qualify hardware that was not available for testing.

| Device/path | Arrify path | Current qualification limit |
| --- | --- | --- |
| Echo, Dot, Studio, Show or Spot playing locally | Alexa custom skill with the advertised `AudioPlayer` interface, HTTPS MP3 and fenced `ENQUEUE` | Protocol regression coverage; direct Echo hardware was unavailable for this work. Screen metadata includes all four documented properties. |
| Echo feeding a speaker by Bluetooth or line-out | Echo owns the same AudioPlayer queue; the attached speaker receives audio | Do not confuse this with a preferred Wi-Fi Sonos output. Hardware routing and reconnection still need testing. |
| Echo with preferred Sonos output, or Alexa built into Sonos | Standard AudioPlayer, plus optional configured LAN continuity for renderers that ignore queued directives | Voice and renderer identities can differ. Office uses an Echo Show as its voice executor and a Sonos Move as its preferred output. Sonos One Bedroom is also available; record actual physical results separately. Other Sonos models and groups remain unqualified. |
| HomePod, HomePod mini, Apple TV, AirPlay speakers/receivers | Arrify iPhone/iPad system AirPlay route picker and long-form audio session | HomePod does not execute an Alexa custom skill. Arrify's iOS Siri intents are not a registered standalone HomePod music service. Apple hardware was unavailable for this audit. |
| Supported Roku TV/Streambar/player with AirPlay 2 | iPhone/iPad AirPlay to supported Roku models | Roku's Alexa skill controls a Roku; it does not establish that an arbitrary AudioPlayer music skill can stream to it. No native Arrify Roku channel is implemented. Check Roku's model/OS table. |
| Google Nest/Home, Google Cast speakers | Bluetooth/system audio when available | No Arrify Cast sender/receiver or native Google music-provider integration is implemented. Do not advertise direct Cast or voice playback. |
| Generic Bluetooth speaker, headphones, AVR or wired output | Native iOS system audio route; alternatively an Echo's attached audio output | Selection, interruption, pause/resume and disconnection belong to the source device's playback session. An accessory does not need to run an Alexa skill. |
| Other Alexa-built-in speakers, soundbars, Fire TV or Alexa app | Only the interfaces the actual request advertises | Check `AudioPlayer` before starting a voice selection. Do not infer support from a screen, Alexa branding, or an assistant's text response. |

Opt-in Sonos LAN discovery now removes the requirement to list every room. It
finds coordinators by device identity and topology rather than room name. This
does not make an arbitrary network speaker an Alexa renderer. See the
[full experience audit](speaker-experience-20261219.md) for native service paths,
metadata and control requirements, account prerequisites and observed limits.

## Code paths reviewed

* `app/alexa_skill.py`: validates advertised AudioPlayer capability for voice
  playback and produces documented directives and complete metadata. Callbacks
  are sessionless and do not receive speech/cards/session flags.
* `app/alexa_playback.py`: queues are scoped to a linked account family, with
  unique current/queued item tokens, retry fences, revocation and HTTPS grants.
  Distinct renderer callbacks resolve only a live token in that same family.
* `app/alexa_sonos_continuity.py`: administrator opt-in LAN fallback; fresh finish
  and signed physical URI checks precede takeover. This is independent of the
  read-only observer and never changes the native iOS queue or ownership.
* `ios/App/PlaybackAudioSession.swift` and `PlayerViews.swift`: system
  `.playback`/`.longFormAudio` routing and `AVRoutePickerView`, including Bluetooth
  and AirPlay output reporting. `allowsExternalPlayback = false` in the player
  prevents video-style remote item handoff; it does not disable audio-session
  AirPlay. iOS audio routing remains a separate qualification from Alexa.
* `ios/App/Siri*`: native app intents resolve music and playback commands. These
  do not constitute a HomePod connected music service.

## Required physical checks per advertised path

Play at least four short tracks without further commands; confirm their order
and the final stop. Test a continuously extending channel separately. Then test
pause/resume position, next/previous, a new selection, long audio, shuffle/loop,
and a different source taking over. Verify revocation and that another room and
the native app queue stay independent. Include locked/background iPhone routing
and receiver disconnection for AirPlay/Bluetooth. Do not use a successful
simulator callback or a completed audio download as proof of audible playback.

## Primary references

* [Amazon AudioPlayer directives and events](https://developer.amazon.com/en-US/docs/alexa/custom-skills/audioplayer-interface-reference.html)
* [Amazon long-form audio requirements](https://developer.amazon.com/en-US/docs/alexa/custom-skills/use-long-form-audio.html)
* [Amazon connected-speaker integration boundaries](https://developer.amazon.com/en-US/alexa/devices/speakers/cloud-controlled-speakers)
* [Sonos Alexa setup with an Echo](https://support.sonos.com/en-us/article/set-up-an-amazon-alexa-device-to-control-sonos)
* [Sonos staff on custom-skill compatibility](https://en.community.sonos.com/amazon-alexa-sonos-229102/alexa-control-of-mymedia-skill-to-play-from-music-library-only-repeats-first-song-6930383)
* [Apple HomePod music services](https://support.apple.com/guide/homepod/use-siri-to-play-and-listen-to-music-apd3399d3179/homepod)
* [Roku Alexa capabilities](https://support.roku.com/article/control-your-streaming-devices-with-alexa)
* [Roku AirPlay model and OS requirements](https://support.roku.com/article/screen-mirror-your-apple-device-with-airplay)
* [Google Cast app requirements](https://support.google.com/chromecast/answer/6279384)
