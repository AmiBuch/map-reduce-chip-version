"""Print a markdown table of results/summary.jsonl (last entry per label)."""
import json, os
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'results')
rows = {}
for l in open(os.path.join(OUT, 'summary.jsonl')):
    s = json.loads(l)
    rows[s['label']] = s
print('| label | config | states | trunc | safety | loss classes | AG EF bad | fair SCC (lost/no-lost) | sweep | dup | time s |')
print('|---|---|---|---|---|---|---|---|---|---|---|')
for k in sorted(rows):
    s = rows[k]
    if 'error' in s:
        print('| %s | ERROR %s |' % (k, s['error'])); continue
    ev = s.get('events', {})
    loss = ','.join(sorted(x.split()[0] for x in s.get('loss', {})))
    fair = '-' if 'fair_scc' not in s else '%d (%d/%d)' % (s['fair_scc'], s.get('fair_lost', 0), s.get('fair_nolost', 0))
    print('| %s | %s | %d | %s | %s | %s | %s | %s | %s | %s | %s |' % (
        k, s['cfg'], s['states'], 'YES' if s['truncated'] else 'no', ','.join(s['viol']) or 'pass',
        loss or '-', s.get('agef_bad', '-'), fair, ev.get('sweep', 0), ev.get('dup', 0), s['time']))
