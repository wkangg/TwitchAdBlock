# python -I gql.py <old bundle> <new bundle>: compares every GQL operation/fragment (cut at its matching brace)
import re, sys

def docs(path):
    d = open(path, 'rb').read()
    out = {}
    for m in re.finditer(rb'(query|mutation|subscription|fragment) ([A-Za-z0-9_]+)[ (]', d):
        i = d.index(b'{', m.start())
        depth = 0
        for j in range(i, min(len(d), i + 200000)):
            c = d[j]
            if c == 123: depth += 1
            elif c == 125:
                depth -= 1
                if depth == 0: break
        text = d[m.start():j + 1]
        key = m.group(1).decode() + ' ' + m.group(2).decode()
        out.setdefault(key, set()).add(text)
    return out

a, b = docs(sys.argv[1]), docs(sys.argv[2])
want = sys.argv[3].split(',') if len(sys.argv) > 3 else None
print(len(a), 'docs in old,', len(b), 'in new')
for k in sorted(set(a) | set(b)):
    if want and not any(w in k for w in want): continue
    if a.get(k) != b.get(k):
        print('CHANGED' if k in a and k in b else 'ONLY ' + ('old' if k in a else 'new'), k)
        if want:
            print('  old:', [t.decode('utf-8', 'replace') for t in a.get(k, ())])
            print('  new:', [t.decode('utf-8', 'replace') for t in b.get(k, ())])
    elif want:
        print('same', k)
