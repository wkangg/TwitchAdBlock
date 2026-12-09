# Swift stored-property types from __swift5_fieldmd.
#   python -I tools/fields.py <binary> <comma-separated field names> <min matches>
# Prints every type that has at least <min matches> of the names, with each field's mangled type:
#   ...Sg = Optional (nil is safe), <class>/<struct>/<enum> without Sg = non-optional, _p = existential (never
#   object_setIvar it), <ref> = a type reference that couldn't be resolved
import os, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from objcdump import MachO, i32, u32

KINDS = {16: '<class>', 17: '<struct>', 18: '<enum>'}  # context descriptor kinds
BOUND = {'CMn': '<class>', 'VMn': '<struct>', 'OMn': '<enum>'}  # nominal type descriptors in another image


def ref(m, addr, b):
    """<class>, <struct> or <enum> for a symbolic reference (1 direct, 2 indirect) to a type, else <ref>."""
    t = addr + i32(m.d, m.off(addr))
    if b == 2: t = m.ptr(t)
    if isinstance(t, tuple): return BOUND.get(t[1][-3:], '<ref>')
    o = m.off(t) if isinstance(t, int) else None
    return KINDS.get(u32(m.d, o) & 0x1f, '<ref>') if o is not None else '<ref>'


def mangled(m, addr):
    d, o, out = m.d, m.off(addr), ''
    while d[o]:
        b = d[o]
        if b in (1, 2): out += ref(m, addr + (o - m.off(addr)) + 1, b); o += 5; continue
        if 3 <= b <= 0x17: out += '<ref>'; o += 5; continue
        if 0x18 <= b <= 0x1f: out += '<ref8>'; o += 9; continue
        out += chr(b); o += 1
    return out


def records(m):
    """Yields each type's [(field name, mangled type)]."""
    d = m.d
    if ('__TEXT', '__swift5_fieldmd') not in m.sects: raise ValueError('no __swift5_fieldmd section')
    a, s = m.sects[('__TEXT', '__swift5_fieldmd')]
    p = a
    while p < a + s:
        o = m.off(p)
        rsz, nf = struct.unpack_from('<HI', d, o + 10)
        if rsz < 12 or p + 16 + nf * rsz > a + s: raise ValueError('damaged field descriptor at 0x%x' % p)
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
