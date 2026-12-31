"""Paced MusicBrainz metadata with an optional authenticated HTTPS mirror fallback."""
import base64,contextlib,fcntl,json,os,stat,time,uuid
from pathlib import Path
from urllib.request import Request,urlopen,build_opener,ProxyHandler,HTTPRedirectHandler,proxy_bypass
from urllib.error import HTTPError,URLError
from urllib.parse import urlparse,parse_qs,quote
from email.utils import parsedate_to_datetime

ROOT=Path(os.getenv('ARRIFY_METADATA_STATE','/srv/arrify/data/metadata-health'))
INTERVAL=1.5
MIRROR_INTERVAL=4.0
MAX_BYTES=8*1024*1024
MIRROR='https://musicbrainz.codeshy.com'

class Deferred(RuntimeError):
    def __init__(self,seconds,lane):
        self.retry_after=max(1,int(seconds));self.lane=lane
        super().__init__('Metadata '+lane+' cooling down; retry in '+str(self.retry_after)+' seconds')

class ConfigurationError(RuntimeError):pass

class NoRedirect(HTTPRedirectHandler):
    # Authorization must never follow a redirect to another host or plain HTTP.
    def redirect_request(self,*args,**kwargs):return None

def fallback_config():
    p=Path(os.getenv('ARRIFY_METADATA_FALLBACK_CONFIG',str(ROOT/'headphones.json')))
    try:
        fd=os.open(p,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    except FileNotFoundError:
        if os.getenv('ARRIFY_METADATA_FALLBACK_CONFIG'):
            raise ConfigurationError('Required metadata proxy configuration is missing') from None
        return None
    except OSError:raise ConfigurationError('Metadata fallback configuration is unreadable') from None
    try:
        info=os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_mode&0o077 or info.st_size>16384:
            raise ConfigurationError('Metadata fallback configuration must be a private regular file')
        with os.fdopen(fd,'r') as stream:
            fd=None
            try:
                content=stream.read(16385)
                if len(content)>16384:raise ValueError()
                cfg=json.loads(content)
            except (ValueError,UnicodeError):raise ConfigurationError('Invalid metadata fallback configuration') from None
    finally:
        if fd is not None:os.close(fd)
    if not isinstance(cfg,dict):raise ConfigurationError('Invalid metadata fallback configuration')
    enabled=cfg.get('enabled') is not False
    user,password=cfg.get('username'),cfg.get('password');proxy=cfg.get('proxy',{})
    if not isinstance(user,str) or not isinstance(password,str) or not user or not password or ':' in user or any(c in user+password for c in '\r\n'):
        raise ConfigurationError('Metadata mirror credentials are missing or invalid')
    if not isinstance(proxy,dict):raise ConfigurationError('Metadata VPN proxy is required')
    try:
        host=proxy['host'];port=int(proxy['port']);pu=proxy['username'];pp=proxy['password']
        if not all(isinstance(v,str) and v for v in [host,pu,pp]) or not 1<=port<=65535 or any(c in host for c in '/@?#:\\ \r\n'):
            raise ValueError()
    except (KeyError,TypeError,ValueError):raise ConfigurationError('Metadata VPN proxy is required') from None
    proxy_url='http://'+quote(pu,safe='')+':'+quote(pp,safe='')+'@'+host+':'+str(port)
    return {'enabled':enabled,'authorization':'Basic '+base64.b64encode((user+':'+password).encode()).decode(),'proxy_url':proxy_url}

def lane_for(url):return 'search' if 'query' in parse_qs(urlparse(url).query) else 'lookup'

def read_state():
    try:return json.loads((ROOT/'state.json').read_text())
    except (OSError,ValueError):return {}

def save(state):
    p=ROOT/('state.'+uuid.uuid4().hex+'.tmp')
    try:
        p.write_text(json.dumps(state));p.chmod(0o660);p.replace(ROOT/'state.json')
    finally:p.unlink(missing_ok=True)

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

def lane_snapshot(state,now):
    lanes={}
    for name in ('search','lookup'):
        row=dict(state.get(name,{}));age=now-row.get('last_success',0)
        row['status']='cooldown' if row.get('retry_at',0)>now else 'degraded' if row.get('failures',0) else 'available' if age<900 else 'unknown'
        row['retry_in_seconds']=max(0,round(row.get('retry_at',0)-now));lanes[name]=row
    return lanes

def snapshot():
    state=read_state();now=time.time();lanes=lane_snapshot(state,now)
    primary='available' if all(x['status']=='available' for x in lanes.values()) else 'degraded' if any(x['status'] in ('cooldown','degraded') for x in lanes.values()) else 'unknown'
    try:
        cfg=fallback_config();configured=bool(cfg and cfg['enabled']);error=None
    except ConfigurationError:configured=False;error='ConfigurationError'
    mirror=lane_snapshot(state.get('headphones',{}),now)
    return {'status':primary,'lanes':lanes,'minimum_interval_seconds':INTERVAL,'observed_at':now,
            'fallback':{'configured':configured,'configuration_error':error,'provider':'headphones','minimum_interval_seconds':MIRROR_INTERVAL,'lanes':mirror},
            'last_provider':state.get('last_provider'),
            'effective_lanes':{name:('available' if row['status']=='available' or configured and mirror[name]['status']=='available' else row['status']) for name,row in lanes.items()}}

def network(req,timeout,cfg):
    if cfg is None:return urlopen(req,timeout=timeout)
    # Both primary probes and fallback requests use the existing authenticated VPN
    # proxy. Its failure never falls through to a direct network connection.
    if proxy_bypass(urlparse(req.full_url).hostname):raise ConfigurationError('Metadata host bypasses the required VPN proxy')
    proxy=cfg['proxy_url']
    return build_opener(ProxyHandler({'http':proxy,'https':proxy}),NoRedirect()).open(req,timeout=timeout)

def attempt(url,headers,deadline,lane,provider,cfg):
    with guard(deadline):
        state=read_state();provider_state=state if provider=='musicbrainz' else state.setdefault('headphones',{})
        row=provider_state.setdefault(lane,{})
        interval=INTERVAL if provider=='musicbrainz' else MIRROR_INTERVAL
        cooldown=max(0,row.get('retry_at',0)-time.time())
        # With a backup configured, do not spend its request budget sleeping
        # behind a primary outage. The next caller probes the primary after expiry.
        if cooldown and cfg and cfg['enabled']:raise Deferred(cooldown,lane)
        wait=max(provider_state.get('last_request',0)+interval-time.time(),cooldown,0)
        if wait+1>deadline-time.monotonic():raise Deferred(wait,lane)
        if wait:time.sleep(wait)
        provider_state['last_request']=time.time();save(state)
        destination=url if provider=='musicbrainz' else MIRROR+url[url.index('/ws/2/'):]
        safe_headers={k:v for k,v in (headers or {}).items() if k.lower() not in ('authorization','proxy-authorization','cookie','host')}
        req=Request(destination,headers={'User-Agent':'ArrifyMetadata/1.0 (https://arrify.app)','Accept':'application/json',**safe_headers})
        if provider=='headphones':req.add_header('Authorization',cfg['authorization'])
        try:
            with network(req,max(.2,min(10,deadline-time.monotonic())),cfg) as response:raw=response.read(MAX_BYTES+1)
            if len(raw)>MAX_BYTES:raise ValueError('Metadata response too large')
            result=json.loads(raw)
            if not isinstance(result,dict) or result.get('error'):raise ValueError('Invalid metadata response')
        except (HTTPError,URLError,TimeoutError,OSError,ValueError) as exc:
            auth_failure=provider=='headphones' and isinstance(exc,HTTPError) and exc.code in (401,403)
            mirror_missing=provider=='headphones' and isinstance(exc,HTTPError) and exc.code==404
            transient=auth_failure or mirror_missing or not isinstance(exc,HTTPError) or exc.code in (429,500,502,503,504)
            if not transient:raise
            row['failures']=row.get('failures',0)+1
            delay=max(retry_seconds(getattr(exc,'headers',None)),min(300,5*2**min(row['failures']-1,6)))
            if auth_failure:delay=max(3600,delay)
            if mirror_missing:delay=max(60,delay)
            row.update(last_failure=time.time(),retry_at=time.time()+delay,error_type='AuthenticationError' if auth_failure else type(exc).__name__,http_status=getattr(exc,'code',None),rate_limit_zone=(getattr(exc,'headers',None) or {}).get('X-RateLimit-Zone'),rate_limit_reason=(getattr(exc,'headers',None) or {}).get('X-RateLimit-Who'))
            save(state)
            raise Deferred(delay,lane) from None
        row.update(failures=0,last_success=time.time(),retry_at=0,error_type=None,http_status=200,rate_limit_zone=None,rate_limit_reason=None)
        state['last_provider']=provider;save(state)
    return result

def fetch_json(url,headers=None,deadline=None,store=None,cache_ttl=86400,allow_stale=True):
    parsed=urlparse(url)
    if parsed.scheme!='https' or parsed.hostname!='musicbrainz.org' or parsed.username or parsed.password or parsed.port not in (None,443) or parsed.fragment or not parsed.path.startswith('/ws/2/'):
        raise ValueError('Only MusicBrainz API URLs are supported')
    if store and cache_ttl:
        cached=store.cached(url,cache_ttl)
        if cached is not None:return cached
    deadline=deadline or time.monotonic()+40;lane=lane_for(url);cfg=fallback_config()
    try:
        failures=[]
        backup_enabled=bool(cfg and cfg['enabled'])
        for provider in (('musicbrainz','headphones') if backup_enabled else ('musicbrainz',)*3):
            try:result=attempt(url,headers,deadline,lane,provider,cfg)
            except Deferred as exc:
                if exc.lane=='busy':raise
                failures.append(exc);continue
            # Never hold the provider pacing lock while waiting for the cache DB.
            if store:store.cache_response(url,result)
            return result
        if backup_enabled:raise min(failures,key=lambda x:x.retry_after)
        # Preserve the legacy minimum cooldown after three failed primary attempts.
        with guard(deadline):
            state=read_state();row=state.setdefault(lane,{})
            row['retry_at']=max(row.get('retry_at',0),time.time()+30);save(state)
        raise Deferred(max(30,row['retry_at']-time.time()),lane)
    except Deferred:
        if store and allow_stale:
            cached=store.cached(url,7*86400)
            if cached is not None:return cached
        raise
