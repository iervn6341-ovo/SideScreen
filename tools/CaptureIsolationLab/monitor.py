"""Record CPU/GPU counters alongside the lab's timestamped phase markers."""
import json
import re
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / 'dist/gpu-comparison-20261028'
OUT.mkdir(parents=True, exist_ok=True)
lab_pid = subprocess.check_output(['pgrep', '-x', 'CaptureIsolationLab'], text=True).split()
ws_pid = subprocess.check_output(['pgrep', '-x', 'WindowServer'], text=True).split()
if len(lab_pid) != 1 or len(ws_pid) != 1:
    raise SystemExit('Expected one lab and one WindowServer process')
stage = 'capture-isolation-' + time.strftime('%H%M%S')
log = Path('/tmp/sidescreen-capture-isolation.log')
start = time.time()
(OUT / (stage + '-metadata.json')).write_text(json.dumps({
    'start': start, 'lab_pid': lab_pid[0], 'windowserver_pid': ws_pid[0],
    'duration_seconds': 240,
}, indent=2))
print(stage, flush=True)
with (OUT / (stage + '-cpu.txt')).open('w') as cpu:
    top = subprocess.Popen(['top', '-l', '241', '-s', '1', '-pid', lab_pid[0],
                            '-pid', ws_pid[0], '-stats', 'pid,command,cpu,mem,threads'],
                           stdout=cpu, stderr=subprocess.STDOUT)
    try:
        with (OUT / (stage + '-gpu.jsonl')).open('w') as gpu:
            while time.time() - start < 240:
                raw = subprocess.check_output(['ioreg', '-r', '-c', 'AGXAccelerator', '-l'], text=True)
                values = {k: int(v) for k, v in re.findall(
                    r'"(Device Utilization %|Renderer Utilization %|Tiler Utilization %)"=(\d+)', raw)}
                values['time'] = time.time()
                gpu.write(json.dumps(values) + '\n')
                gpu.flush()
                if log.exists():
                    (OUT / (stage + '-phases.log')).write_bytes(log.read_bytes())
                time.sleep(1)
    finally:
        top.terminate()
        top.wait()
print('completed', stage, flush=True)
