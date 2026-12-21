"""Bound admission to XCTest on a simulator host with sustained excessive load."""
import json,math,re,subprocess,time
from pathlib import Path

def wait_for_host(sample,*,clock=time.monotonic,sleep=time.sleep,limit=12.0,required=3,interval=30.0,timeout=1200.0,report=lambda v:None):
    start=clock();stable=errors=0
    while clock()-start < timeout:
        try:
            load=float(sample())
            if not math.isfinite(load) or load<0:raise ValueError('Invalid load measurement')
        except (ValueError,subprocess.SubprocessError,OSError) as error:
            stable=0;errors+=1;report({'elapsedSeconds':round(clock()-start,2),'measurementError':type(error).__name__,'consecutiveErrors':errors})
            if errors>=3:raise RuntimeError('Host load could not be measured reliably') from error
        else:
            if clock()-start>=timeout:break
            errors=0;stable=stable+1 if load<=limit else 0
            report({'elapsedSeconds':round(clock()-start,2),'oneMinuteLoad':load,'consecutiveHealthy':stable,'maximumLoad':limit})
            if stable>=required:return {'elapsedSeconds':round(clock()-start,2),'oneMinuteLoad':load,'consecutiveHealthy':stable,'maximumLoad':limit}
        remaining=timeout-(clock()-start)
        if remaining>0:sleep(min(interval,remaining))
    raise TimeoutError('Simulator host load did not settle before the bounded XCTest admission deadline')

def read_load():
    raw=subprocess.check_output(['sysctl','-n','vm.loadavg'],text=True,stderr=subprocess.PIPE,timeout=10)
    match=re.fullmatch(r'\s*\{\s*([0-9.]+)\s+[0-9.]+\s+[0-9.]+\s*\}\s*',raw)
    if not match:raise ValueError('Unrecognized sysctl load response')
    return float(match[1])

if __name__=='__main__':
    started=time.monotonic()
    try:
        result=wait_for_host(read_load,report=lambda v:print(json.dumps(v),flush=True))
    except (TimeoutError,RuntimeError) as error:
        Path('build/host-readiness.json').write_text(json.dumps({'status':'unhealthy','elapsedSeconds':round(time.monotonic()-started,2),'error':type(error).__name__,'reason':str(error)},indent=2)+'\n')
        raise
    Path('build/host-readiness.json').write_text(json.dumps({'status':'ready',**result},indent=2)+'\n')
    print('Simulator host load admission passed; unchanged XCTest suite must still pass.',flush=True)
