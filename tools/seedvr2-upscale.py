import argparse, json, sys, time, urllib.request, urllib.error

p = argparse.ArgumentParser()
p.add_argument('--file', required=True)
p.add_argument('--prefix', default='comfy_video/seedvr2_test')
p.add_argument('--multiplier', type=float, default=2.0)
p.add_argument('--seed', type=int, default=42)
p.add_argument('--color', default='lab')
p.add_argument('--sampler', default='euler')
p.add_argument('--scheduler', default='simple')
p.add_argument('--overlap', type=int, default=4)
a = p.parse_args()

wf = {
    '1': {'class_type': 'LoadVideo', 'inputs': {'file': a.file}},
    '2': {'class_type': 'GetVideoComponents', 'inputs': {'video': ['1', 0]}},
    '3': {'class_type': 'ResizeImageMaskNode', 'inputs': {'input': ['2', 0], 'resize_type': 'scale by multiplier', 'resize_type.multiplier': a.multiplier, 'scale_method': 'lanczos'}},
    '4': {'class_type': 'SeedVR2Preprocess', 'inputs': {'resized_images': ['3', 0]}},
    '5': {'class_type': 'VAELoader', 'inputs': {'vae_name': 'seedvr2_ema_vae_fp16.safetensors'}},
    '6': {'class_type': 'VAEEncodeTiled', 'inputs': {'pixels': ['4', 0], 'vae': ['5', 0], 'tile_size': 512, 'overlap': 128, 'temporal_size': 64, 'temporal_overlap': 8}},
    '7': {'class_type': 'UNETLoader', 'inputs': {'unet_name': 'seedvr2_3b_int8_convrot.safetensors', 'weight_dtype': 'default'}},
    '14': {'class_type': 'SeedVR2TemporalChunk', 'inputs': {'latent': ['6', 0], 'temporal_overlap': a.overlap, 'chunking_mode': 'auto'}},
    '8': {'class_type': 'SeedVR2Conditioning', 'inputs': {'model': ['7', 0], 'vae_conditioning': ['14', 0]}},
    '9': {'class_type': 'KSampler', 'inputs': {'model': ['7', 0], 'positive': ['8', 0], 'negative': ['8', 1], 'latent_image': ['14', 0], 'seed': a.seed, 'steps': 1, 'cfg': 1.0, 'sampler_name': a.sampler, 'scheduler': a.scheduler, 'denoise': 1.0}},
    '15': {'class_type': 'SeedVR2TemporalMerge', 'inputs': {'latents': ['9', 0], 'temporal_overlap': ['14', 1]}},
    '10': {'class_type': 'VAEDecodeTiled', 'inputs': {'samples': ['15', 0], 'vae': ['5', 0], 'tile_size': 512, 'overlap': 128, 'temporal_size': 64, 'temporal_overlap': 8}},
    '11': {'class_type': 'SeedVR2PostProcessing', 'inputs': {'images': ['10', 0], 'original_resized_images': ['3', 0], 'color_correction_method': a.color}},
    '12': {'class_type': 'CreateVideo', 'inputs': {'images': ['11', 0], 'fps': ['2', 2]}},
    '13': {'class_type': 'SaveVideo', 'inputs': {'video': ['12', 0], 'filename_prefix': a.prefix, 'format': 'mp4'}},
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

print('submitting SeedVR2: file=%s multiplier=%s' % (a.file, a.multiplier), flush=True)
res = call('/prompt', {'prompt': wf, 'client_id': 'probe-seedvr2'})
print('response', json.dumps(res, ensure_ascii=False)[:1200], flush=True)
pid = res.get('prompt_id')
if not pid:
    sys.exit(1)
t0 = time.time(); last = ''
while time.time() - t0 < 3600:
    h = call('/history/' + pid)
    e = h.get(pid)
    if e:
        st = e.get('status', {})
        s = st.get('status_str')
        if s == 'error':
            print('ERROR:', json.dumps(st, ensure_ascii=False)[:5000]); sys.exit(2)
        if s == 'success':
            print('DONE in %.1fs' % (time.time() - t0), flush=True)
            print('outputs', json.dumps(e.get('outputs', {}), ensure_ascii=False)[:1500]); break
    q = call('/queue')
    qs = 'running' if any(x[1] == pid for x in q.get('queue_running', [])) else ('pending' if any(x[1] == pid for x in q.get('queue_pending', [])) else 'gone')
    if qs != last:
        print('queue:', qs, 'at %.1fs' % (time.time() - t0), flush=True); last = qs
    time.sleep(3)
else:
    print('TIMEOUT'); sys.exit(3)
