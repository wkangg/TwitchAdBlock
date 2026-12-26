// Tests for ad detection (TWAdBlockPlaylist.m) and segment numbering (TWAdBlockBackups.m), run on
// macOS by tests/run.sh. The playlists are made up, modelled on the bugs the sources' comments
// describe. Numbering is tested through the public API, with Twitch's answers stubbed.
#import "AdBlock/TWAdBlockBackups.h"
#import "AdBlock/TWAdBlockPlaylist.h"

// Tweak.x's settings. nil reads as every setting off, so no debug log is written
NSUserDefaults *tweakDefaults;

static int failures;

static void check(NSString *what, id actual, id expected) {
  BOOL ok = actual == expected || [actual isEqual:expected];
  if (!ok) failures++;
  printf("  %s %s", ok ? "ok  " : "FAIL", what.UTF8String);
  if (!ok) printf("\n         got %s\n    expected %s", [actual description].UTF8String, [expected description].UTF8String);
  printf("\n");
}

#pragma mark - Playlists

static NSDate *streamStart;

static NSString *dateString(NSTimeInterval seconds) {
  NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
  formatter.formatOptions |= NSISO8601DateFormatWithFractionalSeconds;
  return [formatter stringFromDate:[streamStart dateByAddingTimeInterval:seconds]];
}

static NSString *segment(NSString *title, NSString *URL) {
  return [NSString stringWithFormat:@"#EXTINF:2.000,%@\n%@\n", title, URL];
}

static NSString *live(void) { return segment(@"live", @"https://video.test/live.ts"); }
static NSString *ad(void) { return segment(@"Amazon|1234", @"https://video.test/ad.ts"); }

static NSString *range(NSString *rangeClass, NSString *attributes) {
  return [NSString stringWithFormat:@"#EXT-X-DATERANGE:ID=\"x\",CLASS=\"%@\",START-DATE=\"%@\"%@\n", rangeClass,
                                    dateString(0), attributes];
}
// On every live playlist on iOS, break or not
static NSString *trigger(void) { return range(@"twitch-trigger", @""); }
static NSString *midroll(void) {
  return range(@"twitch-stitched-ad", @",X-TV-TWITCH-AD-ROLL-TYPE=\"MIDROLL\"");
}

static NSString *const kPrefetch = @"#EXT-X-TWITCH-PREFETCH:https://video.test/next.ts\n";

// first is the first segment's date in seconds; liveSequence NSNotFound leaves the line out
static NSString *media(NSInteger sequence, NSInteger liveSequence, NSTimeInterval first, NSString *body) {
  NSString *liveLine = liveSequence == NSNotFound
                           ? @""
                           : [NSString stringWithFormat:@"#EXT-X-TWITCH-LIVE-SEQUENCE:%ld\n", (long)liveSequence];
  return [NSString stringWithFormat:@"#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:%ld\n%@"
                                    @"#EXT-X-PROGRAM-DATE-TIME:%@\n%@",
                                    (long)sequence, liveLine, dateString(first), body];
}

static NSString *threeLive(void) { return [@[ live(), live(), live() ] componentsJoinedByString:@""]; }

#pragma mark - Ad detection

static TWAdBlockMediaPlaylist *parse(NSString *text) { return [TWAdBlockMediaPlaylist playlistWithText:text]; }

static void testParser(void) {
  printf("clean live playlist\n");
  TWAdBlockMediaPlaylist *clean = parse(media(100, 90, 0, [trigger() stringByAppendingString:threeLive()]));
  check(@"no ads", clean.stateDescription, @"clean");
  check(@"live segments", @(clean.liveSegments), @3);
  check(@"MEDIA-SEQUENCE", @(clean.sequence), @100);
  check(@"live sequence", @(clean.liveSequence), @90);
  check(@"first segment's date", clean.firstSegmentDate, streamStart);
  check(@"last segment's date", clean.lastSegmentDate, [streamStart dateByAddingTimeInterval:4]);

  printf("break with ad segments\n");
  TWAdBlockMediaPlaylist *ads =
      parse(media(100, 90, 0, [@[ midroll(), ad(), ad(), live() ] componentsJoinedByString:@""]));
  check(@"ad segments", @(ads.adSegments), @2);
  check(@"live segments", @(ads.liveSegments), @1);
  check(@"ad title", ads.adTitle, @"Amazon");
  check(@"roll type", ads.rollType, @"MIDROLL");
  check(@"no live sequence when an ad is first", @(ads.liveSequence), @(NSNotFound));

  printf("ad URLs titled live\n");
  for (NSString *path in @[ @"adsquared/1.ts", @"_404/1.ts", @"processing.ts" ])
    check(path, @(parse(media(100, 90, 0, segment(@"live", [@"https://video.test/" stringByAppendingString:path]))).adSegments), @1);

  printf("break announced before its first ad segment\n");
  for (NSString *line in @[ midroll(), range(@"twitch-stitched-new", @""), @"#EXT-X-CUE-OUT:30\n" ])
    check(line, @(parse(media(100, 90, 0, [line stringByAppendingString:live()])).adRanges), @1);

  printf("ranges that aren't a break\n");
  for (NSString *rangeClass in @[ @"twitch-trigger", @"twitch-maf-ad", @"twitch-ad-quartile" ])
    check(rangeClass, @(parse(media(100, 90, 0, [range(rangeClass, @"") stringByAppendingString:live()])).adRanges), @0);
}

static void testCleanup(void) {
  // Dropping prefetch for twitch-trigger alone turned low latency off for every stream
  printf("prefetch outside a break\n");
  for (NSString *rangeClass in @[ @"twitch-trigger", @"twitch-maf-ad", @"twitch-ad-quartile" ]) {
    NSString *rest = [threeLive() stringByAppendingString:kPrefetch];
    check([rangeClass stringByAppendingString:@" dropped, everything else kept"],
          TWAdBlockCleanPlaylist(media(100, 90, 0, [range(rangeClass, @"") stringByAppendingString:rest]), NSNotFound),
          media(100, 90, 0, rest));
  }

  printf("prefetch during a break\n");
  NSString *hints = [kPrefetch stringByAppendingString:@"#EXT-X-PRELOAD-HINT:TYPE=PART,URI=\"https://video.test/part.ts\"\n"];
  NSString *adURL = segment(@"live", @"https://video.test/adsquared/1.ts");
  check(@"announced", TWAdBlockCleanPlaylist(media(100, 90, 0, [@[ midroll(), live(), hints ] componentsJoinedByString:@""]), NSNotFound),
        media(100, 90, 0, live()));
  check(@"CUE-OUT", TWAdBlockCleanPlaylist(media(100, 90, 0, [@[ @"#EXT-X-CUE-OUT:30\n", live(), hints ] componentsJoinedByString:@""]), NSNotFound),
        media(100, 90, 0, [@"#EXT-X-CUE-OUT:30\n" stringByAppendingString:live()]));
  check(@"ad title without a range", TWAdBlockCleanPlaylist(media(100, 90, 0, [@[ live(), ad(), hints ] componentsJoinedByString:@""]), NSNotFound),
        media(100, 90, 0, [live() stringByAppendingString:ad()]));
  check(@"ad URL titled live", TWAdBlockCleanPlaylist(media(100, 90, 0, [adURL stringByAppendingString:hints]), NSNotFound),
        media(100, 90, 0, adURL));
  check(@"only the prefetch points at an ad",
        TWAdBlockCleanPlaylist(media(100, 90, 0, [live() stringByAppendingString:@"#EXT-X-TWITCH-PREFETCH:https://video.test/adsquared/1.ts\n"]), NSNotFound),
        media(100, 90, 0, live()));

  printf("renumbering changes only MEDIA-SEQUENCE\n");
  check(@"100 to 107", TWAdBlockCleanPlaylist(media(100, 90, 0, threeLive()), 107), media(107, 90, 0, threeLive()));
}

static void testVariants(void) {
  printf("closest backup quality\n");
  NSString *(^stream)(NSString *, NSString *, NSString *, NSInteger) =
      ^(NSString *video, NSString *resolution, NSString *codecs, NSInteger bandwidth) {
        return [NSString stringWithFormat:@"#EXT-X-STREAM-INF:BANDWIDTH=%ld,RESOLUTION=%@,CODECS=\"%@,mp4a.40.2\",VIDEO=\"%@\"\n"
                                          @"https://video.test/%@-%@.m3u8\n",
                                          (long)bandwidth, resolution, codecs, video, video, codecs];
      };
  TWAdBlockVariant *(^pick)(NSString *, NSArray *) = ^(NSString *wanted, NSArray<NSString *> *offered) {
    return [[TWAdBlockVariant variantsInMaster:wanted].firstObject
        closestIn:[TWAdBlockVariant variantsInMaster:[offered componentsJoinedByString:@""]]];
  };
  NSString *source = stream(@"chunked", @"1920x1080", @"avc1.64002A", 6000000);
  NSString *hevcSource = stream(@"chunked", @"1920x1080", @"hev1.1.6", 6000000);
  NSString *avc720 = stream(@"720p60", @"1280x720", @"avc1.4D401F", 3000000);
  NSString *avc360 = stream(@"360p30", @"640x360", @"avc1.4D401F", 600000);
  NSString *audio = stream(@"audio_only", @"0x0", @"none", 5900000);
  check(@"same codec before same name", pick(source, @[ hevcSource, avc360, avc720 ]).video, @"720p60");
  check(@"same name", pick(avc720, @[ source, avc720 ]).video, @"720p60");
  check(@"same resolution", pick(stream(@"other", @"640x360", @"avc1", 6000000), @[ source, avc360 ]).video, @"360p30");
  check(@"closest bandwidth, never audio only",
        pick(stream(@"other", @"1x1", @"vp9", 5800000), @[ audio, avc360, source ]).video, @"chunked");
}

#pragma mark - Numbering

static NSString *backupText;

// Answers the tweak's own requests: a token, a master with one variant, and backupText
@interface TwitchStub : NSURLProtocol
@end
@implementation TwitchStub
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
  NSURL *URL = self.request.URL;
  NSString *body = backupText;
  if ([URL.host isEqualToString:@"gql.twitch.tv"])
    body = @"{\"data\":{\"streamPlaybackAccessToken\":{\"value\":\"made-up\",\"signature\":\"made-up\"}}}";
  else if ([URL.host isEqualToString:@"usher.ttvnw.net"])
    body = @"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1,VIDEO=\"chunked\"\nhttps://video.test/backup.m3u8\n";
  NSURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:URL
                                                        statusCode:body ? 200 : 404
                                                       HTTPVersion:@"HTTP/1.1"
                                                      headerFields:nil];
  [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
  if (body) [self.client URLProtocol:self didLoadData:[body dataUsingEncoding:NSUTF8StringEncoding]];
  [self.client URLProtocolDidFinishLoading:self];
}
- (void)stopLoading {
}
@end

// A launch of the app: no numbering yet
static TWAdBlockBackups *launch(void) {
  backupText = nil;
  TWAdBlockBackups *backups = [[TWAdBlockBackups alloc] init];
  // The one private thing used here: its session, so no request leaves the test
  NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  configuration.protocolClasses = @[ TwitchStub.class ];
  [backups setValue:[NSURLSession sessionWithConfiguration:configuration] forKey:@"session"];
  NSMutableURLRequest *request =
      [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://gql.twitch.tv/gql"]];
  [request setValue:@"made-up" forHTTPHeaderField:@"Client-ID"];
  [backups recordGQLRequest:request isTokenRequest:YES];
  return backups;
}

static NSURL *playlistURL(NSString *name) {
  return [NSURL URLWithString:[NSString stringWithFormat:@"https://video.test/%@.m3u8", name]];
}

// The app fetched a master for channel whose one media playlist is name
static void openMaster(TWAdBlockBackups *backups, NSString *channel, NSString *name) {
  [backups recordMaster:[NSString stringWithFormat:@"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1,VIDEO=\"chunked\"\n%@\n", playlistURL(name)]
                    URL:[NSURL URLWithString:[NSString stringWithFormat:@"https://usher.ttvnw.net/api/channel/hls/%@.m3u8", channel]]];
}

// What the player gets when it polls the playlist
static NSString *poll(TWAdBlockBackups *backups, NSString *name, NSString *text) {
  __block NSString *served;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  [backups playlistForMedia:text
                        URL:playlistURL(name)
                 completion:^(NSString *playlist) {
                   served = playlist;
                   dispatch_semaphore_signal(done);
                 }];
  dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
  return served;
}

static NSString *announced(void) { return [midroll() stringByAppendingString:threeLive()]; }

static void testNumbering(void) {
  TWAdBlockBackups *backups = launch();
  openMaster(backups, @"channel", @"original");
  printf("no break: the player gets the playlist as it is\n");
  for (NSInteger i = 0; i < 3; i++) {
    NSString *text = media(100 + i, 90 + i, i * 2, [threeLive() stringByAppendingString:kPrefetch]);
    check([NSString stringWithFormat:@"poll %ld", (long)i + 1], poll(backups, @"original", text), text);
  }

  // The app fetches new masters while you watch; one came in 3 ahead and the player replayed 6 s
  printf("new master for the same channel, numbered 3 ahead\n");
  openMaster(backups, @"channel", @"refreshed");
  check(@"keeps the player's numbers", poll(backups, @"refreshed", media(106, 93, 6, threeLive())),
        media(103, 93, 6, threeLive()));
  printf("another channel\n");
  openMaster(backups, @"other", @"other");
  check(@"has its own numbers", poll(backups, @"other", media(7, 5, 8, threeLive())), media(7, 5, 8, threeLive()));

  // After a break the original counts its ad segments and its dates are 1.071 s late. Its own
  // numbers replayed several seconds, and numbers by date replayed one segment
  printf("midroll with a backup, then the original again\n");
  backups = launch();
  openMaster(backups, @"channel", @"original");
  poll(backups, @"original", media(100, 90, 0, threeLive()));
  backupText = media(5000, 95, 10, threeLive());
  check(@"backup continues the original", poll(backups, @"original", media(105, 95, 10, announced())),
        media(105, 95, 10, threeLive()));
  backupText = media(5005, 100, 20, threeLive());
  check(@"next backup poll", poll(backups, @"original", media(110, NSNotFound, 20, [midroll() stringByAppendingString:ad()])),
        media(110, 100, 20, threeLive()));
  check(@"original continues the backup", poll(backups, @"original", media(118, 101, 23.071, threeLive())),
        media(111, 101, 23.071, threeLive()));
  check(@"and keeps going", poll(backups, @"original", media(119, 102, 25.071, threeLive())),
        media(112, 102, 25.071, threeLive()));

  // Between two of the player's segments a backup takes the later number: replaying a fraction of
  // a second, not skipping it. Up to 0.1 s is jitter and mustn't cost a 2 s replay
  printf("backup lined up by date\n");
  NSDictionary<NSNumber *, NSNumber *> *numbers =
      @{@10 : @105, @10.05 : @105, @10.25 : @106, @9.75 : @105, @11.5 : @106, @-4 : @98, @-3.75 : @99};
  for (NSNumber *seconds in [numbers.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
    backups = launch();
    openMaster(backups, @"channel", @"original");
    poll(backups, @"original", media(100, NSNotFound, 0, threeLive()));
    backupText = media(5000, NSNotFound, seconds.doubleValue, threeLive());
    check([NSString stringWithFormat:@"%@ s after the reference", seconds],
          poll(backups, @"original", media(105, NSNotFound, 10, announced())),
          media(numbers[seconds].integerValue, NSNotFound, seconds.doubleValue, threeLive()));
  }

  // After a maf-ad slot the live number stood still, ahead of MEDIA-SEQUENCE. Numbered by it, every
  // poll was the same window and the player froze
  printf("live number stuck ahead of MEDIA-SEQUENCE\n");
  backups = launch();
  openMaster(backups, @"channel", @"original");
  poll(backups, @"original", media(3559, 3559, 0, threeLive()));
  for (NSInteger sequence = 3560; sequence <= 3574; sequence++) {
    NSString *text = media(sequence, MAX(sequence, 3573), (sequence - 3559) * 2, threeLive());
    check([NSString stringWithFormat:@"poll at %ld moves on", (long)sequence], poll(backups, @"original", text), text);
  }

  // Ads that reach the player use up more numbers than the live time they replace, so the old live
  // offset would send the player back
  printf("ads passed through (no backup), then live again\n");
  backups = launch();
  openMaster(backups, @"channel", @"original");
  poll(backups, @"original", media(100, 90, 0, threeLive()));
  NSString *ads = [ad() stringByAppendingString:ad()];
  check(@"ads keep their numbers", poll(backups, @"original", media(110, NSNotFound, 20, [midroll() stringByAppendingString:ads])),
        media(110, NSNotFound, 20, ads));
  for (NSInteger i = 0; i < 2; i++) {
    NSString *text = media(125 + i, 103 + i, 50 + i * 2, threeLive());
    check([NSString stringWithFormat:@"live poll %ld after the ads", (long)i + 1], poll(backups, @"original", text), text);
  }
}

int main(void) {
  @autoreleasepool {
    // Recent, or a backup counts as too far behind. Whole seconds, so dates compare exactly
    streamStart = [NSDate dateWithTimeIntervalSince1970:floor(NSDate.date.timeIntervalSince1970) - 60];
    testParser();
    testCleanup();
    testVariants();
    testNumbering();
    printf("%d failed\n", failures);
    return failures != 0;
  }
}
