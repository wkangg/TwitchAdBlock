#import "Tweak.h"
#import <stdatomic.h>

NSBundle *tweakBundle;
NSUserDefaults *tweakDefaults;

// Server-side video ad blocking

%hook NSURLSession
+ (NSURLSession *)sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                  delegate:(id<NSURLSessionDelegate>)delegate
                             delegateQueue:(NSOperationQueue *)queue {
  if (![TWAdBlockPlaylistProtocol isPlayerSessionDelegate:delegate])
    return %orig(configuration, delegate, queue);
  TWAdBlockLog(@"player session created");
  return %orig([TWAdBlockPlaylistProtocol configurationByAddingProtocol:configuration], delegate,
               queue);
}
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request {
  if ([tweakDefaults boolForKey:@"TWAdBlockEnabled"]) [request.HTTPBody twab_recordGQLRequest:request];
  return %orig;
}
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request
                            completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
  if ([tweakDefaults boolForKey:@"TWAdBlockEnabled"]) [request.HTTPBody twab_recordGQLRequest:request];
  return %orig;
}
- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request
                                         fromData:(NSData *)bodyData {
  if ([tweakDefaults boolForKey:@"TWAdBlockEnabled"]) [bodyData twab_recordGQLRequest:request];
  return %orig;
}
%end

// Client-side video ad blocking

// Classes without theaterAdController, which is nearly all of them: looking an ivar up by name takes the
// runtime's lock, and this runs on every weak reference the app's Swift code reads or writes. The
// superclass is there because a class made at runtime (KVO) can be freed and its address reused by one
// that inherits the ivar. Threads can mix up two entries, but no superclass here has the ivar either, so
// a match is still right. Only Twitch's own compiled classes declare the ivar; runtime ones inherit it.
static struct {
  _Atomic(uintptr_t) cls, superclass;
} classesWithoutAds[1024];

static void removeAdControllers(void *ptr) {
  if (!ptr || ((uintptr_t)ptr & 0xFFFF800000000000) != 0) return;
  // Not retained: the caller keeps it alive, and it may not be an NSObject
  __unsafe_unretained id obj = (__bridge id)ptr;
  Class cls = object_getClass(obj);
  uintptr_t key = (uintptr_t)cls, superclass = (uintptr_t)class_getSuperclass(cls);
  __auto_type entry = &classesWithoutAds[(key >> 4) % 1024];
  if (atomic_load_explicit(&entry->cls, memory_order_relaxed) == key &&
      atomic_load_explicit(&entry->superclass, memory_order_relaxed) == superclass)
    return;
  Ivar theaterAdControllerIvar = class_getInstanceVariable(cls, "theaterAdController");
  if (!theaterAdControllerIvar) {
    atomic_store_explicit(&entry->cls, key, memory_order_relaxed);
    atomic_store_explicit(&entry->superclass, superclass, memory_order_relaxed);
    return;
  }
  // Only read here because it costs several times more than the lookup
  if (![tweakDefaults boolForKey:@"TWAdBlockEnabled"]) return;
  id theaterAdController = object_getIvar(obj, theaterAdControllerIvar);
  // Keep in sync with MEMBERS and OPTIONAL in tools/check.py
  const char *ivars[] = {"streamDisplayAdStateManager", "streamDisplayAdPodStateManager",
                         "vastAdController"};
  for (int i = 0; i < sizeof(ivars) / sizeof(ivars[0]); i++) {
    Ivar adControllerIvar =
        class_getInstanceVariable(object_getClass(theaterAdController), ivars[i]);
    if (!adControllerIvar) continue;
    // All Optional<class> in 31.7+, so reading them is safe; logs once per controller
    // cleared
    id adController = object_getIvar(theaterAdController, adControllerIvar);
    if (!adController) continue;
    TWAdBlockLog(@"CLIENT AD cleared %s (%@)", ivars[i], NSStringFromClass(object_getClass(adController)));
    object_setIvar(theaterAdController, adControllerIvar, nil);
  }
}

static void *(*orig_swift_unknownObjectWeakAssign)(void *, void *);
static void *hook_swift_unknownObjectWeakAssign(void *ref, void *value) {
  void *result = orig_swift_unknownObjectWeakAssign(ref, value);
  removeAdControllers(value);
  return result;
}

static void *(*orig_swift_unknownObjectWeakLoadStrong)(void *);
static void *hook_swift_unknownObjectWeakLoadStrong(void *ref) {
  void *result = orig_swift_unknownObjectWeakLoadStrong(ref);
  removeAdControllers(result);
  return result;
}

// Hide feed ads and promotions in GQL responses
//
// A response can arrive in several chunks, none of them whole JSON, so the responses to rewrite are
// held until the task completes and handed on in one piece (Apollo and React Native's fetch only read
// the whole body anyway). Other responses pass through as they come.
static const void *kGQLBufferKey = &kGQLBufferKey;
static const void *kGQLPassthroughKey = &kGQLPassthroughKey;

static BOOL isGQLTask(NSURLSessionTask *task) {
  NSURL *url = task.currentRequest.URL;
  return [url.host isEqualToString:@"gql.twitch.tv"] && [url.path isEqualToString:@"/gql"];
}

// Whether the request's body has any of these strings. Decided once, on a GQL task's first chunk
static BOOL shouldHoldResponse(NSURLSessionTask *task, NSArray<NSString *> *strings) {
  if (!strings.count) return NO;
  // Not currentRequest: its body is gone by the time data arrives
  NSData *body = task.originalRequest.HTTPBody;
  // No body to look at (sent as a stream): hold it, it's a small GQL response either way
  if (!body) return YES;
  for (NSString *string in strings)
    if ([body rangeOfData:[string dataUsingEncoding:NSUTF8StringEncoding]
                  options:0
                    range:NSMakeRange(0, body.length)].length)
      return YES;
  return NO;
}

// YES if the chunk was held. NO for other requests (images, other APIs), a response that isn't held,
// our own flush, or another tweak re-sending it after we've flushed
static BOOL holdChunk(NSURLSessionDataTask *task, NSData *data, NSArray<NSString *> *strings) {
  if (!isGQLTask(task) || objc_getAssociatedObject(task, kGQLPassthroughKey)) return NO;
  NSMutableData *buffer = objc_getAssociatedObject(task, kGQLBufferKey);
  if (!buffer) {
    if (!shouldHoldResponse(task, strings)) {
      // So a later chunk isn't held after this one went through (a setting turned on mid-response)
      objc_setAssociatedObject(task, kGQLPassthroughKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      return NO;
    }
    buffer = [NSMutableData data];
    objc_setAssociatedObject(task, kGQLBufferKey, buffer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  [buffer appendData:data];
  return YES;
}

// The held response of a task that completed, or nil. From here on the task's data passes through
static NSData *takeHeldResponse(NSURLSessionTask *task) {
  NSMutableData *buffer = objc_getAssociatedObject(task, kGQLBufferKey);
  if (!buffer) return nil;
  objc_setAssociatedObject(task, kGQLBufferKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  // Stays set: a tweak hooked inside this one (Freemote) can hold the body and re-send it after
  // this returns, and that must reach the app rather than be held again
  objc_setAssociatedObject(task, kGQLPassthroughKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  return buffer.length && [task isKindOfClass:NSURLSessionDataTask.class] ? buffer : nil;
}

// Native screens: the feed's ads (FeedItems query) and the sponsor banner (ChannelSkin query)
%hook _TtC9TwitchKit18TKURLSessionClient
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
  NSMutableArray *strings = [NSMutableArray array];
  // The operation's name, or the field in its text; ActivityFeedItems is another query
  if ([tweakDefaults boolForKey:@"TWAdBlockEnabled"])
    [strings addObjectsFromArray:@[ @"\"FeedItems\"", @"feedItems(" ]];
  if ([tweakDefaults boolForKey:@"TWAdBlockHidePromotions"])
    [strings addObjectsFromArray:@[ @"ChannelSkin", @"TurboUpsellButton" ]];
  if (holdChunk(dataTask, data, strings)) return;
  // A held response comes back through here whole, so this filters it too
  %orig(session, dataTask, [data twab_responseDataForRequest:dataTask.originalRequest]);
}
%end

// TKURLSessionClient inherits this method. Hooked here and not on the subclass, where %orig would be a
// copy of Apollo's method that can skip Freemote's hook on it, losing the responses Freemote holds
%hook _TtC6Apollo16URLSessionClient
- (void)URLSession:(NSURLSession *)session
                    task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
  // On an error too: Apollo passes what arrived along with it
  NSData *held = takeHeldResponse(task);
  if (held) [self URLSession:session dataTask:(NSURLSessionDataTask *)task didReceiveData:held];
  %orig;
}
%end

// React Native's fetch: the JS theatre's ChannelSkins GQL query and the TurboUpsellButton query
// ("Try Ad-Free" on the Following tab)
%hook RCTHTTPRequestHandler
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
  // Both queries are only rewritten to hide promotions
  NSArray *strings = [tweakDefaults boolForKey:@"TWAdBlockHidePromotions"]
                         ? @[ @"ChannelSkins", @"TurboUpsellButton" ]
                         : @[];
  if (!holdChunk(dataTask, data, strings)) %orig;
}
- (void)URLSession:(NSURLSession *)session
                    task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
  NSData *held = takeHeldResponse(task);
  // A failed request's body isn't read, so it's dropped
  if (held && !error)
    [self URLSession:session
              dataTask:(NSURLSessionDataTask *)task
        didReceiveData:[held twab_responseDataForRequest:task.originalRequest]];
  %orig;
}
%end

// Block ads in following tab

// Both are Optional<class> in 31.7+, so nil is a valid value
static void removeHeadliners(id followingViewController) {
  if (![tweakDefaults boolForKey:@"TWAdBlockEnabled"]) return;
  // Keep in sync with MEMBERS and OPTIONAL in tools/check.py
  for (NSString *name in @[ @"headlinerManager", @"headlinerAdRenderer" ]) {
    Ivar ivar = class_getInstanceVariable(object_getClass(followingViewController), name.UTF8String);
    if (ivar) object_setIvar(followingViewController, ivar, nil);
  }
}

%hook _TtC6Twitch23FollowingViewController
// 31.x
- (instancetype)initWithThemeManager:(id)themeManager urlController:(id)urlController {
  self = %orig;
  if (self) removeHeadliners(self);
  return self;
}
// 32.0: no init is visible to ObjC any more, so clear them before the view loads
- (void)viewDidLoad {
  removeHeadliners(self);
  %orig;
}
%end

// Block update prompt

// 31.x
%hook TWAppUpdatePrompt
+ (void)startMonitoringSavantSettingsToShowPromptIfNeeded {
}
%end

static BOOL viewContainsLabelWithText(UIView *view, NSString *text) {
  if ([view isKindOfClass:UILabel.class] && [((UILabel *)view).text isEqualToString:text])
    return YES;
  for (UIView *subview in view.subviews) {
    if (viewContainsLabelWithText(subview, text)) return YES;
  }
  return NO;
}

// Twitch presents the dedicated update screen and the optional update alert through UIKit.
%hook UIViewController
- (void)presentViewController:(UIViewController *)viewController
                     animated:(BOOL)animated
                   completion:(void (^)(void))completion {
  Class promptClass = objc_getClass("_TtC6Twitch29AppUpdatePromptViewController");
  if (promptClass && [viewController isKindOfClass:promptClass]) return;

  Class alertClass = objc_getClass("_TtC12TwitchCoreUI19AlertViewController");
  if (alertClass && [viewController isKindOfClass:alertClass]) {
    NSString *updateTitle = NSLocalizedString(@"App Update Available", @"App update prompt title");
    if (viewContainsLabelWithText(viewController.view, updateTitle)) return;
  }
  %orig;
}
%end

%ctor {
  rebind_symbols(
      (struct rebinding[]){
          {"swift_unknownObjectWeakAssign", (void *)hook_swift_unknownObjectWeakAssign,
           (void **)&orig_swift_unknownObjectWeakAssign},
          {"swift_unknownObjectWeakLoadStrong", (void *)hook_swift_unknownObjectWeakLoadStrong,
           (void **)&orig_swift_unknownObjectWeakLoadStrong},
      },
      2);
  tweakBundle = [NSBundle bundleWithPath:[NSBundle.mainBundle pathForResource:@"TwitchAdBlock"
                                                                       ofType:@"bundle"]];
  if (!tweakBundle)
    tweakBundle = [NSBundle
        bundleWithPath:ROOT_PATH_NS(@"/Library/Application Support/TwitchAdBlock.bundle")];
  tweakDefaults = [[NSUserDefaults alloc] initWithSuiteName:@"com.level3tjg.twitchadblock"];
  // Before Hide Promotions existed, Ad Block also hid the sponsor banner: carry that over
  if (![tweakDefaults objectForKey:@"TWAdBlockHidePromotions"])
    [tweakDefaults setBool:[tweakDefaults objectForKey:@"TWAdBlockEnabled"]
                               ? [tweakDefaults boolForKey:@"TWAdBlockEnabled"]
                               : YES
                    forKey:@"TWAdBlockHidePromotions"];
  if (![tweakDefaults objectForKey:@"TWAdBlockEnabled"])
    [tweakDefaults setBool:YES forKey:@"TWAdBlockEnabled"];
  TWAdBlockLog(@"--- launch: Twitch %@, TwitchAdBlock %@ (%@), %@, signed-out backups %@",
               [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
               PACKAGE_VERSION, GIT_COMMIT, NSProcessInfo.processInfo.operatingSystemVersionString,
               [tweakDefaults boolForKey:@"TWAdBlockSignedOutBackups"] ? @"on" : @"off");
}
