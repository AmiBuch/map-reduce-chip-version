"""Explicit-state model of the tier 2 ring scheduler (docs/SPEC_T2.md v0.1).

Message-level, untimed. Timers are guarded events. See docs/wp_t2model_report.md
for the abstractions and their justification.

State = (done, tiles, links, crashes_used, fwatch_used)
  done   : int bitmask over global task ids (shared DONE table, SPEC_T2 §3)
  tiles  : tuple of per-tile records, None for a dead tile (crash-stop)
  links  : tuple of FIFOs (tuples of messages), one per directed link in cfg.link_list

Tile record (tuple, field indices below):
  CORE   -1 idle (will read TASK) | -2 crashed | g>=0 running task g (holds its token)
  OWN    bitmask
  LEASE  -1 or g   (token epoch abstracted, see report §2.3)
  SHADOW bitmask
  DIRTY  own_dirty
  SUCC, PRED
  ADOPT  bitmask of tiles (adopted)
  STEAL  0 IDLE | 1 WAITING
  RES    last steal result: 0 none | 1 ring empty | 2 timeout | 3 got a task
  KNOWN  bitmask of tiles this QU knows are dead
  PEND   tuple of pending DEAD notices (d, origin)
  PHASE  phase of this QU
  SHADA  adopted vector of predecessor (only with fix F2, else 0)
  PRESP  pending STEAL_RESP (only with seeded bug B1, else ())

Messages: ('Q', thief, hops) STEAL_REQ ; ('R', thief, g, hops) STEAL_RESP ;
          ('D', d, origin) DEAD ; ('S', own, adopted, phase) SNAPSHOT (phase used only with fix F1).
BEAT is not modelled (watch timeout is a guarded event, R-T2).
"""

CORE, OWN, LEASE, SHADOW, DIRTY, SUCC, PRED, ADOPT, STEAL, RES, KNOWN, PEND, PHASE, SHADA, PRESP = range(15)
IDLE, CDEAD = -1, -2
R_NONE, R_EMPTY, R_TIMEOUT, R_GOT = 0, 1, 2, 3

# environment (unfair, finitely often) transition kinds
ENV_KINDS = {'crash_tile', 'crash_core', 'fsusp', 'fwatch'}


class Cfg:
    DEFAULTS = dict(
        N=3, phases=(3,), crashes=0, kinds=('tile',), fsusp=False, fwatch=0,
        sweep=True, sweep_guard='strict', steal_to='any', links='spec', depth=4,
        fixes=frozenset(), bugs=frozenset(), hops=False, hop_cap=None, por=True,
    )

    def __init__(self, **kw):
        for k, v in self.DEFAULTS.items():
            setattr(self, k, kw.pop(k, v))
        if kw:
            raise ValueError('unknown cfg keys %s' % kw)
        self.fixes = frozenset(self.fixes)
        if 'F8' in self.fixes:
            self.sweep_guard = 'sticky'   # F8: the sweep timer is not reset by a new steal
        self.bugs = frozenset(self.bugs)

    def name(self):
        s = 'N%d ph%s cr%d%s' % (self.N, '+'.join(map(str, self.phases)), self.crashes,
                                  '(' + ','.join(self.kinds) + ')' if self.crashes else '')
        s += ' sweep=%s' % (self.sweep_guard if self.sweep else 'off')
        s += ' st=%s' % self.steal_to
        if self.fsusp: s += ' fsusp'
        if self.fwatch: s += ' fwatch%d' % self.fwatch
        if self.links != 'spec': s += ' links=%s' % self.links
        if self.fixes: s += ' fixes=' + ','.join(sorted(self.fixes))
        if self.bugs: s += ' BUGS=' + ','.join(sorted(self.bugs))
        if self.hops: s += ' hops'
        if not self.por: s += ' noPOR'
        return s


class Model:
    def __init__(self, cfg):
        self.cfg = c = cfg
        N = c.N
        self.N = N
        self.nph = len(c.phases)
        self.base = []
        b = 0
        for n in c.phases:
            self.base.append(b)
            b += n
        self.M = b
        self.ALL = (1 << b) - 1
        self.pm = [((1 << n) - 1) << self.base[k] for k, n in enumerate(c.phases)]
        # home tasks: phase-local index mod N (SPEC C21)
        self.home = [[sum(1 << (self.base[k] + i) for i in range(n) if i % N == t) for t in range(N)]
                     for k, n in enumerate(c.phases)]
        if c.links == 'spec':
            offs = (1, 2)
        else:
            offs = tuple(range(1, N))
        ll = []
        for s in range(N):
            for o in offs:
                d = (s + o) % N
                if d != s and (s, d) not in ll:
                    ll.append((s, d))
        self.link_list = ll
        self.lidx = {p: i for i, p in enumerate(ll)}
        self.in_links = [[i for i, (s, d) in enumerate(ll) if d == t] for t in range(N)]
        self.hop_cap = c.hop_cap if c.hop_cap is not None else 2 * N + 1
        self.gname = {}
        for k, n in enumerate(c.phases):
            for i in range(n):
                self.gname[self.base[k] + i] = 'g%d' % (self.base[k] + i) if self.nph == 1 else 'p%d.%d' % (k, i)

    # ------------------------------------------------------------------ helpers
    def init(self):
        N = self.N
        tiles = []
        for t in range(N):
            tiles.append((IDLE, self.home[0][t], -1,
                          self.home[0][(t - 1) % N] if 'F1' in self.cfg.fixes else 0,
                          1, (t + 1) % N, (t - 1) % N, 0, 0, R_NONE, 0, (), 0, 0, ()))
        return (0, tuple(tiles), tuple(() for _ in self.link_list), 0, 0)

    def curphase(self, done):
        for k in range(self.nph):
            if self.pm[k] & ~done:
                return k
        return self.nph

    def gn(self, g):
        return self.gname[g]

    def bits(self, m):
        return [g for g in range(self.M) if m >> g & 1]

    def mstr(self, m):
        return '{' + ','.join(self.gn(g) for g in self.bits(m)) + '}'

    def msgstr(self, m):
        if m[0] == 'Q':
            return 'STEAL_REQ(T%d)' % m[1]
        if m[0] == 'R':
            return 'STEAL_RESP(T%d,%s)' % (m[1], self.gn(m[2]))
        if m[0] == 'D':
            return 'DEAD(%d,from %d)' % (m[1], m[2])
        return 'SNAPSHOT(%s)' % self.mstr(m[1])

    def after(self, d, known, x):
        """first tile after d in ring order that x does not know dead (x itself if none)."""
        N = self.N
        t = (d + 1) % N
        while t != x and (known >> t & 1 or t == d):
            t = (t + 1) % N
        return t

    def before(self, d, known, x):
        N = self.N
        t = (d - 1) % N
        while t != x and (known >> t & 1 or t == d):
            t = (t - 1) % N
        return t

    def gap(self, p, t):
        """tiles strictly between p and t in ring order (all of them if p == t)."""
        out = []
        a = (p + 1) % self.N
        while a != t:
            out.append(a)
            a = (a + 1) % self.N
        if p == t:
            out = [a2 for a2 in range(self.N) if a2 != t]
        return out

    def send(self, tiles, links, x, dst, msg):
        """returns status; appends to links (list) on 'ok'."""
        if dst == x:
            return 'self'
        if tiles[dst] is None:
            return 'lost'
        li = self.lidx.get((x, dst))
        if li is None:
            return 'nolink'
        if len(links[li]) >= self.cfg.depth:
            return 'full'
        links[li] = links[li] + (msg,)
        return 'ok'

    def phase_start(self, tiles, newph):
        """all live QUs move to newph in the same cycle (SPEC_T2 §8)."""
        F1 = 'F1' in self.cfg.fixes
        F9 = 'F9' in self.cfg.fixes
        hm = self.home[newph]
        for t, r in enumerate(tiles):
            if r is None:
                continue
            r = list(r)
            own = hm[t]
            for a in range(self.N):
                if r[ADOPT] >> a & 1:
                    own |= hm[a]
            if F9:
                # F9: adopt the home tasks of every tile in the ring gap between pred and t
                for a in self.gap(r[PRED], t):
                    own |= hm[a]
            r[OWN] = own
            r[DIRTY] = 1
            r[PHASE] = newph
            r[RES] = R_NONE
            if F1:
                sh = hm[r[PRED]] if r[PRED] != t else 0
                for a in range(self.N):
                    if r[SHADA] >> a & 1:
                        sh |= hm[a]
                if F9 and r[PRED] != t:
                    # the gap of pred as seen by t: tiles between the tile before pred and pred
                    pp = self.before(r[PRED], r[KNOWN], t)
                    for a in self.gap(pp, r[PRED]):
                        if a != t:
                            sh |= hm[a]
                r[SHADOW] = sh
            tiles[t] = tuple(r)

    # ------------------------------------------------------------------ successors
    def succ(self, st, desc=False):
        """yield (cls, newstate, info). cls = (kind, tile, extra). info: dict or None."""
        c = self.cfg
        done, tiles, links, crU, fwU = st
        out = []
        N = self.N
        gph = self.curphase(done)
        if gph >= self.nph:
            return out  # job finished: terminal
        bugs = c.bugs
        fixes = c.fixes
        if c.por:
            # tau-priority: a SNAPSHOT at the head of an in-FIFO of a live tile only writes that
            # tile's SHADOW. It commutes with every other action and disables none (takeover
            # needs the FIFO drained; a crash of either end gives the same result in both
            # orders). Take it alone (confluent tau-prioritisation, see report).
            for li, q in enumerate(links):
                if q and q[0][0] == 'S':
                    x = self.link_list[li][1]
                    if tiles[x] is not None:
                        res = self.process(st, x, li, self.link_list[li][0], q[0], desc)
                        res[2]['tau'] = 1
                        return [res]
        for x in range(N):
            r = tiles[x]
            if r is None:
                continue
            core = r[CORE]
            ph = r[PHASE]
            pm = self.pm[ph] if ph < self.nph else 0
            # ---------------- core: TASK read
            if core == IDLE:
                info = {}
                nr = list(r)
                if nr[LEASE] >= 0 and 'F7' in fixes:
                    # F7: an idle core with a valid lease = reservation made at steal receipt
                    g = nr[LEASE]
                    if not (done >> g & 1):
                        nr[CORE] = g
                        nt = list(tiles)
                        nt[x] = tuple(nr)
                        out.append((('task', x, None), (done, tuple(nt), links, crU, fwU), info,
                                    'T%d core TASK -> grant reserved %s' % (x, self.gn(g)) if desc else None))
                        nr = None
                    else:
                        nr[LEASE] = -1
                if nr is not None and nr[LEASE] >= 0:
                    nr[LEASE] = -1
                    info['abandon'] = 1
                if nr is not None:
                    if 'B3' in bugs:
                        avail = nr[OWN] & pm          # BUG: no DONE check before grant
                    else:
                        nr[OWN] &= ~done
                        avail = nr[OWN] & pm
                    nl = None
                    if avail:
                        g = (avail & -avail).bit_length() - 1
                        if done >> g & 1:
                            info['viol'] = 'T-S4: grant of DONE task %s by QU%d' % (self.gn(g), x)
                        nr[LEASE] = g
                        nr[CORE] = g
                        d = 'T%d core TASK -> grant %s' % (x, self.gn(g)) if desc else None
                    else:
                        d = 'T%d core TASK -> WAIT' % x if desc else None
                        if nr[STEAL] == 0:
                            if nr[SUCC] == x:
                                nr[RES] = R_EMPTY
                                if desc: d += ' (alone: ring empty)'
                            else:
                                nl = list(links)
                                s = self.send(tiles, nl, x, nr[SUCC], ('Q', x, 1 if c.hops else 0))
                                if s == 'full':
                                    nl = None
                                    if desc: d += ' (link full: no steal)'
                                else:
                                    nr[STEAL] = 1
                                    if c.sweep_guard == 'strict':
                                        nr[RES] = R_NONE
                                    if desc: d += ', starts steal: STEAL_REQ(T%d) -> T%d [%s]' % (x, nr[SUCC], s)
                                    if s != 'ok':
                                        info['msglost'] = s
                    nt = list(tiles)
                    nt[x] = tuple(nr)
                    out.append((('task', x, None), (done, tuple(nt), tuple(nl) if nl else links, crU, fwU), info, d))
            # ---------------- core: DONE write
            elif core >= 0:
                g = core
                info = {}
                nr = list(r)
                nt = list(tiles)
                ndone = done
                match = nr[LEASE] == g
                accept = match or 'B5' in bugs
                if accept:
                    if not match:
                        info['viol'] = 'T-S3: DONE of %s by T%d accepted without matching lease' % (self.gn(g), x)
                    if done >> g & 1:
                        info['dup'] = 1
                    ndone = done | (1 << g)
                    nr[LEASE] = -1
                    nr[OWN] &= ~(1 << g)
                    d = 'T%d core DONE(%s) accepted%s' % (x, self.gn(g), ' (DUPLICATE)' if info.get('dup') else '') if desc else None
                else:
                    info['stale'] = 1
                    d = 'T%d core DONE(%s) stale' % (x, self.gn(g)) if desc else None
                nr[CORE] = IDLE
                nt[x] = tuple(nr)
                if accept:
                    k = gph
                    complete = not (self.pm[k] & ~ndone)
                    if 'B4' in bugs:
                        # BUG: advance when at most one task of the phase is missing
                        complete = bin(self.pm[k] & ~ndone).count('1') <= 1
                    if complete and k + 1 < self.nph:
                        self.phase_start(nt, k + 1)
                        info['phase'] = k + 1
                        if desc: d += '; ALL QUs start phase %d' % (k + 1)
                out.append((('done', x, None), (ndone, tuple(nt), links, crU, fwU), info, d))
            # ---------------- lease watchdog
            if r[LEASE] >= 0:
                if core == CDEAD or (c.fsusp and core >= 0):
                    nr = list(r)
                    nr[LEASE] = -1
                    nt = list(tiles)
                    nt[x] = tuple(nr)
                    kind = 'expire' if core == CDEAD else 'fsusp'
                    d = ('T%d lease of %s expires (%s)' % (x, self.gn(r[LEASE]), 'core dead' if core == CDEAD else 'FALSE suspicion: core slow')) if desc else None
                    out.append(((kind, x, None), (done, tuple(nt), links, crU, fwU), {}, d))
            # ---------------- crashes
            if crU < c.crashes:
                if 'core' in c.kinds and core != CDEAD:
                    nr = list(r)
                    nr[CORE] = CDEAD
                    nt = list(tiles)
                    nt[x] = tuple(nr)
                    out.append((('crash_core', x, None), (done, tuple(nt), links, crU + 1, fwU), {},
                                'T%d CORE CRASH' % x if desc else None))
                if 'tile' in c.kinds:
                    nt = list(tiles)
                    nt[x] = None
                    nl = list(links)
                    for li in self.in_links[x]:
                        nl[li] = ()
                    out.append((('crash_tile', x, None), (done, tuple(nt), tuple(nl), crU + 1, fwU), {},
                                'T%d TILE CRASH' % x if desc else None))
            # ---------------- message processing
            for li in self.in_links[x]:
                q = links[li]
                if not q:
                    continue
                m = q[0]
                src = self.link_list[li][0]
                res = self.process(st, x, li, src, m, desc)
                if res is not None:
                    out.append(res)
            # ---------------- emit pending (priority: [B1 RESP] DEAD > SNAPSHOT)
            res = self.emit(st, x, desc)
            if res is not None:
                out.append(res)
            # ---------------- watch timeout (takeover)
            p = r[PRED]
            if p != x:
                dead = tiles[p] is None
                li = self.lidx.get((p, x))
                drained = li is None or not links[li]
                if dead and drained:
                    out.append(self.takeover(st, x, p, 'watch', desc))
                elif not dead and fwU < c.fwatch:
                    out.append(self.takeover(st, x, p, 'fwatch', desc))
            # ---------------- steal timeout
            if r[STEAL] == 1:
                ok = True
                if c.steal_to == 'lost':
                    ok = not self.steal_alive(st, x)
                if ok:
                    nr = list(r)
                    nr[STEAL] = 0
                    nr[RES] = R_TIMEOUT
                    nt = list(tiles)
                    nt[x] = tuple(nr)
                    out.append((('stealto', x, None), (done, tuple(nt), links, crU, fwU), {},
                                'T%d STEAL_TIMEOUT' % x if desc else None))
            # ---------------- sweep
            if c.sweep and ph < self.nph:
                g_ok = r[RES] in (R_EMPTY, R_TIMEOUT) and not (r[OWN] & ~done & pm)
                if c.sweep_guard == 'strict' and r[STEAL] != 0:
                    g_ok = False
                if 'F4' in fixes and not r[KNOWN]:
                    g_ok = False
                if 'F10' in fixes and g_ok:
                    # F10: global activity (HEARTBEAT/DONE/grant) resets every sweep timer; a running
                    # core heartbeats every G < SWEEP_T, so the sweep needs no running core anywhere
                    if any(t is not None and t[CORE] >= 0 for t in tiles):
                        g_ok = False
                if g_ok:
                    nr = list(r)
                    nr[OWN] |= pm & ~done
                    nr[DIRTY] = 1
                    nr[RES] = R_NONE
                    nt = list(tiles)
                    nt[x] = tuple(nr)
                    out.append((('sweep', x, None), (done, tuple(nt), links, crU, fwU), {'sweep': 1},
                                'T%d SWEEP: OWN |= %s' % (x, self.mstr(pm & ~done & ~r[OWN])) if desc else None))
        return out

    def steal_alive(self, st, x):
        done, tiles, links, crU, fwU = st
        for li, q in enumerate(links):
            for m in q:
                if (m[0] == 'Q' or m[0] == 'R') and m[1] == x:
                    return True
        for r in tiles:
            if r is not None:
                for (T, g) in r[PRESP]:
                    if T == x:
                        return True
        return False

    def takeover(self, st, x, d, kind, desc):
        done, tiles, links, crU, fwU = st
        c = self.cfg
        r = list(tiles[x])
        ph = r[PHASE]
        pm = self.pm[ph] if ph < self.nph else 0
        got = r[SHADOW] & ~done & pm
        r[OWN] |= got
        r[DIRTY] = 1
        r[ADOPT] |= 1 << d
        if 'F2' in c.fixes:
            r[ADOPT] |= r[SHADA] & ~(1 << x)
        r[KNOWN] |= 1 << d
        r[PRED] = self.before(d, r[KNOWN], x)
        r[SHADOW] = 0
        r[SHADA] = 0
        if 'F1' in c.fixes and r[PRED] != x:
            # fresh shadow: home tasks of new predecessor are not known to be held; keep 0 until SNAPSHOT
            pass
        if 'F5' in c.fixes and r[SUCC] == d:
            r[SUCC] = self.after(d, r[KNOWN], x)
        r[PEND] = r[PEND] + ((d, x),)
        nt = list(tiles)
        nt[x] = tuple(r)
        dsc = None
        if desc:
            dsc = 'T%d %s on T%d: takeover OWN |= SHADOW&~DONE = %s, pred=%d, queue DEAD(%d)' % (
                x, 'WATCH TIMEOUT (pred dead)' if kind == 'watch' else 'FALSE WATCH TIMEOUT (pred alive)',
                d, self.mstr(got), r[PRED], d)
        return ((kind, x, None), (done, tuple(nt), links, crU, fwU + (kind == 'fwatch')), {'takeover': 1}, dsc)

    def emit(self, st, x, desc):
        done, tiles, links, crU, fwU = st
        r = tiles[x]
        c = self.cfg
        # seeded bug B1: the pending STEAL_RESP goes out AFTER the snapshot (R-T1 order inverted)
        if r[PEND]:
            (d, o) = r[PEND][0]
            nl = list(links)
            s = self.send(tiles, nl, x, r[SUCC], ('D', d, o))
            if s == 'full':
                return None
            nr = list(r)
            nr[PEND] = r[PEND][1:]
            nt = list(tiles)
            nt[x] = tuple(nr)
            return (('emit', x, None), (done, tuple(nt), tuple(nl), crU, fwU), {'msglost': s} if s not in ('ok',) else {},
                    'T%d sends DEAD(%d) -> T%d [%s]' % (x, d, r[SUCC], s) if desc else None)
        if r[DIRTY]:
            nl = list(links)
            s = self.send(tiles, nl, x, r[SUCC], ('S', r[OWN], r[ADOPT] if 'F2' in c.fixes else 0,
                                                   r[PHASE] if 'F1' in c.fixes else 0))
            if s == 'full':
                return None
            nr = list(r)
            nr[DIRTY] = 0
            nt = list(tiles)
            nt[x] = tuple(nr)
            return (('emit', x, None), (done, tuple(nt), tuple(nl), crU, fwU), {},
                    'T%d sends SNAPSHOT(%s) -> T%d [%s]' % (x, self.mstr(r[OWN]), r[SUCC], s) if desc else None)
        if r[PRESP]:
            (T, g) = r[PRESP][0]
            nl = list(links)
            s = self.send(tiles, nl, x, r[SUCC], ('R', T, g, 0))
            if s == 'full':
                return None
            nr = list(r)
            nr[PRESP] = r[PRESP][1:]
            nt = list(tiles)
            nt[x] = tuple(nr)
            return (('emit', x, None), (done, tuple(nt), tuple(nl), crU, fwU),
                    {'msglost': s, 'lost_g': g} if s != 'ok' else {},
                    'T%d sends (late) STEAL_RESP(T%d,%s) -> T%d [%s]' % (x, T, self.gn(g), r[SUCC], s) if desc else None)
        return None

    def process(self, st, x, li, src, m, desc):
        done, tiles, links, crU, fwU = st
        c = self.cfg
        r = list(tiles[x])
        nl = list(links)
        nl[li] = links[li][1:]
        info = {}
        ph = r[PHASE]
        pm = self.pm[ph] if ph < self.nph else 0
        kind = m[0]
        dsc = 'T%d recv %s from T%d: ' % (x, self.msgstr(m), src) if desc else None
        hopsmode = c.hops
        if kind == 'Q':
            T = m[1]
            if T == x:
                r[STEAL] = 0
                r[RES] = R_EMPTY
                if hopsmode: info['hops_empty'] = m[2]
                if desc: dsc += 'own request back -> ring empty'
            elif 'F3' in c.fixes and r[KNOWN] >> T & 1:
                if desc: dsc += 'thief known dead -> drop'
            else:
                spare = r[OWN] & ~done & pm
                if r[LEASE] >= 0:
                    spare &= ~(1 << r[LEASE])
                if spare:
                    g = spare.bit_length() - 1
                    r[OWN] &= ~(1 << g)
                    r[DIRTY] = 1
                    if 'B1' in c.bugs:
                        r[PRESP] = r[PRESP] + ((T, g),)
                        if tiles[T] is None:
                            info['gift_dead_thief'] = g
                        if desc: dsc += 'gives %s, RESP deferred (BUG B1)' % self.gn(g)
                    else:
                        s = self.send(tiles, nl, x, r[SUCC], ('R', T, g, m[2] if hopsmode else 0))
                        if s == 'full':
                            return None
                        if s != 'ok':
                            info['msglost'] = s
                            info['lost_g'] = g
                        if tiles[T] is None:
                            info['gift_dead_thief'] = g
                        if desc: dsc += 'victim gives %s, sends STEAL_RESP(T%d,%s) -> T%d [%s]' % (self.gn(g), T, self.gn(g), r[SUCC], s)
                else:
                    h = 0
                    if hopsmode:
                        h = m[2] + 1
                        if h > self.hop_cap:
                            info['circling'] = 'STEAL_REQ(T%d)' % T
                            h = self.hop_cap
                    s = self.send(tiles, nl, x, r[SUCC], ('Q', T, h))
                    if s == 'full':
                        return None
                    if s != 'ok': info['msglost'] = s
                    if desc: dsc += 'no spare, forward -> T%d [%s]' % (r[SUCC], s)
        elif kind == 'R':
            T, g = m[1], m[2]
            if T == x:
                if hopsmode: info['hops_got'] = m[3]
                if not (done >> g & 1):
                    r[OWN] |= 1 << g
                    if 'B2' not in c.bugs:
                        r[DIRTY] = 1
                    if 'F7' in c.fixes and r[LEASE] < 0:
                        r[LEASE] = g      # F7: reserve for own core (watchdog covers a dead core)
                r[STEAL] = 0
                r[RES] = R_GOT
                if desc: dsc += 'thief takes %s%s' % (self.gn(g), ' (already DONE: drop)' if done >> g & 1 else '')
            elif 'F3' in c.fixes and r[KNOWN] >> T & 1:
                if not (done >> g & 1):
                    r[OWN] |= 1 << g
                    r[DIRTY] = 1
                if desc: dsc += 'thief known dead -> adopt %s' % self.gn(g)
            else:
                h = 0
                if hopsmode:
                    h = m[3] + 1
                    if h > self.hop_cap:
                        info['circling'] = 'STEAL_RESP(T%d)' % T
                        h = self.hop_cap
                s = self.send(tiles, nl, x, r[SUCC], ('R', T, g, h))
                if s == 'full':
                    return None
                if s != 'ok':
                    info['msglost'] = s
                    info['lost_g'] = g
                if desc: dsc += 'forward -> T%d [%s]' % (r[SUCC], s)
        elif kind == 'D':
            d, o = m[1], m[2]
            already = r[KNOWN] >> d & 1
            r[KNOWN] |= 1 << d
            if d == r[SUCC]:
                r[SUCC] = self.after(d, r[KNOWN], x)
                r[DIRTY] = 1
                if desc: dsc += 'succ := T%d (skip link), own_dirty' % r[SUCC]
            elif o == x:
                if desc: dsc += 'back at origin -> drop'
            elif 'F6' in c.fixes and already:
                if desc: dsc += 'already known -> drop'
            else:
                s = self.send(tiles, nl, x, r[SUCC], m)
                if s == 'full':
                    return None
                if s != 'ok': info['msglost'] = s
                if desc: dsc += 'forward -> T%d [%s]' % (r[SUCC], s)
        else:  # SNAPSHOT
            if 'F1' in c.fixes and m[3] < r[PHASE]:
                if desc: dsc += 'SNAPSHOT of an older phase -> ignore (F1)'
            elif src == r[PRED]:
                r[SHADOW] = m[1]
                r[SHADA] = m[2]
                if desc: dsc += 'SHADOW := %s' % self.mstr(m[1])
            else:
                if desc: dsc += 'not from pred -> ignore'
        nt = list(tiles)
        nt[x] = tuple(r)
        return (('msg', x, li), (done, tuple(nt), tuple(nl), crU, fwU), info, dsc)

    def canon(self, st):
        """mask DONE bits out of OWN, SHADOW and SNAPSHOT contents. Sound: every read of these
        sets is masked with ~DONE (grant step 5, spare, takeover, coverage) and DONE only grows.
        Not applied with bug B3 (which reads unmasked OWN)."""
        c = self.cfg
        done, tiles, links, crU, fwU = st
        if 'B3' in c.bugs:
            return st
        nd = ~done
        # once no further tile crash / false watch timeout can happen, SHADOW of a tile with a
        # live predecessor and SNAPSHOT contents from a live sender are never read again
        # (takeover needs a dead or falsely-suspected predecessor). Zero them.
        frozen = not (('tile' in c.kinds and crU < c.crashes) or fwU < c.fwatch)
        nt = []
        for x, r in enumerate(tiles):
            if r is None:
                nt.append(r)
                continue
            own, sh, sa = r[OWN] & nd, r[SHADOW] & nd, r[SHADA]
            if frozen and tiles[r[PRED]] is not None:
                sh, sa = 0, 0
            if own != r[OWN] or sh != r[SHADOW] or sa != r[SHADA]:
                r = list(r)
                r[OWN], r[SHADOW], r[SHADA] = own, sh, sa
                r = tuple(r)
            nt.append(r)
        nl = []
        for li, q in enumerate(links):
            if q:
                live_src = tiles[self.link_list[li][0]] is not None
                if any(m[0] == 'S' and (m[1] & done or (frozen and live_src and (m[1] or m[2]))) for m in q):
                    if frozen and live_src:
                        q = tuple(('S', 0, 0, m[3]) if m[0] == 'S' else m for m in q)
                    else:
                        q = tuple(('S', m[1] & nd, m[2], m[3]) if m[0] == 'S' else m for m in q)
            nl.append(q)
        return (done, tuple(nt), tuple(nl), crU, fwU)

    # ------------------------------------------------------------------ analysis helpers
    def coverage(self, st):
        """tasks that some live mechanism still holds (OWN, in-flight RESP to a live thief,
        SHADOW/SNAPSHOT of a dead predecessor awaiting takeover)."""
        done, tiles, links, crU, fwU = st
        F3 = 'F3' in self.cfg.fixes
        cov = 0
        for x, r in enumerate(tiles):
            if r is None:
                continue
            cov |= r[OWN]
            for (T, g) in r[PRESP]:
                if tiles[T] is not None:
                    cov |= 1 << g
            p = r[PRED]
            if p != x and tiles[p] is None:
                # the takeover will use the last SNAPSHOT still queued from p, else SHADOW
                eff = r[SHADOW]
                li = self.lidx.get((p, x))
                if li is not None:
                    for m in links[li]:
                        if m[0] == 'S' and ('F1' not in self.cfg.fixes or m[3] >= r[PHASE]):
                            eff = m[1]
                cov |= eff
        for li, q in enumerate(links):
            if tiles[self.link_list[li][1]] is None:
                continue
            for m in q:
                if m[0] == 'R' and (F3 or tiles[m[1]] is not None):
                    cov |= 1 << m[2]
        return cov

    def lost(self, st):
        done = st[0]
        k = self.curphase(done)
        if k >= self.nph:
            return 0
        return self.pm[k] & ~done & ~self.coverage(st)

    def classify_crash_loss(self, st, x, lost):
        """explain each lost task of a tile crash of x from the pre-state st."""
        done, tiles, links, crU, fwU = st
        r = tiles[x]
        out = {}
        for g in self.bits(lost):
            b = 1 << g
            why = None
            if r[OWN] & b:
                s = r[SUCC]
                if s == x or tiles[s] is None or tiles[s][PRED] != x:
                    why = 'K1b owned by crashed tile, its successor link broken'
                elif r[DIRTY]:
                    why = 'K1 owned by crashed tile, SNAPSHOT not yet sent'
            if why is None and r[PRED] != x and tiles[r[PRED]] is None and r[SHADOW] & b:
                why = 'K5 held only in SHADOW of crashed tile (pending takeover)'
            if why is None:
                for li in self.in_links[x]:
                    for m in links[li]:
                        if m[0] == 'R' and m[2] == g:
                            why = 'K2 STEAL_RESP in FIFO of crashed tile'
                        if m[0] == 'S' and m[1] & b and why is None:
                            why = 'K5 in SNAPSHOT from dead pred in FIFO of crashed tile'
            if why is None:
                for q in links:
                    for m in q:
                        if m[0] == 'R' and m[1] == x and m[2] == g:
                            why = 'K3 STEAL_RESP in flight to crashed thief'
                for r2 in tiles:
                    if r2 is not None and (x, g) in r2[PRESP]:
                        why = 'K3 STEAL_RESP in flight to crashed thief'
            if why is None:
                why = 'UNEXPECTED'
            out[g] = why
        return out
