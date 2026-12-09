# Version check tools

Scripts for checking a new Twitch release against the tweak. Python 3.9+, standard library only, no
class-dump or unzip needed.

```sh
python -I tools/check.py tv.twitch-32.4.ipa                                  # a decrypted IPA
python -I tools/check.py TwitchAdBlock_32.4-0.5.0.ipa                        # a patched IPA: also checks its dylib
python -I tools/check.py tv.twitch-32.4.ipa --dylib com.level3tjg.twitchadblock_0.5.0_iphoneos-arm64.deb
```

`check.py` takes an `.ipa`, a `Payload/Twitch.app` or a folder holding `Payload/`. It prints problems
and a summary (`-v` prints every check) and exits 1 if any audit fails:

1. **Hook targets.** Every `%hook` class and its hooked methods, and every `objc_getClass` /
   `NSClassFromString` class, read from `src/`, plus the ivars and called methods in `MEMBERS`, exist in
   the app. Superclasses are followed. A hook on a method the class only inherits from UIKit shows up as
   not found (`chain ends at UIViewController`); check that case by hand. `LEGACY` lists 31.x hooks that
   are expected to be missing. If `src/` reads a new ivar with `class_getInstanceVariable`, the check
   asks for it to be added to `MEMBERS`.
2. **Optional ivars.** The ivars the tweak sets to nil are still `Optional` in Swift (`OPTIONAL`).
3. **Strings.** The GQL operations, JSON keys and Swift runtime imports the tweak matches (`STRINGS`).
4. **New ad code.** Every ObjC/Swift class and GQL operation whose name looks ad-related (`AD_NAME`) is
   listed in `known-ad-names.txt`. A new one fails until someone looks at what it does and adds it
   (then, for a query, run `--update` to store its text).
   Names listed there but gone from the build are printed, not failed.
5. **Changed ad queries.** Each known GQL operation's full text matches `known-ad-queries.json`.
   Changes are listed as `-old +new` words. After reviewing them, accept with `--update`, which stores
   the text from the build given, and commit the JSON with the version bump. Classes aren't compared:
   their ObjC-visible methods are mostly thin wrappers around stripped Swift functions, and code bytes
   shift every build, so a code comparison would need a disassembler and still be noisy.
6. **Built dylib.** In a patched IPA (`Frameworks/TwitchAdBlock.dylib`) or with `--dylib` (a `.dylib`
   or `.deb`): every hooked class and selector, looked-up class and ivar name in `src/` appears in the
   binary, so a stale build is caught. `Sideloaded.x` is required only in a patched IPA.

When hooks change, update `MEMBERS`, `OPTIONAL` or `STRINGS` for anything the source parse can't see.

Other scripts:

- `gql.py <old> <new> [name1,name2,...]`: compares the GQL queries in two binaries or `main.jsbundle`s
  (CHANGED, ONLY old, ONLY new), e.g. `PrefetchPlaybackAccessToken,StreamAccessTokenQuery,ChannelSkins`.
  With names it also prints the text.
- `objcdump.py <Mach-O> <out.json>`: dumps ObjC classes, ivars and methods (Swift classes included) to
  JSON, for diffing two versions. Only `@objc`-visible methods appear.
- `fields.py <binary> <field1,field2,...> <min matches>`: Swift stored-property types. `...Sg` is
  Optional (nil is safe), `_p` is an existential (never `object_setIvar` it).
