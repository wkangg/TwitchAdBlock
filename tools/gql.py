# python -I tools/gql.py <old binary or main.jsbundle> <new> [name1,name2,...]
# Compares every GQL operation/fragment (cut at its matching brace). With names, only those, and prints the text.
import re, sys

# Any whitespace between the keyword and the name; the name is followed by ( or { (operations) or "on" (fragments)
OPERATION = re.compile(rb'(query|mutation|subscription|fragment)\s+([A-Za-z_][A-Za-z0-9_]*)(?=\s*[({]|\s+on\s)')


def names(data):
    """'query Name' keys of every GQL operation/fragment in the bytes."""
    return {m.group(1).decode() + ' ' + m.group(2).decode() for m in OPERATION.finditer(data)}


def docs(data):
    out = {}
    for m in OPERATION.finditer(data):
        i = data.find(b'{', m.start())
        if i < 0: continue
        depth = 0
        for j in range(i, min(len(data), i + 200000)):
            c = data[j]
            if c == 123: depth += 1
            elif c == 125:
                depth -= 1
                if depth == 0: break
        out.setdefault(m.group(1).decode() + ' ' + m.group(2).decode(), set()).add(data[m.start():j + 1])
    return out


if __name__ == '__main__':
    a, b = docs(open(sys.argv[1], 'rb').read()), docs(open(sys.argv[2], 'rb').read())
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
