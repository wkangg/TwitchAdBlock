#import "TWAdBlockBackups.h"
#import "Log/TWAdBlockLog.h"
#import "TWAdBlockPlaylist.h"

extern NSUserDefaults *tweakDefaults;

// The app's own token query (Twitch 31.x, PrefetchPlaybackAccessToken), sent as full text
static NSString *const kTokenQuery =
    @"query PrefetchPlaybackAccessToken($login: String!, $playerType: String!, $platform: String!) {\n"
    @"  streamPlaybackAccessToken(channelName: $login, params: {platform: $platform, playerBackend: "
    @"\"mediaplayer\", playerType: $playerType}) {\n"
    @"    value\n    signature\n    expiresAt\n"
    @"    authorization {\n      isForbidden\n      forbiddenReasonCode\n    }\n  }\n"
    @"  user(login: $login) {\n    id\n    login\n    profileImageURL(width: 600)\n  }\n}";

// mobile_feed (the app's feed previews) first: in testing on 31.7 it was the only clean type during
// prerolls, at full quality. Then Purple's order (F-09): the 720p types, then the 360p-only ones;
// autoplay was usually clean during prerolls on the web (B-052). From ryanbr's vaft (68.5.100,
// 68.5.112), all full quality: site asked for as the iOS app ("site/ios", clean at 1080p60 when
// site had the ad), and the website's channel home and creator dashboard players.
// Signed-out checks of the 30 biggest channels on 2026-12-26: all of these get a stream. mobile_player
// (the app's own player) had ads on 6 channels, the others on 8 or 9. site as a PlayStation did no
// better than site, and vaft dropped site-PS4 (68.5.117); they are here as extra chances, since a new
// session sometimes gets no ad. picture-by-picture and autoplay are 360p, so they stay last
// A type may name its platform after a slash; else platformForPlayerType picks it
static NSArray<NSString *> *backupPlayerTypes(void) {
  return @[
    @"mobile_feed", @"mobile_player", @"embed", @"popout", @"site", @"site/ios", @"mobile_feed/android",
    @"channel_home_live", @"dashboard", @"site/ps4", @"site/ps5", @"mobile_web", @"frontpage",
    @"picture-by-picture", @"autoplay"
  ];
}

// The player type sent to Twitch, without a platform suffix
static NSString *playerTypeName(NSString *playerType) {
  return [playerType componentsSeparatedByString:@"/"].firstObject;
}

static NSString *platformForPlayerType(NSString *playerType) {
  NSArray<NSString *> *parts = [playerType componentsSeparatedByString:@"/"];
  if (parts.count > 1) return parts[1];
  if ([playerType isEqualToString:@"autoplay"]) return @"android";
  if ([playerType hasPrefix:@"mobile_"] && ![playerType isEqualToString:@"mobile_web"]) return @"ios";
  return @"web";
}

static const NSInteger kMaxTypesPerPoll = 3;
// No new type starts after this. While a clean playlist can be served again, no request does either;
// one already under way may still finish
static const NSTimeInterval kPollBudget = 3.0;
static const NSTimeInterval kBackupLifetime = 5 * 60;
// How long a backup session with ads is kept to be re-read: its own ad (~15-30 s) plus the ~30 s
// Twitch leaves a finished ad in the playlist
static const NSTimeInterval kKeepWithAdsLifetime = 90;
// Under the poll budget, so a stalled request leaves time to try the next type. At 4 s a stalled
// mobile_feed playlist used up the whole 3 s budget and the poll passed a midroll through
static const NSTimeInterval kRequestTimeout = 1.5;
// How long a poll that finds no backup may serve the last clean playlist again instead of the ads
static const NSTimeInterval kStalePlaylistLifetime = 10;
// How far a backup's newest segment may be dated before the stream's (vaft's figure)
static const NSTimeInterval kMaxBackupLag = 20;
// Live segments that must follow a finished ad before it's cut out. The original waits for 24 s of
// them: until then a backup covers the break, and one that ran kMaxBackupLag behind at the last poll
// still meets the original's first segment. A backup is the alternative to the ad, so it needs less (vaft takes 2)
static const NSInteger kMinLiveInOriginal = 12;
static const NSInteger kMinLiveInBackup = 4;
// Types refused signed out, with none accepted in between, before a channel's backups are requested
// signed in
static const NSUInteger kMaxSignedOutRefusals = 3;

// ryanbr vaft 68.5.126: backup tokens asked for as a signed-out viewer. Signed in, every backup
// carried the account's ad break after break; signed out, a clean full-quality backup came at once.
// Only the app's identity headers are kept (no Authorization, Cookie or session ID), with a device
// ID of its own for the launch, like a real signed-out viewer has
static NSDictionary<NSString *, NSString *> *signedOutHeaders(NSDictionary<NSString *, NSString *> *headers) {
  static NSString *deviceID;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    deviceID = [[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""]
                   .lowercaseString;
  });
  NSArray *keep = @[
    @"client-id", @"client-version", @"x-app-version", @"user-agent", @"accept-language",
    @"api-consumer-type"
  ];
  NSMutableDictionary *result = [NSMutableDictionary dictionary];
  [headers enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
    if ([keep containsObject:name.lowercaseString]) result[name] = value;
  }];
  result[@"X-Device-Id"] = deviceID;
  return result;
}

static NSString *channelForMaster(NSURL *URL) {
  if (![URL.host isEqualToString:@"usher.ttvnw.net"]) return nil;
  NSArray<NSString *> *parts = URL.path.pathComponents;
  NSUInteger hls = [parts indexOfObject:@"hls"];
  if (hls == NSNotFound || hls + 1 >= parts.count || ![parts containsObject:@"channel"]) return nil;
  return parts[hls + 1].stringByDeletingPathExtension.lowercaseString;
}

static NSString *queryEncode(NSString *value) {
  NSMutableCharacterSet *allowed = NSCharacterSet.URLQueryAllowedCharacterSet.mutableCopy;
  [allowed removeCharactersInString:@"&=+?#"];
  return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed];
}

@interface TWAdBlockMediaInfo : NSObject
@property(nonatomic, copy) NSString *channel;
@property(nonatomic, strong) TWAdBlockVariant *variant;
@end
@implementation TWAdBlockMediaInfo
@end

// A channel's numbering: the first segment of the last playlist served (for lining up by date)
// and the live number offset
@interface TWAdBlockSequenceReference : NSObject
@property(nonatomic, strong) NSDate *date;
@property(nonatomic, assign) NSInteger sequence;
// The last segment too when that playlist had ads: each ad ends on a short segment, so dates and
// numbers don't line up across them. nil when it had none
@property(nonatomic, strong) NSDate *lastDate;
@property(nonatomic, assign) NSInteger lastSequence;
// The player's number minus the stream's live number, NSNotFound until a playlist had one
@property(nonatomic, assign) NSInteger liveOffset;
// The last playlist served (the original or a backup): its path, and the player's number minus its own
@property(nonatomic, copy) NSString *path;
@property(nonatomic, assign) NSInteger offset;
@end
@implementation TWAdBlockSequenceReference
@end

@interface TWAdBlockBackupMaster : NSObject
// With the token in it. Only set while variants is nil: the poll ran out of time before asking for it
@property(nonatomic, strong) NSURL *URL;
@property(nonatomic, copy) NSArray<TWAdBlockVariant *> *variants;
@property(nonatomic, strong) NSDate *date;
@property(nonatomic, assign) BOOL signedOut;
// A poll ran out of time before it got to the media playlist: the next one tries this type first
@property(nonatomic, assign) BOOL unfinished;
@end
@implementation TWAdBlockBackupMaster
@end

// The last clean playlist served for a playlist (the original or a backup), already numbered for the
// player
@interface TWAdBlockServedPlaylist : NSObject
@property(nonatomic, copy) NSString *text;
@property(nonatomic, strong) NSDate *date;
@end
@implementation TWAdBlockServedPlaylist
@end

NSString *const TWAdBlockBackupRequestKey = @"TWAdBlockBackupRequest";

@interface TWAdBlockBackups ()
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, copy) NSDictionary<NSString *, NSString *> *tokenHeaders;
@property(nonatomic, assign) BOOL tokenHeadersFromTokenRequest;
@property(nonatomic, strong) NSMutableSet<NSString *> *loggedHeaderSets;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSURL *> *masterURLs;
@property(nonatomic, strong) NSMutableDictionary<NSString *, TWAdBlockMediaInfo *> *media;
@property(nonatomic, strong) NSMutableDictionary<NSString *, TWAdBlockBackupMaster *> *backupMasters;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *lastCleanType;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *nextTypeIndex;
@property(nonatomic, strong) NSMutableSet<NSString *> *requestedAds;
// By channel (by playlist path when its master wasn't seen)
@property(nonatomic, strong) NSMutableDictionary<NSString *, TWAdBlockSequenceReference *> *references;
// Last logged offset of each original playlist
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *offsets;
// By playlist path
@property(nonatomic, strong) NSMutableDictionary<NSString *, TWAdBlockServedPlaylist *> *servedPlaylists;
// By channel: types refused signed out since one was last accepted
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *signedOutRefusals;
// Channels whose backups are requested signed in even with the signed-out setting on
@property(nonatomic, strong) NSMutableSet<NSString *> *signedInChannels;
@end

@implementation TWAdBlockBackups
+ (instancetype)shared {
  static TWAdBlockBackups *shared;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    shared = [[self alloc] init];
  });
  return shared;
}

- (instancetype)init {
  if ((self = [super init])) {
    _queue = dispatch_queue_create("com.level3tjg.twitchadblock.backups", DISPATCH_QUEUE_SERIAL);
    NSURLSessionConfiguration *configuration =
        NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = kRequestTimeout;
    _session = [NSURLSession sessionWithConfiguration:configuration];
    _masterURLs = [NSMutableDictionary dictionary];
    _loggedHeaderSets = [NSMutableSet set];
    _media = [NSMutableDictionary dictionary];
    _backupMasters = [NSMutableDictionary dictionary];
    _lastCleanType = [NSMutableDictionary dictionary];
    _nextTypeIndex = [NSMutableDictionary dictionary];
    _requestedAds = [NSMutableSet set];
    _references = [NSMutableDictionary dictionary];
    _offsets = [NSMutableDictionary dictionary];
    _servedPlaylists = [NSMutableDictionary dictionary];
    _signedOutRefusals = [NSMutableDictionary dictionary];
    _signedInChannels = [NSMutableSet set];
  }
  return self;
}

- (void)recordGQLRequest:(NSURLRequest *)request isTokenRequest:(BOOL)isToken {
  NSMutableDictionary *headers = [NSMutableDictionary dictionary];
  __block BOOL hasClientID = NO;
  [request.allHTTPHeaderFields
      enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
        NSString *lower = name.lowercaseString;
        if ([@[ @"content-length", @"content-type", @"sentry-trace", @"baggage" ]
                containsObject:lower])
          return;
        if ([lower isEqualToString:@"client-id"]) hasClientID = YES;
        headers[name] = value;
      }];
  if (!hasClientID) return;
  dispatch_async(self.queue, ^{
    if (self.tokenHeadersFromTokenRequest && !isToken) return;
    // Each source and set of header names is logged once per launch (e.g. Authorization after
    // sign-in shows up as a new set). The app's GQL requests switch back and forth between a few
    // sets, and logging every switch filled one log with 177 of these lines
    NSString *names = [[headers.allKeys sortedArrayUsingSelector:@selector(compare:)]
        componentsJoinedByString:@","];
    NSString *source = isToken ? @"token request" : @"other GQL request";
    NSString *logged = [NSString stringWithFormat:@"%@ [%@]", source, names];
    // Only marked as logged when the log is on, so turning it on later still shows every set
    if (TWAdBlockLogEnabled() && ![self.loggedHeaderSets containsObject:logged]) {
      [self.loggedHeaderSets addObject:logged];
      TWAdBlockLog(@"BACKUP token headers captured from %@", logged);
    }
    self.tokenHeaders = headers;
    if (isToken) self.tokenHeadersFromTokenRequest = YES;
  });
}

- (void)recordMaster:(NSString *)text URL:(NSURL *)URL {
  NSString *channel = channelForMaster(URL);
  if (!channel) return;
  NSArray<TWAdBlockVariant *> *variants = [TWAdBlockVariant variantsInMaster:text];
  dispatch_async(self.queue, ^{
    self.masterURLs[channel] = URL;
    for (TWAdBlockVariant *variant in variants) {
      TWAdBlockMediaInfo *info = [[TWAdBlockMediaInfo alloc] init];
      info.channel = channel;
      info.variant = variant;
      self.media[variant.URL.path] = info;
    }
  });
}

- (void)playlistForMedia:(NSString *)text
                     URL:(NSURL *)URL
              completion:(void (^)(NSString *playlist))completion {
  text = TWAdBlockDropFinishedAds(text, kMinLiveInOriginal);
  TWAdBlockMediaPlaylist *playlist = [TWAdBlockMediaPlaylist playlistWithText:text];
  // Even when ads pass through, the player gets no ad markers, so the ad UI never starts
  BOOL hasMarkers = TWAdBlockHasAdMarkers(text);
  NSString *original = hasMarkers ? TWAdBlockCleanPlaylist(text, NSNotFound) : text;
  BOOL ads = playlist.adSegments || playlist.adRanges;
  dispatch_async(self.queue, ^{
    TWAdBlockSequenceReference *reference = [self referenceForPlaylist:playlist path:URL.path];
    // The original keeps the numbering the player saw: after a break its own numbers run ahead
    // of the backup's for the same moment, and the player replayed those seconds
    void (^serveOriginal)(NSString *) = ^(NSString *served) {
      // The start of a break can then serve it again while the search for a backup goes on
      if (!ads) [self rememberServed:served path:URL.path];
      completion(served);
    };
    void (^passOriginal)(void) = ^{
      if (!reference || playlist.sequence == NSNotFound) return serveOriginal(original);
      // Ads passing through use up more numbers than the live time they replace: go by date (the
      // stitched timeline the player now plays) until the next live playlist sets a new offset
      if (playlist.adSegments) reference.liveOffset = NSNotFound;
      NSString *how;
      NSInteger sequence = [self sequenceForPlaylist:playlist path:URL.path alignedTo:reference how:&how];
      if (sequence == NSNotFound) return serveOriginal(original);
      NSInteger offset = sequence - playlist.sequence;
      if (offset != self.offsets[URL.path].integerValue)
        TWAdBlockLog(@"BACKUP original %@ seq %ld served as %ld (offset %+ld, %@)",
                     TWAdBlockShortID(URL), (long)playlist.sequence, (long)sequence, (long)offset,
                     how);
      if (self.offsets.count > 1000) [self.offsets removeAllObjects];
      self.offsets[URL.path] = @(offset);
      [self remember:playlist path:URL.path servedAs:sequence in:reference];
      // Remembered from live segments before the ads
      if (playlist.adSegments) reference.liveOffset = NSNotFound;
      serveOriginal(offset || hasMarkers ? TWAdBlockCleanPlaylist(text, sequence) : text);
    };
    // Swap from the announcing poll on (an ad range before any ad segment), like vaft does:
    // midroll ads still played for a few seconds when the swap waited for ad-titled segments
    if (!ads) return passOriginal();
    if (![playlist.rollType isEqualToString:@"MIDROLL"]) [self fetchOneAdSegment:playlist URL:URL];
    TWAdBlockMediaInfo *info = self.media[URL.path];
    if (!info) {
      TWAdBlockLog(@"BACKUP no master known for this playlist, passing ads through");
      return passOriginal();
    }
    NSMutableArray<NSString *> *types = [NSMutableArray array];
    NSString *lastClean = self.lastCleanType[info.channel];
    if (lastClean) [types addObject:lastClean];
    NSArray<NSString *> *all = backupPlayerTypes();
    for (NSString *type in all)
      if (types.count < kMaxTypesPerPoll && ![types containsObject:type] &&
          self.backupMasters[[self keyForChannel:info.channel type:type]].unfinished)
        [types addObject:type];
    NSInteger start = self.nextTypeIndex[info.channel].integerValue;
    for (NSUInteger i = 0; i < all.count && types.count < kMaxTypesPerPoll; i++) {
      NSString *type = all[(start + i) % all.count];
      if (![types containsObject:type]) [types addObject:type];
    }
    [self tryTypes:types
               index:0
                info:info
            playlist:playlist
                path:URL.path
            deadline:[NSDate dateWithTimeIntervalSinceNow:kPollBudget]
          completion:^(NSString *backup) {
            if (backup) {
              [self rememberServed:backup path:URL.path];
              return completion(backup);
            }
            // The same playlist again only makes the player poll again (a short stall at worst);
            // the original would have it play the ad
            TWAdBlockServedPlaylist *last = [self freshServedPlaylistForPath:URL.path];
            if (last) {
              TWAdBlockLog(@"BACKUP %@: serving the last clean playlist again (%.1f s old)",
                           info.channel, -last.date.timeIntervalSinceNow);
              return completion(last.text);
            }
            TWAdBlockLog(@"BACKUP %@: passing ads through", info.channel);
            passOriginal();
          }];
  });
}

// Runs on self.queue
- (void)rememberServed:(NSString *)text path:(NSString *)path {
  TWAdBlockServedPlaylist *served = [[TWAdBlockServedPlaylist alloc] init];
  served.text = text;
  served.date = [NSDate date];
  // Useless after kStalePlaylistLifetime, so few are worth keeping
  if (self.servedPlaylists.count > 100) [self.servedPlaylists removeAllObjects];
  self.servedPlaylists[path] = served;
}

// The last clean playlist, while it may be served again. Runs on self.queue
- (TWAdBlockServedPlaylist *)freshServedPlaylistForPath:(NSString *)path {
  TWAdBlockServedPlaylist *last = self.servedPlaylists[path];
  return last && -last.date.timeIntervalSinceNow < kStalePlaylistLifetime ? last : nil;
}

// vaft: during a preroll the player never loads the ad (it gets a backup), so load one ad segment
// per poll ourselves; the preroll otherwise doesn't count as watched. Runs on self.queue.
- (void)fetchOneAdSegment:(TWAdBlockMediaPlaylist *)playlist URL:(NSURL *)URL {
  for (NSString *string in playlist.adSegmentURLs) {
    NSURL *segment = [NSURL URLWithString:string relativeToURL:URL].absoluteURL;
    if (!segment || [self.requestedAds containsObject:segment.absoluteString]) continue;
    if (self.requestedAds.count > 500) [self.requestedAds removeAllObjects];
    [self.requestedAds addObject:segment.absoluteString];
    [[self.session dataTaskWithURL:segment] resume];
    return;
  }
}

// So polls don't try this type first any more. Runs on self.queue
- (void)forgetCleanType:(NSString *)type forChannel:(NSString *)channel {
  if ([self.lastCleanType[channel] isEqualToString:type])
    [self.lastCleanType removeObjectForKey:channel];
}

// Runs on self.queue. No type starts after deadline
- (void)tryTypes:(NSArray<NSString *> *)types
           index:(NSUInteger)index
            info:(TWAdBlockMediaInfo *)info
        playlist:(TWAdBlockMediaPlaylist *)playlist
            path:(NSString *)path
        deadline:(NSDate *)deadline
      completion:(void (^)(NSString *backup))completion {
  if (index >= types.count || deadline.timeIntervalSinceNow <= 0) {
    TWAdBlockLog(@"BACKUP %@: no clean backup this poll", info.channel);
    return completion(nil);
  }
  NSString *type = types[index];
  NSArray<NSString *> *all = backupPlayerTypes();
  NSUInteger position = [all indexOfObject:type];
  if (position != NSNotFound) self.nextTypeIndex[info.channel] = @((position + 1) % all.count);
  void (^next)(void) = ^{
    [self tryTypes:types
               index:index + 1
                info:info
            playlist:playlist
                path:path
            deadline:deadline
          completion:completion];
  };
  // With nothing clean to serve again (a preroll) giving up mid-type would show the ad, so the type
  // is finished first
  BOOL (^outOfTime)(void) = ^BOOL {
    return deadline.timeIntervalSinceNow <= 0 && [self freshServedPlaylistForPath:path];
  };
  self.backupMasters[[self keyForChannel:info.channel type:type]].unfinished = NO;
  [self backupVariantForChannel:info.channel
                     playerType:type
                        variant:info.variant
                      outOfTime:outOfTime
                     completion:^(TWAdBlockVariant *variant) {
                       if (outOfTime()) {
                         // Not a failure: what this type has so far is kept, and the next poll goes
                         // on from there
                         TWAdBlockBackupMaster *master =
                             self.backupMasters[[self keyForChannel:info.channel type:type]];
                         if (master) {
                           TWAdBlockLog(@"BACKUP %@ %@: out of time, continuing next poll", info.channel,
                                        type);
                           master.unfinished = YES;
                         }
                         return next();
                       }
                       if (!variant) return next();
                       [self fetch:[NSURLRequest requestWithURL:variant.URL]
                           completion:^(NSData *data, NSInteger status) {
                             NSString *text = data ? [[NSString alloc] initWithData:data
                                                                           encoding:NSUTF8StringEncoding]
                                                   : nil;
                             // A session's own ad may be over but still listed
                             if (text) text = TWAdBlockDropFinishedAds(text, kMinLiveInBackup);
                             TWAdBlockMediaPlaylist *backup =
                                 text ? [TWAdBlockMediaPlaylist playlistWithText:text] : nil;
                             if (!backup || backup.adSegments || !backup.liveSegments) {
                               TWAdBlockLog(@"BACKUP %@ %@: %@", info.channel, type,
                                            backup ? backup.stateDescription
                                                   : [NSString stringWithFormat:@"playlist failed (%ld)",
                                                                                (long)status]);
                               // A young session with ads (its own ad, opened during this break)
                               // keeps its token, so a later poll re-reads it and gets it once
                               // that ad is over. ryanbr's vaft (68.5.116): every new token is a
                               // new viewer session Twitch can give an ad of its own. An older one
                               // likely carries this break's ad, and a failed or empty playlist
                               // may be an expired token: those get a new token next time
                               NSString *key = [self keyForChannel:info.channel type:type];
                               NSDate *opened = self.backupMasters[key].date;
                               if (!backup.adSegments || !opened ||
                                   -opened.timeIntervalSinceNow > kKeepWithAdsLifetime)
                                 [self.backupMasters removeObjectForKey:key];
                               [self forgetCleanType:type forChannel:info.channel];
                               return next();
                             }
                             // ryanbr vaft 68.5.127: a clean backup a minute behind the stream
                             // served a whole break, and the player jumped 63 s forward when the
                             // stream came back. Numbered against the stream, it would replay too.
                             // Measured as each playlist's age: the stream's own dates run ahead
                             // by ~1 s per SSAI break (stitched timeline), so its age stops at 0
                             // rather than letting that drift add up to skipping every backup
                             NSTimeInterval behind = 0;
                             if (playlist.lastSegmentDate && backup.lastSegmentDate)
                               behind = -backup.lastSegmentDate.timeIntervalSinceNow -
                                        MAX(-playlist.lastSegmentDate.timeIntervalSinceNow, 0);
                             if (behind > kMaxBackupLag) {
                               TWAdBlockLog(@"BACKUP %@ %@: clean but %.1f s behind the stream, skipped",
                                            info.channel, type, behind);
                               // A new session next time, not the same lagging one for 5 minutes
                               [self.backupMasters
                                   removeObjectForKey:[self keyForChannel:info.channel type:type]];
                               [self forgetCleanType:type forChannel:info.channel];
                               return next();
                             }
                             TWAdBlockSequenceReference *reference =
                                 [self referenceForPlaylist:playlist path:path];
                             NSString *how = @"no reference";
                             NSInteger sequence = reference ? [self sequenceForPlaylist:backup
                                                                                   path:variant.URL.path
                                                                              alignedTo:reference
                                                                                    how:&how]
                                                            : NSNotFound;
                             if (sequence != NSNotFound)
                               [self remember:backup path:variant.URL.path servedAs:sequence in:reference];
                             TWAdBlockLog(@"BACKUP %@ %@ %@: clean, serving seq %ld (own %ld, %@)",
                                          info.channel, type, variant.video ?: variant.resolution,
                                          (long)sequence, (long)backup.sequence, how);
                             self.lastCleanType[info.channel] = type;
                             completion(TWAdBlockCleanPlaylist(text, sequence));
                           }];
                     }];
}

// Purple F-23: number a playlist's first segment as the player numbered the same moment. A
// segment that starts between two of the player's goes to the later number, so the player
// replays a fraction of a second instead of skipping it (sources can be ~0.25 s apart). shift is
// how far the segment starts after the moment its number stands for (<= 0 replays).
- (NSInteger)sequenceForFirstSegmentOf:(TWAdBlockMediaPlaylist *)playlist
                             alignedTo:(TWAdBlockSequenceReference *)reference
                                 shift:(NSTimeInterval *)shift {
  NSDate *date = playlist.firstSegmentDate;
  *shift = 0;
  if (!date || !reference.date || reference.sequence == NSNotFound) return NSNotFound;
  NSTimeInterval interval = [date timeIntervalSinceDate:reference.date];
  NSInteger sequence = reference.sequence;
  // A playlist without ads goes on from the last segment. One with them is another quality of the
  // same break: count from the nearer end, so as few short segments as possible are in between
  if (reference.lastDate && (!playlist.adSegments || fabs([date timeIntervalSinceDate:reference.lastDate]) < fabs(interval))) {
    interval = [date timeIntervalSinceDate:reference.lastDate];
    sequence = reference.lastSequence;
  }
  // 0.1 s of slack: ad segments are 2.002 s, and jitter shouldn't cost a 2 s replay
  NSInteger segments = (NSInteger)ceil(interval / 2.0 - 0.05);
  *shift = interval - segments * 2.0;
  return sequence + segments;
}

// The player's number for a playlist's first segment: by the stream's live number when it and
// the reference have one, else by date. After an SSAI break the original's PROGRAM-DATE-TIMEs run
// on the stitched timeline: each break moves them by the pod's length minus the live time it
// replaced (+1.071 s after a 101.071 s pod over 50 segments), so by date the original's first
// segment after a break got the next number and the player replayed a 2 s segment. how says
// which way and the date shift (> 0: the segment's date is after the moment its number stands for)
- (NSInteger)sequenceForPlaylist:(TWAdBlockMediaPlaylist *)playlist
                            path:(NSString *)path
                       alignedTo:(TWAdBlockSequenceReference *)reference
                             how:(NSString **)how {
  // The player is still on this playlist, and a segment's MEDIA-SEQUENCE never changes in it. Its live
  // number can disappear and its dates can move for the same segments
  if (playlist.sequence != NSNotFound && [reference.path isEqualToString:path]) {
    *how = @"same playlist";
    return playlist.sequence + reference.offset;
  }
  NSTimeInterval shift;
  NSInteger byDate = [self sequenceForFirstSegmentOf:playlist alignedTo:reference shift:&shift];
  if (playlist.liveSequence == NSNotFound || reference.liveOffset == NSNotFound) {
    *how = [NSString stringWithFormat:@"by date, %+.3f s", shift];
    return byDate;
  }
  NSInteger sequence = playlist.liveSequence + reference.liveOffset;
  if (byDate != NSNotFound) shift += (byDate - sequence) * 2.0;
  NSMutableString *description =
      [NSMutableString stringWithFormat:@"live %ld, date %+.3f s", (long)playlist.liveSequence, shift];
  if (byDate != NSNotFound && byDate != sequence)
    [description appendFormat:@", by date %ld", (long)byDate];
  *how = description;
  return sequence;
}

// One numbering per channel, set by the first playlist seen: the stream's live number plus a
// fixed offset. MEDIA-SEQUENCE differs between masters (each counts the stitched ad segments of
// its own session) and the app fetches new masters while you watch (at the end of a test log a
// new playlist came in 3 ahead and the player replayed 6 s), so every variant of every master
// gets the channel's numbering and switching playlists never moves the player
- (TWAdBlockSequenceReference *)referenceForPlaylist:(TWAdBlockMediaPlaylist *)playlist
                                                path:(NSString *)path {
  NSString *key = self.media[path].channel ?: path;
  TWAdBlockSequenceReference *reference = self.references[key];
  if (reference || playlist.sequence == NSNotFound) return reference;
  if (self.references.count > 1000) [self.references removeAllObjects];
  reference = [[TWAdBlockSequenceReference alloc] init];
  reference.liveOffset = NSNotFound;
  [self remember:playlist path:path servedAs:playlist.sequence in:reference];
  self.references[key] = reference;
  return reference;
}

- (void)remember:(TWAdBlockMediaPlaylist *)playlist
            path:(NSString *)path
        servedAs:(NSInteger)sequence
              in:(TWAdBlockSequenceReference *)reference {
  reference.date = playlist.firstSegmentDate;
  reference.sequence = sequence;
  reference.path = playlist.sequence != NSNotFound && sequence != NSNotFound ? path : nil;
  if (reference.path) reference.offset = sequence - playlist.sequence;
  reference.lastDate = nil;
  if (playlist.adSegments && sequence != NSNotFound) {
    reference.lastDate = playlist.lastSegmentDate;
    reference.lastSequence = sequence + playlist.adSegments + playlist.liveSegments - 1;
  }
  // A playlist without one keeps the last offset: the player's numbering didn't change
  if (playlist.liveSequence != NSNotFound && sequence != NSNotFound)
    reference.liveOffset = sequence - playlist.liveSequence;
}

- (NSString *)keyForChannel:(NSString *)channel type:(NSString *)type {
  return [NSString stringWithFormat:@"%@|%@", channel, type];
}

// ryanbr vaft 68.5.137: a channel that needs an account to watch (age-restricted, for one) refuses
// every signed-out request, so no backup ever worked there. Counted by type, so one type that keeps
// failing can't switch a channel where the others work. Runs on self.queue
- (void)signedOutRefused:(NSString *)type forChannel:(NSString *)channel {
  NSMutableSet *refused = self.signedOutRefusals[channel];
  if (!refused) self.signedOutRefusals[channel] = refused = [NSMutableSet set];
  [refused addObject:type];
  if (refused.count < kMaxSignedOutRefusals || [self.signedInChannels containsObject:channel]) return;
  [self.signedInChannels addObject:channel];
  TWAdBlockLog(@"BACKUP %@: signed-out requests refused for %@, requesting backups signed in", channel,
               [[refused.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "]);
}

// Runs on self.queue; calls back on self.queue. Once out of time no new request starts: it
// calls back with nil and keeps the token for the next call
- (void)backupVariantForChannel:(NSString *)channel
                     playerType:(NSString *)type
                        variant:(TWAdBlockVariant *)variant
                      outOfTime:(BOOL (^)(void))outOfTime
                     completion:(void (^)(TWAdBlockVariant *variant))completion {
  NSString *key = [self keyForChannel:channel type:type];
  BOOL signedOut = [tweakDefaults boolForKey:@"TWAdBlockSignedOutBackups"] &&
                   ![self.signedInChannels containsObject:channel];
  TWAdBlockBackupMaster *cached = self.backupMasters[key];
  // A session opened before the setting changed isn't reused
  if (cached && cached.signedOut == signedOut && -cached.date.timeIntervalSinceNow < kBackupLifetime) {
    if (cached.variants) return completion([variant closestIn:cached.variants]);
    // A kept token is used once: if its master fails, the next try gets a new one
    [self.backupMasters removeObjectForKey:key];
    return [self fetchMaster:cached.URL
                  forChannel:channel
                  playerType:type
                     variant:variant
                   signedOut:signedOut
                  completion:completion];
  }
  [self.backupMasters removeObjectForKey:key];
  NSURL *masterURL = self.masterURLs[channel];
  NSDictionary *headers = self.tokenHeaders;
  if (!masterURL || !headers) {
    TWAdBlockLog(@"BACKUP %@: %@", channel, headers ? @"no master URL" : @"no token headers yet");
    return completion(nil);
  }
  NSMutableURLRequest *request =
      [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://gql.twitch.tv/gql"]];
  request.HTTPMethod = @"POST";
  request.allHTTPHeaderFields = signedOut ? signedOutHeaders(headers) : headers;
  [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
    @"operationName" : @"PrefetchPlaybackAccessToken",
    @"query" : kTokenQuery,
    @"variables" : @{@"login" : channel, @"playerType" : playerTypeName(type), @"platform" : platformForPlayerType(type)}
  }
                                                     options:0
                                                       error:nil];
  [NSURLProtocol setProperty:@YES forKey:TWAdBlockBackupRequestKey inRequest:request];
  [self fetch:request
      completion:^(NSData *data, NSInteger status) {
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSDictionary *payload = [json isKindOfClass:NSDictionary.class] ? json[@"data"] : nil;
        // vaft: embed answers without the data wrapper
        if (![payload isKindOfClass:NSDictionary.class]) payload = json;
        NSDictionary *token = [payload isKindOfClass:NSDictionary.class]
                                  ? payload[@"streamPlaybackAccessToken"]
                                  : nil;
        if (![token isKindOfClass:NSDictionary.class] || ![token[@"value"] isKindOfClass:NSString.class] ||
            ![token[@"signature"] isKindOfClass:NSString.class]) {
          NSString *body = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
          TWAdBlockLog(@"BACKUP %@ %@: %@token failed (%ld) %@", channel, type,
                       signedOut ? @"signed-out " : @"", (long)status,
                       body.length > 300 ? [body substringToIndex:300] : body);
          // Twitch answered without a token. A failed request (Twitch down, rate limiting) doesn't count
          if (signedOut && json) [self signedOutRefused:type forChannel:channel];
          return completion(nil);
        }
        NSURLComponents *components = [NSURLComponents componentsWithURL:masterURL
                                                 resolvingAgainstBaseURL:NO];
        NSDictionary *replace = @{
          @"sig" : token[@"signature"],
          @"token" : token[@"value"],
          @"player_type" : playerTypeName(type),
          @"platform" : platformForPlayerType(type),
          @"play_session_id" : [[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-"
                                                                                  withString:@""]
                                   .lowercaseString,
        };
        NSMutableArray *items = [NSMutableArray array];
        for (NSURLQueryItem *item in components.queryItems) {
          if (replace[item.name] || [item.name isEqualToString:@"parent_domains"]) continue;
          [items addObject:[NSString stringWithFormat:@"%@=%@", item.name, queryEncode(item.value ?: @"")]];
        }
        [replace enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
          [items addObject:[NSString stringWithFormat:@"%@=%@", name, queryEncode(value)]];
        }];
        components.percentEncodedQuery = [items componentsJoinedByString:@"&"];
        if (outOfTime()) {
          // Another playlist's poll may have opened this backup in the meantime
          if (!self.backupMasters[key]) {
            TWAdBlockBackupMaster *master = [[TWAdBlockBackupMaster alloc] init];
            master.URL = components.URL;
            master.date = [NSDate date];
            master.signedOut = signedOut;
            self.backupMasters[key] = master;
          }
          return completion(nil);
        }
        [self fetchMaster:components.URL
               forChannel:channel
               playerType:type
                  variant:variant
                signedOut:signedOut
               completion:completion];
      }];
}

// Runs on self.queue; calls back on self.queue
- (void)fetchMaster:(NSURL *)URL
         forChannel:(NSString *)channel
         playerType:(NSString *)type
            variant:(TWAdBlockVariant *)variant
          signedOut:(BOOL)signedOut
         completion:(void (^)(TWAdBlockVariant *variant))completion {
  [self fetch:[NSURLRequest requestWithURL:URL]
      completion:^(NSData *data, NSInteger status) {
        NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        NSArray<TWAdBlockVariant *> *variants = text ? [TWAdBlockVariant variantsInMaster:text] : nil;
        if (!variants.count) {
          TWAdBlockLog(@"BACKUP %@ %@: master failed (%ld)", channel, type, (long)status);
          if (signedOut && status >= 400 && status < 500 && status != 429)
            [self signedOutRefused:type forChannel:channel];
          return completion(nil);
        }
        if (signedOut) [self.signedOutRefusals removeObjectForKey:channel];
        TWAdBlockBackupMaster *master = [[TWAdBlockBackupMaster alloc] init];
        master.variants = variants;
        master.date = [NSDate date];
        master.signedOut = signedOut;
        self.backupMasters[[self keyForChannel:channel type:type]] = master;
        completion([variant closestIn:variants]);
      }];
}

// Calls back on self.queue with the body of a 200 response (else nil) and the status (0 on error)
- (void)fetch:(NSURLRequest *)request completion:(void (^)(NSData *data, NSInteger status))completion {
  [[self.session dataTaskWithRequest:request
                   completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                     NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                                            ? ((NSHTTPURLResponse *)response).statusCode
                                            : 0;
                     if (error) status = 0;
                     dispatch_async(self.queue, ^{
                       completion(status == 200 ? data : nil, status);
                     });
                   }] resume];
}
@end
