#pragma once
#import <AVFoundation/AVFoundation.h>
#import <CoreTelephony/CTCallCenter.h>
#import <CoreTelephony/CTCall.h>
#import <CallKit/CallKit.h>
#import <dlfcn.h>

// Main-queue, playback-only lease on MobilePhone's shared session. A call,
// interruption, route loss or foreign category revokes it WITHOUT session writes.
@interface AxsCallRecorderPlaybackSession : NSObject <CXCallObserverDelegate>
@property(nonatomic, copy) dispatch_block_t axs_callrecorder_onRevoked;
@property(nonatomic, strong) CTCallCenter *axs_callrecorder_cellular;
@property(nonatomic, strong) CXCallObserver *axs_callrecorder_calls;
@property(nonatomic, copy) NSString *axs_callrecorder_savedCategory;
@property(nonatomic, copy) NSString *axs_callrecorder_savedMode;
@property(nonatomic) AVAudioSessionCategoryOptions axs_callrecorder_savedOptions;
@property(nonatomic) AVAudioSessionRouteSharingPolicy axs_callrecorder_savedPolicy;
@property(atomic) NSUInteger axs_callrecorder_generation;
@property(nonatomic) NSUInteger axs_callrecorder_ticket;
@property(atomic) BOOL axs_callrecorder_settingCategory;
@property(nonatomic) BOOL axs_callrecorder_owned;
@property(nonatomic) BOOL axs_callrecorder_activated;
- (BOOL)axs_callrecorder_hasCall;
- (BOOL)axs_callrecorder_matches;
- (BOOL)axs_callrecorder_begin:(NSError **)error;
- (void)axs_callrecorder_finish;
- (void)axs_callrecorder_abandon;
- (void)axs_callrecorder_revoke;
@end

@implementation AxsCallRecorderPlaybackSession
- (instancetype)init {
    if ((self = [super init])) {
        _axs_callrecorder_cellular = [CTCallCenter new];
        // Keep CallKit optional; no new framework link dependency or Makefile edit.
        dlopen("/System/Library/Frameworks/CallKit.framework/CallKit", RTLD_LAZY | RTLD_LOCAL);
        _axs_callrecorder_calls = [NSClassFromString(@"CXCallObserver") new];
        [_axs_callrecorder_calls setDelegate:self queue:dispatch_get_main_queue()];
        __weak typeof(self) weakSelf = self;
        _axs_callrecorder_cellular.callEventHandler = ^(CTCall *call) {
            if (![call.callState isEqualToString:CTCallStateDisconnected]) [weakSelf axs_callrecorder_revoke];
        };
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        for (NSString *name in @[AVAudioSessionInterruptionNotification, AVAudioSessionRouteChangeNotification,
                                  AVAudioSessionMediaServicesWereLostNotification, AVAudioSessionMediaServicesWereResetNotification])
            [center addObserver:self selector:@selector(axs_callrecorder_audioChanged:) name:name object:nil];
    }
    return self;
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    _axs_callrecorder_cellular.callEventHandler = nil;
    [_axs_callrecorder_calls setDelegate:nil queue:NULL];
}
- (BOOL)axs_callrecorder_hasCall {
    // If both observers are unavailable, do not risk commandeering Phone audio.
    if (!self.axs_callrecorder_cellular && !self.axs_callrecorder_calls) return YES;
    for (CXCall *call in self.axs_callrecorder_calls.calls) if (!call.hasEnded) return YES;
    for (CTCall *call in self.axs_callrecorder_cellular.currentCalls)
        if (![call.callState isEqualToString:CTCallStateDisconnected]) return YES;
    return NO;
}
- (BOOL)axs_callrecorder_matches {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    return self.axs_callrecorder_owned && self.axs_callrecorder_ticket == self.axs_callrecorder_generation &&
        [session.category isEqualToString:AVAudioSessionCategoryPlayback] &&
        [session.mode isEqualToString:AVAudioSessionModeDefault] && session.categoryOptions == 0 &&
        session.routeSharingPolicy == AVAudioSessionRouteSharingPolicyDefault;
}
- (void)axs_callrecorder_abandon {
    @synchronized (self) { self.axs_callrecorder_generation++; }
    self.axs_callrecorder_owned = NO;
    self.axs_callrecorder_activated = NO;
    self.axs_callrecorder_savedCategory = nil;
    self.axs_callrecorder_savedMode = nil;
}
- (void)axs_callrecorder_revoke {
    // Invalidate before hopping to main, so cleanup cannot restore after takeover.
    @synchronized (self) { self.axs_callrecorder_generation++; }
    dispatch_block_t cleanup = ^{
        [self axs_callrecorder_abandon];
        if (self.axs_callrecorder_onRevoked) self.axs_callrecorder_onRevoked();
    };
    if (NSThread.isMainThread) cleanup();
    else dispatch_async(dispatch_get_main_queue(), cleanup);
}
- (void)callObserver:(CXCallObserver *)observer callChanged:(CXCall *)call {
    if (!call.hasEnded) [self axs_callrecorder_revoke];
}
- (void)axs_callrecorder_audioChanged:(NSNotification *)note {
    // A delayed notification from our normal release must not delete a paused player.
    if (!self.axs_callrecorder_owned) return;
    if ([note.name isEqualToString:AVAudioSessionInterruptionNotification] &&
        [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] == AVAudioSessionInterruptionTypeEnded) return;
    if ([note.name isEqualToString:AVAudioSessionRouteChangeNotification] &&
        [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue] == AVAudioSessionRouteChangeReasonCategoryChange) {
        // setCategory itself emits this notification, sometimes after it returns.
        // Ignore only our in-flight setter or a still-matching playback fingerprint.
        if (self.axs_callrecorder_settingCategory || [self axs_callrecorder_matches]) return;
    }
    [self axs_callrecorder_revoke];
}
- (BOOL)axs_callrecorder_begin:(NSError **)error {
    if (!NSThread.isMainThread || [self axs_callrecorder_hasCall]) {
        if (error) *error = [NSError errorWithDomain:@"com.axs.callrecorder.playback" code:1
            userInfo:@{NSLocalizedDescriptionKey: @"通话期间不能回放录音，请挂断后重试。"}];
        return NO;
    }
    if (self.axs_callrecorder_owned) return [self axs_callrecorder_matches];
    AVAudioSession *session = AVAudioSession.sharedInstance;
    self.axs_callrecorder_savedCategory = session.category;
    self.axs_callrecorder_savedMode = session.mode;
    self.axs_callrecorder_savedOptions = session.categoryOptions;
    self.axs_callrecorder_savedPolicy = session.routeSharingPolicy;
    self.axs_callrecorder_ticket = self.axs_callrecorder_generation;
    self.axs_callrecorder_owned = YES;
    self.axs_callrecorder_settingCategory = YES;
    BOOL configured = [session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault
        routeSharingPolicy:AVAudioSessionRouteSharingPolicyDefault options:0 error:error];
    self.axs_callrecorder_settingCategory = NO;
    if (!configured || ![self axs_callrecorder_matches] || [self axs_callrecorder_hasCall]) {
        [self axs_callrecorder_abandon];
        return NO;
    }
    BOOL active = [session setActive:YES error:error];
    self.axs_callrecorder_activated = active;
    if (![self axs_callrecorder_matches] || [self axs_callrecorder_hasCall]) {
        [self axs_callrecorder_abandon];
        return NO;
    }
    if (!active) { [self axs_callrecorder_finish]; return NO; }
    return YES;
}
- (void)axs_callrecorder_finish {
    if (!self.axs_callrecorder_owned) return;
    if (!NSThread.isMainThread || ![self axs_callrecorder_matches] || [self axs_callrecorder_hasCall]) {
        [self axs_callrecorder_abandon];
        return;
    }
    AVAudioSession *session = AVAudioSession.sharedInstance;
    BOOL released = YES;
    NSError *error = nil;
    if (self.axs_callrecorder_activated)
        released = [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&error];
    if (error) NSLog(@"[AxsCallRecorderPlayback] release code=%ld", (long)error.code);
    // Recheck AFTER deactivation: a notification/call may have revoked our lease.
    if (released && [self axs_callrecorder_matches] && ![self axs_callrecorder_hasCall] &&
        self.axs_callrecorder_savedCategory && self.axs_callrecorder_savedMode) {
        self.axs_callrecorder_settingCategory = YES;
        [session setCategory:self.axs_callrecorder_savedCategory mode:self.axs_callrecorder_savedMode
            routeSharingPolicy:self.axs_callrecorder_savedPolicy options:self.axs_callrecorder_savedOptions error:&error];
        self.axs_callrecorder_settingCategory = NO;
        if (error) NSLog(@"[AxsCallRecorderPlayback] restore code=%ld", (long)error.code);
    }
    [self axs_callrecorder_abandon]; // Never reactivate a previous host session.
}
@end
