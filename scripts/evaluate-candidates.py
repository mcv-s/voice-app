"""Measure optional CPU model exports with the same public speech fixture as Mac QA.

Pass the weights directory, clip-1.wav, then one or more of xasr-catalog,
xasr (release tarball) and granite. For xasr-catalog use build/model-cache/xasr
after running scripts/cache-models.py xasr.
Use Python 3.13 with sherpa-onnx 2.0.4, tokenizers, numpy and onnxruntime.
"""
import hashlib, json, pathlib, re, statistics, sys, tarfile, time, wave
import numpy as np

root, wav = map(pathlib.Path, sys.argv[1:3])
def verified(name, digest):
    path = root / name
    with path.open('rb') as stream:
        if hashlib.file_digest(stream, 'sha256').hexdigest() != digest:
            raise ValueError('Checksum mismatch for ' + name)
    return path

with wave.open(str(wav), 'rb') as stream:
    assert stream.getnchannels() == 1 and stream.getsampwidth() == 2 and stream.getframerate() == 16000
    audio = np.frombuffer(stream.readframes(stream.getnframes()), '<i2').astype(np.float32) / 32768
truth = "and so my fellow americans ask not what your country can do for you ask what you can do for your country".split()

def measure(name, decode):
    samples = []
    for _ in range(4):
        start = time.perf_counter()
        text = decode()
        samples.append(time.perf_counter() - start)
    row = list(range(len(truth) + 1))
    for i, word in enumerate(re.findall('[a-z]+', text.lower())):
        nxt = [i+1]
        for j, target in enumerate(truth):
            nxt.append(min(row[j] + (word != target), row[j+1]+1, nxt[j]+1))
        row = nxt
    print(json.dumps(dict(model=name, audio=len(audio)/16000, first=samples[0],
                          median=statistics.median(samples[1:]), wer=row[-1]/len(truth))), flush=True)

if 'xasr-catalog' in sys.argv:
    import sherpa_onnx as sherpa
    catalog = pathlib.Path(__file__).resolve().parent.parent / 'iScribr/ModelCatalog.json'
    assets = next(item['files'] for item in json.loads(catalog.read_text()) if item['id'] == 'xasr')
    files = {asset['role']: str(verified(asset['path'], asset['checksum'])) for asset in assets}
elif 'xasr' in sys.argv:
    import sherpa_onnx as sherpa
    archive = verified('xasr.tar.bz2', '5d02c36d7b44e886b7c8f0d8e051f8713acab96c264bb6ef9e718be39a6a2224')
    files = {}
    with tarfile.open(archive) as tar:
        for part in tar:
            path = pathlib.PurePosixPath(part.name)
            role = path.name.split('-')[0].split('.')[0]
            if part.isfile() and role in ('encoder','decoder','joiner','tokens'):
                tar.extract(part, root, filter='data')
                files[role] = str(root/path)

if 'xasr' in sys.argv or 'xasr-catalog' in sys.argv:
    recognizer = sherpa.OfflineRecognizer.from_transducer(**files, num_threads=2, provider='cpu',
                                                         model_type='transducer', feature_dim=80)
    def recognize():
        stream = recognizer.create_stream()
        stream.accept_waveform(16000, audio)
        recognizer.decode_stream(stream)
        return stream.result.text
    measure('X-ASR catalog' if 'xasr-catalog' in sys.argv else 'X-ASR release', recognize)

if 'granite' in sys.argv:
    import onnxruntime as ort
    from tokenizers import Tokenizer
    model = verified('model.int8.onnx', '3db95700883af468c8b78c09131ede9302b273e8388c1467a778a02f1d00c632')
    tokenizer = Tokenizer.from_file(str(verified('tokenizer.json', 'a1c3ca763ce0690faf0df3456365358547acfdf766122c9e4a69be8e8708042e')))
    if not hasattr(tokenizer, 'decode'):
        tokenizer = tokenizer.compile()
    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    session = ort.InferenceSession(str(model), options, providers=['CPUExecutionProvider'])
    def transcribe():
        data = np.append(audio,np.float32(0)) if len(audio)%320 == 160 else audio
        ids = session.run(None, {'waveforms': data[None]})[0][0]
        keep = np.concatenate([[True], ids[1:] != ids[:-1]]) & (ids != 0)
        return tokenizer.decode(ids[keep].tolist(), skip_special_tokens=True)
    measure('Granite 5 TurboCTC int8', transcribe)
