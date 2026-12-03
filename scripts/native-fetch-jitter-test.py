#!/usr/bin/env python3
"""Exercise bounded jitter and refusal categories without a real network."""
from pathlib import Path
import io,json,ssl,sys,tempfile,time,urllib.error
from unittest.mock import patch
import fetch_transport_core as f


def main():
    assert f.BACKOFF_BASE == 2 and f.BACKOFF_CAP == 60 and f.ATTEMPTS == 4
    payload=b'pinned';pin=f.digest(payload)
    with tempfile.TemporaryDirectory(prefix='fetch-jitter-') as tmp:
        log=Path(tmp)/'attempts.jsonl'
        with patch.object(f.urllib.request,'urlopen',side_effect=[urllib.error.URLError('reset'),io.BytesIO(payload)]) as get,patch.object(f.time,'sleep') as sleep,patch.object(f.random,'uniform',return_value=1.25) as jitter:
            assert f.bytes_url('https://example.invalid',pin,log=log)==payload
            assert get.call_count==2 and sleep.call_args.args==(1.25,) and jitter.call_args.args==(0,2)
        rows=[json.loads(s) for s in log.read_text().splitlines()]
        assert [r['attempt'] for r in rows if r['state']=='started']==[1,2]
        assert all(r['total_budget_seconds']==900 for r in rows)
        with patch.object(f.urllib.request,'urlopen',side_effect=urllib.error.URLError('offline')) as get,patch.object(f.time,'sleep') as sleep,patch.object(f.random,'uniform',side_effect=lambda a,b:b):
            try:f.bytes_url('https://example.invalid',pin)
            except OSError:pass
            else:raise AssertionError('persistent failure accepted')
            assert get.call_count==4 and [r.args[0] for r in sleep.call_args_list]==[2,4,8]
        for error in [urllib.error.HTTPError('url',403,'denied',{},None),urllib.error.HTTPError('url',408,'denied',{},None),urllib.error.URLError(ssl.SSLCertVerificationError('bad certificate'))]:
            with patch.object(f.urllib.request,'urlopen',side_effect=error) as get,patch.object(f.time,'sleep') as sleep:
                try:f.bytes_url('https://example.invalid',pin)
                except OSError:pass
                else:raise AssertionError('nonretryable error accepted')
                assert get.call_count==1 and not sleep.called
        for code in [429,500,501,599]:assert f.transient(urllib.error.HTTPError('url',code,'retry',{},None))
        assert f.transient(urllib.error.URLError(ssl.SSLEOFError('EOF')))
        with patch.object(f.urllib.request,'urlopen',return_value=io.BytesIO(b'wrong')) as get,patch.object(f.time,'sleep') as sleep:
            try:f.bytes_url('https://example.invalid',pin)
            except ValueError:pass
            else:raise AssertionError('wrong digest accepted')
            assert get.call_count==1 and not sleep.called
        for attempt in range(1,15):
            for fraction in [0,.5,1]:
                with patch.object(f.random,'uniform',side_effect=lambda a,b:b*fraction):
                    delay=f.backoff(attempt)
                assert 0<=delay<=min(60,2*2**(attempt-1))
        with patch.object(f,'TOTAL_SECONDS',.02):
            started=time.monotonic()
            try:f.acquire('blocked',lambda:time.sleep(1),lambda _:None,pin='fixture')
            except OSError:pass
            else:raise AssertionError('total deadline ignored')
            assert time.monotonic()-started<.5
    print('OK jitter ranges, retry categories, integrity refusal and total deadline')

if __name__=='__main__':main()
