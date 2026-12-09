# Version check tools

Scripts for checking a new Twitch release against what the tweak depends on. Python 3, standard
library only, no class-dump needed. Run them on a decrypted IPA, unzipped into its own folder:

```sh
mkdir twitch-32.4 && unzip -q tv.twitch-32.4.ipa -d twitch-32.4
python -I tools/check.py twitch-32.4/Payload/Twitch.app
```

- `check.py <Twitch.app>`: checks every class, method and ivar the tweak hooks or reads, that the ivars it
  sets to nil are still Optional, and that the strings it matches (token and skin queries, `FeedAd`, the
  Swift weak-reference imports) are still there. Prints the Twitch and IVS versions and exits 1 if anything
  current is missing. `(legacy)` lines are hooks kept for 31.x, where MISS is expected. Update its lists
  when the hooks change.
- `gql.py <old> <new> [name1,name2,...]`: compares the GQL queries in two binaries or `main.jsbundle`s
  (CHANGED, ONLY old, ONLY new), e.g. `PrefetchPlaybackAccessToken,StreamAccessTokenQuery,ChannelSkins`.
  With names it also prints the old and new text.
- `objcdump.py <Mach-O> <out.json>`: dumps ObjC classes, ivars and methods (Swift classes included) to
  JSON, for diffing two versions. Only `@objc`-visible methods appear.
- `fields.py <binary> <field1,field2,...> <min matches>`: Swift stored-property types. `...Sg` is
  Optional (nil is safe), `_p` is an existential (never `object_setIvar` it).
