# python -I tools/gql.py <old binary or main.jsbundle> <new> [name1,name2,...]
# Compares every GQL operation/fragment (cut at its matching brace). With names, only those, and prints the text.
import re, sys

# Any whitespace between the keyword and the name; the name is followed by ( or { (operations) or "on" (fragments)
OPERATION = re.compile(rb'(query|mutation|subscription|fragment)\s+([A-Za-z_][A-Za-z0-9_]*)(?=\s*[({]|\s+on\s)')


def names(data):
    """'query Name' keys of every GQL operation/fragment in the bytes."""
    return {m.group(1).decode() + ' ' + m.group(2).decode() for m in OPERATION.finditer(data)}


def matching(data, i, open_, close):
    """Index of the bracket closing the one at i, or -1 if it isn't closed within 200 KB."""
    depth = 0
    for j in range(i, min(len(data), i + 200000)):
        if data[j] == open_: depth += 1
        elif data[j] == close:
            depth -= 1
            if depth == 0: return j
    return -1


def docs(data):
    """{'query Name': {text, ...}} for every complete GQL operation/fragment in the bytes."""
    out = {}
    for m in OPERATION.finditer(data):
        i = m.end()
        while i < len(data) and data[i] in b' \t\r\n': i += 1
        if i < len(data) and data[i] == 40:  # skip the variable list, whose defaults can hold { }
            i = matching(data, i, 40, 41)
            if i < 0: continue
        # The selection set starts after directives or a fragment's "on Type", a short way on
        i = data.find(b'{', i, i + 300)
        if i < 0: continue
        j = matching(data, i, 123, 125)
        if j < 0: continue  # unclosed: not a whole document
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
