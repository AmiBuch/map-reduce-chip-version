"""Run one named configuration and write a compact report to ver_t2/results/<label>.txt.

usage: python3 run.py <label> [key=value ...]
  values are python literals, e.g. N=4 phases=(2,2) crashes=1 kinds=('tile','core')
  fixes=('F1','F3') sweep=False sweep_guard='sticky' steal_to='lost'
"""
import ast
import os
import sys
import time

from model import Model, Cfg
from checker import (explore, trace, fmt_trace, describe_state, ag_ef_goal, fair_cycles,
                     cycle_in, edge_desc)

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'results')


def check(label, liveness=True, time_limit=1200, max_states=6_000_000, **kw):
    cfg = Cfg(**kw)
    m = Model(cfg)
    lines = []
    P = lines.append
    P('# %s' % label)
    P('config: %s' % cfg.name())
    t0 = time.time()
    R = explore(m, graph=liveness, time_limit=time_limit, max_states=max_states)
    P('states=%d edges=%d maxdepth=%d explore=%.1fs%s' % (R.nstates, R.nedges, R.maxdepth, R.time_explore,
                                                          ' TRUNCATED' if R.truncated else ''))
    summ = dict(label=label, cfg=cfg.name(), states=R.nstates, edges=R.nedges, truncated=R.truncated)
    P('max FIFO occupancy per link: ' + ', '.join('%d->%d:%d' % (s, d, R.maxocc[i]) for i, (s, d) in enumerate(m.link_list)))
    summ['maxocc'] = max(R.maxocc) if R.maxocc else 0
    if cfg.hops:
        P('max hops per steal: empty(own REQ back)=%d, got(REQ+RESP)=%d' % (R.maxhops['empty'], R.maxhops['got']))
    P('events: ' + ', '.join('%s=%d' % (k, v[0]) for k, v in sorted(R.events.items())))
    summ['events'] = {k: v[0] for k, v in R.events.items()}
    # safety
    if R.viol:
        for name, (sid, ei, txt) in sorted(R.viol.items()):
            P('\n!! VIOLATION %s: %s' % (name, txt))
            P(fmt_trace(trace(R, sid, ei)))
    else:
        P('safety T-S1..T-S4 + loss classification: no violation')
    summ['viol'] = sorted(R.viol)
    # losses
    if R.loss:
        P('\ntask-loss events (task no longer held by any live mechanism):')
        for why, (cnt, (sid, ei), g) in sorted(R.loss.items()):
            P(' - %s: %d edges' % (why, cnt))
        for why, (cnt, (sid, ei), g) in sorted(R.loss.items()):
            P('\n  shortest example for [%s], task %s:' % (why, m.gn(g)))
            P(fmt_trace(trace(R, sid, ei)))
    else:
        P('no task-loss event')
    summ['loss'] = {k: v[0] for k, v in R.loss.items()}
    for evn in ('dup', 'sweep', 'circling'):
        if evn in R.events:
            sid, ei = R.events[evn][1]
            P('\nshortest trace to first "%s" event:' % evn)
            P(fmt_trace(trace(R, sid, ei)))
    if liveness and not R.truncated:
        t1 = time.time()
        bad = ag_ef_goal(R)
        P('\nAG EF done (premise: a live tile with a working core; no further env events): %s (%d bad states) [%.1fs]' % (
            'HOLDS' if not bad else 'FAILS', len(bad), time.time() - t1))
        summ['agef_bad'] = len(bad)
        if bad:
            sid = min(bad, key=lambda i: R.depth[i])
            # is it a deadlock?
            n_out = R.e_off[sid + 1] - R.e_off[sid]
            P('shortest path to a state from which DONE is unreachable (%d outgoing edges):' % n_out)
            P(fmt_trace(trace(R, sid)))
            P(describe_state(R, sid))
            lostbad = sum(1 for i in bad if R.lostm[i])
            P('bad states with a lost task: %d of %d' % (lostbad, len(bad)))
            dead = [i for i in bad if R.e_off[i + 1] == R.e_off[i]]
            P('bad states that are deadlocks (no successor): %d' % len(dead))
            if dead:
                sid = min(dead, key=lambda i: R.depth[i])
                P('shortest deadlock:')
                P(fmt_trace(trace(R, sid)))
                P(describe_state(R, sid))
        # reachable lost-states that still reach done
        lr = sum(1 for i in range(R.nstates) if R.lostm[i] and R.reach[i])
        lt = sum(1 for i in range(R.nstates) if R.lostm[i])
        P('states with a lost task: %d, of which can still reach DONE: %d' % (lt, lr))
        t1 = time.time()
        fair = fair_cycles(R)
        P('weakly-fair non-progress SCCs: %d (of %d non-trivial SCCs) [%.1fs]' % (len(fair), R.nscc_nontriv, time.time() - t1))
        summ['fair_scc'] = len(fair)
        fl = [c for c in fair if any(R.lostm[i] for i in c)]
        fn = [c for c in fair if not any(R.lostm[i] for i in c)]
        P('  fair SCCs containing a lost task: %d; without a lost task: %d' % (len(fl), len(fn)))
        summ['fair_lost'], summ['fair_nolost'] = len(fl), len(fn)
        for title, group in (('WITHOUT a lost task', fn), ('WITH a lost task', fl)):
            if not group:
                continue
            comp = min(group, key=lambda c: min(R.depth[i] for i in c))
            P('\n[fair non-progress cycle %s]' % title)
            entry = min(comp, key=lambda i: R.depth[i])
            P('stem to fair non-progress cycle (SCC size %d):' % len(comp))
            P(fmt_trace(trace(R, entry)))
            P(describe_state(R, entry))
            cyc = cycle_in(R, comp, entry)
            P('cycle (repeats for ever):')
            P(fmt_trace([edge_desc(R, s, e) for (s, e) in cyc]))
    P('total %.1fs' % (time.time() - t0))
    summ['time'] = round(time.time() - t0, 1)
    os.makedirs(OUT, exist_ok=True)
    with open(os.path.join(OUT, label + '.txt'), 'w') as f:
        f.write('\n'.join(lines) + '\n')
    print('\n'.join(lines[:12]))
    print('SUMMARY', summ)
    sys.stdout.flush()
    return summ


if __name__ == '__main__':
    label = sys.argv[1]
    kw = {}
    live = True
    for a in sys.argv[2:]:
        k, v = a.split('=', 1)
        if k == 'liveness':
            live = ast.literal_eval(v)
            continue
        kw[k] = ast.literal_eval(v)
    check(label, liveness=live, **kw)
