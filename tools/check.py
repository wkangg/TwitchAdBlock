#!/usr/bin/env python3
"""Checks a decrypted Twitch build against TwitchAdBlock.

    python -I tools/check.py <Twitch .ipa | Payload/Twitch.app | folder with Payload/> [--dylib PATH] [-v]

Audits (exit 1 if any fails):
  1. Hook targets: every class and method hooked in src/ (%hook blocks, objc_getClass, NSClassFromString),
     plus the ivars and methods listed in MEMBERS below, exist in the app (superclasses and categories followed).
  2. Optional ivars: the ivars the tweak sets to nil are still Optional object references in Swift, and the ones it
     reads or writes by name alone keep the type it assumes.
  3. Strings: the GQL operations and JSON keys the tweak matches are still there, and the Swift runtime
     functions it rebinds are still imported.
  4. New ad code: no ad-related class or GQL operation that isn't in tools/known-ad-names.txt.
  5. Changed ad queries: the known GQL operations' text, and their spread fragments', matches
     tools/known-ad-queries.json. After reviewing a change, accept it with --update.
  6. Built dylib: when the input is a patched IPA with Frameworks/TwitchAdBlock.dylib (or --dylib is given, a
     .dylib or .deb), the commit it was built from has the same src/, include/, vendor/ and Makefile as this
     checkout, so it isn't a stale build.
"""
import argparse, difflib, glob, io, json, lzma, os, plistlib, re, subprocess, sys, tarfile, time, zipfile, zlib
TOOLS = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, TOOLS)
from objcdump import MachO, u32
from fields import records
from gql import docs as gql_docs, names as gql_names

REPO = os.path.dirname(TOOLS)

# Members the tweak reads or calls that aren't hooked methods, so the source parse can't find them.
# '-sel', '+sel', '.ivar'. Keep in sync with src/ (Tweak.x reads most ivars through arrays the parse can't see).
MEMBERS = {
    '_TtC6Twitch23FollowingViewController': ['.headlinerManager', '.headlinerAdRenderer'],
    '_TtC6Twitch19TheaterAdController': ['.streamDisplayAdStateManager', '.streamDisplayAdPodStateManager',
                                         '.vastAdController'],
    '_TtC6Twitch15PlaybackSession': ['.theaterAdController'],
    '_TtC6Twitch21TheaterViewController': ['.theaterAdController'],
    '_TtC6Twitch25AccountMenuViewController': ['-numberOfSectionsInTableView:'],  # called directly by Settings.x
    '_TtC6Twitch34ConfigurableAccessoryTableViewCell': ['-initWithStyle:reuseIdentifier:', '-configureWithTitle:',
                                                        '.useDefaultBackgroundColor', '.customImageView'],
}
# Hooks kept for 31.x: missing from 32.0 on, so a MISS doesn't fail
LEGACY = {'TWAppUpdatePrompt', '_TtC6Twitch23FollowingViewController -initWithThemeManager:urlController:'}
# Ivars the tweak sets to nil: must stay Optional object references. Grouped by the type that holds them, since
# other types reuse some of the names.
OPTIONAL = [['headlinerManager', 'headlinerAdRenderer'],
            ['streamDisplayAdStateManager', 'streamDisplayAdPodStateManager', 'vastAdController']]
# Optional of a Swift class or an ObjC class (So<name>C). Rejects structs and enums, stdlib values like SiSg
# (Int?), existentials (_pSg), C function pointers (XCSg) and type references fields.py couldn't resolve (<ref>).
OPTIONAL_OBJECT = re.compile(r'^(<class>|So\d+\w+C)Sg$')
# Ivars the tweak reads or writes by their name alone, with the type it assumes: checked in every type that declares
# them. theaterAdController is read as an object on any type that has it (removeAdControllers); Settings.x reads
# customImageView as an object and writes useDefaultBackgroundColor as a 1-byte BOOL.
OBJECT = re.compile(r'^(<class>|So\d+\w+C)(Sg)?$')
READ_ANY = {'theaterAdController': OBJECT, 'customImageView': OBJECT, 'useDefaultBackgroundColor': re.compile(r'^Sb$')}
# Swift runtime functions the tweak rebinds with fishhook: must still be imported by the main binary
IMPORTS = ['_swift_unknownObjectWeakAssign', '_swift_unknownObjectWeakLoadStrong']
STRINGS = {
    'Twitch': [b'query PrefetchPlaybackAccessToken', b'on FeedAd {', b'feedItems(',  # the feed query's typename, field
               b'App Update Available'],  # the update alert's title (Tweak.x)
    'Frameworks/TwitchGraphQLAPI.framework/TwitchGraphQLAPI': [b'query FeedItems(', b'query ChannelSkin(', b'channelSkin'],
    'main.jsbundle': [b'StreamAccessTokenQuery', b'VodAccessTokenQuery', b'ChannelSkins', b'TurboUpsellButton',
                      b'channelSkin'],
}
# The lookahead keeps out Add, Admin, Adapter; Ad after a lowercase letter (TheaterAdController) is meant to match
AD_NAME = re.compile(r'Ads?(?=[A-Z_]|$)|Advert|Headliner|Sponsor|Upsell|Promo(?!te)|Commercial|VAST|'
                     r'Preroll|Midroll|StreamDisplay|DisplayAd|ChannelSkin')
PRIVATE_HASH = re.compile(r'P33_[0-9A-F]{32}')
HERMES_MAGIC = (0x1F1903C103BC1FC6).to_bytes(8, 'little')
# Images whose classes are checked. Twitch*.framework are all scanned for ad code too.
REQUIRED = ['Twitch', 'Frameworks/TwitchKit.framework/TwitchKit', 'Frameworks/React.framework/React',
            'Frameworks/AmazonIVSPlayer.framework/AmazonIVSPlayer',
            'Frameworks/TwitchGraphQLAPI.framework/TwitchGraphQLAPI', 'main.jsbundle']


class App:
    """Files of Twitch.app, from an .ipa or a folder."""
    def __init__(self, path):
        self.zip = None
        path = path.rstrip('/\\')
        if zipfile.is_zipfile(path):
            try: self.zip = zipfile.ZipFile(path)
            except (zipfile.BadZipFile, OSError, ValueError) as e: sys.exit('ERROR: %s is damaged: %s' % (path, e))  # ValueError: bad names
            info = next((n for n in self.zip.namelist() if re.fullmatch(r'Payload/[^/]+\.app/Info\.plist', n)), None)
            if not info: sys.exit('ERROR: no Payload/*.app in ' + path)
            self.root = info[:-len('Info.plist')]
            self.files = [n[len(self.root):] for n in self.zip.namelist() if n.startswith(self.root)]
        else:
            apps = [path] if path.endswith('.app') else \
                glob.glob(os.path.join(glob.escape(path), 'Payload', '*.app')) or glob.glob(os.path.join(glob.escape(path), '*.app'))
            if not apps or not os.path.isdir(apps[0]): sys.exit('ERROR: no .app at ' + path)
            self.root = apps[0]
            self.files = [os.path.relpath(os.path.join(d, f), self.root).replace(os.sep, '/')
                          for d, _, fs in os.walk(self.root) for f in fs]

    def read(self, rel):
        try:
            if self.zip: return self.zip.read(self.root + rel)
            with open(os.path.join(self.root, rel), 'rb') as f: return f.read()
        # NotImplementedError: an unsupported compression method; RuntimeError: an encrypted member; ValueError: a
        # member name that isn't valid UTF-8
        except (KeyError, OSError, EOFError, ValueError, NotImplementedError, RuntimeError, zipfile.BadZipFile,
                zlib.error, lzma.LZMAError):
            sys.exit('ERROR: %s is missing or damaged in the app (did Twitch move it?)' % rel)


def swift_class_name(name):
    """Twitch.Foo (NSClassFromString's form) -> _TtC6Twitch3Foo; other names unchanged."""
    parts = name.split('.')
    return '_TtC' + ''.join('%d%s' % (len(p), p) for p in parts) if len(parts) == 2 else name


def parse_source():
    """(hooked {class: [selectors]}, looked-up classes, literal ivar names) from src/."""
    hooks, lookups, ivars = {}, set(), set()
    for path in glob.glob(os.path.join(REPO, 'src', '**', '*.*'), recursive=True):
        if not path.endswith(('.x', '.xm', '.m', '.mm')): continue
        with io.open(path, encoding='utf-8', errors='replace') as f: text = f.read()
        # Drop comments but keep string literals (which can contain // in URLs)
        text = re.sub(r'"(?:\\.|[^"\\\n])*"|/\*.*?\*/|//[^\n]*',
                      lambda m: m.group(0) if m.group(0).startswith('"') else ' ', text, flags=re.S)
        for cls, body in re.findall(r'%hook\s+(\w+)(.*?)%end', text, re.S):
            sels = hooks.setdefault(cls, [])
            for new, kind, sig in re.findall(r'(%new[^\n]*\s*)?^\s*([-+])\s*\([^)]*\)\s*([^{;]*)\{', body, re.M):
                if new: continue
                while True:  # drop argument types, which can nest: (void (^)(void))
                    stripped = re.sub(r'\([^()]*\)', ' ', sig)
                    if stripped == sig: break
                    sig = stripped
                labels = re.findall(r'(\w+)\s*:', sig)
                sels.append(kind + (''.join(l + ':' for l in labels) if labels else sig.split()[0]))
        lookups |= {swift_class_name(n) for n in
                    re.findall(r'(?:objc_getClass|NSClassFromString)\(\s*@?"([\w.]+)"\s*\)', text)}
        lookups |= set(re.findall(r'%c\(\s*(\w+)\s*\)', text))
        ivars |= set(re.findall(r'class_getInstanceVariable\([^,]+,\s*"(\w+)"\s*\)', text))
    return hooks, lookups, ivars


def main():
    ap = argparse.ArgumentParser(description='Check a Twitch build against TwitchAdBlock')
    ap.add_argument('app', help='decrypted Twitch .ipa (patched or not), Payload/Twitch.app, or a folder with Payload/')
    ap.add_argument('--dylib', help='a built TwitchAdBlock.dylib or .deb to check against the source')
    ap.add_argument('-v', '--verbose', action='store_true', help='print every check, not only problems')
    ap.add_argument('--update', action='store_true',
                    help='store this build\'s text of the known ad queries (after reviewing audit 5)')
    args = ap.parse_args()
    t0 = time.monotonic()
    app = App(args.app)
    failures = {}
    def fail(audit, msg): failures.setdefault(audit, []).append(msg)
    def ok(msg):
        if args.verbose: print('  OK  ', msg)

    # Images: the main binary, every Twitch framework, and the frameworks hooked classes live in
    images = {rel for rel in REQUIRED if rel != 'main.jsbundle'}
    for f in app.files:
        m = re.fullmatch(r'Frameworks/((?:Twitch\w*|Apollo_-?\w+_PackageProduct))\.framework/\1', f)
        if m: images.add(f)  # Apollo has TKURLSessionClient's superclass (its name has a build hash)
    classes, machos, categories, swift_classes = {}, {}, [], set()
    for rel in sorted(images):
        try: machos[rel] = MachO(app.read(rel))
        except Exception as e: sys.exit('ERROR: %s isn\'t a readable Mach-O: %s' % (rel, e or type(e).__name__))
        if machos[rel].cryptid: sys.exit('ERROR: %s is encrypted (cryptid %d); use a decrypted IPA' % (rel, machos[rel].cryptid))
        try: cls, cats = machos[rel].classes()
        except Exception as e: sys.exit('ERROR: %s\'s ObjC metadata can\'t be read: %s' % (rel, e or type(e).__name__))
        for c in cls:
            if c.get('name'): classes[c['name']] = c
            if c.get('error') or not c.get('name'):
                fail('4. new ad code', '%s: class %s can\'t be fully read (%s), so this scan is incomplete' % (
                    rel, c.get('name') or '(unnamed)', c.get('error') or 'no name'))
        categories += cats
        try: swift_classes |= machos[rel].swift_classes()
        except Exception as e: fail('4. new ad code', '%s: its Swift types can\'t be read (%s), so this scan is incomplete' % (rel, e or type(e).__name__))
    # Methods from categories (Swift @objc extensions compile to these) count as the class's own
    for cat in categories:
        if cat.get('error'):
            fail('4. new ad code', 'a category of %s can\'t be read (%s), so this scan and the hook check are incomplete' % (
                cat.get('class') or '?', cat['error']))
        name = (cat.get('class') or '').replace('_OBJC_CLASS_$_', '')
        if name.startswith('_$s') and name.endswith('CN'): name = '_TtC' + name[3:-2]
        if name in classes:
            classes[name]['methods'] = classes[name]['methods'] + cat['methods']
            classes[name]['classMethods'] = classes[name]['classMethods'] + cat['classMethods']
    twitch = machos['Twitch']
    def plist(rel):
        try: p = plistlib.loads(app.read(rel))
        except Exception as e: sys.exit('ERROR: %s is damaged in the app: %s' % (rel, e))
        if not isinstance(p, dict): sys.exit('ERROR: %s is damaged in the app: not a dictionary' % rel)
        return p
    version = plist('Info.plist').get('CFBundleShortVersionString')
    ivs = plist('Frameworks/AmazonIVSPlayer.framework/Info.plist').get('CFBundleShortVersionString')
    print('Twitch %s, IVS %s, %d classes' % (version, ivs, len(classes)))
    bundle = app.read('main.jsbundle')  # Hermes: magic, version, a 20-byte hash, then the file length
    if len(bundle) < 36 or bundle[:8] != HERMES_MAGIC or int.from_bytes(bundle[32:36], 'little') != len(bundle):
        sys.exit('ERROR: main.jsbundle is damaged in the app (not Hermes bytecode of its declared length)')

    # 1. Hook targets
    hooks, lookups, src_ivars = parse_source()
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
        seen = set()
        while cls in classes:
            if cls in seen: return 'not found (damaged metadata: the superclass chain loops at %s)' % cls
            seen.add(cls)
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
    try:
        for fields in records(twitch):
            names = {n for n, _ in fields}
            for group in OPTIONAL:
                if set(group) <= names:
                    for n, t in fields:
                        if n in group: found.setdefault(n, set()).add(t)
            for n, t in fields:
                if n in READ_ANY: found.setdefault(n, set()).add(t)
    except Exception as e: fail('2. optional ivars', 'Swift field metadata of Twitch can\'t be read: %s' % e)
    for n, want in READ_ANY.items():
        if found.get(n) and all(want.match(t) for t in found[n]): ok('%s is %s in every type' % (n, sorted(found[n])))
        else: fail('2. optional ivars', '%s: %s (the tweak assumes %s)' % (n, sorted(found.get(n, ['not found'])), want.pattern))
    for n in sum(OPTIONAL, []):
        if found.get(n) and all(OPTIONAL_OBJECT.match(t) for t in found[n]): ok('%s is an Optional object' % n)
        else: fail('2. optional ivars', '%s: %s (setting it to nil may crash)' % (n, sorted(found.get(n, ['not found']))))

    # 3. Strings
    for sym in IMPORTS:
        if sym in twitch.imports: ok('%s imported by Twitch' % sym)
        else: fail('3. strings', '%s isn\'t imported by Twitch (fishhook can\'t rebind it)' % sym)
    data = {rel: machos[rel].d if rel in machos else app.read(rel) for rel in set(STRINGS) | {'main.jsbundle'}}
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

    # A class in an extension is in __swift5_types without its extended type, so it's dropped when the class list has
    # it already (the same module and last identifier, also in an extension)
    def module(name):
        m = re.match(r'_Tt[A-Z]+(\d+)', name)
        return m and name[m.end():m.end() + int(m.group(1))]
    in_ext = {(module(c), short(c)) for c in classes if re.match(r'_Tt[A-Z]*E', c)}
    swift = {c for c in swift_classes if not (re.match(r'_Tt[A-Z]*E', c) and (module(c), short(c)) in in_ext)}
    ad = {PRIVATE_HASH.sub('', c) for c in set(classes) | swift if AD_NAME.search(short(c))}
    gql_sources = [twitch.d, data['main.jsbundle'], data['Frameworks/TwitchGraphQLAPI.framework/TwitchGraphQLAPI']]
    ad |= {g for blob in gql_sources for g in gql_names(blob) if AD_NAME.search(g.split()[1])}
    for name in sorted(ad - known):
        fail('4. new ad code', '%s (review it, then add it to tools/known-ad-names.txt)' % name)
    gone = sorted(known - ad)
    if gone: print('Listed in known-ad-names.txt but not in this build: ' + ', '.join(gone))

    # 5. Changed ad queries (class code can't be compared reliably: see tools/README.md)
    texts = {}
    for blob in gql_sources:
        for k, v in gql_docs(blob).items(): texts.setdefault(k, set()).update(t.decode('utf-8', 'replace') for t in v)
    # The known queries, plus the fragments they spread (a change there changes the query too). Strings and comments
    # are removed first (they can't spread); a spread is then ... and a name, with whitespace or commas between.
    # '... on Type' is an inline fragment.
    code = re.compile(r'"""(?:\\"""|[\s\S])*?"""|"(?:\\.|[^"\\\r\n])*"|#[^\r\n]*')
    spread = re.compile(r'\.\.\.[\s,\ufeff]*([A-Za-z_]\w*)')
    current, todo = {}, [(name, None) for name in known & ad if name in texts]
    while todo:
        name, parent = todo.pop()
        if name in current: continue
        if name not in texts:
            fail('5. changed ad queries', '%s spreads %s, whose text couldn\'t be read' % (parent, name)); continue
        current[name] = sorted(texts[name])
        todo += [('fragment ' + n, name) for t in current[name] for n in spread.findall(code.sub('', t)) if n != 'on']
    current = dict(sorted(current.items()))
    queries_path = os.path.join(TOOLS, 'known-ad-queries.json')
    try:
        with io.open(queries_path, encoding='utf-8') as f: stored = json.load(f)
    except FileNotFoundError: stored = {}
    if args.update:
        stored.update(current)  # queries gone from this build keep their old text
        # Drop what's no longer listed, but keep spread fragments, which aren't (this build may not spread them)
        stored = {k: v for k, v in stored.items() if k in known or k.startswith('fragment ')}
        with io.open(queries_path, 'w', encoding='utf-8', newline='\n') as f:
            json.dump(stored, f, indent=1, sort_keys=True, ensure_ascii=False); f.write('\n')
        print('Wrote %d queries to tools/known-ad-queries.json' % len(stored))
    for name in sorted(known & ad):
        if name.split()[0] in ('query', 'mutation', 'subscription', 'fragment') and name not in current:
            fail('5. changed ad queries', '%s is named in the build but its text couldn\'t be read' % name)
    for name, now in current.items():
        was = stored.get(name)
        if was is None:
            fail('5. changed ad queries', '%s has no stored text (run with --update)' % name)
        elif was == now: ok('%s unchanged' % name)
        else:
            words = lambda t: ' '.join(t).replace('{', ' { ').replace('}', ' } ').split()
            old, new, changes = words(was), words(now), []
            for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes():
                removed, added = ' '.join(old[i1:i2]), ' '.join(new[j1:j2])
                if tag == 'delete': changes.append('-' + removed)
                elif tag == 'insert': changes.append('+' + added)
                elif tag == 'replace': changes.append('-%s +%s' % (removed, added))
            text = '; '.join(changes) or 'whitespace only: ' + ' | '.join(repr(t) for t in now)
            fail('5. changed ad queries', '%s: %s' % (name, text if len(text) <= 600 else text[:600] + ' …'))

    # 6. Built dylib
    dylib, where = None, None
    if args.dylib:
        where = os.path.basename(args.dylib)
        try:
            if args.dylib.endswith('.deb'): dylib = dylib_from_deb(args.dylib)
            else:
                with open(args.dylib, 'rb') as f: dylib = f.read()
        except OSError as e: sys.exit('ERROR: can\'t read %s: %s' % (args.dylib, e))
    elif 'Frameworks/TwitchAdBlock.dylib' in app.files:
        where, dylib = 'Frameworks/TwitchAdBlock.dylib', app.read('Frameworks/TwitchAdBlock.dylib')
    if dylib is not None:
        built = stale_check(dylib)
        if built.startswith('ERROR'): fail('6. built dylib', '%s: %s' % (where, built[6:]))
        else: ok('%s built from %s' % (where, built))

    print('Checked %d hook targets, %d ivar types, %d strings, %d ad names, %s in %.1f s' % (
        n_checked, len(sum(OPTIONAL, [])) + len(READ_ANY), sum(map(len, STRINGS.values())) + len(IMPORTS), len(ad),
        where if dylib is not None else 'no dylib (patched IPA or --dylib)', time.monotonic() - t0))
    for audit in sorted(failures):
        print('\nFAIL %s' % audit)
        for msg in failures[audit]: print('  - ' + msg)
    if failures: sys.exit(1)
    print('PASS')


def stale_check(dylib):
    """The commit the dylib was built from (GIT_COMMIT, shown in Settings as "TwitchAdBlock vX.Y.Z (<hash>)"),
    or 'ERROR <why>' when it's unknown, was built from uncommitted changes, or the tweak's sources changed since."""
    try:
        m = MachO(dylib)
    except Exception: return 'ERROR not a Mach-O dylib'
    if u32(m.d, 12) != 6: return 'ERROR not a dylib (Mach-O file type %d)' % u32(m.d, 12)  # MH_DYLIB
    if any(fileoff + filesize > len(m.d) for _, _, fileoff, filesize in m.segs): return 'ERROR it\'s truncated'
    marker = re.search(rb'TwitchAdBlock v[^\x00()]* \(([0-9a-f]{7,40}|unknown)(-dirty)?\)', m.d)
    if not marker: return 'ERROR no "TwitchAdBlock v… (<commit>)" build marker in it'
    h = marker.group(1).decode()
    if h == 'unknown': return 'ERROR built without git, so its source is unknown'
    if marker.group(2): return 'ERROR built from uncommitted changes on top of %s, so its source is unknown' % h
    def git(*args):
        try: return subprocess.run(['git', '-C', REPO] + list(args), capture_output=True, text=True)
        except OSError: return None
    if not git('--version'): return 'ERROR git isn\'t installed, so the build commit can\'t be compared'
    if git('rev-parse', '--git-dir').returncode: return 'ERROR %s isn\'t a git checkout' % REPO
    if git('rev-parse', '--verify', '--quiet', h + '^{commit}').returncode:
        return 'ERROR built from %s, which this clone doesn\'t have (git fetch?)' % h
    paths = ['src', 'include', 'vendor', 'Makefile']
    diff = git('diff', '--name-only', h, '--', *paths)
    # New files the Makefile's wildcards would build aren't in git diff until they're added
    untracked = git('ls-files', '--others', '--exclude-standard', '--', *paths)
    if diff.returncode or untracked.returncode: return 'ERROR git failed: ' + (diff.stderr or untracked.stderr).strip()
    changed = diff.stdout.split() + untracked.stdout.split()
    if changed: return 'ERROR built from %s, but these changed since: %s' % (h, ', '.join(changed))
    return h


def dylib_from_deb(path):
    """The TwitchAdBlock.dylib inside a .deb (an ar archive with data.tar.*)."""
    with open(path, 'rb') as f: d = f.read()
    if not d.startswith(b'!<arch>\n'): sys.exit('ERROR: %s isn\'t a .deb (ar archive)' % path)
    o = 8
    try:
        while o + 60 <= len(d):
            name, field = d[o:o + 16].decode().strip(), d[o + 48:o + 58].strip()
            if not field.isdigit(): raise ValueError('%s has a bad size %r' % (name, field))  # a negative size would loop
            size = int(field)
            if o + 60 + size > len(d): raise ValueError('%s is cut short' % name)
            if name.startswith('data.tar'):
                with tarfile.open(fileobj=io.BytesIO(d[o + 60:o + 60 + size])) as t:
                    for m in t.getmembers():
                        if m.isfile() and os.path.basename(m.name) == 'TwitchAdBlock.dylib':
                            return t.extractfile(m).read()
            o += 60 + size + (size & 1)
    except (ValueError, EOFError, OSError, lzma.LZMAError, zlib.error, tarfile.TarError) as e:  # OSError: bad gzip
        sys.exit('ERROR: %s is damaged: %s' % (path, e))
    sys.exit('ERROR: no TwitchAdBlock.dylib in ' + path)


if __name__ == '__main__':
    main()
