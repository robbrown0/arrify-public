"""Explicit original-file music downloads, independent of playback ownership.

Capabilities are short-lived, renewable only with native authentication, and
bound to a session family and immutable source representation. Downloading a
collection never claims output, advances a queue, or renews remote controls.
"""
from contextlib import nullcontext
import base64
import hashlib
import hmac
import json
import os
import time
from urllib.parse import parse_qs, urlencode, urlparse
from .native_auth import NativeError
from .native_library import selection, track
from .media_identity import source_revision
from .media_type import original_mime, audio_mime
from .errors import CatalogError


class NativeMusicDownloads:
    TTL = 3600
    PAGE = 24
    MAX_TRACKS = 10000
    AUDIO = '/api/v1/native/music-downloads/audio/'

    def __init__(self, server, now=time.time):
        self.s, self.a, self.now = server, server.accounts, now

    @staticmethod
    def encode(value):
        return base64.urlsafe_b64encode(value).rstrip(b'=').decode('ascii')

    def grant(self, uid, family, expires, tid, revision):
        claims = {'v':1,'purpose':'music-download','u':uid,'f':family,'t':tid,'r':revision,'x':expires}
        body = self.encode(json.dumps(claims, sort_keys=True, separators=(',',':')).encode())
        return body+'.'+self.encode(hmac.digest(self.s.stream_grants.key,body.encode(),'sha256'))

    def manifest(self, uid, access, data):
        if not isinstance(data,dict) or set(data)-{'source','ids','offset','revision'}:
            raise NativeError(400,'invalid_request','Choose an album or playlist to download.')
        offset = data.get('offset',0)
        if type(offset) is not int or not 0 <= offset <= self.MAX_TRACKS:
            raise NativeError(400,'invalid_request','Invalid download page.')
        source, ids = data.get('source'), data.get('ids')
        if source is not None:
            if (ids is not None or not isinstance(source,dict) or set(source)!={'kind','id'}
                    or source['kind'] not in ('albums','playlists','collections','favorites')
                    or not isinstance(source['id'],str) or not 1<=len(source['id'])<=200):
                raise NativeError(400,'invalid_request','Choose an album or playlist to download.')
            item, ids = selection(self.s.library,self.a,uid,source['kind'],source['id'])
        else:
            if (not isinstance(ids,list) or not 1<=len(ids)<=self.PAGE or offset
                    or any(type(tid) is not int or not 0<tid<2**53 for tid in ids)):
                raise NativeError(400,'invalid_request','Choose up to 24 songs to download.')
            ids=list(dict.fromkeys(ids))
            item={'id':'songs','kind':'tracks','name':'Downloaded songs','subtitle':'','section':'','track_count':len(ids)}
        if not ids or len(ids)>self.MAX_TRACKS:
            raise NativeError(400,'invalid_request','Choose a nonempty collection with up to 10,000 songs.')
        revision=hashlib.sha256(json.dumps([source,ids,getattr(getattr(self.s.library,'search',None),'revision','')],separators=(',',':')).encode()).hexdigest()[:32]
        supplied=data.get('revision')
        if (offset and supplied is None) or (supplied is not None and supplied!=revision):
            raise NativeError(409,'catalog_changed','This collection changed. Refresh the download before continuing.')
        with self.a.lock:
            family=self.s.native_media.family(uid,access)
            expires=min(int(self.now())+self.TTL,family['expires'])
        items=[]
        for tid in ids[offset:offset+self.PAGE]:
            try:
                self.s.library.track(tid)
                row,filename=self.s.library.music._track_file(tid)
                stat=os.stat(filename);identity=source_revision(filename,stat)
                if stat.st_size<=0:raise ValueError('Empty media')
                token=self.grant(uid,family['id'],expires,tid,identity)
                items.append({'track_id':tid,'track':track({**dict(row),'id':tid,'artwork':'/api/v1/artwork/'+str(tid)}),
                              'source_revision':identity,'size_bytes':stat.st_size,'mime_type':original_mime(filename,row['mime_type']),
                              'duration_seconds':self.s.native_media.duration(filename,identity),
                              'url':self.AUDIO+str(tid)+'?'+urlencode({'download_grant':token}),'url_expires':expires})
            except (OSError,ValueError,LookupError,CatalogError):
                raise NativeError(409,'download_source_unavailable','A song in this collection is unavailable. Refresh it before downloading.') from None
        next_offset=offset+len(items)
        try:self.a.identity(access,'native')
        except PermissionError:raise NativeError(401,'unauthenticated','Sign in again.') from None
        return {'item':item,'revision':revision,'total':len(ids),'items':items,'next_offset':next_offset if next_offset<len(ids) else None}

    def identity(self, tid, query, check_expiry=True, file_stat=None):
        try:
            if set(query)!={'download_grant'} or len(query['download_grant'])!=1:raise ValueError()
            token=query['download_grant'][0]
            if not isinstance(token,str) or len(token)>1800:raise ValueError()
            body,signature=token.split('.')
            expected=self.encode(hmac.digest(self.s.stream_grants.key,body.encode('ascii'),'sha256'))
            if not hmac.compare_digest(signature,expected):raise ValueError()
            c=json.loads(base64.b64decode(body+'='*(-len(body)%4),altchars=b'-_',validate=True))
            if (c['v']!=1 or c['purpose']!='music-download' or type(c['t']) is not int or c['t']!=tid
                    or type(c['u']) is not int or type(c['x']) is not int or (check_expiry and self.now()>=c['x'])):raise ValueError()
            with self.a.lock:
                row=self.a.db.execute('''SELECT f.id FROM native_families f
                    JOIN sessions s ON s.digest=f.anchor JOIN users u ON u.id=f.user_id
                    WHERE f.id=? AND f.user_id=? AND f.expires>? AND s.expires>?
                    AND u.approved=1 AND u.frozen=0 AND u.deleted_at=0''',
                    (c['f'],c['u'],int(self.now()),int(self.now()))).fetchone()
            if not row:raise ValueError()
            row,filename=self.s.library.music._track_file(tid)
            if source_revision(filename,file_stat)!=c['r']:raise ValueError()
            return c['u'],filename,row['mime_type']
        except (ValueError,TypeError,KeyError,UnicodeError,AttributeError,OverflowError,OSError,CatalogError):
            raise NativeError(403,'download_grant_expired','Refresh this download to continue.') from None

    def serve(self, handler, tid):
        query=parse_qs(urlparse(handler.path).query,keep_blank_values=True)
        uid,filename,mime=self.identity(tid,query)
        work=getattr(self.s,'playback_work',None)
        with work.admit('background',uid) if work else nullcontext():
            with open(filename,'rb') as audio:
                self.identity(tid,query,file_stat=os.fstat(audio.fileno()))
                checked=0.0
                def authorized():
                    nonlocal checked
                    if time.monotonic()-checked<1:return True
                    checked=time.monotonic()
                    try:self.identity(tid,query,check_expiry=False,file_stat=os.fstat(audio.fileno()));return True
                    except NativeError:return False
                handler.stream_prepare_started=time.perf_counter()
                handler.active_stream_key=self.s.active_streams.open(uid,tid,'original')
                try:return handler.serve_audio(audio,audio_mime(audio,mime),authorized)
                finally:
                    self.s.active_streams.close(handler.active_stream_key);handler.active_stream_key=None
