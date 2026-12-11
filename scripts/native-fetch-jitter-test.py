#!/usr/bin/env python3
"""Exercise bounded jitter and refusal categories without a real network."""
from pathlib import Path
import io,json,signal,ssl,subprocess,sys,tempfile,time,urllib.error
from contextlib import contextmanager
from unittest.mock import patch
import fetch_transport_core as f


class Clock:
    """Model elapsed real-timer time without installing process signals."""
    def __init__(self, delay=0, interval=0):
        self.now = 100
        self.handler = object()
        self.timer = (self.now + delay if delay else None, interval)
        self.waits = []

    def monotonic(self): return self.now
    def advance(self, seconds): self.now += seconds
    def sleep(self, seconds):
        self.waits.append(seconds)
        self.advance(seconds)

    def gettimer(self, which):
        assert which == signal.ITIMER_REAL
        end, interval = self.timer
        return (max(0, end - self.now) if end is not None else 0, interval)

    def settimer(self, which, seconds, interval=0):
        old = self.gettimer(which)
        self.timer = (self.now + seconds if seconds else None, interval)
        return old

    def setsignal(self, which, handler):
        assert which == signal.SIGALRM
        old, self.handler = self.handler, handler
        return old

    @contextmanager
    def installed(self):
        with patch.object(f.time, 'monotonic', self.monotonic), \
             patch.object(f.time, 'sleep', self.sleep), \
             patch.object(f.signal, 'getsignal', side_effect=lambda _: self.handler), \
             patch.object(f.signal, 'signal', side_effect=self.setsignal) as handler, \
             patch.object(f.signal, 'getitimer', side_effect=self.gettimer), \
             patch.object(f.signal, 'setitimer', side_effect=self.settimer) as timer:
            yield handler, timer


def nested_deadlines():
    for original in (None, 150):
        for fail in (False, True):
            clock = Clock()
            previous = clock.handler
            token = f.DEADLINE.set(original)
            error = RuntimeError('nested fixture failure')
            try:
                with clock.installed(), patch.object(f, 'TOTAL_SECONDS', 10):
                    with f.acquisition_deadline():
                        assert f.DEADLINE.get() == 110
                        clock.advance(3)
                        try:
                            with f.acquisition_deadline():
                                assert f.DEADLINE.get() == 110, 'inner deadline extended outer budget'
                                assert f.remaining() == 7
                                clock.advance(1)
                                if fail: raise error
                        except RuntimeError as exc:
                            assert exc is error
                        assert f.DEADLINE.get() == 110, 'outer deadline not restored'
                        with patch.object(f, 'TOTAL_SECONDS', 2), f.acquisition_deadline():
                            assert f.DEADLINE.get() == 106
                            clock.advance(1)
                        assert f.DEADLINE.get() == 110 and f.remaining() == 5, 'outer deadline not restored'
                    assert f.DEADLINE.get() == original, 'original deadline not restored'
                    assert clock.handler is previous and clock.gettimer(signal.ITIMER_REAL) == (0, 0)
            finally:
                f.DEADLINE.reset(token)


def alarm_recovery():
    for delay in (4, 30):
        for fail in (False, True):
            clock = Clock(delay, 7)
            previous = clock.handler
            original = f.DEADLINE.get()
            error = RuntimeError('alarm fixture failure')
            with clock.installed() as (handler, timer), patch.object(f, 'TOTAL_SECONDS', 10):
                try:
                    with f.acquisition_deadline():
                        if delay == 4:
                            assert clock.handler is previous
                            assert not handler.called and not timer.called, 'earlier alarm replaced'
                        else:
                            assert clock.handler is not previous
                            assert clock.gettimer(signal.ITIMER_REAL) == (10, 0)
                        clock.advance(1)
                        with patch.object(f, 'TOTAL_SECONDS', 2 if delay == 30 else 10), f.acquisition_deadline():
                            assert f.DEADLINE.get() == (103 if delay == 30 else 110)
                            clock.advance(1)
                            if fail: raise error
                        assert f.DEADLINE.get() == 110
                        assert clock.gettimer(signal.ITIMER_REAL) == (delay - 2 if delay == 4 else 8, 7 if delay == 4 else 0), 'elapsed timer or interval lost'
                except RuntimeError as exc:
                    assert fail and exc is error
                assert f.DEADLINE.get() == original, 'exception leaked deadline'
                assert clock.handler is previous, 'original signal handler not restored'
                assert clock.gettimer(signal.ITIMER_REAL) == (delay - 2, 7), 'elapsed timer or interval lost'
                if delay == 4: assert not handler.called and not timer.called


def shared_budget(log):
    clock = Clock()
    seen = []
    def transfer():
        seen.append(f.remaining())
        clock.advance(3)
        if len(seen) == 1: raise urllib.error.URLError('reset')
        return b'pinned'
    def validate(value):
        assert value == b'pinned' and f.remaining() == 2
        clock.advance(1)
        assert f.remaining() == 1
    with clock.installed(), patch.object(f, 'TOTAL_SECONDS', 10), \
         patch.object(f.random, 'uniform', return_value=2):
        assert f.acquire('shared-budget', transfer, validate, pin='fixture', log=log) == b'pinned'
        assert seen == [10, 5] and clock.waits == [2]
        assert f.DEADLINE.get() is None
    rows = [json.loads(line) for line in log.read_text().splitlines()]
    rows = [row for row in rows if row['name'] == 'shared-budget']
    assert [row['remaining_seconds'] for row in rows if row['state'] == 'started'] == [10, 5]
    assert rows[-1]['state'] == 'success' and rows[-1]['total_elapsed_seconds'] == 9


def signal_child():
    """Only this bounded child exercises real SIGALRM delivery."""
    previous = signal.getsignal(signal.SIGALRM)
    timer = signal.getitimer(signal.ITIMER_REAL)
    def unrelated(*_): raise AssertionError('caller alarm fired')
    try:
        signal.signal(signal.SIGALRM, unrelated)
        for stage in ('transfer', 'validation'):
            signal.setitimer(signal.ITIMER_REAL, 2, .5)
            started = time.monotonic()
            with patch.object(f, 'TOTAL_SECONDS', .03):
                try:
                    with f.acquisition_deadline():
                        f.acquire('blocked-' + stage,
                                  lambda: time.sleep(1) if stage == 'transfer' else b'pinned',
                                  lambda _: time.sleep(1) if stage == 'validation' else None, pin='fixture')
                except f.FetchError as exc:
                    assert 'total deadline exceeded' in str(exc)
                else: raise AssertionError('total deadline ignored during ' + stage)
            assert time.monotonic() - started < .5
            assert f.DEADLINE.get() is None and signal.getsignal(signal.SIGALRM) is unrelated
            remaining, interval = signal.getitimer(signal.ITIMER_REAL)
            assert 1 < remaining < 2 and interval == .5
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)
        if timer[0]: signal.setitimer(signal.ITIMER_REAL, *timer)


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
        nested_deadlines()
        alarm_recovery()
        shared_budget(log)
        subprocess.run([sys.executable, '-B', __file__, '--signal-child'], check=True, timeout=5)
    print('OK jitter ranges, retry categories, integrity refusal, nested deadlines and signal recovery')

if __name__=='__main__':
    if sys.argv[1:] == ['--signal-child']: signal_child()
    else: main()
