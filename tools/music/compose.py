#!/usr/bin/python3
"""compose.py - writes src/musicdata.inc: the six tracks of music.asm as NOTE rows, and checks them
(melody on its scale, every note within an octave of its instrument's reference, at most 6 notes starting
together). Run: /usr/bin/python3 tools/music/compose.py src/musicdata.inc
Instruments: 0 pad (ref 60), 1 pluck (72), 2 bass (36), 3 bell (84). Tick = sixteenth, bar = 16."""
import sys
PAD, PLUCK, BASS, BELL = 0, 1, 2, 3
REF = {PAD: 60, PLUCK: 72, BASS: 36, BELL: 84}
NAMES = {}
def n(name):
    """'D5' / 'F#4' / 'Bb3' -> MIDI."""
    pcs = {'C':0,'D':2,'E':4,'F':5,'G':7,'A':9,'B':11}
    p = pcs[name[0]]; i = 1
    while i < len(name) and name[i] in '#b':
        p += 1 if name[i] == '#' else -1; i += 1
    return 12 * (int(name[i:]) + 1) + p

class Track:
    def __init__(s, label, title, bpm, bars, scale, chords):
        s.label, s.title, s.bpm, s.bars, s.scale, s.chords = label, title, bpm, bars, scale, chords
        s.notes = []
    def add(s, bar, step, inst, note, vel):
        s.notes.append((bar * 16 + step, inst, n(note) if isinstance(note, str) else note, vel))

def pads(t, voicings, beats=(0, 8), vel=60, bars=None):
    for b in (bars if bars is not None else range(t.bars)):
        for st in beats:
            for p in voicings[b % len(voicings)]:
                t.add(b, st, PAD, p, vel)

# ---- Hearth: title, D minor, 72 bpm, 16 bars, Dm Bb F C x4 -------------------------------------------------
hearth = Track('trk_hearth', 'Hearth', 72, 16, ['D','F','G','A','C'], ['Dm','Bb','F','C'])
pads(hearth, [['D4','F4','A4'], ['D4','F4','Bb4'], ['C4','F4','A4'], ['C4','E4','G4']], vel=58)
bass_h = [('D2','A2'), ('Bb1','F2'), ('F2','C3'), ('C2','G2')]
for b in range(16):
    r, f = bass_h[b % 4]
    hearth.add(b, 0, BASS, r, 80); hearth.add(b, 8, BASS, f, 70)
mel_h = {0: [(0,'A5'),(12,'G5')], 1: [(0,'F5'),(8,'D5')], 2: [(0,'A5'),(8,'C6')], 3: [(0,'G5')],
         4: [(0,'A5'),(8,'F5')], 5: [(0,'D5'),(12,'F5')], 6: [(0,'C6'),(8,'A5')], 7: [(0,'G5'),(12,'A5')],
         8: [(0,'F5'),(8,'A5')], 9: [(0,'D6')], 10: [(0,'C6'),(12,'A5')], 11: [(0,'G5')],
         12: [(0,'A5'),(8,'F5')], 13: [(0,'D5'),(8,'F5')], 14: [(0,'A5'),(8,'C6')], 15: [(0,'G5'),(12,'A5')]}
for b, ns in mel_h.items():
    for st, p in ns: hearth.add(b, st, BELL, p, 78)
arp_h = [['D4','F4','A4','F4'], ['D4','F4','Bb4','F4'], ['F4','A4','C5','A4'], ['E4','G4','C5','G4']]
for b in range(8, 16):
    ch = arp_h[b % 4]
    for k in range(8): hearth.add(b, 2 * k, PLUCK, ch[k % 4], 46)

# ---- Meadow: day, G major pentatonic, 66 bpm, 16 bars, G Em C D x4 -----------------------------------------
meadow = Track('trk_meadow', 'Meadow', 66, 16, ['G','A','B','D','E'], ['G','Em','C','D'])
pads(meadow, [['G3','B3','D4'], ['G3','B3','E4'], ['G3','C4','E4'], ['F#3','A3','D4']], vel=52)
mel_m = {0: [(0,'B4'),(4,'D5'),(6,'E5'),(8,'D5'),(12,'B4')], 2: [(0,'E5'),(4,'D5'),(8,'B4'),(12,'G4')],
         4: [(0,'D5'),(2,'E5'),(4,'G5'),(8,'E5'),(12,'D5')], 6: [(0,'E5'),(4,'D5'),(6,'B4'),(8,'A4')],
         8: [(0,'G5'),(4,'E5'),(8,'D5'),(10,'E5'),(12,'D5')], 10: [(0,'E5'),(4,'G5'),(8,'E5'),(12,'D5')],
         12: [(0,'B4'),(4,'D5'),(6,'E5'),(8,'D5'),(12,'B4')], 14: [(0,'E5'),(4,'D5'),(8,'A4'),(12,'B4')]}
for b, ns in mel_m.items():
    for st, p in ns: meadow.add(b, st, PLUCK, p, 62)
for b in range(8, 16):
    meadow.add(b, 0, BASS, ['G2','E2','C2','D2'][b % 4], 72)

# ---- Nocturne: night, A minor, 56 bpm, 12 bars, Am F C Em x3 -----------------------------------------------
noct = Track('trk_nocturne', 'Nocturne', 56, 12, ['A','B','C','D','E','F','G'], ['Am','F','C','Em'])
pads(noct, [['A3','C4','E4'], ['A3','C4','F4'], ['G3','C4','E4'], ['G3','B3','E4']], vel=50)
for b in range(12):
    noct.add(b, 0, BASS, ['A1','F1','C2','E2'][b % 4], 62)
mel_n = {0: [(4,'E5')], 1: [(4,'C6')], 2: [(4,'G5')], 3: [(4,'B5')],
         4: [(0,'A5'),(8,'C6')], 5: [(0,'A5'),(8,'F5')], 6: [(0,'E5'),(8,'G5')], 7: [(0,'B5')],
         8: [(4,'A5')], 9: [(4,'F5')], 10: [(4,'E5')], 11: [(8,'E5')]}
for b, ns in mel_n.items():
    for st, p in ns: noct.add(b, st, BELL, p, 70)

# ---- Depths: underground, E phrygian, 50 bpm, 12 bars, Em F Em Dm x3 ---------------------------------------
depths = Track('trk_depths', 'Depths', 50, 12, ['E','F','G','A','B','C','D'], ['Em','F','Em','Dm'])
pads(depths, [['G3','B3','E4'], ['A3','C4','F4'], ['G3','B3','E4'], ['A3','D4','F4']], beats=(0,), vel=40)
for b in range(12):
    depths.add(b, 0, BASS, 'E2', 70)
mel_d = {0: [(0,'E5')], 2: [(4,'G5')], 4: [(0,'B5')], 6: [(8,'A5')], 8: [(0,'F5')], 10: [(4,'E5')]}
for b, ns in mel_d.items():
    for st, p in ns: depths.add(b, st, BELL, p, 64)

# ---- The Fallen King: boss, D minor, 132 bpm, 8 bars, Dm Dm Bb A x2 ----------------------------------------
king = Track('trk_king', 'The Fallen King', 132, 8, ['D','E','F','G','A','Bb','C#'], ['Dm','Dm','Bb','A'])
stab = [['D4','F4','A4'], ['D4','F4','A4'], ['D4','F4','Bb4'], ['C#4','E4','A4']]
for b in range(8):
    for st in (0, 8):
        for p in stab[b % 4]: king.add(b, st, PAD, p, 64)
    root = ['D2','D2','Bb1','A1'][b % 4]
    for k in range(8): king.add(b, 2 * k, BASS, root, 84 if k % 2 == 0 else 70)
    ost = [['D5','A4','F5','A4'], ['D5','A4','F5','A4'], ['D5','Bb4','F5','Bb4'], ['C#5','A4','E5','A4']][b % 4]
    for k in range(16): king.add(b, k, PLUCK, ost[k % 4], 50 if k % 4 else 62)
    king.add(b, 0, BELL, ['D6','A5','Bb5','C#6','D6','F6','D6','E6'][b], 86)

# ---- Dawn: the ending, D major, 76 bpm, 16 bars D A Bm G x4 + a held D ------------------------------------
dawn = Track('trk_dawn', 'Dawn', 76, 17, ['D','E','F#','G','A','B','C#'], ['D','A','Bm','G'])
pads(dawn, [['D4','F#4','A4'], ['C#4','E4','A4'], ['D4','F#4','B4'], ['D4','G4','B4']], vel=56, bars=range(16))
pads(dawn, [['D4','F#4','A4']], beats=(0,), vel=60, bars=[16])
for b in range(16):
    r, f = [('D2','A2'), ('A1','E2'), ('B1','F#2'), ('G1','D2')][b % 4]
    dawn.add(b, 0, BASS, r, 78); dawn.add(b, 8, BASS, f, 68)
dawn.add(16, 0, BASS, 'D2', 80)
mel_w = {0: [(0,'A5'),(12,'F#5')], 1: [(0,'E5'),(8,'A5')], 2: [(0,'F#5'),(8,'D6')], 3: [(0,'B5')],
         4: [(0,'A5'),(8,'F#5')], 5: [(0,'E5'),(8,'C#6')], 6: [(0,'D6'),(8,'B5')], 7: [(0,'G5'),(12,'A5')],
         8: [(0,'F#5'),(8,'A5')], 9: [(0,'E5'),(8,'A5')], 10: [(0,'B5'),(8,'D6')], 11: [(0,'D6'),(8,'B5')],
         12: [(0,'A5'),(8,'F#5')], 13: [(0,'E5'),(8,'C#6')], 14: [(0,'D6'),(8,'F#6')], 15: [(0,'B5'),(8,'A5')],
         16: [(0,'D6')]}
for b, ns in mel_w.items():
    for st, p in ns: dawn.add(b, st, BELL, p, 80)
arp_w = [['D4','F#4','A4','F#4'], ['C#4','E4','A4','E4'], ['D4','F#4','B4','F#4'], ['D4','G4','B4','G4']]
for b in range(4, 16):
    ch = arp_w[b % 4]
    for k in range(8): dawn.add(b, 2 * k, PLUCK, ch[k % 4], 44)

TRACKS = [hearth, meadow, noct, depths, king, dawn]
for t, mi in zip(TRACKS, [BELL, PLUCK, BELL, BELL, PLUCK, BELL]): t.melody = mi

# ---- checks ---------------------------------------------------------------------------------------------
PC = {'C':0,'C#':1,'Db':1,'D':2,'D#':3,'Eb':3,'E':4,'F':5,'F#':6,'Gb':6,'G':7,'G#':8,'Ab':8,'A':9,'A#':10,'Bb':10,'B':11}
bad = 0
for t in TRACKS:
    t.notes.sort(key=lambda x: (x[0], x[1]))
    scale = {PC[x] for x in t.scale}
    starts = {}
    for tick, inst, m, v in t.notes:
        if not (REF[inst] - 12 <= m <= REF[inst] + 12):
            print(f"{t.title}: note {m} out of range for inst {inst}"); bad += 1
        if inst == t.melody and m % 12 not in scale:
            print(f"{t.title}: melody note {m} at tick {tick} off the scale"); bad += 1
        starts[tick] = starts.get(tick, 0) + 1
        if tick >= t.bars * 16:
            print(f"{t.title}: note past the end"); bad += 1
    if max(starts.values()) > 6:
        print(f"{t.title}: {max(starts.values())} notes start together"); bad += 1
    bells = {}
    for tick, inst, m, v in t.notes:
        if inst == BELL: bells[tick // 16] = bells.get(tick // 16, 0) + 1
    print(f"{t.title:16} {t.bpm:3} bpm {t.bars:2} bars {len(t.notes):4} notes, max starts {max(starts.values())}, bells/bar max {max(bells.values()) if bells else 0}")
if bad:
    sys.exit(f"{bad} problem(s)")

out = ["; musicdata.inc - the tracks of music.asm, written by tools/music/compose.py (edit that, then run it):",
       "; keys, tempi and forms from the cohesion plan's briefs. NOTE tick (sixteenths), instrument (0 pad,",
       "; 1 pluck, 2 bass, 3 bell), MIDI note, velocity.", ""]
for t in TRACKS:
    chords = ' '.join(t.chords)
    out.append(f"; {t.title}: {t.bpm} bpm, {t.bars} bars, {chords}")
    out.append("align 4")
    out.append(f"{t.label}:")
    out.append(f"    TRACK {t.bpm}, {t.bars * 16}")
    for tick, inst, m, v in t.notes:
        out.append(f"    NOTE {tick}, {inst}, {m}, {v}")
    out.append("    TEND")
    out.append("")
open(sys.argv[1], 'w').write('\n'.join(out))
