import argparse, json, sys, time, urllib.request, urllib.error

p = argparse.ArgumentParser()
p.add_argument('--file', required=True)
p.add_argument('--prefix', default='comfy_video/rife_test')
p.add_argument('--model', default='rife_v4.26_heavy.safetensors')
p.add_argument('--multiplier', type=int, default=2)
p.add_argument('--fps', type=float, default=50)
a = p.parse_args()

wf = {
    '1': {'class_type': 'LoadVideo', 'inputs': {'file': a.file}},
    '2': {'class_type': 'GetVideoComponents', 'inputs': {'video': ['1', 0]}},
    '3': {'class_type': 'FrameInterpolationModelLoader', 'inputs': {'model_name': a.model}},
    '4': {'class_type': 'FrameInterpolate', 'inputs': {'interp_model': ['3', 0], 'images': ['2', 0], 'multiplier': a.multiplier}},
    '5': {'class_type': 'CreateVideo', 'inputs': {'images': ['4', 0], 'fps': a.fps}},
    '6': {'class_type': 'SaveVideo', 'inputs': {'video': ['5', 0], 'filename_prefix': a.prefix, 'format': 'mp4'}},
}

def call(path, body=None, timeout=60):
    data = None if body is None else json.dumps(body).encode('utf-8')
    req = urllib.request.Request('http://127.0.0.1:8188' + path, data=data, headers={'Content-Type': 'application/json'} if data else {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        print('HTTP', e.code, e.read().decode('utf-8')[:4000], flush=True)
        raise

print('submitting RIFE: file=%s multiplier=%s fps=%s' % (a.file, a.multiplier, a.fps), flush=True)
res = call('/prompt', {'prompt': wf, 'client_id': 'probe-rife'})
print('response', json.dumps(res, ensure_ascii=False)[:1000], flush=True)
pid = res.get('prompt_id')
if not pid:
    sys.exit(1)
t0 = time.time(); last = ''
while time.time() - t0 < 1800:
    h = call('/history/' + pid)
    e = h.get(pid)
    if e:
        st = e.get('status', {})
        s = st.get('status_str')
        if s == 'error':
            print('ERROR:', json.dumps(st, ensure_ascii=False)[:4000]); sys.exit(2)
        if s == 'success':
            print('DONE in %.1fs' % (time.time() - t0), flush=True)
            print('outputs', json.dumps(e.get('outputs', {}), ensure_ascii=False)[:1500]); break
    q = call('/queue')
    qs = 'running' if any(x[1] == pid for x in q.get('queue_running', [])) else ('pending' if any(x[1] == pid for x in q.get('queue_pending', [])) else 'gone')
    if qs != last:
        print('queue:', qs, 'at %.1fs' % (time.time() - t0), flush=True); last = qs
    time.sleep(2)
else:
    print('TIMEOUT'); sys.exit(3)
