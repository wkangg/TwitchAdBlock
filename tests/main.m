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

  // Each is numbered for the segment after it, and the first segment's is the playlist's
  NSString *resumed = @"#EXT-X-TWITCH-LIVE-SEQUENCE:91\n";
  check(@"live sequence of the first segment, not of the one after the ad",
        @(parse(media(100, 90, 0, [@[ midroll(), live(), ad(), resumed, live() ] componentsJoinedByString:@""])).liveSequence), @90);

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

// seconds is when it starts
static NSString *datedRange(NSString *rangeClass, NSTimeInterval seconds, NSString *attributes) {
  return [NSString stringWithFormat:@"#EXT-X-DATERANGE:ID=\"x\",CLASS=\"%@\",START-DATE=\"%@\"%@\n", rangeClass,
                                    dateString(seconds), attributes];
}
static NSString *stitchedAd(NSTimeInterval start) {
  return datedRange(@"twitch-stitched-ad", start, @",DURATION=4.000,X-TV-TWITCH-AD-ROLL-TYPE=\"MIDROLL\"");
}
static NSString *join(NSArray<NSString *> *parts) { return [parts componentsJoinedByString:@""]; }
static NSString *fourLive(void) { return [threeLive() stringByAppendingString:live()]; }
static NSString *twelveLive(void) { return join(@[ fourLive(), fourLive(), fourLive() ]); }
static NSString *dateLine(NSTimeInterval seconds) {
  return [NSString stringWithFormat:@"#EXT-X-PROGRAM-DATE-TIME:%@\n", dateString(seconds)];
}

// The live stream from seconds on, the way Twitch lists it after an ad
static NSString *liveAgain(NSTimeInterval seconds, NSInteger liveSequence, NSString *segments) {
  return join(@[
    datedRange(@"twitch-stream-source", seconds, @",X-TV-TWITCH-STREAM-SOURCE=\"live\""), @"#EXT-X-DISCONTINUITY\n",
    [NSString stringWithFormat:@"#EXT-X-TWITCH-LIVE-SEQUENCE:%ld\n", (long)liveSequence],
    dateLine(seconds), segments
  ]);
}

// A playlist that starts with the live stream after an ad: what is left once the ad is dropped
static NSString *afterAd(NSInteger sequence, NSString *liveAgain) {
  return [NSString stringWithFormat:@"#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:%ld\n%@", (long)sequence, liveAgain];
}

static NSString *dropAds(NSString *text) { return TWAdBlockDropFinishedAds(text, 4); }

static void testFinishedAds(void) {
  printf("finished ad still listed\n");
  NSString *twoAds = [ad() stringByAppendingString:ad()];
  NSString *back = liveAgain(4, 90, fourLive());
  check(@"dropped, with the segments before it", dropAds(media(100, 80, -2, join(@[ stitchedAd(0), live(), twoAds, back ]))),
        afterAd(103, back));
  check(@"start at the top gone, and the stream's time 4 s on",
        dropAds(media(100, 80, 0, join(@[ @"#EXT-X-START:TIME-OFFSET=0.000\n#EXT-X-TWITCH-ELAPSED-SECS:50.500\n", stitchedAd(0), twoAds, back ]))),
        afterAd(102, [@"#EXT-X-TWITCH-ELAPSED-SECS:54.500\n" stringByAppendingString:back]));
  NSString *map = @"#EXT-X-MAP:URI=\"https://video.test/init.mp4\"\n";
  check(@"the last EXT-X-MAP is kept", dropAds(media(100, NSNotFound, 0, join(@[ stitchedAd(0), map, twoAds, back ]))),
        afterAd(102, [map stringByAppendingString:back]));

  printf("ad not over yet\n");
  NSDictionary<NSString *, NSString *> *bodies = @{
    @"too few live segments" : join(@[ stitchedAd(0), twoAds, liveAgain(4, 90, threeLive()) ]),
    @"not marked live" : join(@[ stitchedAd(0), twoAds, fourLive() ]),
    @"live mark from before the ad" : join(@[ liveAgain(-60, 60, @""), stitchedAd(0), twoAds, fourLive() ]),
    @"another ad announced" : join(@[ stitchedAd(0), stitchedAd(12), twoAds, back ]),
    @"announced, no segments yet" : join(@[ stitchedAd(8), fourLive() ]),
    @"CUE-OUT" : join(@[ @"#EXT-X-CUE-OUT:30\n", stitchedAd(0), twoAds, back ]),
  };
  for (NSString *what in bodies) {
    NSString *text = media(100, NSNotFound, 0, bodies[what]);
    check(what, dropAds(text), text);
  }

  printf("only a finished ad's range is left\n");
  check(@"range dropped", dropAds(media(100, 90, 10, [stitchedAd(6) stringByAppendingString:threeLive()])),
        media(100, 90, 10, threeLive()));
  NSString *noDuration = media(100, 90, 10, [datedRange(@"twitch-stitched-ad", 6, @"") stringByAppendingString:threeLive()]);
  check(@"kept without a duration", dropAds(noDuration), noDuration);
}

#pragma mark - Numbering

static NSString *backupText;
// Twitch gives signed-out viewers (no Authorization) no token
static BOOL refuseSignedOut;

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
    body = refuseSignedOut && ![self.request valueForHTTPHeaderField:@"Authorization"]
               ? @"{\"data\":{\"streamPlaybackAccessToken\":null}}"
               : @"{\"data\":{\"streamPlaybackAccessToken\":{\"value\":\"made-up\",\"signature\":\"made-up\"}}}";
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
  [request setValue:@"made-up" forHTTPHeaderField:@"Authorization"];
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
  if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC))) {
    printf("  FAIL no answer for %s\n", name.UTF8String);
    exit(1);
  }
  return served;
}

static NSString *announced(void) { return [midroll() stringByAppendingString:threeLive()]; }

static void testNumbering(void) {
  TWAdBlockBackups *backups = launch();
  openMaster(backups, @"channel", @"original");
  printf("no break: only the ad range is dropped\n");
  for (NSInteger i = 0; i < 3; i++) {
    NSString *body = [threeLive() stringByAppendingString:kPrefetch];
    check([NSString stringWithFormat:@"poll %ld", (long)i + 1],
          poll(backups, @"original", media(100 + i, 90 + i, i * 2, [trigger() stringByAppendingString:body])),
          media(100 + i, 90 + i, i * 2, body));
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
  // 0.25 s off the original: by date it would get 106
  backupText = media(5000, 95, 10.25, threeLive());
  check(@"backup continues the original", poll(backups, @"original", media(105, 95, 10, announced())),
        media(105, 95, 10.25, threeLive()));
  // Without a live number: by date, from the backup before
  backupText = media(5005, NSNotFound, 20.25, threeLive());
  check(@"next backup poll", poll(backups, @"original", media(110, NSNotFound, 20, [midroll() stringByAppendingString:ad()])),
        media(110, NSNotFound, 20.25, threeLive()));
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
  for (NSNumber *sequence in @[ @3560, @3561, @3572 ]) {
    NSString *text = media(sequence.integerValue, 3573, (sequence.integerValue - 3559) * 2, threeLive());
    check([NSString stringWithFormat:@"poll at %@ moves on", sequence], poll(backups, @"original", text), text);
  }
  // Dated 1.071 s late, so by date it would get 3574
  NSString *caughtUp = media(3573, 3573, 29.071, threeLive());
  check(@"live number used again once MEDIA-SEQUENCE catches up", poll(backups, @"original", caughtUp), caughtUp);

  printf("no backup at the start of a midroll\n");
  backups = launch();
  openMaster(backups, @"channel", @"original");
  NSString *beforeBreak = media(100, 90, 0, threeLive());
  poll(backups, @"original", beforeBreak);
  check(@"the last clean playlist again, not the ad",
        poll(backups, @"original", media(105, NSNotFound, 10, [midroll() stringByAppendingString:ad()])), beforeBreak);

  // Ads that reach the player use up more numbers than the live time they replace, so the old live
  // offset would send the player back
  printf("ads passed through (no master seen, so no backup), then live again\n");
  backups = launch();
  poll(backups, @"original", media(100, 90, 0, threeLive()));
  NSString *ads = [ad() stringByAppendingString:ad()];
  check(@"ads keep their numbers", poll(backups, @"original", media(110, NSNotFound, 20, [midroll() stringByAppendingString:ads])),
        media(110, NSNotFound, 20, ads));
  for (NSInteger i = 0; i < 2; i++) {
    NSString *text = media(125 + i, 103 + i, 50 + i * 2, threeLive());
    check([NSString stringWithFormat:@"live poll %ld after the ads", (long)i + 1], poll(backups, @"original", text), text);
  }

  // Twitch could drop twitch-trigger, which is what gets every live playlist cleaned today
  printf("no ad marker and no backup\n");
  backups = launch();
  NSString *adHint = @"#EXT-X-TWITCH-PREFETCH:https://video.test/adsquared/1.ts\n";
  check(@"ad segments: prefetch dropped",
        poll(backups, @"ads", media(100, NSNotFound, 0, [ads stringByAppendingString:kPrefetch])),
        media(100, NSNotFound, 0, ads));
  check(@"prefetch of an ad: dropped", poll(backups, @"hint", media(100, 90, 0, [threeLive() stringByAppendingString:adHint])),
        media(100, 90, 0, threeLive()));
  NSString *noAds = media(100, 90, 0, [threeLive() stringByAppendingString:kPrefetch]);
  check(@"no ads: prefetch kept", poll(backups, @"clean", noAds), noAds);
}

static void testFinishedAdNumbering(void) {
  NSString *twoAds = [ad() stringByAppendingString:ad()];
  printf("midroll with a backup, then the original with the finished ad still listed\n");
  TWAdBlockBackups *backups = launch();
  openMaster(backups, @"channel", @"original");
  poll(backups, @"original", media(100, 90, 0, threeLive()));
  backupText = media(5000, 95, 10, threeLive());
  poll(backups, @"original", media(105, 95, 10, announced()));
  backupText = nil;
  // The original's own number for this segment is 108
  NSString *back = liveAgain(14, 97, twelveLive());
  check(@"starts after the ad, numbered by live number",
        poll(backups, @"original", media(106, NSNotFound, 10, join(@[ stitchedAd(10), twoAds, back ]))), afterAd(107, back));
  check(@"same numbers once Twitch drops the ad", poll(backups, @"original", media(109, 98, 16, threeLive())),
        media(108, 98, 16, threeLive()));

  printf("backup whose own ad is finished but still listed\n");
  backups = launch();
  openMaster(backups, @"channel", @"original");
  poll(backups, @"original", media(100, 90, 0, threeLive()));
  back = liveAgain(10, 95, fourLive());
  backupText = media(3, NSNotFound, 6, join(@[ stitchedAd(6), twoAds, back ]));
  check(@"served from after its ad", poll(backups, @"original", media(105, 95, 10, announced())), afterAd(105, back));
  back = liveAgain(10.759, 95, fourLive());
  backupText = media(3, NSNotFound, 6, join(@[ stitchedAd(6), twoAds, back ]));
  check(@"same numbers with new dates", poll(backups, @"original", media(106, 96, 12, announced())), afterAd(105, back));

  // From a capture: the live number went, the same segments' dates moved, then the ad's range went
  printf("ads passed through (no master seen), then finished but still listed\n");
  backups = launch();
  poll(backups, @"original", media(100, 90, 0, threeLive()));
  poll(backups, @"original", media(110, NSNotFound, 20, [stitchedAd(20) stringByAppendingString:twoAds]));
  back = liveAgain(24, 104, twelveLive());
  check(@"ad dropped", poll(backups, @"original", media(110, NSNotFound, 20, join(@[ stitchedAd(20), twoAds, back ]))),
        afterAd(112, back));
  back = join(@[ datedRange(@"twitch-stream-source", 24.759, @",X-TV-TWITCH-STREAM-SOURCE=\"live\""), dateLine(24.759), twelveLive() ]);
  check(@"same numbers with new dates", poll(backups, @"original", media(110, NSNotFound, 20, join(@[ stitchedAd(20), twoAds, back ]))),
        afterAd(112, back));
  check(@"and without the ad's range", poll(backups, @"original", media(111, NSNotFound, 22, [ad() stringByAppendingString:back])),
        afterAd(112, back));

  // Four ad segments in 5 s (each ad ends on a short one): by date from the first of them, the backup
  // would start at 111 and replay the live segment at 25 s, which was 114
  printf("preroll passed through, then another quality, then a backup\n");
  backups = launch();
  openMaster(backups, @"channel", @"original");
  NSString *preroll = media(110, NSNotFound, 20, join(@[ stitchedAd(20), twoAds, twoAds, dateLine(25), live() ]));
  poll(backups, @"original", preroll);
  openMaster(backups, @"channel", @"720p");
  check(@"the same playlist in another quality keeps its numbers", poll(backups, @"720p", preroll),
        media(110, NSNotFound, 20, join(@[ twoAds, twoAds, dateLine(25), live() ])));
  backupText = media(7, NSNotFound, 21, threeLive());
  check(@"continues from the live segment played", poll(backups, @"original", preroll), media(112, NSNotFound, 21, threeLive()));
}

// The live number before the ads doesn't count them, so by it the backup would get 112
static void testBackupAfterPassedAds(void) {
  printf("midroll passed through from before its first ad, then a backup\n");
  TWAdBlockBackups *backups = launch();
  openMaster(backups, @"channel", @"original");
  NSString *midrollAds = media(110, 100, 20, join(@[ stitchedAd(22), live(), ad(), ad(), ad(), dateLine(26), live() ]));
  poll(backups, @"original", midrollAds);
  backupText = media(200, 102, 26, threeLive());
  check(@"continues from the live segment played", poll(backups, @"original", midrollAds), media(114, 102, 26, threeLive()));
}

static void testSignedOutRefusal(void) {
  printf("channel that refuses signed-out viewers\n");
  NSString *suite = @"TwitchAdBlockTests";
  tweakDefaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
  [tweakDefaults setBool:YES forKey:@"TWAdBlockSignedOutBackups"];
  TWAdBlockBackups *backups = launch();
  refuseSignedOut = YES;
  openMaster(backups, @"channel", @"original");
  NSString *before = media(100, 90, 0, threeLive());
  poll(backups, @"original", before);
  backupText = media(5000, 95, 10, threeLive());
  NSString *breakText = media(105, 95, 10, announced());
  check(@"three types refused", poll(backups, @"original", breakText), before);
  check(@"then signed in", poll(backups, @"original", breakText), media(105, 95, 10, threeLive()));
  refuseSignedOut = NO;
  [tweakDefaults removePersistentDomainForName:suite];
  tweakDefaults = nil;
}

int main(void) {
  @autoreleasepool {
    // Recent, or a backup counts as too far behind. Whole seconds, so dates compare exactly
    streamStart = [NSDate dateWithTimeIntervalSince1970:floor(NSDate.date.timeIntervalSince1970) - 60];
    testParser();
    testCleanup();
    testFinishedAds();
    testNumbering();
    testFinishedAdNumbering();
    testBackupAfterPassedAds();
    testSignedOutRefusal();
    printf("%d failed\n", failures);
    return failures != 0;
  }
}
