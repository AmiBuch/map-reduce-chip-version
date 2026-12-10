"""Seeded-bug self-check. Each bug is a model option (cfg.bugs); default is off.
Each run must report the named violation; the same config without the bug must not."""
import json
import os
from run import check, OUT

ALL = ('F1', 'F2', 'F3', 'F4', 'F5', 'F6', 'F7', 'F8')
B = dict(N=3, phases=(3,), steal_to='lost', fixes=ALL)
CASES = [
    ('B1', 'R-T1 order inverted: victim sends SNAPSHOT before STEAL_RESP', dict(B, crashes=1), 'LOSS-UNEXPECTED'),
    ('B2', 'thief forgets own_dirty after it receives a stolen task', dict(B, crashes=1), 'LOSS-UNEXPECTED'),
    ('B3', 'grant without the DONE check (TASK step 5 skipped)', dict(B, crashes=1), 'T-S4'),
    ('B4', 'phase advance when one task of the phase is still missing', dict(B, phases=(2, 2)), 'T-S2'),
    ('B5', 'DONE accepted without a matching lease', dict(B, fsusp=True), 'T-S3'),
]

if __name__ == '__main__':
    lines = []
    for bug, text, kw, expect in CASES:
        s_bug = check('selfcheck_' + bug, liveness=False, bugs=(bug,), max_states=3_000_000, **kw)
        s_ok = check('selfcheck_' + bug + '_clean', liveness=False, max_states=3_000_000, **kw)
        caught = expect in s_bug['viol']
        clean = not s_ok['viol']
        lines.append('%s (%s): expected %s; with bug: %s (%d states); without bug: %s (%d states) -> %s' % (
            bug, text, expect, s_bug['viol'] or 'none', s_bug['states'], s_ok['viol'] or 'none', s_ok['states'],
            'CAUGHT' if caught and clean else 'NOT CAUGHT'))
        print(lines[-1], flush=True)
    with open(os.path.join(OUT, 'selfcheck.txt'), 'w') as f:
        f.write('\n'.join(lines) + '\n')
