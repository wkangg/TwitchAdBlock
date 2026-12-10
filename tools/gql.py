# python -I tools/gql.py <old binary or main.jsbundle> <new> [name1,name2,...]
# Compares every GQL operation/fragment (cut at its matching brace). With names, only those, and prints the text.
import re, sys

# Whitespace, a comma (insignificant in GraphQL) or a # comment. A comment runs to the end of its line, so a run of #
# can't be split up (no backtracking).
IGNORED = rb'(?:[\s,]|\xef\xbb\xbf|#[^\r\n]*(?![^\r\n]))'  # \xef\xbb\xbf: a UTF-8 BOM
# Ignored text between the keyword and the name; the name is followed by ( { or a directive, or "on" (fragments).
# The name can't end early (so "a query, mutation" isn't read as a query named "mutati" before "on"). There's no
# boundary before the keyword: Hermes packs strings with nothing between them, so a query can follow a string ending
# in a letter.
OPERATION = re.compile(rb'(query|mutation|subscription|fragment)' + IGNORED + rb'+([A-Za-z_][A-Za-z0-9_]*)(?![A-Za-z0-9_])'
                       rb'(?=' + IGNORED + rb'*[({@]|' + IGNORED + rb'+on' + IGNORED + rb')')


def names(data):
    """'query Name' keys of every GQL operation/fragment in the bytes."""
    return {m.group(1).decode() + ' ' + m.group(2).decode() for m in OPERATION.finditer(data)}


def matching(data, i, open_, close):
    """Index of the bracket closing the one at i, or -1 if it isn't closed within 200 KB. Brackets inside
    "strings" (productName: "turbo"), triple-quoted block strings and # comments don't count."""
    depth, j, end = 0, i, min(len(data), i + 200000)
    while j < end:
        c = data[j]
        if data.startswith(b'"""', j):  # block string, whose only escape is \"""
            j += 3
            while j < end and not data.startswith(b'"""', j): j += 4 if data.startswith(b'\\"""', j) else 1
            j += 2
        elif c == 34:  # "string", with \" escapes
            j += 1
            while j < end and data[j] != 34: j += 2 if data[j] == 92 else 1
        elif c == 35:  # comment to the end of the line
            while j < end and data[j] not in b'\r\n': j += 1
        elif c == open_: depth += 1
        elif c == close:
            depth -= 1
            if depth == 0: return j
        j += 1
    return -1


SKIP = re.compile(IGNORED + rb'*')
HEADER = re.compile(IGNORED + rb'*(?:@[A-Za-z_]\w*|on' + IGNORED + rb'+[A-Za-z_]\w*)')  # a directive or a fragment's "on Type"


def docs(data):
    """{'query Name': {text, ...}} for every complete GQL operation/fragment in the bytes."""
    out = {}
    for m in OPERATION.finditer(data):
        i = m.end()
        while True:  # skip the variable list, directives (with their arguments) and "on Type"
            i = SKIP.match(data, i).end()  # whitespace, commas, a BOM and # comments
            if i < len(data) and data[i] == 40:  # ( … ), whose defaults can hold { } and strings
                i = matching(data, i, 40, 41)
                if i < 0: break
                i += 1
                continue
            h = HEADER.match(data, i)
            if not h: break
            i = h.end()
        if i < 0 or i >= len(data) or data[i] != 123: continue  # no selection set: not a document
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
