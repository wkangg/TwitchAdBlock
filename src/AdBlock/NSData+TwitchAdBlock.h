#import <Foundation/Foundation.h>

BOOL TWAdBlockIsGQLRequest(NSURLRequest *request);

@interface NSData (TwitchAdBlock)
// A GQL request: keeps its headers for backup tokens, and logs it if it asks for a token
- (void)twab_recordGQLRequest:(NSURLRequest *)request;
- (NSData *)twab_responseDataForRequest:(NSURLRequest *)request;
@end