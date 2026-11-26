#pragma once
#import <AVFoundation/AVFoundation.h>
#import <CoreTelephony/CTCallCenter.h>
#import <CoreTelephony/CTCall.h>
#import <CallKit/CallKit.h>

// A bounded lease on the host's shared session. Never force a speaker route or
// change system volume. Do not release/restore after a call or another owner takes over.
@interface AxsCallRecorderPlaybackSession : NSObject <CXCallObserverDelegate>
@property(nonatomic, strong) CTCallCenter *cellular;
@property(nonatomic, strong) CXCallObserver *calls;
@property(nonatomic, copy) dispatch_block_t onCall;
@property(nonatomic, copy) NSString *savedCategory;
@property(nonatomic, copy) NSString *savedMode;
@property(nonatomic) AVAudioSessionCategoryOptions savedOptions;
@property(nonatomic) AVAudioSessionRouteSharingPolicy savedPolicy;
@property(nonatomic) BOOL owned;
@property(nonatomic) BOOL acquiring;
@property(nonatomic) BOOL releasing;
@property(atomic) NSUInteger generation;
@property(nonatomic) NSUInteger leaseGeneration;
- (void)revoke;
- (BOOL)hasCall;
- (BOOL)matches;
- (BOOL)begin:(NSError **)error;
- (void)finish;
- (void)abandon;
@end
@implementation AxsCallRecorderPlaybackSession
- (instancetype)init {
    if ((self=[super init])) {
        _cellular=[CTCallCenter new];_calls=[CXCallObserver new];
        [_calls setDelegate:self queue:dispatch_get_main_queue()];
        __weak __typeof(self) weakSelf=self;
        _cellular.callEventHandler=^(CTCall *call){
            if ([call.callState isEqualToString:CTCallStateDisconnected]) return;
            AxsCallRecorderPlaybackSession *owner=weakSelf;
            [owner revoke]; // Thread-safe invalidation precedes the main-queue cleanup.
            dispatch_async(dispatch_get_main_queue(), ^{
                [owner abandon];if(owner.onCall)owner.onCall();
            });
        };
    }
    return self;
}
- (void)callObserver:(CXCallObserver *)observer callChanged:(CXCall *)call {
    if (call.hasEnded) return;
    [self abandon];if(self.onCall)self.onCall();
}
- (void)revoke { @synchronized(self) { self.generation=self.generation+1; } }
- (BOOL)hasCall {
    for (CXCall *call in self.calls.calls) if (!call.hasEnded) return YES;
    for (CTCall *call in self.cellular.currentCalls)
        if (![call.callState isEqualToString:CTCallStateDisconnected]) return YES;
    return NO;
}
- (BOOL)matches {
    AVAudioSession *session=AVAudioSession.sharedInstance;
    return self.owned && self.leaseGeneration==self.generation && [session.category isEqualToString:AVAudioSessionCategoryPlayback] &&
        [session.mode isEqualToString:AVAudioSessionModeDefault] && session.categoryOptions==0 &&
        session.routeSharingPolicy==AVAudioSessionRouteSharingPolicyDefault;
}
- (BOOL)begin:(NSError **)error {
    if (self.owned && ![self matches]) { [self abandon];return NO; }
    if ([self hasCall]) {
        if(error)*error=[NSError errorWithDomain:@"com.axs.callrecorder.playback" code:1
            userInfo:@{NSLocalizedDescriptionKey:@"通话期间不能回放录音，请挂断后重试。"}];
        return NO;
    }
    if (self.owned) return YES;
    AVAudioSession *session=AVAudioSession.sharedInstance;
    self.savedCategory=session.category;self.savedMode=session.mode;
    self.savedOptions=session.categoryOptions;self.savedPolicy=session.routeSharingPolicy;
    [self revoke];NSUInteger ticket=self.generation;self.leaseGeneration=ticket;
    self.owned=YES;self.acquiring=YES;
    BOOL configured=[session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault
        routeSharingPolicy:AVAudioSessionRouteSharingPolicyDefault options:0 error:error];
    if (ticket!=self.generation) return NO;
    if (!configured || ![self matches] || [self hasCall]) { [self abandon];return NO; }
    BOOL activated=[session setActive:YES error:error];
    if (ticket!=self.generation) return NO;
    self.acquiring=NO;
    if ([self hasCall] || ![self matches]) { [self abandon];return NO; }
    if (!activated) { [self finish];return NO; }
    return YES;
}
- (void)abandon {
    [self revoke];self.owned=NO;self.acquiring=NO;self.releasing=NO;
    self.savedCategory=nil;self.savedMode=nil;
}
- (void)finish {
    if (!self.owned) return;
    // Cancellation during an acquiring setter must not reactivate or restore.
    if (self.acquiring || ![self matches] || [self hasCall]) { [self abandon];return; }
    AVAudioSession *session=AVAudioSession.sharedInstance;
    NSString *category=self.savedCategory,*mode=self.savedMode;
    AVAudioSessionCategoryOptions options=self.savedOptions;
    AVAudioSessionRouteSharingPolicy policy=self.savedPolicy;
    NSUInteger ticket=self.generation;self.releasing=YES;
    NSError *error=nil;
    BOOL deactivated=[session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&error];
    if(error) NSLog(@"[AxsCallRecorderPlayback] deactivate code=%ld",(long)error.code);
    BOOL restore=deactivated && ticket==self.generation && [self matches] && ![self hasCall];
    if (restore && category && mode) {
        [session setCategory:category mode:mode routeSharingPolicy:policy options:options error:&error];
        if(error)NSLog(@"[AxsCallRecorderPlayback] restore code=%ld",(long)error.code);
    }
    [self abandon];
}
@end
