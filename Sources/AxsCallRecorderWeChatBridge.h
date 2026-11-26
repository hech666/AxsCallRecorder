#pragma once
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <sys/types.h>

NS_ASSUME_NONNULL_BEGIN
// CONTROL ONLY. Call exclusively from main/non-realtime lifecycle callbacks.
// No audio, filenames, contact metadata, helper launch or sandbox extensions.
typedef NS_ENUM(NSUInteger, AxsCallRecorderWeChatBridgeEvent) {
    AxsCallRecorderWeChatBridgeBegin = 1,
    AxsCallRecorderWeChatBridgeEnd = 2,
};
typedef NS_ENUM(NSUInteger, AxsCallRecorderWeChatBridgeStopReason) {
    AxsCallRecorderWeChatBridgeNormal = 0,
    AxsCallRecorderWeChatBridgeExpired,
    AxsCallRecorderWeChatBridgeProcessGone,
    AxsCallRecorderWeChatBridgeDisabled,
    AxsCallRecorderWeChatBridgeSuperseded,
    AxsCallRecorderWeChatBridgeBeginRejected,
};
// Invoked serially on a private serial queue targeting callbackQueue (main if nil).
// MUST return promptly; enqueue onto the recorder's own non-audio queue if needed.
// Return YES for Begin only after accepting that generation. For End, return YES
// ONLY after the matching recorder has observed/persisted normal-stop (or is
// already stopped). NO retains End and retries each second. End is idempotent;
// never stop a different owner/generation. Never interpret pid as a tap PID.
typedef BOOL (^AxsCallRecorderWeChatBridgeBrokerCallback)(
    AxsCallRecorderWeChatBridgeEvent event, NSString *generation, pid_t pid,
    AxsCallRecorderWeChatBridgeStopReason reason);

// Stable hook-facing C API. UUID is NSUUID.UUID.UUIDString, not a path.
// Calls enqueue in order; no completion/token race for begin -> immediate finish.
// Invalid/disabled/duplicate/terminal UUIDs are ignored. Call from non-audio code.
typedef NS_ENUM(NSUInteger, AxsCallRecorderWeChatFinishReason) {
    AxsCallRecorderWeChatFinishNormal = 0,
    AxsCallRecorderWeChatFinishHangup,
    AxsCallRecorderWeChatFinishCancelled,
    AxsCallRecorderWeChatFinishInterrupted,
    AxsCallRecorderWeChatFinishError,
    AxsCallRecorderWeChatFinishNoAnswer,
    AxsCallRecorderWeChatFinishTimeout,
    AxsCallRecorderWeChatFinishStopped,
};
FOUNDATION_EXPORT void axs_callrecorder_wechat_begin(NSString *uuid, BOOL video, BOOL incoming);
FOUNDATION_EXPORT void axs_callrecorder_wechat_finish(NSString *uuid, AxsCallRecorderWeChatFinishReason reason);
FOUNDATION_EXPORT void axs_callrecorder_wechat_heartbeat(NSString *uuid);

@interface AxsCallRecorderWeChatBridge : NSObject
// WeChat process only. Completion on main: nil means disabled/invalid/write
// failure/busy. Keep the returned UUID and pass it to heartbeat/end. Duplicate
// Begin does NOT replace an active session. No automatic liveness heartbeat:
// the hook owner must renew at <=2s intervals from a verified live call state.
+ (void)axs_callrecorder_wechatBegin:(void (^)(NSString * _Nullable generation))completion;
+ (void)axs_callrecorder_wechatHeartbeat:(NSString *)generation;
+ (void)axs_callrecorder_wechatEnd:(NSString *)generation;
// Optional preference hint; 1s polling also closes the OFF race.
+ (void)axs_callrecorder_wechatPreferencesChanged;

// SpringBoard only, process-lifetime singleton; first registration wins.
// Does not install hooks or start a recorder. No caller-provided paths/commands.
+ (void)axs_callrecorder_startWeChatBrokerOnQueue:(dispatch_queue_t _Nullable)callbackQueue
                                      callback:(AxsCallRecorderWeChatBridgeBrokerCallback)callback;
+ (void)axs_callrecorder_wechatBrokerPreferencesChanged;
@end

// Side-effect-free schema/clock parser, also used by the broker and test harness.
// Exact-key binary/XML plist dictionary; returns an immutable normalized record.
FOUNDATION_EXPORT NSDictionary * _Nullable axs_callrecorder_wechatParseRequest(
    NSData *data, NSTimeInterval now, uint64_t bootSeconds);
NS_ASSUME_NONNULL_END
