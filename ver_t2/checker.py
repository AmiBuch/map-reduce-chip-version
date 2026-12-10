"""Exhaustive BFS + safety invariants + AG EF done + weak-fair non-progress cycle search."""
import marshal
import sys
import time
from array import array
from collections import deque

from model import Model, Cfg, ENV_KINDS, CDEAD, PHASE, CORE


class Result:
    pass


def explore(model, graph=True, time_limit=1200, max_states=6_000_000, verbose=True):
    t0 = time.time()
    m = model
    N = m.N
    init = m.init()
    # marshal version 2 has no back-references: equal states give equal bytes.
    # (version >= 3 emits references that depend on reference counts, so equal states
    # could get different keys.)
    loads = marshal.loads

    def dumps(x):
        return marshal.dumps(x, 2)
    ids = {}
    keys = []
    parent = array('i')
    pedge = array('i')
    depth = array('i')
    lostm = []           # lost mask per state
    goal = bytearray()
    prem = bytearray()
    e_off = array('q', [0])
    e_dst = array('i')
    e_cls = array('i')
    e_env = bytearray()
    red = bytearray()
    cls_ids = {}
    cls_names = []
    R = Result()
    R.viol = {}          # name -> (sid, edge index or -1, text)
    R.events = {}        # name -> [count, (sid, eidx)]
    R.loss = {}          # class -> [count, (sid, eidx), task]
    R.maxocc = [0] * len(m.link_list)
    R.maxhops = {'empty': 0, 'got': 0}
    R.truncated = False

    def add(st, par, pe, dep):
        k = dumps(st)
        i = ids.get(k)
        if i is not None:
            return i, False
        i = len(keys)
        ids[k] = i
        keys.append(k)
        parent.append(par)
        pedge.append(pe)
        depth.append(dep)
        lostm.append(m.lost(st))
        done, tiles = st[0], st[1]
        goal.append(1 if m.curphase(done) >= m.nph else 0)
        prem.append(1 if any(r is not None and r[CORE] != CDEAD for r in tiles) else 0)
        # occupancy
        for li, q in enumerate(st[2]):
            if len(q) > R.maxocc[li]:
                R.maxocc[li] = len(q)
        # state invariants
        cp = m.curphase(done)
        for x, r in enumerate(tiles):
            if r is None:
                continue
            k2 = r[PHASE]
            for j in range(min(k2, m.nph)):
                if m.pm[j] & ~done:
                    R.viol.setdefault('T-S2', (i, -1, 'QU%d in phase %d while phase %d not all DONE' % (x, k2, j)))
            if k2 > cp:
                R.viol.setdefault('T-S1', (i, -1, 'QU%d phase %d beyond DONE phase %d' % (x, k2, cp)))
        if cp >= m.nph and done != m.ALL:
            R.viol.setdefault('T-S1', (i, -1, 'job end with tasks not DONE'))
        return i, True

    def ev(name, sid, ei):
        e = R.events.get(name)
        if e is None:
            R.events[name] = [1, (sid, ei)]
        else:
            e[0] += 1

    init = m.canon(init)
    add(init, -1, -1, 0)
    head = 0
    while head < len(keys):
        if time.time() - t0 > time_limit or len(keys) > max_states:
            R.truncated = True
            break
        sid = head
        st = loads(keys[sid])
        head += 1
        succs = m.succ(st)
        red.append(1 if (len(succs) == 1 and succs[0][2] and 'tau' in succs[0][2]) else 0)
        lo = lostm[sid]
        dep = depth[sid] + 1
        for ei, (cls, nst, info, _) in enumerate(succs):
            nst = m.canon(nst)
            j, new = add(nst, sid, ei, dep)
            if graph:
                ci = cls_ids.get(cls)
                if ci is None:
                    ci = cls_ids[cls] = len(cls_names)
                    cls_names.append(cls)
                e_dst.append(j)
                e_cls.append(ci)
                e_env.append(1 if cls[0] in ENV_KINDS else 0)
            if info:
                if 'viol' in info:
                    R.viol.setdefault(info['viol'].split(':')[0], (sid, ei, info['viol']))
                for k in ('dup', 'sweep', 'abandon', 'phase', 'msglost', 'gift_dead_thief', 'takeover'):
                    if k in info:
                        ev(k if k != 'msglost' else 'msglost_' + str(info[k]), sid, ei)
                if 'circling' in info:
                    ev('circling', sid, ei)
                if 'hops_empty' in info:
                    R.maxhops['empty'] = max(R.maxhops['empty'], info['hops_empty'])
                if 'hops_got' in info:
                    R.maxhops['got'] = max(R.maxhops['got'], info['hops_got'])
            if cls[0] in ('fsusp',):
                ev('fsusp', sid, ei)
            # loss detection
            ln = lostm[j]
            if m.curphase(nst[0]) == m.curphase(st[0]):
                newl = ln & ~lo
            else:
                newl = ln
            if newl:
                kind = cls[0]
                if kind == 'crash_tile':
                    cl = m.classify_crash_loss(st, cls[1], newl)
                elif kind == 'done' and info and 'phase' in info:
                    cl = {g: 'K6 phase start: home task of a dead, not yet adopted tile' for g in m.bits(newl)}
                elif info and info.get('msglost') == 'lost' and 'lost_g' in info:
                    cl = {g: 'K4 STEAL_RESP sent to dead successor (DEAD not yet known)' for g in m.bits(newl)}
                elif info and info.get('msglost') == 'nolink':
                    cl = {g: 'K7 no physical link to successor' for g in m.bits(newl)}
                elif info and 'gift_dead_thief' in info:
                    cl = {g: 'K3b victim gives task to a dead thief' for g in m.bits(newl)}
                else:
                    cl = {g: 'UNEXPECTED(%s)' % kind for g in m.bits(newl)}
                for g, why in cl.items():
                    e = R.loss.get(why)
                    if e is None:
                        R.loss[why] = [1, (sid, ei), g]
                    else:
                        e[0] += 1
                    if why.startswith('UNEXPECTED'):
                        R.viol.setdefault('LOSS-UNEXPECTED', (sid, ei, why + ' task ' + m.gn(g)))
        if graph:
            e_off.append(len(e_dst))
    R.nstates = len(keys)
    R.nedges = len(e_dst)
    R.time_explore = time.time() - t0
    R.maxdepth = max(depth) if depth else 0
    R.model = m
    R.keys = keys
    R.parent, R.pedge, R.depth = parent, pedge, depth
    R.lostm = lostm
    R.goal, R.prem = goal, prem
    R.red = red
    R.e_off, R.e_dst, R.e_cls, R.e_env = e_off, e_dst, e_cls, e_env
    R.cls_names = cls_names
    R.graph = graph and not R.truncated
    return R


# ---------------------------------------------------------------------- traces
def trace(R, sid, extra_edge=-1):
    m = R.model
    path = []
    s = sid
    while s > 0:
        path.append((R.parent[s], R.pedge[s]))
        s = R.parent[s]
    path.reverse()
    lines = []
    for (p, ei) in path:
        st = marshal.loads(R.keys[p])
        lines.append(m.succ(st, desc=True)[ei][3])
    if extra_edge >= 0:
        st = marshal.loads(R.keys[sid])
        lines.append(m.succ(st, desc=True)[extra_edge][3])
    return lines


def fmt_trace(lines):
    return '\n'.join('  %2d. %s' % (i + 1, l) for i, l in enumerate(lines))


def describe_state(R, sid):
    m = R.model
    st = marshal.loads(R.keys[sid])
    done, tiles, links, crU, fwU = st
    out = ['  DONE=%s phase=%d lost=%s' % (m.mstr(done), m.curphase(done), m.mstr(R.lostm[sid]))]
    for x, r in enumerate(tiles):
        if r is None:
            out.append('  T%d: DEAD' % x)
            continue
        core = {-1: 'idle', -2: 'CRASHED'}.get(r[0], 'runs ' + m.gn(r[0]) if r[0] >= 0 else '?')
        out.append('  T%d: core %s OWN=%s lease=%s SHADOW=%s dirty=%d succ=%d pred=%d steal=%s res=%s known=%s adopted=%s' % (
            x, core, m.mstr(r[1]), m.gn(r[2]) if r[2] >= 0 else '-', m.mstr(r[3]), r[4], r[5], r[6],
            'WAIT' if r[8] else 'IDLE', ['none', 'empty', 'timeout', 'got'][r[9]], bin(r[10]), bin(r[7])))
    for li, q in enumerate(links):
        if q:
            s, d = m.link_list[li]
            out.append('  link %d->%d: %s' % (s, d, ', '.join(m.msgstr(x) for x in q)))
    return '\n'.join(out)


# ---------------------------------------------------------------------- liveness
def ag_ef_goal(R):
    """states (premise, not goal) from which no goal state is reachable via non-env edges."""
    n = R.nstates
    off, dst, env = R.e_off, R.e_dst, R.e_env
    # reverse adjacency (non-env edges)
    cnt = array('i', [0]) * (n + 1)
    for s in range(n):
        for e in range(off[s], off[s + 1]):
            if not env[e]:
                cnt[dst[e] + 1] += 1
    for i in range(n):
        cnt[i + 1] += cnt[i]
    rsrc = array('i', [0]) * cnt[n]
    pos = array('i', cnt)
    for s in range(n):
        for e in range(off[s], off[s + 1]):
            if not env[e]:
                d = dst[e]
                rsrc[pos[d]] = s
                pos[d] += 1
    reach = bytearray(R.goal)
    dq = deque(i for i in range(n) if R.goal[i])
    while dq:
        d = dq.popleft()
        for k in range(cnt[d], cnt[d + 1]):
            s = rsrc[k]
            if not reach[s]:
                reach[s] = 1
                dq.append(s)
    bad = [i for i in range(n) if R.prem[i] and not reach[i]]
    R.reach = reach
    return bad


def fair_cycles(R, limit_report=3):
    """weakly-fair SCCs among premise & non-goal states, non-env edges only.
    An SCC is fair iff every class enabled in all its states is taken inside it."""
    n = R.nstates
    off, dst, env, ecls = R.e_off, R.e_dst, R.e_env, R.e_cls
    inset = bytearray(1 if (R.prem[i] and not R.goal[i]) else 0 for i in range(n))
    index = array('i', [-1]) * n
    low = array('i', [0]) * n
    onst = bytearray(n)
    stack = []
    idx = 0
    fair = []
    nscc_nontriv = 0
    for root in range(n):
        if not inset[root] or index[root] != -1:
            continue
        work = [(root, off[root])]
        index[root] = low[root] = idx
        idx += 1
        stack.append(root)
        onst[root] = 1
        while work:
            v, ep = work[-1]
            end = off[v + 1]
            pushed = False
            while ep < end:
                e = ep
                ep += 1
                if env[e]:
                    continue
                w = dst[e]
                if not inset[w]:
                    continue
                if index[w] == -1:
                    work[-1] = (v, ep)
                    index[w] = low[w] = idx
                    idx += 1
                    stack.append(w)
                    onst[w] = 1
                    work.append((w, off[w]))
                    pushed = True
                    break
                elif onst[w]:
                    if index[w] < low[v]:
                        low[v] = index[w]
            if pushed:
                continue
            work.pop()
            if work:
                u = work[-1][0]
                if low[v] < low[u]:
                    low[u] = low[v]
            if low[v] == index[v]:
                comp = []
                while True:
                    w = stack.pop()
                    onst[w] = 0
                    comp.append(w)
                    if w == v:
                        break
                cset = set(comp)
                nontriv = len(comp) > 1 or any(dst[e] == v and not env[e] for e in range(off[v], off[v + 1]))
                if not nontriv:
                    continue
                nscc_nontriv += 1
                # fairness test
                enabled_all = None
                taken = set()
                for s in comp:
                    if R.red[s]:
                        # tau-reduced state: its full enabled set is a superset of the next state's
                        for e in range(off[s], off[s + 1]):
                            if dst[e] in cset:
                                taken.add(ecls[e])
                        continue
                    en = set()
                    for e in range(off[s], off[s + 1]):
                        if env[e]:
                            continue
                        en.add(ecls[e])
                        if dst[e] in cset:
                            taken.add(ecls[e])
                    enabled_all = en if enabled_all is None else (enabled_all & en)
                if enabled_all <= taken:
                    fair.append(comp)
    R.nscc_nontriv = nscc_nontriv
    return fair


def cycle_in(R, comp, start):
    """shortest cycle start -> ... -> start inside comp; returns list of (sid, eidx)."""
    cset = set(comp)
    off, dst, env = R.e_off, R.e_dst, R.e_env
    prev = {}
    dq = deque()
    for e in range(off[start], off[start + 1]):
        if env[e] or dst[e] not in cset:
            continue
        w = dst[e]
        if w == start:
            return [(start, e - off[start])]
        if w not in prev:
            prev[w] = (start, e - off[start])
            dq.append(w)
    while dq:
        v = dq.popleft()
        for e in range(off[v], off[v + 1]):
            if env[e] or dst[e] not in cset:
                continue
            w = dst[e]
            if w == start:
                path = [(v, e - off[v])]
                while v != start:
                    path.append(prev[v])
                    v = prev[v][0]
                path.reverse()
                return path
            if w not in prev:
                prev[w] = (v, e - off[v])
                dq.append(w)
    return []


def edge_desc(R, sid, ei):
    st = marshal.loads(R.keys[sid])
    return R.model.succ(st, desc=True)[ei][3]
