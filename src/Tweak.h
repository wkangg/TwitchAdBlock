#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <rootless.h>

#import "TWAdBlockDefaults.h"
#import "AdBlock/NSData+TwitchAdBlock.h"
#import "Log/TWAdBlockLog.h"
#import "AdBlock/TWAdBlockPlaylistProtocol.h"
#import "fishhook/fishhook.h"

// The GQL client TKURLSessionClient inherits from; declared for the same reason as the one below
@interface _TtC6Apollo16URLSessionClient : NSObject <NSURLSessionDataDelegate>
@end

// React Native's fetch handler (React.framework); declared so the hook can message self under ARC
@interface RCTHTTPRequestHandler : NSObject <NSURLSessionDataDelegate>
@end
