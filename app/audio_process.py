"""Bounded process supervision without a duration or output-size cutoff."""
import os
from pathlib import Path
import selectors
import subprocess
import time


def run_audio(args, *, output=None, idle_timeout=120):
    """FFmpeg callers emit -progress pipe:1; only stalled work expires.

    Keep only the final 128 KiB of diagnostics, never read an audio file into
    memory, and watch output writes as well as advancing media timestamps.
    """
    process=subprocess.Popen(args,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    selector=selectors.DefaultSelector()
    stderr=bytearray();line_buffer=bytearray();last=time.monotonic();clock=-1;size=-1;stamp=None
    for stream in (process.stdout,process.stderr):
        os.set_blocking(stream.fileno(),False);selector.register(stream,selectors.EVENT_READ)
    try:
        while selector.get_map() or process.poll() is None:
            for key,_ in selector.select(timeout=min(1,idle_timeout)):
                try:chunk=os.read(key.fileobj.fileno(),65536)
                except BlockingIOError:continue
                if not chunk:
                    selector.unregister(key.fileobj);continue
                if key.fileobj is process.stderr:
                    stderr.extend(chunk)
                    if len(stderr)>131072:del stderr[:-131072]
                else:
                    line_buffer.extend(chunk)
                    while b'\n' in line_buffer:
                        raw,_,rest=line_buffer.partition(b'\n');line_buffer=bytearray(rest)
                        name,_,value=raw.partition(b'=')
                        if name in (b'out_time_us',b'total_size'):
                            try:n=int(value)
                            except ValueError:continue
                            if name==b'out_time_us' and n>clock:clock=n;last=time.monotonic()
                            if name==b'total_size' and n>size:size=n;last=time.monotonic()
                    if len(line_buffer)>4096:line_buffer.clear()
            if output:
                try:
                    st=Path(output).stat();current=(st.st_size,st.st_mtime_ns)
                    if current!=stamp:stamp=current;last=time.monotonic()
                except FileNotFoundError:pass
            if process.poll() is None and time.monotonic()-last>idle_timeout:
                raise subprocess.TimeoutExpired(args,idle_timeout)
        code=process.wait()
        if code:raise subprocess.CalledProcessError(code,args,stderr=bytes(stderr))
        return subprocess.CompletedProcess(args,code,stderr=bytes(stderr))
    finally:
        if process.poll() is None:process.kill()
        process.wait();selector.close();process.stdout.close();process.stderr.close()
