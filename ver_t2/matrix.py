"""Run the job matrix (3 parallel workers) and append summaries to results/summary.jsonl.
usage: python3 matrix.py <group> [<group> ...]"""
import json
import os
import sys
from multiprocessing import Pool

from run import check, OUT

ALL = ('F1', 'F2', 'F3', 'F4', 'F5', 'F6', 'F7', 'F8')
B = dict(N=3, phases=(3,), steal_to='lost')
CAP = dict(max_states=4_000_000, time_limit=1200)

JOBS = {
    # ---- spec v0.1 as written
    'spec': [
        ('s_n3_c0', dict(B)),
        ('s_n3_c0_fs', dict(B, fsusp=True)),
        ('s_n3_c1t', dict(B, crashes=1)),
        ('s_n3_c1c', dict(B, crashes=1, kinds=('core',))),
        ('s_n3_c1t_noswp', dict(B, crashes=1, sweep=False)),
        ('s_n3_2ph_c1t', dict(B, phases=(2, 2), crashes=1)),
        ('s_n4_c0', dict(B, N=4, phases=(4,))),
        ('s_n4_c1t', dict(B, N=4, phases=(4,), crashes=1)),
        ('s_n3_fw1', dict(B, fwatch=1)),
    ],
    'spec2': [
        ('s_n3_c2t', dict(B, crashes=2)),
        ('s_n4_c2t', dict(B, N=4, phases=(3,), crashes=2)),
        ('s_n3_any_c0', dict(B, steal_to='any')),
    ],
    'fixed': [
        ('f_n3_c0', dict(B, fixes=ALL)),
        ('f_n3_c0_fs', dict(B, fsusp=True, fixes=ALL)),
        ('f_n3_c1t', dict(B, crashes=1, fixes=ALL)),
        ('f_n3_c1c', dict(B, crashes=1, kinds=('core',), fixes=ALL)),
        ('f_n3_c1tc_fs', dict(B, crashes=1, kinds=('tile', 'core'), fsusp=True, fixes=ALL)),
        ('f_n3_c1t_noswp', dict(B, crashes=1, sweep=False, fixes=ALL)),
        ('f_n3_2ph_c1t', dict(B, phases=(2, 2), crashes=1, fixes=ALL)),
        ('f_n4_c0', dict(B, N=4, phases=(4,), fixes=ALL)),
        ('f_n4_c1t', dict(B, N=4, phases=(4,), crashes=1, fixes=ALL)),
        ('f_n3_fw1', dict(B, fwatch=1, fixes=ALL)),
    ],
    'fixed2': [
        ('f_n3_c2t', dict(B, crashes=2, fixes=ALL)),
        ('f_n4_c2t', dict(B, N=4, phases=(3,), crashes=2, fixes=ALL)),
        ('f_n4_c2t_all', dict(B, N=4, phases=(3,), crashes=2, links='all', fixes=ALL)),
        ('f_n3_any_c0', dict(B, steal_to='any', fixes=ALL)),
        ('f_n3_any_c1t', dict(B, steal_to='any', crashes=1, fixes=ALL)),
    ],
    'q1': [
        ('s_n3_ph12_c2t', dict(B, phases=(1, 2), crashes=2)),
        ('f_n3_ph12_c2t', dict(B, phases=(1, 2), crashes=2, fixes=ALL)),
        ('f_n3_ph12_c2t_noF2', dict(B, phases=(1, 2), crashes=2, fixes=tuple(f for f in ALL if f != 'F2'))),
        ('f_n3_ph12_c2t_noswp', dict(B, phases=(1, 2), crashes=2, sweep=False, fixes=ALL)),
    ],
    'hops': [
        ('h_s_n3_c1t', dict(B, crashes=1, hops=True)),
        ('h_f_n3_c1t', dict(B, crashes=1, hops=True, fixes=ALL)),
        ('h_s_n3_c2t', dict(B, crashes=2, hops=True, liveness=False)),
        ('h_f_n4_c0', dict(B, N=4, phases=(4,), hops=True, fixes=ALL, liveness=False)),
    ],
    'occ': [
        ('o_s_n3_c0_nopor', dict(B, por=False)),
        ('o_f_n3_c0_nopor', dict(B, por=False, fixes=ALL)),
        ('o_f_n3_c1t_nopor', dict(B, crashes=1, por=False, fixes=ALL)),
        ('o_f_n4_c0_nopor', dict(B, N=4, phases=(4,), por=False, fixes=ALL, liveness=False)),
    ],
    'ablate': [
        ('a_noF1_n3_c1t', dict(B, crashes=1, fixes=tuple(f for f in ALL if f != 'F1'))),
        ('a_noF3_n3_c1t', dict(B, crashes=1, fixes=tuple(f for f in ALL if f != 'F3'))),
        ('a_noF4_n3_c0', dict(B, fixes=tuple(f for f in ALL if f != 'F4'))),
        ('a_noF7_n3_c0', dict(B, fixes=tuple(f for f in ALL if f != 'F7'))),
        ('a_noF8_n3_c1t', dict(B, crashes=1, fixes=tuple(f for f in ALL if f != 'F8'))),
        ('a_noF5_n3_c2t', dict(B, crashes=2, fixes=tuple(f for f in ALL if f != 'F5'))),
        ('a_noF6_n3_c2t', dict(B, crashes=2, fixes=tuple(f for f in ALL if f != 'F6'))),
    ],
    'n4': [
        ('s_n4m3_c0', dict(B, N=4, phases=(3,))),
        ('f_n4m3_c0', dict(B, N=4, phases=(3,), fixes=ALL)),
        ('s_n4m2_c1t', dict(B, N=4, phases=(2,), crashes=1)),
        ('f_n4m2_c1t', dict(B, N=4, phases=(2,), crashes=1, fixes=ALL)),
        ('f_n4m3_c1t', dict(B, N=4, phases=(3,), crashes=1, fixes=ALL)),
        ('f_n4m2_c1t_noswp', dict(B, N=4, phases=(2,), crashes=1, sweep=False, fixes=ALL)),
    ],
    'fw': [
        ('s_n3m2_fw1', dict(B, phases=(2,), fwatch=1)),
        ('f_n3m2_fw1', dict(B, phases=(2,), fwatch=1, fixes=ALL)),
    ],
    'q1b': [
        ('f9_n3_ph12_c2t', dict(B, phases=(1, 2), crashes=2, fixes=ALL + ('F9',))),
        ('f9noF2_n3_ph12_c2t', dict(B, phases=(1, 2), crashes=2, fixes=tuple(f for f in ALL if f != 'F2') + ('F9',))),
        ('f9_n3_ph12_c2t_noswp', dict(B, phases=(1, 2), crashes=2, sweep=False, fixes=ALL + ('F9',))),
        ('f9_n3_2ph_c1t', dict(B, phases=(2, 2), crashes=1, fixes=ALL + ('F9',))),
    ],
    'n4b': [
        ('f_n4m2_c0', dict(B, N=4, phases=(2,), fixes=ALL, max_states=8_000_000)),
        ('s_n4m2_c0', dict(B, N=4, phases=(2,), max_states=8_000_000)),
        ('f_n4m2_c1t_d2', dict(B, N=4, phases=(2,), crashes=1, depth=2, fixes=ALL, max_states=8_000_000)),
    ],
    'hfw': [
        ('h_s_n3m2_fw1', dict(B, phases=(2,), fwatch=1, hops=True, liveness=False)),
        ('h_f3off_n3m2_fw1', dict(B, phases=(2,), fwatch=1, hops=True, liveness=False,
                                  fixes=tuple(f for f in ALL if f != 'F3'))),
    ],
    'f10': [
        ('f10_n3_c0', dict(B, fixes=ALL + ('F10',))),
        ('f10_n3_c1c', dict(B, crashes=1, kinds=('core',), fixes=ALL + ('F10',))),
        ('f10_n3_c1t', dict(B, crashes=1, fixes=ALL + ('F10',))),
        ('f10_n3_c2t', dict(B, crashes=2, fixes=ALL + ('F10',))),
        ('f10_n3_2ph_c1t', dict(B, phases=(2, 2), crashes=1, fixes=ALL + ('F10',))),
        ('f10_n3_ph12_c2t', dict(B, phases=(1, 2), crashes=2, fixes=ALL + ('F10',))),
    ],
}


def one(job):
    label, kw = job
    kw = dict(kw)
    live = kw.pop('liveness', True)
    cap = dict(CAP)
    for k in ('max_states', 'time_limit'):
        if k in kw:
            cap[k] = kw.pop(k)
    try:
        s = check(label, liveness=live, **cap, **kw)
    except Exception as e:  # keep the matrix going
        import traceback
        traceback.print_exc()
        s = dict(label=label, error=repr(e))
    with open(os.path.join(OUT, 'summary.jsonl'), 'a') as f:
        f.write(json.dumps(s) + '\n')
    return s


if __name__ == '__main__':
    jobs = []
    for g in sys.argv[1:]:
        jobs += JOBS[g]
    os.makedirs(OUT, exist_ok=True)
    with Pool(int(os.environ.get('WORKERS', '3')), maxtasksperchild=1) as p:
        for s in p.imap_unordered(one, jobs):
            print('DONE', s.get('label'), s.get('states'), s.get('viol'), s.get('agef_bad'), s.get('fair_scc'), flush=True)
