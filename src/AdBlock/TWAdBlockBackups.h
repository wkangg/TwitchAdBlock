#import <Foundation/Foundation.h>

// Purple Adblock's backup strategy: when a live media playlist has ad segments, ask Twitch for the
// same stream under other player types and serve the first playlist without ads instead.
// NSURLProtocol property on the tweak's own token requests, so they aren't taken for the app's
extern NSString *const TWAdBlockBackupRequestKey;

@interface TWAdBlockBackups : NSObject
+ (instancetype)shared;
// Headers of the app's own GQL requests, reused for backup tokens. A token request's headers
// always win; any other GQL request's are kept only until one is seen (the app doesn't always
// send a token request the tweak can see, e.g. when it reuses a prefetched token)
- (void)recordGQLRequest:(NSURLRequest *)request isTokenRequest:(BOOL)isToken;
// A live channel master from usher, to map its media playlists back to channel and quality
- (void)recordMaster:(NSString *)text URL:(NSURL *)URL;
// Calls back with the playlist to give the player: a backup without ads, or the original text
- (void)playlistForMedia:(NSString *)text
                     URL:(NSURL *)URL
              completion:(void (^)(NSString *playlist))completion;
@end
