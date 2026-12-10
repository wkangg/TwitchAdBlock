import struct, sys, json

def u32(b, o): return struct.unpack_from('<I', b, o)[0]
def i32(b, o): return struct.unpack_from('<i', b, o)[0]
def u64(b, o): return struct.unpack_from('<Q', b, o)[0]

class MachO:
    def __init__(self, path):
        """path: a file path, or the binary's bytes."""
        if isinstance(path, (bytes, bytearray)): d = path
        else:
            with open(path, 'rb') as f: d = f.read()
        magic = struct.unpack_from('>I', d, 0)[0]
        if magic == 0xCAFEBABE:
            n = struct.unpack_from('>I', d, 4)[0]
            for i in range(n):
                cpu, sub, off, size, al = struct.unpack_from('>IIIII', d, 8 + i * 20)
                if cpu == 0x0100000C and sub & 0xFF != 2:  # arm64, not arm64e
                    d = d[off:off + size]
                    break
        self.d = d
        if len(d) < 32 or u32(d, 0) != 0xFEEDFACF: raise ValueError('not a 64-bit Mach-O (or no arm64 slice)')
        if u32(d, 8) & 0xFF == 2: raise ValueError('arm64e Mach-O: its authenticated pointers aren\'t decoded')
        ncmds = u32(d, 16)
        o = 32
        self.segs = []
        self.sects = {}
        self.base = None
        self.imports = []
        self.cryptid = None
        end = 32 + u32(d, 20)  # sizeofcmds
        if end > len(d): raise ValueError('load commands past the end of the file')
        for _ in range(ncmds):
            cmd, size = u32(d, o), u32(d, o + 4)
            if size < 8 or o + size > end: raise ValueError('load command at %#x has a bad size (%d)' % (o, size))
            if cmd == 0x19:
                name = d[o + 8:o + 24].rstrip(b'\0').decode()
                vmaddr, vmsize, fileoff, filesize = struct.unpack_from('<QQQQ', d, o + 24)
                self.segs.append((vmaddr, vmsize, fileoff, filesize))
                if name == '__TEXT': self.base = vmaddr
                nsects = u32(d, o + 64)
                for s in range(nsects):
                    so = o + 72 + s * 80
                    sn = d[so:so + 16].rstrip(b'\0').decode()
                    sg = d[so + 16:so + 32].rstrip(b'\0').decode()
                    addr, ssize = struct.unpack_from('<QQ', d, so + 32)
                    self.sects[(sg, sn)] = (addr, ssize)
            elif cmd == 0x80000034:
                self.parse_fixups(u32(d, o + 8))
            elif cmd == 0x2C:
                self.cryptid = u32(d, o + 16)
            o += size

    def parse_fixups(self, off):
        d = self.d
        imports_off, symbols_off, count, fmt = u32(d, off + 8), u32(d, off + 12), u32(d, off + 16), u32(d, off + 20)
        for i in range(count):
            if fmt == 1:
                v = u32(d, off + imports_off + i * 4); name_off = v >> 9
            elif fmt == 2:  # DYLD_CHAINED_IMPORT_ADDEND: name offset in the first word, then a 32-bit addend
                v = u32(d, off + imports_off + i * 8); name_off = v >> 9
            else:
                v = u64(d, off + imports_off + i * 16); name_off = u32(d, off + imports_off + i * 16 + 4)
            s = off + symbols_off + name_off
            self.imports.append(d[s:d.index(b'\0', s)].decode())

    def off(self, addr):
        for vm, vs, fo, fs in self.segs:
            if vm <= addr < vm + fs: return fo + addr - vm
        return None

    def ptr(self, addr):
        o = self.off(addr)
        if o is None: return None
        v = u64(self.d, o)
        if v >> 63:
            return ('bind', self.imports[v & 0xFFFFFF] if (v & 0xFFFFFF) < len(self.imports) else '?')
        t = v & 0xFFFFFFFFF
        if t and t < self.base: t += self.base
        return t

    def cstr(self, addr):
        if not isinstance(addr, int): return None
        o = self.off(addr)
        if o is None: return None
        return self.d[o:self.d.index(b'\0', o)].decode('utf-8', 'replace')

    def methods(self, addr):
        if not isinstance(addr, int) or not addr: return []
        o = self.off(addr)
        ef, n = u32(self.d, o), u32(self.d, o + 4)
        out = []
        if ef & 0x80000000:
            for i in range(n):
                e = addr + 8 + i * 12
                ref = e + i32(self.d, self.off(e))
                if ef & 0x40000000:  # selectors are direct
                    out.append(self.cstr(ref))
                else:
                    out.append(self.cstr(self.ptr(ref)))
        else:
            es = ef & 0xFFFC
            for i in range(n):
                out.append(self.cstr(self.ptr(addr + 8 + i * es)))
        return out

    def ivars(self, addr):
        if not isinstance(addr, int) or not addr: return []
        o = self.off(addr)
        es, n = u32(self.d, o), u32(self.d, o + 4)
        return [self.cstr(self.ptr(addr + 8 + i * es + 8)) for i in range(n)]

    def cls(self, addr):
        name_of = lambda a: a[1].replace('_OBJC_CLASS_$_', '') if isinstance(a, tuple) else (self.ro(a) or {}).get('name')
        isa = self.ptr(addr)
        sup = self.ptr(addr + 8)
        ro = self.ro(addr) or {}
        meta = self.ro(isa) if isinstance(isa, int) else {}
        return {'name': ro.get('name'), 'super': name_of(sup) if sup else None,
                'ivars': ro.get('ivars', []), 'methods': ro.get('methods', []),
                'classMethods': (meta or {}).get('methods', [])}

    def ro(self, addr):
        if not isinstance(addr, int): return None
        data = self.ptr(addr + 32)
        if not isinstance(data, int): return None
        data &= ~7
        o = self.off(data)
        if o is None: return None
        return {'name': self.cstr(self.ptr(data + 24)), 'methods': self.methods(self.ptr(data + 32)),
                'ivars': self.ivars(self.ptr(data + 48))}

    def classes(self):
        out = []
        for key in (('__DATA', '__objc_classlist'), ('__DATA_CONST', '__objc_classlist')):
            if key in self.sects:
                a, s = self.sects[key]
                for i in range(s // 8):
                    c = self.ptr(a + i * 8)
                    if isinstance(c, int):
                        try: out.append(self.cls(c))
                        except Exception as e:  # keep the name if it's readable; 'error' marks the class incomplete
                            try: name = self.cstr(self.ptr((self.ptr(c + 32) & ~7) + 24))
                            except Exception: name = None
                            out.append({'name': name, 'error': str(e) or type(e).__name__, 'super': None,
                                        'ivars': [], 'methods': [], 'classMethods': []})
        cats = []
        for key in (('__DATA', '__objc_catlist'), ('__DATA_CONST', '__objc_catlist')):
            if key in self.sects:
                a, s = self.sects[key]
                for i in range(s // 8):
                    c = self.ptr(a + i * 8)
                    cat = {'category': None, 'class': None, 'methods': [], 'classMethods': []}
                    try:
                        cat['category'] = self.cstr(self.ptr(c))
                        cl = self.ptr(c + 8)
                        cat['class'] = cl[1] if isinstance(cl, tuple) else (self.ro(cl) or {}).get('name')
                        if not cat['class'] and cl:  # a null class (weak-linked, missing) is skipped by the runtime too
                            raise ValueError('its class at %s can\'t be resolved' % (hex(cl) if isinstance(cl, int) else cl))
                        cat['methods'] = self.methods(self.ptr(c + 16))
                        cat['classMethods'] = self.methods(self.ptr(c + 24))
                    except Exception as e:  # kept with what was read, so the dump and check.py show it
                        cat.update(methods=[], classMethods=[], error='category at %#x: %s' % (a + i * 8, e or type(e).__name__))
                    cats.append(cat)
        return out, cats

if __name__ == '__main__':
    m = MachO(sys.argv[1])
    cl, cats = m.classes()
    json.dump({'cryptid': m.cryptid, 'classes': cl, 'categories': cats}, open(sys.argv[2], 'w'), indent=0)
    print(sys.argv[1], 'cryptid', m.cryptid, 'classes', len(cl), 'cats', len(cats))
