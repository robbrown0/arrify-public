"""Reconcile explicit downloaded playback without overriding a newer intent."""
import hashlib
import json
import math
import re
from .library import PlaybackConflict
from .native_auth import NativeError
from .native_playback import snapshot


def fence(state):
    d=state['listening']
    return [d['owner'],d['epoch'],d['revision'],state['current'],d['intent'],d['play_id'],bool(d['playing'])]


def observe(listening,uid):
    """One authenticated snapshot, including the full bounded queue of IDs."""
    with listening.a.lock:
        state=listening.load(uid);value=snapshot(listening.public(state))
        value['upcoming_track_ids']=list(state['upcoming'])
        binding=state.get('_downloaded_playback_binding',{})
        return {'playback':value,'queue_id':binding.get('queue'),'occurrence_id':binding.get('occurrence')}


def reconcile(listening,library,uid,data,authorize):
    allowed={'operation_id','device_id','device_name','expected','ids','position_seconds','duration_seconds',
             'playing','observed','output','collection_id','name','queue_id','occurrence_id'}
    if not isinstance(data,dict) or set(data)-allowed:
        raise NativeError(400,'invalid_request','Invalid downloaded playback request.')
    operation=data.get('operation_id');ids=data.get('ids');expected=data.get('expected')
    if (not isinstance(operation,str) or not re.fullmatch(r'[a-f0-9-]{36}',operation)
            or not isinstance(ids,list) or not 1<=len(ids)<=10000
            or any(type(i) is not int or not 0<i<2**53 for i in ids) or len(set(ids))!=len(ids)
            or type(data.get('playing')) is not bool
            or not isinstance(data.get('collection_id'),str) or not re.fullmatch(r'[a-f0-9]{64}',data['collection_id'])
            or not isinstance(data.get('name'),str) or not 1<=len(data['name'])<=120
            or any(not isinstance(data.get(key),str) or not re.fullmatch(r'[a-f0-9-]{36}',data[key]) for key in ('queue_id','occurrence_id'))
            or not isinstance(data.get('device_name',''),str) or len(data.get('device_name',''))>60
            or not isinstance(data.get('output',''),str) or len(data.get('output',''))>80):
        raise NativeError(400,'invalid_request','Invalid downloaded playback selection.')
    fields={'owner_device_id','owner_epoch','queue_revision','current_track_id','intent','play_id','playing'}
    if not isinstance(expected,dict) or set(expected)!=fields:
        raise NativeError(400,'invalid_request','Provide the witnessed playback state.')
    for key in ('owner_epoch','queue_revision','intent','play_id'):
        if type(expected[key]) is not int or not 0<=expected[key]<2**53:
            raise NativeError(400,'invalid_request','Invalid playback fence.')
    if type(expected['playing']) is not bool:raise NativeError(400,'invalid_request','Invalid playback fence.')
    owner,current=expected['owner_device_id'],expected['current_track_id']
    if (owner is not None and (not isinstance(owner,str) or not re.fullmatch(r'[a-f0-9-]{16,64}',owner))
            or current is not None and (type(current) is not int or not 0<current<2**53)):
        raise NativeError(400,'invalid_request','Invalid playback fence.')
    for key in ('position_seconds','duration_seconds'):
        value=data.get(key,0)
        if isinstance(value,bool) or not isinstance(value,(int,float)) or not math.isfinite(value) or not 0<=value<=86400:
            raise NativeError(400,'invalid_request','Invalid playback position.')
    device=listening.device(data)
    observed=data.get('observed','playing' if data['playing'] else 'paused')
    if observed not in ('playing','paused','buffering','interrupted','recovering','failed','needs-gesture'):
        raise NativeError(400,'invalid_request','Invalid playback observation.')
    encoded=json.dumps(data,sort_keys=True,separators=(',',':'),ensure_ascii=True).encode()
    if len(encoded)>256*1024:raise NativeError(400,'invalid_request','Downloaded playback request is too large.')
    fingerprint=hashlib.sha256(encoded).hexdigest()
    witnessed=[owner,expected['owner_epoch'],expected['queue_revision'],current,expected['intent'],expected['play_id'],expected['playing']]

    def inspect():
        authorize()
        state=listening.load(uid);receipt=state.get('_downloaded_playback_receipt')
        if receipt and receipt.get('id')==operation:
            if receipt.get('fingerprint')!=fingerprint:raise PlaybackConflict('Downloaded playback request changed. Choose Play here again.')
            if fence(state)!=receipt.get('after'):raise PlaybackConflict('Playback changed after this download was synchronized.')
            return state,receipt
        if fence(state)!=witnessed:raise PlaybackConflict('Playback changed on another device. Choose where to keep listening.')
        return state,None

    def result(state):
        value=snapshot(listening.public(state))
        value['upcoming_track_ids']=list(state['upcoming'])
        value['downloaded_playback_receipt']={'id':operation,'track_ids':ids}
        return value

    with listening.a.lock:
        state,receipt=inspect()
        if receipt:return result(state)
    for tid in ids:library.track(tid)
    with listening.a.transaction():
        state,receipt=inspect()
        if receipt:return result(state)
        common={'device_id':device,'device_name':data.get('device_name','Native app')}
        binding=state.get('_downloaded_playback_binding',{})
        same=(state['listening']['owner']==device and state['current']==ids[0]
              and binding.get('queue')==data['queue_id'] and binding.get('occurrence')==data['occurrence_id'])
        if same:
            # Pause/seek/shuffle within an occurrence must not create a new
            # play ID or duplicate listening history. Public queue operations
            # retain the current song while replacing this explicit queue.
            if state['upcoming']!=ids[1:]:
                listening._command(uid,{**common,'action':'clear','expected_revision':state['listening']['revision']})
                state=listening.load(uid)
                if ids[1:]:listening._command(uid,{**common,'action':'queue','ids':ids[1:],'expected_revision':state['listening']['revision']})
        else:
            # This private argument is never read from a request body. The full
            # prior-state fence authorizes this one explicit local selection.
            listening._command(uid,{**common,'action':'play','ids':ids,'expected_revision':state['listening']['revision'],
                'playback_context':{'kind':'downloads','id':data['collection_id'],'name':data['name']}},explicit_selection_owner=True)
        state=listening.load(uid);d=state['listening']
        listening._command(uid,{**common,'action':'seek','owner_epoch':d['epoch'],'expected_revision':d['revision'],
            'expected_current':ids[0],'position':data.get('position_seconds',0),'playing':data['playing']})
        state=listening.load(uid);d=state['listening']
        listening._command(uid,{**common,'action':'heartbeat','owner_epoch':d['epoch'],'intent':d['intent'],
            'expected_current':ids[0],'position':data.get('position_seconds',0),'duration':data.get('duration_seconds',0),
            'observed':observed,'profile':'original','quality':'Original','output':data.get('output','')})
        state=listening.load(uid)
        state['_downloaded_playback_binding']={'queue':data['queue_id'],'occurrence':data['occurrence_id']}
        state['_downloaded_playback_receipt']={'id':operation,'fingerprint':fingerprint,'after':fence(state)}
        listening.a.db.execute('UPDATE player SET state=? WHERE user_id=?',(json.dumps(state),uid))
        value=result(state)
    if listening.events:listening.events.publish(uid)
    return value
