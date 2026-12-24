#!/usr/bin/env python3
"""Extract SideScreen Annex-B video from an Ethernet/IPv4 tcpdump pcap.

Only complete, consecutive frames starting at a keyframe are emitted. A gap
starts a new segment at the next keyframe, avoiding misleading decode damage.
No authentication/control packets are needed or retained in the output.
"""
import argparse
import json
import struct
from pathlib import Path


def extract(source, destination, port=54323):
    frames = {}
    order = []
    with source.open('rb') as capture:
        header = capture.read(24)
        endian = {b'\xd4\xc3\xb2\xa1': '<', b'\xa1\xb2\xc3\xd4': '>',
                  b'\x4d\x3c\xb2\xa1': '<', b'\xa1\xb2\x3c\x4d': '>'}.get(header[:4])
        if not endian or len(header) != 24:
            raise ValueError('Expected classic pcap (not pcapng)')
        link = struct.unpack(endian + 'I', header[20:24])[0] & 0xffff
        if link != 1:
            raise ValueError(f'Expected Ethernet link type 1, got {link}; capture on en0')
        while record := capture.read(16):
            if len(record) != 16:
                raise ValueError('Incomplete pcap record; wait until tcpdump finishes')
            _, _, size, original = struct.unpack(endian + 'IIII', record)
            packet = capture.read(size)
            if len(packet) != size:
                raise ValueError('Incomplete pcap packet; wait until tcpdump finishes')
            if size < original or size < 34:
                continue
            offset, ether = 14, packet[12:14]
            while ether in (b'\x81\x00', b'\x88\xa8') and len(packet) >= offset + 4:
                ether = packet[offset + 2:offset + 4]
                offset += 4
            if ether != b'\x08\x00' or len(packet) < offset + 20:
                continue
            ip = packet[offset:]
            ihl = (ip[0] & 15) * 4
            # IP-fragmented packets cannot be treated as complete UDP datagrams.
            if ip[0] >> 4 != 4 or ihl < 20 or ip[9] != 17 or int.from_bytes(ip[6:8], 'big') & 0x3fff:
                continue
            if len(ip) < ihl + 18:
                continue
            udp = ip[ihl:]
            src, _, length, _ = struct.unpack('!HHHH', udp[:8])
            if src != port or length < 18 or len(udp) < length:
                continue
            data = udp[8:length]
            fid, index, count, flags, reserved = struct.unpack('!IHHBB', data[:10])
            if not count or index >= count or reserved or flags & ~1:
                continue
            if fid not in frames:
                frames[fid] = {'count': count, 'key': bool(flags & 1), 'parts': {}, 'invalid': False}
                order.append(fid)
            frame = frames[fid]
            if frame['count'] != count or frame['key'] != bool(flags & 1):
                frame['invalid'] = True
            payload = data[10:]
            if index in frame['parts'] and frame['parts'][index] != payload:
                frame['invalid'] = True
            frame['parts'][index] = payload

    # Sequence numbers, rather than arrival order, handle UDP reordering.
    first = order[0] if order else 0
    order.sort(key=lambda fid: (fid - first) & 0xffffffff)
    destination.mkdir(parents=True, exist_ok=True)
    segments, current, previous = [], None, None
    incomplete = 0
    for fid in order:
        frame = frames[fid]
        complete = not frame['invalid'] and len(frame['parts']) == frame['count']
        if not complete:
            incomplete += 1
        if not complete or (previous is not None and fid != (previous + 1) & 0xffffffff):
            current = None
        previous = fid
        if not complete:
            continue
        if current is None:
            if not frame['key']:
                continue
            current = {'first_frame': fid, 'frames': 0, 'bytes': bytearray()}
            segments.append(current)
        current['bytes'].extend(b''.join(frame['parts'][i] for i in range(frame['count'])))
        current['frames'] += 1
    outputs = []
    for index, segment in enumerate(segments):
        path = destination / f'segment-{index:03d}.annexb'
        path.write_bytes(segment['bytes'])
        outputs.append({'path': str(path.resolve()), 'frames': segment['frames'],
                        'first_frame': segment['first_frame'], 'bytes': len(segment['bytes'])})
    report = {'observed_frames': len(frames), 'incomplete_frames': incomplete,
              'segments': outputs}
    (destination / 'capture-report.json').write_text(json.dumps(report, indent=2) + '\n')
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('pcap', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--port', type=int, default=54323)
    args = parser.parse_args()
    print(json.dumps(extract(args.pcap, args.output, args.port), indent=2))
