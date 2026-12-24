#!/usr/bin/env python3
"""Decode and compare a timestamp-matched SideScreen diagnostic frame pair."""
import array
import sys
import argparse
import json
import shutil
import subprocess
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('directory', type=Path)
parser.add_argument('--ffmpeg', default=shutil.which('ffmpeg'))
args = parser.parse_args()
if not args.ffmpeg:
    parser.error('Specify --ffmpeg /path/to/ffmpeg')
root = args.directory
meta = json.loads((root / 'metadata.json').read_text())
width, height = meta['width'], meta['height']
ten_bit = meta.get('format') == 'p010le'
pixel_format = 'p010le' if ten_bit else 'nv12'
extension = 'p010' if ten_bit else 'nv12'
scale = 4 if ten_bit else 1

def run(*arguments):
    subprocess.run([args.ffmpeg, '-hide_banner', '-v', 'error', '-y', *arguments], check=True)

run('-i', str(root / 'after.annexb'), '-frames:v', '1', '-pix_fmt', pixel_format,
    '-f', 'rawvideo', str(root / f'after.{extension}'))
for name in ('before', 'after'):
    run('-f', 'rawvideo', '-pixel_format', pixel_format, '-video_size', f'{width}x{height}',
        '-i', str(root / f'{name}.{extension}'), '-vf',
        'scale=in_color_matrix=bt709:in_range=tv:out_range=pc,format=rgb24',
        '-frames:v', '1', str(root / f'{name}.png'))
run('-i', str(root / 'before.png'), '-i', str(root / 'after.png'),
    '-filter_complex', 'hstack', '-frames:v', '1', str(root / 'comparison.png'))
def samples(name):
    raw = (root / f'{name}.{extension}').read_bytes()
    if not ten_bit:
        return raw
    words = array.array('H', raw)
    if sys.byteorder != 'little': words.byteswap()
    assert all(value & 63 == 0 for value in words), 'P010 padding bits must be zero'
    return [value >> 6 for value in words]

before, after = samples('before'), samples('after')
assert len(before) == len(after) == width * height * 3 // 2
pixels = width * height

def stats(pairs):
    histogram = [0] * (1024 if ten_bit else 256)
    count = total = maximum = 0
    for a, b in pairs:
        error = abs(a - b)
        histogram[error] += 1
        count += 1
        total += error
        maximum = max(maximum, error)
    if not count:
        return {'samples': 0}
    cumulative = 0
    percentile = 0
    for error, frequency in enumerate(histogram):
        cumulative += frequency
        if cumulative >= count * .99:
            percentile = error
            break
    return {'samples': count, 'mean_absolute_error': total / count / scale,
            'maximum_error': maximum / scale, 'p99_absolute_error': percentile / scale,
            'unchanged_percent': histogram[0] * 100 / count}

report = {'timestamp': meta['timestamp'], 'width': width, 'height': height,
          'format': pixel_format,
          'note': 'Errors normalized to 8-bit YUV units; forced keyframe. PNG previews are 8-bit, raw comparison retains native precision.',
          'luma': stats(zip(before[:pixels], after[:pixels])),
          'dark_luma_source_below_64': stats((a, b) for a, b in zip(before[:pixels], after[:pixels]) if a < 64 * scale),
          'chroma': stats(zip(before[pixels:], after[pixels:]))}
(root / 'comparison-report.json').write_text(json.dumps(report, indent=2) + '\n')
print(json.dumps(report, indent=2))
