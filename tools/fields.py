# Swift stored-property types from __swift5_fieldmd.
#   python -I tools/fields.py <binary> <comma-separated field names> <min matches>
# Prints every type that has at least <min matches> of the names, with each field's mangled type:
#   ...Sg = Optional (nil is safe), <ref> without Sg = non-optional, _p = existential (never object_setIvar it)
import os, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from objcdump import MachO, i32


def mangled(m, addr):
    d, o, out = m.d, m.off(addr), ''
    while d[o]:
        b = d[o]
        if 1 <= b <= 0x17: out += '<ref>'; o += 5; continue
        if 0x18 <= b <= 0x1f: out += '<ref8>'; o += 9; continue
        out += chr(b); o += 1
    return out


def records(m):
    """Yields each type's [(field name, mangled type)]."""
    d = m.d
    a, s = m.sects[('__TEXT', '__swift5_fieldmd')]
    p = a
    while p < a + s:
        o = m.off(p)
        rsz, nf = struct.unpack_from('<HI', d, o + 10)
        fields = []
        for i in range(nf):
            fo = p + 16 + i * rsz; ff = m.off(fo)
            tn = i32(d, ff + 4); nn = i32(d, ff + 8)
            fields.append((m.cstr(fo + 8 + nn) if nn else '', mangled(m, fo + 4 + tn) if tn else ''))
        yield fields
        p += 16 + nf * rsz


if __name__ == '__main__':
    m = MachO(sys.argv[1]); want = set(sys.argv[2].split(','))
    for fields in records(m):
        if len(want & {f[0] for f in fields}) >= int(sys.argv[3]):
            print('---'); [print('  ', n, ':', t) for n, t in fields if n in want]
