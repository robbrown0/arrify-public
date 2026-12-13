"""Source-bound loudness metadata; original audio bytes stay unchanged."""
import math
import re
from urllib.parse import parse_qs,urlsplit
from .media_identity import source_revision
from .native_auth import NativeError
from .errors import CatalogError


def leveling(server,uid,token,path):
    q=parse_qs(urlsplit(path).query,keep_blank_values=True)
    if set(q)!={'track_id','source_revision','mode'} or any(len(v)!=1 for v in q.values()):
        raise NativeError(400,'invalid_request','Choose a song and normalization mode.')
    tid,revision,mode=q['track_id'][0],q['source_revision'][0],q['mode'][0]
    if not re.fullmatch('[1-9][0-9]{0,15}',tid) or int(tid)>=2**53 or not re.fullmatch('[a-f0-9]{64}',revision) or mode not in ('off','track','album'):
        raise NativeError(400,'invalid_request','Invalid loudness metadata request.')
    try:
        server.library.track(int(tid))
        _,filename=server.library.music._track_file(int(tid))
        if source_revision(filename)!=revision:raise NativeError(409,'audio_changed','The audio file changed.')
        result=server.sound.status(int(tid),mode)
        if source_revision(filename)!=revision:raise NativeError(409,'audio_changed','The audio file changed.')
    except (OSError,LookupError,ValueError,CatalogError):
        raise NativeError(409,'audio_unavailable','The source audio is unavailable for analysis.') from None
    gain=result.get('gain_db',0)
    if isinstance(gain,bool) or not isinstance(gain,(int,float)) or not math.isfinite(gain) or not -60<=gain<=12:
        raise NativeError(503,'loudness_unavailable','Loudness metadata is unavailable.')
    try:server.accounts.identity(token,'native')
    except PermissionError:raise NativeError(401,'unauthenticated','Sign in again.') from None
    return {**result,'track_id':int(tid),'source_revision':revision}
