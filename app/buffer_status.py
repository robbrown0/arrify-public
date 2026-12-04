"""Bounded, untrusted client observations; never used to authorize playback."""
import math
import re


def clean_buffer_report(value):
    if not isinstance(value,dict) or value.get('state') not in ('active','inactive'):return None
    def number(v,maximum):
        if isinstance(v,bool) or not isinstance(v,(int,float)) or not math.isfinite(v) or not 0<=v<=maximum:raise ValueError()
        return int(v)
    try:
        # Native v2 has a bounded adaptive disk window. Keep the existing web/v1
        # contract unchanged, including its four-item and fixed-budget checks.
        adaptive=value.get('worker_version')=='ios-cache-v2' and value.get('storage')=='disk'
        items=value.get('items')
        if not isinstance(items,list) or len(items)>(64 if adaptive else 4):return None
        result=[]
        for item in items:
            if not isinstance(item,dict) or item.get('state') not in ('ready','downloading','retrying','partial','waiting','queued','oversized','budget','storage-full'):return None
            loaded=number(item.get('loaded_bytes'),256*1024*1024);total=number(item.get('total_bytes'),256*1024*1024)
            if loaded>total:return None
            result.append({'id':number(item.get('id'),2**53-1),'loaded_bytes':loaded,'total_bytes':total,'state':item['state'],'retries':number(item.get('retries',0),1000000)})
            if item.get('failure_reason') in ('unsupported-response','representation-changed','storage-incomplete','buffer-limit','download-failed'):
                result[-1]['failure_reason']=item['failure_reason']
        maximum=(1024 if adaptive else 512)*1024*1024
        limit=number(value.get('limit_bytes',96*1024*1024),maximum)
        used=sum(x['loaded_bytes'] for x in result)
        if adaptive:
            if limit not in (0,256*1024*1024,512*1024*1024,1024*1024*1024):return None
            if len({x['id'] for x in result})!=len(result):return None
            # Installed items remain until AVPlayer releases them, so a shrink
            # or Off can temporarily retain more than the newly selected limit.
            # These observations never authorize playback or allocate storage.
            resident=number(value.get('resident_bytes'),maximum)
            if used>resident:return None
            used=resident
        elif limit not in (96*1024*1024,512*1024*1024) or used>limit:return None
        version=value.get('worker_version')
        identity={'worker_version':version} if isinstance(version,str) and re.fullmatch(r'[a-zA-Z0-9._-]{1,32}',version) else {}
        return {**identity,'storage':'disk' if value.get('storage')=='disk' else 'memory','state':value['state'],'downloaded_bytes':used,'limit_bytes':limit,'items':result,'player_seconds':number(value.get('player_seconds',0),86400),'sample_age_seconds':number(value.get('sample_age_seconds',0),15)}
    except (ValueError,TypeError,OverflowError):return None
