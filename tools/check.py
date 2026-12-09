# Checks a decrypted, unzipped Twitch build for everything the tweak looks up at runtime.
#   python -I tools/check.py <path to Payload/Twitch.app>
# Exits 1 if anything current is missing. "legacy" lines are hooks kept for older versions (MISS is expected there).
import glob, os, plistlib, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from objcdump import MachO
from fields import records

app = sys.argv[1]
images = {'Twitch': 'Twitch'}
for fw in ('TwitchKit', 'React', 'AmazonIVSPlayer'):
    images[fw] = os.path.join('Frameworks', fw + '.framework', fw)
# TKURLSessionClient's delegate methods are on its superclass in Apollo (the framework name has a build hash)
for path in glob.glob(os.path.join(app, 'Frameworks', 'Apollo_*_PackageProduct.framework')):
    name = os.path.basename(path)[:-len('.framework')]
    images['Apollo'] = os.path.join('Frameworks', name + '.framework', name)

classes, machos = {}, {}
for name, rel in images.items():
    machos[name] = MachO(os.path.join(app, rel))
    for c in machos[name].classes()[0]:
        if c.get('name'): classes[c['name']] = c

# Class -> members it hooks or reads: '-sel', '+sel', '.ivar'. Keep in sync with src/.
DEPS = {
    '_TtC9TwitchKit18TKURLSessionClient': ['-URLSession:dataTask:didReceiveData:'],
    'RCTHTTPRequestHandler': ['-URLSession:dataTask:didReceiveData:', '-URLSession:task:didCompleteWithError:'],
    'IVSPlayerURLSessionDelegate': [],
    '_TtC6Twitch23FollowingViewController': ['-viewDidLoad', '.headlinerManager', '.headlinerAdRenderer'],
    '_TtC6Twitch29AppUpdatePromptViewController': [],
    '_TtC6Twitch19TheaterAdController': ['.streamDisplayAdStateManager', '.streamDisplayAdPodStateManager',
                                         '.vastAdController'],
    '_TtC6Twitch15PlaybackSession': ['.theaterAdController'],
    '_TtC6Twitch21TheaterViewController': ['.theaterAdController'],
    '_TtC6Twitch25AccountMenuViewController': ['-numberOfSectionsInTableView:', '-tableView:numberOfRowsInSection:',
        '-tableView:cellForRowAtIndexPath:', '-tableView:willDisplayCell:forRowAtIndexPath:',
        '-tableView:didSelectRowAtIndexPath:'],
    '_TtC6Twitch34ConfigurableAccessoryTableViewCell': ['-initWithStyle:reuseIdentifier:', '-configureWithTitle:',
        '.useDefaultBackgroundColor', '.customImageView'],
}
LEGACY = {  # 31.x only
    'TWAppUpdatePrompt': ['+startMonitoringSavantSettingsToShowPromptIfNeeded'],
    '_TtC6Twitch23FollowingViewController': ['-initWithThemeManager:urlController:'],
}
# Ivars the tweak sets to nil: must stay Optional (mangled type ends in Sg). Grouped by the type that
# holds them, since other types reuse some of the names.
OPTIONAL = [['headlinerManager', 'headlinerAdRenderer'],
            ['streamDisplayAdStateManager', 'streamDisplayAdPodStateManager', 'vastAdController']]


def superclass(name):
    s = classes[name].get('super') or ''
    if s.startswith('_$s') and s.endswith('CN'): s = '_TtC' + s[3:-2]  # Swift class in another image
    return s.replace('_OBJC_CLASS_$_', '')


def lookup(cls, member):
    key = {'-': 'methods', '+': 'classMethods', '.': 'ivars'}[member[0]]
    while cls in classes:
        if member[1:] in classes[cls][key]: return 'OK'
        cls = superclass(cls)
    # Not found, but the chain left the checked images (UIKit etc.), so it may be inherited from there
    return 'OUT (not found up to %s)' % cls if cls and cls not in ('NSObject', '_TtCs12_SwiftObject') else 'MISS'


failed = False
def report(deps, legacy):
    global failed
    for cls, members in deps.items():
        status = 'OK' if cls in classes else 'MISS'
        failed |= status == 'MISS' and not legacy
        print('%-4s %s%s' % (status[:4], cls, '  (legacy)' if legacy else ''))
        if cls not in classes: continue
        for m in members:
            s = lookup(cls, m)
            failed |= s != 'OK' and not legacy
            print('  %s %s%s' % (s, m, '  (legacy)' if legacy else ''))

report(DEPS, False)
report(LEGACY, True)

print('\n== Optional ivars')
found = {}
for fields in records(machos['Twitch']):
    names = {n for n, _ in fields}
    for group in OPTIONAL:
        if set(group) <= names:
            for n, t in fields:
                if n in group: found.setdefault(n, set()).add(t)
for n in sum(OPTIONAL, []):
    ok = bool(found.get(n)) and all(t.endswith('Sg') for t in found[n])
    failed |= not ok
    print('%-4s %s %s' % ('OK' if ok else 'BAD', n, sorted(found.get(n, ['(not found)']))))

print('\n== Strings')
twitch = machos['Twitch'].d
bundle = open(os.path.join(app, 'main.jsbundle'), 'rb').read()
for where, data, needles in [
        ('Twitch', twitch, [b'swift_unknownObjectWeakAssign', b'swift_unknownObjectWeakLoadStrong',
                            b'query PrefetchPlaybackAccessToken', b'FeedAd']),
        ('main.jsbundle', bundle, [b'StreamAccessTokenQuery', b'VodAccessTokenQuery', b'ChannelSkins',
                                   b'TurboUpsellButton', b'channelSkin'])]:
    for n in needles:
        ok = n in data
        failed |= not ok
        print('%-4s %s in %s' % ('OK' if ok else 'MISS', n.decode(), where))

for name, rel in [('Twitch', 'Info.plist'), ('AmazonIVSPlayer', 'Frameworks/AmazonIVSPlayer.framework/Info.plist')]:
    print('     %s %s' % (name, plistlib.load(open(os.path.join(app, rel), 'rb')).get('CFBundleShortVersionString')))

sys.exit(1 if failed else 0)
