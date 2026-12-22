"""Shared MusicBrainz pacing, bounded retries and independent search/lookup circuits."""
import contextlib,fcntl,json,os,time,uuid
from pathlib import Path
from urllib.request import Request,urlopen
from urllib.error import HTTPError,URLError
from urllib.parse import urlparse,parse_qs
from email.utils import parsedate_to_datetime
from app.provider_pacing import provider_slot, ProviderDeferred

ROOT=Path(os.getenv('ARRIFY_METADATA_STATE','/srv/arrify/data/metadata-health'))
INTERVAL=4.0
MAX_BYTES=8*1024*1024

class Deferred(RuntimeError):
    def __init__(self,seconds,lane):
        self.retry_after=max(1,int(seconds));self.lane=lane
        super().__init__('Metadata '+lane+' cooling down; retry in '+str(self.retry_after)+' seconds')

def lane_for(url):
    return 'search' if 'query' in parse_qs(urlparse(url).query) else 'lookup'

def read_state():
    try:return json.loads((ROOT/'state.json').read_text())
    except (OSError,ValueError):return {}

def save(state):
    p=ROOT/('state.'+uuid.uuid4().hex+'.tmp')
    try:
        p.write_text(json.dumps(state));p.chmod(0o660);p.replace(ROOT/'state.json')
    finally:
        p.unlink(missing_ok=True)

@contextlib.contextmanager
def guard(deadline):
    ROOT.mkdir(parents=True,exist_ok=True)
    with (ROOT/'provider.lock').open('a') as lock:
        if os.stat(lock.name).st_uid==os.getuid():os.chmod(lock.name,0o660)
        while True:
            try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB);break
            except BlockingIOError:
                if time.monotonic()>=deadline:raise Deferred(5,'busy')
                time.sleep(.1)
        try:yield
        finally:fcntl.flock(lock,fcntl.LOCK_UN)

def retry_seconds(headers):
    value=(headers or {}).get('Retry-After','')
    try:return max(0,float(value))
    except (ValueError,TypeError):
        try:return max(0,parsedate_to_datetime(value).timestamp()-time.time())
        except (ValueError,TypeError,OverflowError):return 0

def snapshot():
    state=read_state();now=time.time();lanes={}
    for name in ('search','lookup'):
        row=dict(state.get(name,{}));age=now-row.get('last_success',0)
        row['status']='cooldown' if row.get('retry_at',0)>now else 'degraded' if row.get('failures',0) else 'available' if age<900 else 'unknown'
        row['retry_in_seconds']=max(0,round(row.get('retry_at',0)-now));lanes[name]=row
    status='available' if all(x['status']=='available' for x in lanes.values()) else 'degraded' if any(x['status'] in ('cooldown','degraded') for x in lanes.values()) else 'unknown'
    return {'status':status,'lanes':lanes,'minimum_interval_seconds':INTERVAL,'observed_at':now}

def fetch_json(url,headers=None,deadline=None,store=None,cache_ttl=86400,allow_stale=True):
    parsed=urlparse(url)
    if parsed.scheme!='https' or parsed.hostname!='musicbrainz.org' or not parsed.path.startswith('/ws/2/'):
        raise ValueError('Only MusicBrainz API URLs are supported')
    if store and cache_ttl:
        cached=store.cached(url,cache_ttl)
        if cached is not None:return cached
    deadline=deadline or time.monotonic()+40;lane=lane_for(url)
    try:
        for attempt in range(3):
            succeeded=False
            with guard(deadline):
                state=read_state();row=state.setdefault(lane,{})
                wait=max(state.get('last_request',0)+INTERVAL-time.time(),row.get('retry_at',0)-time.time(),0)
                if wait+1>deadline-time.monotonic():raise Deferred(wait,lane)
                if wait:time.sleep(wait)
                state['last_request']=time.time();save(state)
                req=Request(url,headers={'User-Agent':'ArrifyMetadata/1.0 (https://arrify.app)','Accept':'application/json',**(headers or {})})
                try:
                    with provider_slot('musicbrainz',ROOT,deadline=deadline) as slot:
                        with urlopen(req,timeout=max(.2,min(10,deadline-time.monotonic()))) as response:
                            slot.observe(getattr(response,'headers',{}));raw=response.read(MAX_BYTES+1)
                    if len(raw)>MAX_BYTES:raise ValueError('Metadata response too large')
                    result=json.loads(raw)
                    if not isinstance(result,dict) or result.get('error'):raise ValueError('Invalid metadata response')
                except ProviderDeferred as exc:
                    raise Deferred(exc.retry_after,lane) from exc
                except (HTTPError,URLError,TimeoutError,OSError,ValueError) as exc:
                    transient=not isinstance(exc,HTTPError) or exc.code in (429,500,502,503,504)
                    if not transient:raise
                    row['failures']=row.get('failures',0)+1
                    delay=max(retry_seconds(getattr(exc,'headers',None)),min(300,5*2**min(row['failures']-1,6)))
                    if attempt==2:delay=max(delay,30)
                    row.update(last_failure=time.time(),retry_at=time.time()+delay,error_type=type(exc).__name__,http_status=getattr(exc,'code',None),rate_limit_zone=(getattr(exc,'headers',None) or {}).get('X-RateLimit-Zone'),rate_limit_reason=(getattr(exc,'headers',None) or {}).get('X-RateLimit-Who'))
                    save(state)
                    if attempt==2:raise Deferred(delay,lane) from exc
                else:
                    row.update(failures=0,last_success=time.time(),retry_at=0,error_type=None,http_status=200,rate_limit_zone=None,rate_limit_reason=None);save(state)
                    succeeded=True
            # Provider pacing must never wait behind the discovery database's
            # writer. Cache successful responses only after releasing its lock.
            if succeeded:
                if store:store.cache_response(url,result)
                return result
        raise Deferred(30,lane)
    except Deferred:
        if store and allow_stale:
            cached=store.cached(url,7*86400)
            if cached is not None:return cached
        raise
