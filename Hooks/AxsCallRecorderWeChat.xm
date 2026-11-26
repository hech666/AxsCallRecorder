#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <substrate.h>
#import "AxsCallRecorderWeChatBridge.h"
#include <atomic>
#include <cstring>
#include <type_traits>

// Evidence: wechat-evidence-recovery/SESSION-HOOKS.md. Names are recovered;
// target WeChat 8.0.69 encodings are NOT available. Every candidate below must
// exactly pass a runtime encoding/signature check, otherwise that selector is
// skipped. No inferred context fields, contacts, direction or group identifiers.
namespace {
static os_unfair_lock axs_stateLock = OS_UNFAIR_LOCK_INIT;
static NSString *axs_generation;
static BOOL axs_activeGroup;
static BOOL axs_pendingVideo;
static BOOL axs_pendingInvite;
static uint64_t axs_pendingAt;
static uint64_t axs_tenSeconds;
static dispatch_source_t axs_timer;
static std::atomic<uint64_t> axs_activity{0};
static uint64_t axs_beganAt;
static_assert(std::atomic<uint64_t>::is_always_lock_free, "RT timestamp must be lock-free");

static inline void AxsWeChatActivity(void) {
    // Entire RT side effect: clock read and lock-free atomic timestamp store.
    // No buffer inspection, ARC, locks, dispatch, preferences, logging or bridge.
    axs_activity.store(mach_absolute_time(), std::memory_order_relaxed);
}

static void AxsWeChatClearLocked(void) {
    axs_beganAt = 0;
    axs_generation = nil;
    axs_activeGroup = NO;
    axs_pendingVideo = NO;
    axs_pendingInvite = NO;
    axs_pendingAt = 0;
}

static void AxsWeChatTick(void) {
    @autoreleasepool {
        os_unfair_lock_lock(&axs_stateLock);
        if (axs_generation) {
            uint64_t now = mach_absolute_time();
            uint64_t last = axs_activity.load(std::memory_order_relaxed);
            if (now >= last && now - last >= axs_tenSeconds) {
                // Normal finalize, not abort; never keep an orphan alive on a
                // self-sustaining timer. Bridge I/O is queued by its C API.
                axs_callrecorder_wechat_finish(axs_generation, AxsCallRecorderWeChatFinishNormal);
                AxsWeChatClearLocked();
            } else {
                // Renew only while real engine/data callbacks are recent.
                axs_callrecorder_wechat_heartbeat(axs_generation);
            }
        }
        os_unfair_lock_unlock(&axs_stateLock);
    }
}

static void AxsWeChatPending(BOOL video, BOOL invite) {
    os_unfair_lock_lock(&axs_stateLock);
    // Preparation never replaces an active generation and never begins one.
    if (!axs_generation) {
        axs_pendingVideo = video;
        axs_pendingInvite = invite;
        axs_pendingAt = mach_absolute_time();
    }
    os_unfair_lock_unlock(&axs_stateLock);
}

static void AxsWeChatBegin(BOOL group) {
    os_unfair_lock_lock(&axs_stateLock);
    if (!axs_generation) {
        NSString *uuid = NSUUID.UUID.UUIDString; // synchronous ownership token
        uint64_t now = mach_absolute_time();
        BOOL video = !group && !axs_pendingInvite && axs_pendingAt && now >= axs_pendingAt &&
                     now - axs_pendingAt <= 3 * axs_tenSeconds && axs_pendingVideo;
        axs_generation = [uuid copy];
        axs_activeGroup = group;
        axs_pendingAt = 0;
        axs_pendingInvite = NO;
        axs_activity.store(now, std::memory_order_relaxed);
        axs_beganAt = now;
        // NO is schema-required UNKNOWN-direction placeholder, NOT evidence of
        // outgoing/incoming. Group media is unknown: audio-only placeholder.
        axs_callrecorder_wechat_begin(uuid, video, NO);
    }
    os_unfair_lock_unlock(&axs_stateLock);
}

static NSString *AxsWeChatSnapshot(BOOL group) {
    os_unfair_lock_lock(&axs_stateLock);
    NSString *token = axs_activeGroup == group ? axs_generation : nil;
    os_unfair_lock_unlock(&axs_stateLock);
    return token;
}

static void AxsWeChatFinish(NSString *token, BOOL group, AxsCallRecorderWeChatFinishReason reason) {
    os_unfair_lock_lock(&axs_stateLock);
    // The pre-original token prevents nested teardown/reentrant begin from
    // stopping a newer generation. Single/group teardown never cross owners.
    if (token && axs_activeGroup == group && [axs_generation isEqualToString:token]) {
        axs_callrecorder_wechat_finish(token, reason);
        AxsWeChatClearLocked();
    } else if (!axs_generation) {
        axs_pendingAt = 0;
        axs_pendingInvite = NO;
        axs_pendingVideo = NO;
    }
    os_unfair_lock_unlock(&axs_stateLock);
}

static const char *AxsWeChatType(const char *type) {
    if (!type) return "";
    while (*type && std::strchr("rnNoORV", *type)) ++type;
    return type;
}
static BOOL AxsWeChatSameType(const char *actual, const char *expected) {
    actual = AxsWeChatType(actual);
    expected = AxsWeChatType(expected);
    // Class-qualified object encoding is still precisely the id ABI. Blocks
    // remain distinct (@?) and are accepted only by a block-typed candidate.
    if (!std::strcmp(expected, "@"))
        return !std::strcmp(actual, "@") || (actual[0] == '@' && actual[1] == '"');
    return !std::strcmp(actual, expected);
}

template<typename R, typename... A>
static bool AxsWeChatABI(Class cls, SEL selector) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : nullptr;
    const char *encoding = method ? method_getTypeEncoding(method) : nullptr;
    if (!encoding || method_getNumberOfArguments(method) != sizeof...(A) + 2) return false;
    @try {
        NSMethodSignature *s = [NSMethodSignature signatureWithObjCTypes:encoding];
        const char *args[] = { @encode(id), @encode(SEL), @encode(A)... };
        if (!s || s.numberOfArguments != sizeof...(A) + 2 ||
            !AxsWeChatSameType(s.methodReturnType, @encode(R))) return false;
        for (NSUInteger i = 0; i < sizeof...(A) + 2; ++i)
            if (!AxsWeChatSameType([s getArgumentTypeAtIndex:i], args[i])) return false;
        return true;
    } @catch (__unused NSException *exception) { return false; }
}

enum class AxsWeChatAction { AudioWindow, VideoWindow, Invite, Begin, End };
#define AXS_EVENT(tag, selectorText, eventAction, isGroup, finishReason) \
struct tag { \
    static const char *selector() { return selectorText; } \
    static constexpr AxsWeChatAction action = AxsWeChatAction::eventAction; \
    static constexpr BOOL group __attribute__((unused)) = isGroup; \
    static constexpr auto reason __attribute__((unused)) = AxsCallRecorderWeChatFinish##finishReason; \
};
AXS_EVENT(AxsOpenAudio, "openAudioWindowWithContext:", AudioWindow, NO, Normal)
AXS_EVENT(AxsOpenVideo, "openVideoWindowWithContext:", VideoWindow, NO, Normal)
AXS_EVENT(AxsBeginTalk, "OnBeginTalk:", Begin, NO, Normal)
AXS_EVENT(AxsHangup, "OnHangup:", End, NO, Hangup)
AXS_EVENT(AxsAutoHangup, "OnAutoHangUp:", End, NO, Hangup)
AXS_EVENT(AxsInterrupt, "OnCallInterrupt:", End, NO, Interrupted)
AXS_EVENT(AxsBroken, "OnTalkBrokenError:ErrNo:", End, NO, Error)
AXS_EVENT(AxsError, "OnError:ErrNo:", End, NO, Error)
AXS_EVENT(AxsNoAnswer, "OnNoAnswer:", End, NO, NoAnswer)
AXS_EVENT(AxsTimeout, "OnTimeOut:", End, NO, Timeout)
AXS_EVENT(AxsCancelled, "BeCanceled", End, NO, Cancelled)
AXS_EVENT(AxsStopTalk, "StopTalk", End, NO, Stopped)
AXS_EVENT(AxsStopSession, "StopSession", End, NO, Stopped)
AXS_EVENT(AxsGroupReady, "onMultiTalkReady", Begin, YES, Normal)
AXS_EVENT(AxsGroupInvite, "onInviteMultiTalk:", Invite, YES, Normal)
AXS_EVENT(AxsGroupHangup, "hangupMultiTalkByCallEnd:", End, YES, Hangup)
AXS_EVENT(AxsGroupInternalHangup, "_hangupMultiTalkByCallEnd", End, YES, Hangup)
AXS_EVENT(AxsGroupPreQuit, "onPreQuit", End, YES, Stopped)
AXS_EVENT(AxsGroupCancel, "onCancelCreateMultiTalk:", End, YES, Cancelled)
AXS_EVENT(AxsGroupTimeout, "onInviteOrAcceptTimeout:", End, YES, Timeout)
#undef AXS_EVENT

// Every specialization has its own exact original-IMP slot. No generic
// objc_msgSend, varargs trampoline, GP-register casts or ABI coercion.
template<typename Tag, typename... A>
struct AxsWeChatEventHook {
    using Function = void (*)(id, SEL, A...);
    inline static Function original = nullptr;
    static void replacement(id self, SEL selector, A... args) {
        if constexpr (Tag::action == AxsWeChatAction::End) {
            NSString *token = AxsWeChatSnapshot(Tag::group);
            original(self, selector, args...);
            AxsWeChatFinish(token, Tag::group, Tag::reason);
        } else {
            if constexpr (Tag::action == AxsWeChatAction::Begin) AxsWeChatBegin(Tag::group);
            if constexpr (Tag::action == AxsWeChatAction::Invite) AxsWeChatPending(NO, YES);
            if constexpr (Tag::action == AxsWeChatAction::AudioWindow) AxsWeChatPending(NO, NO);
            if constexpr (Tag::action == AxsWeChatAction::VideoWindow) AxsWeChatPending(YES, NO);
            original(self, selector, args...);
        }
    }
    static bool install(Class cls) {
        SEL selector = sel_registerName(Tag::selector());
        if (!AxsWeChatABI<void, A...>(cls, selector)) return false;
        MSHookMessageEx(cls, selector, reinterpret_cast<IMP>(&replacement),
                       reinterpret_cast<IMP *>(&original));
        return true;
    }
};

#define AXS_AUDIO(tag, selectorText) \
struct tag { static const char *selector() { return selectorText; } };
AXS_AUDIO(AxsVoIP, "startVoIP:bluetooth:callback:")
AXS_AUDIO(AxsPlay, "startPlay:channels:frameDuration:")
AXS_AUDIO(AxsRecord, "startRecord:channels:frameDuration:")
AXS_AUDIO(AxsGet, "AudioDevGetData:length:")
AXS_AUDIO(AxsPut, "AudioDevPutData:length:")
#undef AXS_AUDIO

template<typename Tag, typename R, typename... A>
struct AxsWeChatAudioHook {
    using Function = R (*)(id, SEL, A...);
    inline static Function original = nullptr;
    static R replacement(__unsafe_unretained id self, SEL selector, A... args) {
        AxsWeChatActivity();
        return original(self, selector, args...); // Includes exact void returns.
    }
    static bool install(Class cls) {
        SEL selector = sel_registerName(Tag::selector());
        if (!AxsWeChatABI<R, A...>(cls, selector)) return false;
        MSHookMessageEx(cls, selector, reinterpret_cast<IMP>(&replacement),
                       reinterpret_cast<IMP *>(&original));
        return true;
    }
};

template<typename Tag, typename... A>
static bool AxsWeChatAudioReturns(Class cls) {
    return AxsWeChatAudioHook<Tag, void, A...>::install(cls) ||
           AxsWeChatAudioHook<Tag, int, A...>::install(cls) ||
           AxsWeChatAudioHook<Tag, unsigned int, A...>::install(cls) ||
           AxsWeChatAudioHook<Tag, bool, A...>::install(cls);
}

template<typename Tag>
static bool AxsWeChatEngine(Class cls) {
    // Deliberately small list of complete typed candidates, NOT assumed types.
    // Float/double duration is safe only when its exact candidate matches.
    return AxsWeChatAudioReturns<Tag, int, int, int>(cls) ||
           AxsWeChatAudioReturns<Tag, unsigned int, unsigned int, unsigned int>(cls) ||
           AxsWeChatAudioReturns<Tag, int, int, double>(cls) ||
           AxsWeChatAudioReturns<Tag, unsigned int, unsigned int, double>(cls);
}
template<typename Tag>
static bool AxsWeChatData(Class cls) {
    return AxsWeChatAudioReturns<Tag, void *, int>(cls) ||
           AxsWeChatAudioReturns<Tag, void *, unsigned int>(cls) ||
           AxsWeChatAudioReturns<Tag, void *, unsigned long long>(cls) ||
           AxsWeChatAudioReturns<Tag, short *, int>(cls) ||
           AxsWeChatAudioReturns<Tag, short *, unsigned int>(cls);
}

static void AxsWeChatReport(Class cls, const char *selectorName, bool installed) {
    // Install-time ABI diagnostics only. No context, UUID, contact or audio logs.
    if (installed) return;
    SEL selector = sel_registerName(selectorName);
    Method m = cls ? class_getInstanceMethod(cls, selector) : nullptr;
    const char *encoding = m ? method_getTypeEncoding(m) : nullptr;
    NSLog(@"[AxsCallRecorderWeChat] skipped %s %s (%s)",
          cls ? class_getName(cls) : "<missing class>", selectorName,
          encoding ? encoding : "missing method/encoding");
}

static void AxsWeChatInstall(void) {
    @autoreleasepool {
        if (![NSProcessInfo.processInfo.processName isEqualToString:@"WeChat"] ||
            ![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.tencent.xin"]) return;
        mach_timebase_info_data_t tb = {};
        if (mach_timebase_info(&tb) != KERN_SUCCESS || !tb.numer) return;
        axs_tenSeconds = 10ULL * NSEC_PER_SEC * tb.denom / tb.numer;
        // One process-lifetime source: no cancelled/stale per-generation handler.
        axs_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        if (!axs_timer) return; // No hooks/session without an expiry timer.
        dispatch_source_set_timer(axs_timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                                  NSEC_PER_SEC, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(axs_timer, ^{ AxsWeChatTick(); });
        dispatch_resume(axs_timer);
        Class voip = objc_getClass("VoipUIManager");
#define AXS_INSTALL_EVENT(cls, tag, ...) \
        AxsWeChatReport(cls, tag::selector(), AxsWeChatEventHook<tag, ##__VA_ARGS__>::install(cls))
        AXS_INSTALL_EVENT(voip, AxsOpenAudio, id);
        AXS_INSTALL_EVENT(voip, AxsOpenVideo, id);
        AXS_INSTALL_EVENT(voip, AxsBeginTalk, id);
        AXS_INSTALL_EVENT(voip, AxsHangup, id);
        AXS_INSTALL_EVENT(voip, AxsAutoHangup, id);
        AXS_INSTALL_EVENT(voip, AxsInterrupt, id);
        AXS_INSTALL_EVENT(voip, AxsNoAnswer, id);
        AXS_INSTALL_EVENT(voip, AxsTimeout, id);
        // ErrNo is not declared as an assumed NSInteger: each exact candidate
        // is checked independently, preserving its actual width and signedness.
        AxsWeChatReport(voip, AxsBroken::selector(),
            AxsWeChatEventHook<AxsBroken, id, int>::install(voip) ||
            AxsWeChatEventHook<AxsBroken, id, unsigned int>::install(voip) ||
            AxsWeChatEventHook<AxsBroken, id, long long>::install(voip));
        AxsWeChatReport(voip, AxsError::selector(),
            AxsWeChatEventHook<AxsError, id, int>::install(voip) ||
            AxsWeChatEventHook<AxsError, id, unsigned int>::install(voip) ||
            AxsWeChatEventHook<AxsError, id, long long>::install(voip));
        AXS_INSTALL_EVENT(voip, AxsCancelled);
        AXS_INSTALL_EVENT(voip, AxsStopTalk);
        AXS_INSTALL_EVENT(voip, AxsStopSession);
        Class group = objc_getClass("MultiTalkMgr");
        AXS_INSTALL_EVENT(group, AxsGroupReady);
        AXS_INSTALL_EVENT(group, AxsGroupInvite, id);
        AxsWeChatReport(group, AxsGroupHangup::selector(),
            AxsWeChatEventHook<AxsGroupHangup, bool>::install(group) ||
            AxsWeChatEventHook<AxsGroupHangup, int>::install(group) ||
            AxsWeChatEventHook<AxsGroupHangup, unsigned int>::install(group));
        AXS_INSTALL_EVENT(group, AxsGroupInternalHangup);
        AXS_INSTALL_EVENT(group, AxsGroupPreQuit);
        AXS_INSTALL_EVENT(group, AxsGroupCancel, id);
        AXS_INSTALL_EVENT(group, AxsGroupTimeout, id);
#undef AXS_INSTALL_EVENT
        Class audio = objc_getClass("MMConfSDKAudioMgr");
        // No unverified object/block-typed RT callback argument: only complete
        // non-ARC primitive candidates. Other callback encodings fail closed.
        AxsWeChatReport(audio, AxsVoIP::selector(),
            AxsWeChatAudioReturns<AxsVoIP, int, bool, void *>(audio) ||
            AxsWeChatAudioReturns<AxsVoIP, unsigned int, bool, void *>(audio));
        AxsWeChatReport(audio, AxsPlay::selector(), AxsWeChatEngine<AxsPlay>(audio));
        AxsWeChatReport(audio, AxsRecord::selector(), AxsWeChatEngine<AxsRecord>(audio));
        AxsWeChatReport(audio, AxsGet::selector(), AxsWeChatData<AxsGet>(audio));
        AxsWeChatReport(audio, AxsPut::selector(), AxsWeChatData<AxsPut>(audio));
    }
}
} // namespace

%ctor {
    // Main/non-RT installation only. WeChat emits control metadata, never audio;
    // SpringBoard is the authoritative default-OFF preference gate because the
    // WeChat sandbox may not expose the tweak preferences.
    dispatch_async(dispatch_get_main_queue(), ^{ AxsWeChatInstall(); });
}
