#!/usr/bin/env python3
"""Checks a decrypted Twitch build against TwitchAdBlock.

    python -I tools/check.py <Twitch .ipa | Payload/Twitch.app | folder with Payload/> [--dylib PATH] [-v]

Audits (exit 1 if any fails):
  1. Hook targets: every class and method hooked in src/ (%hook blocks, objc_getClass, NSClassFromString),
     plus the ivars and methods listed in MEMBERS below, exist in the app (superclasses followed).
  2. Optional ivars: the ivars the tweak sets to nil are still Optional in Swift.
  3. Strings: the GQL operations, JSON keys and Swift runtime imports the tweak matches are still there.
  4. New ad code: no ad-related class or GQL operation that isn't in tools/known-ad-names.txt.
  5. Changed ad code: the known names' methods and ivars (classes) or text (GQL) match the fingerprints in
     tools/known-ad-fingerprints.json. After reviewing a change, accept it with --update.
  6. Built dylib: when the input is a patched IPA with TwitchAdBlock.dylib (or --dylib is given, a .dylib
     or .deb), it contains every hook target and ivar from the current source, so it isn't a stale build.
"""
import argparse, difflib, glob, io, json, os, plistlib, re, sys, tarfile, time, zipfile
TOOLS = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, TOOLS)
from objcdump import MachO
from fields import records
from gql import docs as gql_docs, names as gql_names

REPO = os.path.dirname(TOOLS)

# Members the tweak reads or calls that aren't hooked methods, so the source parse can't find them.
# '-sel', '+sel', '.ivar'. Keep in sync with src/.
MEMBERS = {
    '_TtC6Twitch23FollowingViewController': ['.headlinerManager', '.headlinerAdRenderer'],
    '_TtC6Twitch19TheaterAdController': ['.streamDisplayAdStateManager', '.streamDisplayAdPodStateManager',
                                         '.vastAdController'],
    '_TtC6Twitch15PlaybackSession': ['.theaterAdController'],
    '_TtC6Twitch21TheaterViewController': ['.theaterAdController'],
    '_TtC6Twitch34ConfigurableAccessoryTableViewCell': ['-initWithStyle:reuseIdentifier:', '-configureWithTitle:',
                                                        '.useDefaultBackgroundColor', '.customImageView'],
}
# Hooks kept for 31.x: missing from 32.0 on, so a MISS doesn't fail
LEGACY = {'TWAppUpdatePrompt', '_TtC6Twitch23FollowingViewController -initWithThemeManager:urlController:'}
# Ivars the tweak sets to nil: must stay Optional (mangled type ends in Sg). Grouped by the type that holds
# them, since other types reuse some of the names.
OPTIONAL = [['headlinerManager', 'headlinerAdRenderer'],
            ['streamDisplayAdStateManager', 'streamDisplayAdPodStateManager', 'vastAdController']]
STRINGS = {
    'Twitch': [b'swift_unknownObjectWeakAssign', b'swift_unknownObjectWeakLoadStrong',
               b'query PrefetchPlaybackAccessToken', b'FeedAd', b'feedItems'],
    'Frameworks/TwitchGraphQLAPI.framework/TwitchGraphQLAPI': [b'query ChannelSkin(', b'channelSkin'],
    'main.jsbundle': [b'StreamAccessTokenQuery', b'VodAccessTokenQuery', b'ChannelSkins', b'TurboUpsellButton',
                      b'channelSkin'],
}
AD_NAME = re.compile(r'(?<![a-z])Ads?(?=[A-Z_]|$)|Advert|Headliner|Sponsor|Upsell|Promo(?!te)|Commercial|VAST|'
                     r'Preroll|Midroll|StreamDisplay|DisplayAd|ChannelSkin')
PRIVATE_HASH = re.compile(r'P33_[0-9A-F]{32}')


class App:
    """Files of Twitch.app, from an .ipa or a folder."""
    def __init__(self, path):
        self.zip = None
        if zipfile.is_zipfile(path):
            self.zip = zipfile.ZipFile(path)
            self.files = self.zip.namelist()
            info = next((n for n in self.files if re.fullmatch(r'Payload/[^/]+\.app/Info\.plist', n)), None)
            if not info: sys.exit('ERROR: no Payload/*.app in ' + path)
            self.root = info[:-len('Info.plist')]
        else:
            apps = [path] if path.endswith('.app') else glob.glob(os.path.join(path, 'Payload', '*.app'))
            if not apps: sys.exit('ERROR: no .app at ' + path)
            self.root = apps[0]
            self.files = [os.path.relpath(os.path.join(d, f), self.root).replace(os.sep, '/')
                          for d, _, fs in os.walk(self.root) for f in fs]

    def rel(self, name):  # path relative to the .app
        return name[len(self.root):] if self.zip else name

    def list(self):
        return [self.rel(n) for n in self.files if not self.zip or n.startswith(self.root)]

    def read(self, rel):
        if self.zip: return self.zip.read(self.root + rel)
        with open(os.path.join(self.root, rel), 'rb') as f: return f.read()


def parse_source():
    """(hooked {class: [selectors]}, looked-up classes, literal ivar names, sideload-only strings) from src/.
    Sideloaded.x is only built into patched IPAs, not the .deb."""
    hooks, lookups, ivars, sideload = {}, set(), set(), set()
    for path in glob.glob(os.path.join(REPO, 'src', '**', '*.*'), recursive=True):
        if not path.endswith(('.x', '.xm', '.m', '.mm')): continue
        with io.open(path, encoding='utf-8', errors='replace') as f: text = f.read()
        text = re.sub(r'//[^\n]*', '', text)
        for cls, body in re.findall(r'%hook\s+(\w+)(.*?)%end', text, re.S):
            sels = hooks.setdefault(cls, [])
            before = len(sels)
            for new, kind, sig in re.findall(r'(%new[^\n]*\s*)?^\s*([-+])\s*\([^)]*\)\s*([^{;]*)\{', body, re.M):
                if new: continue
                while True:  # drop argument types, which can nest: (void (^)(void))
                    stripped = re.sub(r'\([^()]*\)', ' ', sig)
                    if stripped == sig: break
                    sig = stripped
                labels = re.findall(r'(\w+)\s*:', sig)
                sels.append(kind + (''.join(l + ':' for l in labels) if labels else sig.split()[0]))
            if os.path.basename(path) == 'Sideloaded.x':
                sideload |= {cls} | {s[1:] for s in sels[before:]}
        lookups |= set(re.findall(r'(?:objc_getClass|NSClassFromString)\(@?"(\w+)"\)', text))
        lookups |= set(re.findall(r'%c\((\w+)\)', text))
        ivars |= set(re.findall(r'class_getInstanceVariable\([^,]+,\s*"(\w+)"\)', text))
    return hooks, lookups, ivars, sideload


def main():
    ap = argparse.ArgumentParser(description='Check a Twitch build against TwitchAdBlock')
    ap.add_argument('app', help='decrypted Twitch .ipa (patched or not), Payload/Twitch.app, or a folder with Payload/')
    ap.add_argument('--dylib', help='a built TwitchAdBlock.dylib or .deb to check against the source')
    ap.add_argument('-v', '--verbose', action='store_true', help='print every check, not only problems')
    ap.add_argument('--update', action='store_true',
                    help='write this build\'s fingerprints of the known ad names (after reviewing audit 5)')
    args = ap.parse_args()
    t0 = time.monotonic()
    app = App(args.app)
    files = app.list()
    failures = {}
    def fail(audit, msg): failures.setdefault(audit, []).append(msg)
    def ok(msg):
        if args.verbose: print('  OK  ', msg)

    # Images: the main binary and the frameworks the hooked classes live in
    images = {'Twitch': 'Twitch'}
    for fw in ('TwitchKit', 'React', 'AmazonIVSPlayer'):
        images[fw] = 'Frameworks/%s.framework/%s' % (fw, fw)
    for f in files:  # TKURLSessionClient's delegate methods are on its superclass in Apollo (name has a build hash)
        m = re.fullmatch(r'Frameworks/(Apollo_\w+_PackageProduct)\.framework/\1', f)
        if m: images['Apollo'] = f
    classes, machos = {}, {}
    for name, rel in images.items():
        machos[name] = MachO(app.read(rel))
        if machos[name].cryptid: sys.exit('ERROR: %s is encrypted (cryptid %d); use a decrypted IPA' % (rel, machos[name].cryptid))
        for c in machos[name].classes()[0]:
            if c.get('name'): classes[c['name']] = c
    version = plistlib.loads(app.read('Info.plist')).get('CFBundleShortVersionString')
    ivs = plistlib.loads(app.read('Frameworks/AmazonIVSPlayer.framework/Info.plist')).get('CFBundleShortVersionString')
    print('Twitch %s, IVS %s, %d classes' % (version, ivs, len(classes)))

    # 1. Hook targets
    hooks, lookups, src_ivars, sideload = parse_source()
    targets = {}
    for cls, sels in hooks.items(): targets.setdefault(cls, set()).update(sels)
    for cls in lookups: targets.setdefault(cls, set())
    for cls, members in MEMBERS.items(): targets.setdefault(cls, set()).update(members)
    listed_ivars = {m[1:] for ms in MEMBERS.values() for m in ms if m[0] == '.'}
    for ivar in sorted(src_ivars - listed_ivars):
        fail('1. hook targets', 'src reads ivar %r, which MEMBERS in tools/check.py doesn\'t list (add it with its class)' % ivar)

    def superclass(name):
        s = classes[name].get('super') or ''
        if s.startswith('_$s') and s.endswith('CN'): s = '_TtC' + s[3:-2]  # Swift class in another image
        return s.replace('_OBJC_CLASS_$_', '')

    def lookup(cls, member):
        key = {'-': 'methods', '+': 'classMethods', '.': 'ivars'}[member[0]]
        while cls in classes:
            if member[1:] in classes[cls][key]: return None
            cls = superclass(cls)
        return 'not found (superclass chain ends at %s)' % (cls or 'root')

    n_checked = 0
    for cls in sorted(targets):
        n_checked += 1
        if cls not in classes:
            if re.match(r'(NS|UI)[A-Z]', cls): ok(cls + ' (system class)'); continue
            if cls in LEGACY: ok(cls + ' (legacy, missing as expected)'); continue
            fail('1. hook targets', 'class %s is missing' % cls); continue
        ok(cls)
        for m in sorted(targets[cls]):
            n_checked += 1
            problem = lookup(cls, m)
            if problem and cls + ' ' + m in LEGACY: ok('%s %s (legacy, missing as expected)' % (cls, m))
            elif problem: fail('1. hook targets', '%s %s %s' % (cls, m, problem))
            else: ok('%s %s' % (cls, m))

    # 2. Optional ivars
    found = {}
    for fields in records(machos['Twitch']):
        names = {n for n, _ in fields}
        for group in OPTIONAL:
            if set(group) <= names:
                for n, t in fields:
                    if n in group: found.setdefault(n, set()).add(t)
    for n in sum(OPTIONAL, []):
        if found.get(n) and all(t.endswith('Sg') for t in found[n]): ok('%s is Optional' % n)
        else: fail('2. optional ivars', '%s: %s (nil may crash)' % (n, sorted(found.get(n, ['not found']))))

    # 3. Strings
    data = {rel: (machos['Twitch'].d if rel == 'Twitch' else app.read(rel)) for rel in STRINGS}
    for rel, needles in STRINGS.items():
        for s in needles:
            if s in data[rel]: ok('%s in %s' % (s.decode(), rel))
            else: fail('3. strings', '%s missing from %s' % (s.decode(), rel))

    # 4. New ad code
    known = set()
    with io.open(os.path.join(TOOLS, 'known-ad-names.txt'), encoding='utf-8') as f:
        for line in f:
            line = line.split('#')[0].strip()
            if line: known.add(line)

    def short(name):  # last identifier of a mangled Swift class name
        if not name.startswith('_Tt'): return name
        ids, j = [], 0
        while j < len(name):
            if name[j].isdigit():
                k = j
                while k < len(name) and name[k].isdigit(): k += 1
                ids.append(name[k:k + int(name[j:k])]); j = k + int(name[j:k])
            else: j += 1
        return ids[-1] if ids else name

    ad = {PRIVATE_HASH.sub('', c) for c in classes if AD_NAME.search(short(c))}
    gql = gql_names(machos['Twitch'].d) | gql_names(data['main.jsbundle']) | \
        gql_names(data['Frameworks/TwitchGraphQLAPI.framework/TwitchGraphQLAPI'])
    ad |= {g for g in gql if AD_NAME.search(g.split()[1])}
    for name in sorted(ad - known):
        fail('4. new ad code', '%s (review it, then add it to tools/known-ad-names.txt)' % name)
    gone = sorted(known - ad)
    if gone: print('Listed in known-ad-names.txt but not in this build: ' + ', '.join(gone))

    # 5. Changed ad code
    by_name = {}
    for c in classes.values(): by_name[PRIVATE_HASH.sub('', c['name'])] = c
    texts = {}
    for blob in (data['main.jsbundle'], data['Frameworks/TwitchGraphQLAPI.framework/TwitchGraphQLAPI'],
                 machos['Twitch'].d):
        for k, v in gql_docs(blob).items():
            if k in known: texts.setdefault(k, set()).update(t.decode('utf-8', 'replace') for t in v)
    current = {}
    for name in sorted(known & ad):
        if name in texts: current[name] = sorted(texts[name])
        elif name in by_name:
            current[name] = {k: sorted(by_name[name][k]) for k in ('ivars', 'methods', 'classMethods')}
    prints_path = os.path.join(TOOLS, 'known-ad-fingerprints.json')
    try:
        with io.open(prints_path, encoding='utf-8') as f: stored = json.load(f)
    except FileNotFoundError: stored = {}
    if args.update:
        stored.update(current)  # names gone from this build keep their old fingerprint
        stored = {k: v for k, v in stored.items() if k in known}
        with io.open(prints_path, 'w', encoding='utf-8', newline='\n') as f:
            json.dump(stored, f, indent=1, sort_keys=True, ensure_ascii=False); f.write('\n')
        print('Wrote %d fingerprints to tools/known-ad-fingerprints.json' % len(stored))
    for name, now in current.items():
        was = stored.get(name)
        if was is None:
            fail('5. changed ad code', '%s has no fingerprint (run with --update)' % name)
        elif was == now: ok('%s unchanged' % name)
        elif isinstance(now, dict):
            diff = []
            for k in now:
                added, removed = set(now[k]) - set(was.get(k, [])), set(was.get(k, [])) - set(now[k])
                if added: diff.append('%s +%s' % (k, sorted(added)))
                if removed: diff.append('%s -%s' % (k, sorted(removed)))
            fail('5. changed ad code', '%s: %s' % (name, ', '.join(diff)))
        else:
            words = lambda t: ' '.join(t).replace('{', ' { ').replace('}', ' } ').split()
            old, new, changes = words(was), words(now), []
            for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes():
                removed, added = ' '.join(old[i1:i2]), ' '.join(new[j1:j2])
                if tag == 'delete': changes.append('-' + removed)
                elif tag == 'insert': changes.append('+' + added)
                elif tag == 'replace': changes.append('-%s +%s' % (removed, added))
            fail('5. changed ad code', '%s: %s' % (name, '; '.join(changes)[:600]))

    # 6. Built dylib
    dylib, where = None, None
    if args.dylib:
        where = os.path.basename(args.dylib)
        if args.dylib.endswith('.deb'): dylib = dylib_from_deb(args.dylib)
        else:
            with open(args.dylib, 'rb') as f: dylib = f.read()
    else:
        inside = [f for f in files if f.endswith('TwitchAdBlock.dylib')]
        if inside: where, dylib = inside[0], app.read(inside[0])
    if dylib is not None:
        # What the tweak names in its code: hooked classes and selectors, looked-up classes, ivar names.
        # MEMBERS' classes aren't named (their ivars are read by name), so only their ivars count.
        needed = set(hooks) | lookups | src_ivars
        needed |= {m[1:] for ms in hooks.values() for m in ms}
        needed |= {m[1:] for ms in MEMBERS.values() for m in ms if m[0] == '.'}
        if not (where.endswith('.dylib') and where.startswith('Frameworks/')): needed -= sideload
        for s in sorted(needed):
            if s.encode() in dylib: ok('%s in the dylib' % s)
            else: fail('6. built dylib', '%s is in src/ but not in %s (stale build?)' % (s, where))

    print('Checked %d hook targets, %d optional ivars, %d strings, %d ad names%s in %.1f s' % (
        n_checked, len(sum(OPTIONAL, [])), sum(map(len, STRINGS.values())), len(ad),
        ', and %s' % where if dylib is not None else '', time.monotonic() - t0))
    for audit in sorted(failures):
        print('\nFAIL %s' % audit)
        for msg in failures[audit]: print('  - ' + msg)
    if failures: sys.exit(1)
    print('PASS')


def dylib_from_deb(path):
    """The TwitchAdBlock.dylib inside a .deb (an ar archive with data.tar.*)."""
    with open(path, 'rb') as f: d = f.read()
    o = 8
    while o < len(d):
        name, size = d[o:o + 16].decode().strip(), int(d[o + 48:o + 58])
        if name.startswith('data.tar'):
            with tarfile.open(fileobj=io.BytesIO(d[o + 60:o + 60 + size])) as t:
                for m in t.getmembers():
                    if m.name.endswith('TwitchAdBlock.dylib'): return t.extractfile(m).read()
        o += 60 + size + (size & 1)
    sys.exit('ERROR: no TwitchAdBlock.dylib in ' + path)


if __name__ == '__main__':
    main()
