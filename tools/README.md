# Version check tools

Scripts for checking a new Twitch release against the tweak. Python 3.9+, standard library only, no
class-dump or unzip needed.

```sh
python -I tools/check.py tv.twitch-32.4.ipa                                  # a decrypted IPA
python -I tools/check.py TwitchAdBlock_32.4-0.5.0.ipa                        # a patched IPA: also checks its dylib
python -I tools/check.py tv.twitch-32.4.ipa --dylib com.level3tjg.twitchadblock_0.5.0_iphoneos-arm64.deb
```

`check.py` takes an `.ipa`, a `Payload/Twitch.app`, `Payload/` or a folder holding it. It prints problems
and a summary (`-v` prints every check) and exits 1 if any audit fails:

1. **Hook targets.** Every `%hook` class and its hooked methods, and every `objc_getClass` /
   `NSClassFromString` class, read from `src/`, plus the ivars and called methods in `MEMBERS`, exist in
   the app. Superclasses and categories (Swift `@objc` extensions) are followed. A hook on a method the
   class only inherits from UIKit shows up as not found (`chain ends at UIViewController`); check that
   case by hand. `LEGACY` lists 31.x hooks that are expected to be missing. If `src/` reads an ivar with a
   literal `class_getInstanceVariable(…, "name")` that `MEMBERS` doesn't list, the check asks for it. Ivars
   read through arrays (most of `Tweak.x`'s) aren't seen: keep `MEMBERS` and `OPTIONAL` in sync by hand.
2. **Optional ivars.** The ivars the tweak sets to nil are still Swift `Optional`s of an object type
   (`OPTIONAL`), so writing nil there is safe. Type references are resolved to a class, struct or enum; one
   that can't be resolved fails. The ivars the tweak touches by name alone (`READ_ANY`: `theaterAdController`,
   `customImageView`, `useDefaultBackgroundColor`) keep the type it assumes in every type that declares them.
3. **Strings.** The GQL operations and JSON keys the tweak matches (`STRINGS`), and the Swift runtime
   functions it rebinds with fishhook, which must still be in the import table (`IMPORTS`). `main.jsbundle` has to
   start with an intact Hermes header, or the check stops.
4. **New ad code.** Every ObjC/Swift class (main binary, every `Twitch*` framework, React, IVS, Apollo) and
   GQL operation whose name looks ad-related (`AD_NAME`) is listed in `known-ad-names.txt`. A new one fails until
   someone looks at what it does and adds it (then, for a query, run `--update` to store its text). Swift classes
   come from `__swift5_types` too, which has the generic ones and those only in `__objc_stublist`. Swift structs
   and enums (SwiftUI views among them) aren't scanned. Names listed there but gone from the build are printed, not
   failed. A class or category that can't be read fails too, since the scan would be incomplete.
5. **Changed ad queries.** Each known GQL operation's full text, and that of every fragment it spreads,
   matches `known-ad-queries.json`.
   Changes are listed as `-old +new` words. After reviewing them, accept with `--update`, which stores
   the text from the build given, and commit the JSON with the version bump. Classes aren't compared:
   their ObjC-visible methods are mostly thin wrappers around stripped Swift functions, and code bytes
   shift every build, so a code comparison would need a disassembler and still be noisy.
6. **Built dylib.** In a patched IPA (`Frameworks/TwitchAdBlock.dylib`) or with `--dylib` (a `.dylib`
   or `.deb`): the dylib's build commit (`GIT_COMMIT`, shown in Settings as `vX.Y.Z (<hash>)`) has the
   same `src/`, `include/`, `vendor/` and `Makefile` as this checkout, uncommitted and untracked files
   included. A build made from uncommitted changes is stamped `<hash>-dirty` and always fails, since its
   source is unknown; so does one from a commit this clone doesn't have (fetch first). This compares
   sources, so even a comment change makes older builds stale. Without a dylib the summary says so.

When hooks change, update `MEMBERS`, `OPTIONAL` or `STRINGS` for anything the source parse can't see.

Other scripts:

- `gql.py <old> <new> [name1,name2,...]`: compares the GQL queries in two binaries or `main.jsbundle`s
  (CHANGED, ONLY old, ONLY new), e.g. `PrefetchPlaybackAccessToken,StreamAccessTokenQuery,ChannelSkins`.
  With names it also prints the text.
- `objcdump.py <Mach-O> <out.json>`: dumps ObjC classes, ivars and methods (Swift classes included) to
  JSON, for diffing two versions. Only `@objc`-visible methods appear.
- `fields.py <binary> <field1,field2,...> <min matches>`: Swift stored-property types. `...Sg` is
  Optional (nil is safe), `_p` is an existential (never `object_setIvar` it).
