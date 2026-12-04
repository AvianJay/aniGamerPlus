#import "DiscordSocialSdkPlugin.h"

#include <memory>
#include <string>

#include "../../src/agp_discord_core.h"

// All SDK calls and Core::RunCallbacks happen on the main thread, where Flutter
// delivers method calls. The SDK installs its own application:openURL: and
// scene:openURLContexts: handlers for the discord-<id>:/authorize/callback
// redirect, and uses ASWebAuthenticationSession when the Discord app is absent.

static NSString *const kChannel = @"tw.avianjay/discord_social_sdk";
static const NSTimeInterval kCallbackInterval = 0.1;

static std::string ToStd(id value) {
  if (![value isKindOfClass:[NSString class]]) return std::string();
  const char *utf8 = [(NSString *)value UTF8String];
  return utf8 ? std::string(utf8) : std::string();
}

static NSString *ToNS(const std::string &value) {
  NSString *text = [[NSString alloc] initWithBytes:value.data()
                                            length:value.size()
                                          encoding:NSUTF8StringEncoding];
  return text ?: @"";
}

static NSDictionary *OutcomeDetails(const agp_discord::Outcome &o) {
  return @{
    @"type" : @(o.type),
    @"httpStatus" : @(o.http_status),
    @"errorCode" : @(o.error_code),
    @"retryable" : @(o.retryable),
    @"retryAfter" : @((double)o.retry_after),
  };
}

@interface DiscordSocialSdkPlugin ()
- (void)onStatus:(int32_t)status error:(int32_t)error detail:(int32_t)detail;
- (void)onTokenExpiring;
- (void)onTokens:(int64_t)request
         outcome:(const agp_discord::Outcome &)outcome
          tokens:(const agp_discord::Tokens &)tokens;
- (void)onUser:(int64_t)request
       outcome:(const agp_discord::Outcome &)outcome
            id:(const std::string &)userId
          name:(const std::string &)name;
- (void)onDone:(int64_t)request outcome:(const agp_discord::Outcome &)outcome;
@end

namespace {

class PluginEvents final : public agp_discord::Events {
 public:
  explicit PluginEvents(DiscordSocialSdkPlugin *plugin) : plugin_(plugin) {}

  void OnStatus(int32_t status, int32_t error, int32_t detail) override {
    [plugin_ onStatus:status error:error detail:detail];
  }
  void OnTokenExpiring() override { [plugin_ onTokenExpiring]; }
  void OnTokens(int64_t request, const agp_discord::Outcome &outcome,
                const agp_discord::Tokens &tokens) override {
    [plugin_ onTokens:request outcome:outcome tokens:tokens];
  }
  void OnUser(int64_t request, const agp_discord::Outcome &outcome, const std::string &id,
              const std::string &name) override {
    [plugin_ onUser:request outcome:outcome id:id name:name];
  }
  void OnDone(int64_t request, const agp_discord::Outcome &outcome) override {
    [plugin_ onDone:request outcome:outcome];
  }

 private:
  __weak DiscordSocialSdkPlugin *plugin_;
};

}  // namespace

@implementation DiscordSocialSdkPlugin {
  std::unique_ptr<PluginEvents> _events;
  std::unique_ptr<agp_discord::Core> _core;
  NSMutableDictionary<NSNumber *, FlutterResult> *_pending;
  FlutterEventSink _sink;
  NSTimer *_timer;
  int64_t _nextRequest;
  int64_t _authorizeRequest;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  DiscordSocialSdkPlugin *plugin = [[DiscordSocialSdkPlugin alloc] init];
  FlutterMethodChannel *channel = [FlutterMethodChannel methodChannelWithName:kChannel
                                                              binaryMessenger:[registrar messenger]];
  [registrar addMethodCallDelegate:plugin channel:channel];
  FlutterEventChannel *events =
      [FlutterEventChannel eventChannelWithName:[kChannel stringByAppendingString:@"/events"]
                                binaryMessenger:[registrar messenger]];
  [events setStreamHandler:plugin];
  [registrar publish:plugin];
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _pending = [NSMutableDictionary dictionary];
    _nextRequest = 1;
  }
  return self;
}

- (void)detachFromEngineForRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  [self shutdown];
}

- (void)dealloc {
  [_timer invalidate];
  _core.reset();
  _events.reset();
}

#pragma mark - Events

- (FlutterError *)onListenWithArguments:(id)arguments eventSink:(FlutterEventSink)events {
  _sink = events;
  return nil;
}

- (FlutterError *)onCancelWithArguments:(id)arguments {
  _sink = nil;
  return nil;
}

#pragma mark - Methods

- (NSString *)applicationId {
  id value = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"AGPDiscordApplicationId"];
  if (![value isKindOfClass:[NSString class]]) return @"";
  NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:
                                          [NSCharacterSet whitespaceCharacterSet]];
  NSRegularExpression *digits = [NSRegularExpression regularExpressionWithPattern:@"^[0-9]{15,19}$"
                                                                          options:0
                                                                            error:nil];
  return [digits numberOfMatchesInString:text options:0 range:NSMakeRange(0, text.length)] == 1
             ? text
             : @"";
}

- (NSDictionary *)availability {
  NSString *applicationId = [self applicationId];
  NSString *reason = applicationId.length == 0 ? @"no_application_id" : @"";
  return @{
    @"supported" : @(reason.length == 0),
    @"reason" : reason,
    @"applicationId" : applicationId,
    @"sdkVersion" : reason.length == 0 ? ToNS(agp_discord::Core::Version()) : @"",
  };
}

- (id)licenseNotices {
  NSBundle *plugin = [NSBundle bundleForClass:[DiscordSocialSdkPlugin class]];
  NSURL *url = [plugin URLForResource:@"discord_social_sdk_notices" withExtension:@"bundle"];
  NSBundle *bundle = url ? [NSBundle bundleWithURL:url] : nil;
  NSString *path = [bundle pathForResource:@"License-Notices" ofType:@"txt"];
  NSString *text = path ? [NSString stringWithContentsOfFile:path
                                                    encoding:NSUTF8StringEncoding
                                                       error:nil]
                        : nil;
  return text ?: [NSNull null];
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  NSString *method = call.method;
  NSDictionary *args = [call.arguments isKindOfClass:[NSDictionary class]] ? call.arguments : @{};
  if ([method isEqualToString:@"availability"]) {
    result([self availability]);
    return;
  }
  if ([method isEqualToString:@"licenseNotices"]) {
    result([self licenseNotices]);
    return;
  }
  if ([method isEqualToString:@"initialize"]) {
    [self initialize:result];
    return;
  }
  if ([method isEqualToString:@"shutdown"]) {
    [self shutdown];
    result(nil);
    return;
  }
  if (!_core) {
    result([FlutterError errorWithCode:@"not_initialized"
                               message:@"Discord Social SDK is not initialized"
                               details:nil]);
    return;
  }
  if ([method isEqualToString:@"authorize"]) {
    if (_authorizeRequest != 0) {
      result([FlutterError errorWithCode:@"busy"
                                 message:@"Authorization is already in progress"
                                 details:nil]);
      return;
    }
    _authorizeRequest = [self enqueue:result];
    _core->Authorize(_authorizeRequest);
  } else if ([method isEqualToString:@"abortAuthorize"]) {
    _core->AbortAuthorize();
    // Answer the pending authorize here instead of relying on the SDK to call
    // back (e.g. the user never came back from the Discord app). A late SDK
    // callback finds no pending result and is ignored.
    // Not a ternary: in Objective-C++ nil is nullptr, which a block type does
    // not convert to inside a conditional expression.
    FlutterResult waiting = nil;
    if (_authorizeRequest != 0) waiting = [self take:_authorizeRequest];
    if (waiting) {
      agp_discord::Outcome aborted;
      aborted.ok = false;
      aborted.type = 7;  // ErrorType::Aborted
      aborted.message = "Authorization aborted";
      [self fail:waiting outcome:aborted];
    }
    result(nil);
  } else if ([method isEqualToString:@"refreshToken"]) {
    _core->RefreshToken([self enqueue:result], ToStd(args[@"refreshToken"]));
  } else if ([method isEqualToString:@"fetchCurrentUser"]) {
    _core->FetchCurrentUser([self enqueue:result], ToStd(args[@"accessToken"]));
  } else if ([method isEqualToString:@"connect"]) {
    _core->Connect([self enqueue:result], ToStd(args[@"accessToken"]));
  } else if ([method isEqualToString:@"disconnect"]) {
    _core->Disconnect();
    result(nil);
  } else if ([method isEqualToString:@"revokeToken"]) {
    _core->RevokeToken([self enqueue:result], ToStd(args[@"token"]));
  } else if ([method isEqualToString:@"updateRichPresence"]) {
    agp_discord::Presence presence;
    NSNumber *type = [args[@"type"] isKindOfClass:[NSNumber class]] ? args[@"type"] : @3;
    NSNumber *start = [args[@"startMs"] isKindOfClass:[NSNumber class]] ? args[@"startMs"] : @0;
    NSNumber *end = [args[@"endMs"] isKindOfClass:[NSNumber class]] ? args[@"endMs"] : @0;
    presence.type = type.intValue;
    presence.name = ToStd(args[@"name"]);
    presence.details = ToStd(args[@"details"]);
    presence.state = ToStd(args[@"state"]);
    presence.large_image = ToStd(args[@"largeImage"]);
    presence.large_text = ToStd(args[@"largeText"]);
    presence.start_ms = start.longLongValue > 0 ? (uint64_t)start.longLongValue : 0;
    presence.end_ms = end.longLongValue > 0 ? (uint64_t)end.longLongValue : 0;
    _core->UpdatePresence([self enqueue:result], presence);
  } else if ([method isEqualToString:@"clearRichPresence"]) {
    _core->ClearPresence();
    result(nil);
  } else {
    result(FlutterMethodNotImplemented);
  }
}

- (int64_t)enqueue:(FlutterResult)result {
  int64_t request = _nextRequest++;
  _pending[@(request)] = [result copy];
  return request;
}

- (FlutterResult)take:(int64_t)request {
  if (request == _authorizeRequest) _authorizeRequest = 0;
  FlutterResult result = _pending[@(request)];
  [_pending removeObjectForKey:@(request)];
  return result;
}

- (void)initialize:(FlutterResult)result {
  if (_core) {
    result(nil);
    return;
  }
  NSString *applicationId = [self applicationId];
  if (applicationId.length == 0) {
    result([FlutterError errorWithCode:@"unavailable" message:@"no_application_id" details:nil]);
    return;
  }
  _events = std::make_unique<PluginEvents>(self);
  _core = std::make_unique<agp_discord::Core>(
      (uint64_t)strtoull(applicationId.UTF8String, nullptr, 10), _events.get());
  [_timer invalidate];
  __weak DiscordSocialSdkPlugin *weakSelf = self;
  _timer = [NSTimer timerWithTimeInterval:kCallbackInterval
                                  repeats:YES
                                    block:^(NSTimer *timer) {
                                      if (weakSelf == nil) {
                                        [timer invalidate];
                                        return;
                                      }
                                      agp_discord::Core::RunCallbacks();
                                    }];
  // Common modes keep callbacks flowing while the user scrolls or drags a slider.
  [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
  result(nil);
}

- (void)shutdown {
  [_timer invalidate];
  _timer = nil;
  _authorizeRequest = 0;
  _core.reset();
  _events.reset();
  NSDictionary<NSNumber *, FlutterResult> *pending = [_pending copy];
  [_pending removeAllObjects];
  agp_discord::Outcome destroyed;
  destroyed.ok = false;
  destroyed.type = 5;  // ErrorType::ClientDestroyed
  for (NSNumber *key in pending) {
    pending[key]([FlutterError errorWithCode:@"discord_error"
                                     message:@"Discord client was shut down"
                                     details:OutcomeDetails(destroyed)]);
  }
}

#pragma mark - SDK callbacks

- (void)fail:(FlutterResult)result outcome:(const agp_discord::Outcome &)outcome {
  result([FlutterError errorWithCode:@"discord_error"
                             message:ToNS(outcome.message)
                             details:OutcomeDetails(outcome)]);
}

- (void)onStatus:(int32_t)status error:(int32_t)error detail:(int32_t)detail {
  if (_sink) {
    _sink(@{@"event" : @"status", @"status" : @(status), @"error" : @(error), @"detail" : @(detail)});
  }
}

- (void)onTokenExpiring {
  if (_sink) _sink(@{@"event" : @"tokenExpiring"});
}

- (void)onTokens:(int64_t)request
         outcome:(const agp_discord::Outcome &)outcome
          tokens:(const agp_discord::Tokens &)tokens {
  FlutterResult result = [self take:request];
  if (!result) return;
  if (!outcome.ok) {
    [self fail:result outcome:outcome];
    return;
  }
  result(@{
    @"accessToken" : ToNS(tokens.access_token),
    @"refreshToken" : ToNS(tokens.refresh_token),
    @"scope" : ToNS(tokens.scope),
    @"expiresIn" : @(tokens.expires_in),
  });
}

- (void)onUser:(int64_t)request
       outcome:(const agp_discord::Outcome &)outcome
            id:(const std::string &)userId
          name:(const std::string &)name {
  FlutterResult result = [self take:request];
  if (!result) return;
  if (!outcome.ok) {
    [self fail:result outcome:outcome];
    return;
  }
  result(@{@"id" : ToNS(userId), @"name" : ToNS(name)});
}

- (void)onDone:(int64_t)request outcome:(const agp_discord::Outcome &)outcome {
  FlutterResult result = [self take:request];
  if (!result) return;
  if (outcome.ok) {
    result(nil);
  } else {
    [self fail:result outcome:outcome];
  }
}

@end
