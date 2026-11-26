#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreTelephony/CTCallCenter.h>
#import <CoreTelephony/CTCall.h>
#import <AVFoundation/AVFoundation.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <signal.h>
#import <spawn.h>
#import <stdlib.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <unistd.h>
#import "AxsCallRecorderPaths.h"
#import "AxsCallRecorderPreferences.h"
#import "AxsCallRecorderSwitches.h"
#import "AxsCallRecorderControl.h"
#import "AxsCallRecorderNamingContext.h"

static int AxsCallRecorderWriteControl(NSString *readyPath, BOOL aborting) {
    NSString *path = [readyPath.stringByDeletingPathExtension stringByAppendingPathExtension:@"control"];
    int directory = open(path.stringByDeletingLastPathComponent.fileSystemRepresentation, O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if (directory < 0) return errno;
    NSString *temporary = [path.lastPathComponent stringByAppendingFormat:@".%@", NSUUID.UUID.UUIDString];
    int code = axs_control_write(directory, path.lastPathComponent.fileSystemRepresentation, temporary.fileSystemRepresentation, aborting ? AxsControlAbort : AxsControlNormal);
    close(directory); return code;
}

// One independent dual-tap realtime PCM -> LAME worker. No CAF/mixer pipeline.

typedef void (*AxsCallRecorderCTCallback)(CFNotificationCenterRef, void *, CFStringRef, const void *, CFDictionaryRef);
typedef CFNotificationCenterRef (*AxsCallRecorderCTGetDefault)(void);
typedef void (*AxsCallRecorderCTAddObserver)(CFNotificationCenterRef, const void *, AxsCallRecorderCTCallback,
                                               CFStringRef, const void *, CFNotificationSuspensionBehavior);

// Deprecated public cellular API is retained only as a second event source on
// supported iOS 15/16 devices; this deliberately does not enable VoIP capture.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static void AxsCallRecorderRecordLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void AxsCallRecorderRecordLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"%@ %@", @"[AxsCallRecorder:Record]", message);
    @synchronized (NSFileManager.class) {
        NSString *directory = [axs_callrecorder_recordingDirectory() stringByAppendingPathComponent:@"Diagnostics"];
        NSFileManager *manager = NSFileManager.defaultManager;
        if (![manager createDirectoryAtPath:directory withIntermediateDirectories:YES
                                attributes:@{NSFilePosixPermissions: @0700} error:NULL]) return;
        NSString *path = [directory stringByAppendingPathComponent:@"AxsCallRecorder-recording.log"];
        NSDictionary *attributes = [manager attributesOfItemAtPath:path error:NULL];
        if ([attributes[NSFileSize] unsignedLongLongValue] > 65536) {
            NSString *previous = [path stringByAppendingString:@".previous"];
            [manager removeItemAtPath:previous error:NULL];
            [manager moveItemAtPath:path toPath:previous error:NULL];
        }
        if (![manager fileExistsAtPath:path]) [manager createFileAtPath:path contents:nil attributes:@{NSFilePosixPermissions: @0600}];
        NSFileHandle *file = [NSFileHandle fileHandleForWritingAtPath:path];
        @try {
            [file seekToEndOfFile];
            NSString *line = [NSString stringWithFormat:@"%.3f %@\n", NSDate.date.timeIntervalSince1970, message];
            [file writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [file closeFile];
        } @catch (__unused NSException *exception) { [file closeFile]; }
    }
}

extern char **environ;
static NSString * const AxsCallRecorderRecordingStateChanged = @"com.axs.callrecorder.call-recording-state";
static CFStringRef AxsCallRecorderCallStatusNotification;
static CFStringRef AxsCallRecorderCallIdentificationNotification;

@interface AxsCallRecorderRecordingIndicator : NSObject
@property(nonatomic, strong) UIWindow *axs_callrecorder_window;
@property(nonatomic, strong) UILabel *axs_callrecorder_label;
@property(nonatomic, strong) NSTimer *axs_callrecorder_hideTimer;
@property(nonatomic) NSUInteger axs_callrecorder_textVersion;
- (void)axs_callrecorder_showRecording;
- (void)axs_callrecorder_showSaved;
- (void)axs_callrecorder_showFailure:(NSString *)reason;
@end

@implementation AxsCallRecorderRecordingIndicator

- (void)axs_callrecorder_ensureWindow {
    if (self.axs_callrecorder_window) return;
    CGRect screen = UIScreen.mainScreen.bounds;
    CGFloat width = MIN(142.0, MAX(116.0, screen.size.width - 24.0));
    CGRect frame = CGRectMake(screen.size.width - width - 8.0, 5.0, width, 30.0);
    UIWindowScene *targetScene = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] && scene.activationState == UISceneActivationStateForegroundActive) {
            targetScene = (UIWindowScene *)scene;
            break;
        }
    }
    UIWindow *window = targetScene ? [[UIWindow alloc] initWithWindowScene:targetScene] : [[UIWindow alloc] initWithFrame:frame];
    window.frame = frame;
    window.windowLevel = UIWindowLevelStatusBar + 2.0;
    window.backgroundColor = [UIColor clearColor];
    window.userInteractionEnabled = NO;
    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = [UIColor clearColor];
    window.rootViewController = controller;
    UILabel *label = [[UILabel alloc] initWithFrame:window.bounds];
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont boldSystemFontOfSize:12.0];
    label.textColor = UIColor.whiteColor;
    label.layer.cornerRadius = 9.0;
    label.layer.masksToBounds = YES;
    [controller.view addSubview:label];
    self.axs_callrecorder_window = window;
    self.axs_callrecorder_label = label;
}

- (void)axs_callrecorder_showText:(NSString *)text color:(UIColor *)color hideAfter:(NSTimeInterval)delay {
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf axs_callrecorder_showText:text color:color hideAfter:delay]; });
        return;
    }
    [self.axs_callrecorder_hideTimer invalidate];
    [self axs_callrecorder_ensureWindow];
    NSUInteger textVersion = ++self.axs_callrecorder_textVersion;
    [self.axs_callrecorder_window.layer removeAllAnimations];
    self.axs_callrecorder_label.text = text;
    self.axs_callrecorder_label.backgroundColor = color;
    self.axs_callrecorder_window.hidden = NO;
    self.axs_callrecorder_window.alpha = 1.0;
    if (delay > 0.0) {
        __weak typeof(self) weakSelf = self;
        self.axs_callrecorder_hideTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(__unused NSTimer *timer) {
            if (weakSelf.axs_callrecorder_textVersion != textVersion) return;
            [UIView animateWithDuration:0.25 animations:^{ weakSelf.axs_callrecorder_window.alpha = 0.0; }
                             completion:^(__unused BOOL finished) {
                if (weakSelf.axs_callrecorder_textVersion == textVersion) weakSelf.axs_callrecorder_window.hidden = YES;
            }];
        }];
    }
}

- (void)axs_callrecorder_showRecording {
    [self axs_callrecorder_showText:@"● 录音中" color:[UIColor colorWithRed:0.78 green:0.08 blue:0.08 alpha:0.94] hideAfter:0.0];
}
- (void)axs_callrecorder_showSaved {
    [self axs_callrecorder_showText:@"录音已保存" color:[UIColor colorWithRed:0.10 green:0.48 blue:0.20 alpha:0.94] hideAfter:2.5];
}
- (void)axs_callrecorder_showFailure:(NSString *)reason {
    NSString *text = reason.length ? [NSString stringWithFormat:@"录音失败：%@", reason] : @"录音失败";
    [self axs_callrecorder_showText:text color:[UIColor colorWithRed:0.72 green:0.30 blue:0.04 alpha:0.94] hideAfter:3.0];
}
@end

// Signal and waitpid share one lock, so a reaped PID can never be signalled
// after the kernel has recycled it. Escalation runs even after UI state clears.
@interface AxsCallRecorderRecordingWorker : NSObject
@property(nonatomic) pid_t axs_callrecorder_pid;
@property(nonatomic, copy) NSString *axs_callrecorder_readyPath;
@property(nonatomic) BOOL axs_callrecorder_stopSent;
@property(nonatomic) BOOL axs_callrecorder_abortRequested;
@property(nonatomic) NSTimeInterval axs_callrecorder_stopTime;
- (void)axs_callrecorder_requestStop;
- (void)axs_callrecorder_requestAbort;
- (int)axs_callrecorder_wait:(pid_t *)result;
@end
@implementation AxsCallRecorderRecordingWorker
- (void)axs_callrecorder_requestStop {
    @synchronized (self) {
        if (self.axs_callrecorder_pid <= 0 || self.axs_callrecorder_stopTime > 0) return;
        self.axs_callrecorder_stopTime = NSProcessInfo.processInfo.systemUptime;
        int code=AxsCallRecorderWriteControl(self.axs_callrecorder_readyPath, NO);
        self.axs_callrecorder_stopSent=code==0;
        BOOL ready=[NSFileManager.defaultManager fileExistsAtPath:self.axs_callrecorder_readyPath];
        AxsCallRecorderRecordLog(@"normal-stop control errno=%d ready=%d",code,ready);
        // SIGINT is fallback only; a successful file handshake does not depend on signal disposition.
        if(code && ready){errno=0;int rc=kill(self.axs_callrecorder_pid,SIGINT);int e=rc?errno:0;AxsCallRecorderRecordLog(@"stop fallback SIGINT rc=%d errno=%d",rc,e);}
    }
}
- (void)axs_callrecorder_requestAbort {
    @synchronized(self) {
        if(self.axs_callrecorder_pid<=0)return;
        self.axs_callrecorder_stopTime=NSProcessInfo.processInfo.systemUptime;
        self.axs_callrecorder_abortRequested=YES;
        int code=AxsCallRecorderWriteControl(self.axs_callrecorder_readyPath, YES);
        self.axs_callrecorder_stopSent=code==0;
        errno=0;int rc=kill(self.axs_callrecorder_pid,SIGTERM);int e=rc?errno:0;
        AxsCallRecorderRecordLog(@"abort control errno=%d SIGTERM rc=%d errno=%d",code,rc,e);
    }
}
- (int)axs_callrecorder_wait:(pid_t *)result {
    int status = 0;
    BOOL sentTerm = NO, sentKill = NO;
    for (;;) {
        @synchronized (self) {
            pid_t pid = self.axs_callrecorder_pid;
            pid_t value = waitpid(pid, &status, WNOHANG);
            if (value == pid || (value < 0 && errno != EINTR)) {
                self.axs_callrecorder_pid = 0;
                if (result) *result = value;
                return status;
            }
            NSTimeInterval age = self.axs_callrecorder_stopTime > 0 ? NSProcessInfo.processInfo.systemUptime - self.axs_callrecorder_stopTime : 0;
            if(self.axs_callrecorder_stopTime>0 && !self.axs_callrecorder_stopSent){
                int code=AxsCallRecorderWriteControl(self.axs_callrecorder_readyPath,self.axs_callrecorder_abortRequested);
                self.axs_callrecorder_stopSent=code==0;
            }
            if (age > 60.0 && !sentTerm) { self.axs_callrecorder_abortRequested=YES;self.axs_callrecorder_stopSent=AxsCallRecorderWriteControl(self.axs_callrecorder_readyPath,YES)==0;errno=0;int rc=kill(pid,SIGTERM);AxsCallRecorderRecordLog(@"escalate SIGTERM rc=%d errno=%d",rc,rc?errno:0);sentTerm=YES; }
            if (age > 65.0 && !sentKill) { errno=0;int rc=kill(pid,SIGKILL);AxsCallRecorderRecordLog(@"escalate SIGKILL rc=%d errno=%d",rc,rc?errno:0);sentKill=YES; }
        }
        usleep(100000);
    }
}
@end

@interface AxsCallRecorderCallRecorder : NSObject {
@public
    dispatch_queue_t _axs_callrecorder_queue;
    AxsCallRecorderRecordingWorker *_axs_callrecorder_worker;
    NSString *_axs_callrecorder_outputPath;
    NSString *_axs_callrecorder_statusPath;
    NSUInteger _axs_callrecorder_generation;
    BOOL _axs_callrecorder_active, _axs_callrecorder_finishing, _axs_callrecorder_failed;
    NSTimeInterval _axs_callrecorder_startedAt;
    AxsCallRecorderRecordingIndicator *_axs_callrecorder_indicator;
    CTCallCenter *_axs_callrecorder_cellularCenter;
    AxsCallRecorderNamingContext *_axs_callrecorder_namingContext;
}
+ (instancetype)axs_callrecorder_shared;
- (void)axs_callrecorder_installTelephonyObserver;
- (void)axs_callrecorder_handleCallStatus:(int)status;
- (void)axs_callrecorder_stopLockedWithReason:(NSString *)reason;
@end

static void AxsCallRecorderCallNotification(CFNotificationCenterRef center, void *observer,
                                             CFStringRef name, const void *object, CFDictionaryRef userInfo);

static NSString *AxsCallRecorderResolveHelper(NSString *name) {
    NSString *path = axs_callrecorder_resourcePath([@"/usr/local/bin/" stringByAppendingString:name]);
    if (path.length && access(path.fileSystemRepresentation, X_OK) == 0) return path;
    return nil;
}

static BOOL AxsCallRecorderSpawn(NSString *path, NSArray<NSString *> *arguments, pid_t *pidOut, int *errorOut) {
    if (!path.length || !pidOut || arguments.count == 0) {
        if (errorOut) *errorOut = EINVAL;
        return NO;
    }
    NSMutableArray<NSString *> *argvStrings = [NSMutableArray arrayWithObject:path];
    [argvStrings addObjectsFromArray:arguments];
    char **argv = (char **)calloc(argvStrings.count + 1, sizeof(char *));
    if (!argv) {
        if (errorOut) *errorOut = ENOMEM;
        return NO;
    }
    for (NSUInteger i = 0; i < argvStrings.count; i++) argv[i] = (char *)argvStrings[i].fileSystemRepresentation;
    pid_t pid = 0;
    // Match the original coordinator: do not inherit SpringBoard's injection
    // environment into the entitled standalone audio worker.
    posix_spawn_file_actions_t actions;
    int actionError = posix_spawn_file_actions_init(&actions);
    BOOL actionsInitialized = actionError == 0;
    NSString *diagnostics = [axs_callrecorder_recordingDirectory() stringByAppendingPathComponent:@"Diagnostics"];
    [NSFileManager.defaultManager createDirectoryAtPath:diagnostics withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:NULL];
    NSString *log = [diagnostics stringByAppendingPathComponent:@"AxsCallRecorder-helpers.log"];
    int logFD = open(log.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (!actionError && logFD >= 0) actionError = posix_spawn_file_actions_adddup2(&actions, logFD, STDERR_FILENO);
    int error = actionError ? actionError : posix_spawn(&pid, path.fileSystemRepresentation, &actions, NULL, argv, NULL);
    if (actionsInitialized) posix_spawn_file_actions_destroy(&actions);
    if (logFD >= 0) close(logFD);
    free(argv);
    if (errorOut) *errorOut = error;
    if (error != 0) return NO;
    *pidOut = pid;
    return YES;
}

@implementation AxsCallRecorderCallRecorder

+ (instancetype)axs_callrecorder_shared {
    static AxsCallRecorderCallRecorder *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [self new]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _axs_callrecorder_queue = dispatch_queue_create("com.axs.callrecorder.call-recording", DISPATCH_QUEUE_SERIAL);
        _axs_callrecorder_indicator = [AxsCallRecorderRecordingIndicator new];
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(axs_callrecorder_preferencesChanged:)
            name:AxsCallRecorderPreferencesChanged object:nil];
    }
    return self;
}

- (void)axs_callrecorder_preferencesChanged:(NSNotification *)notification {
    dispatch_async(_axs_callrecorder_queue, ^{
        if (!AxsCallRecorderOn(@"callRecordingEnabled") && self->_axs_callrecorder_active)
            [self axs_callrecorder_stopLockedWithReason:@"设置已关闭"];
    });
}

- (void)axs_callrecorder_installTelephonyObserver {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        _axs_callrecorder_cellularCenter = [CTCallCenter new];
        __weak typeof(self) weakSelf = self;
        _axs_callrecorder_cellularCenter.callEventHandler = ^(CTCall *call) {
            AxsCallRecorderCallRecorder *recorder = weakSelf;
            if (!recorder) return;
            NSString *state = [call.callState copy];
            NSString *namingID = [call.callID copy];
            BOOL namingMultiple = recorder->_axs_callrecorder_cellularCenter.currentCalls.count > 1;
            dispatch_async(recorder->_axs_callrecorder_queue, ^{
                [recorder->_axs_callrecorder_namingContext axs_callrecorder_observeID:namingID state:state multiple:namingMultiple];
                [recorder->_axs_callrecorder_namingContext axs_callrecorder_sample:recorder->_axs_callrecorder_cellularCenter];
            });
            // No callID, phone number, address or contact details are logged.
            BOOL connected = [state isEqualToString:CTCallStateConnected];
            BOOL ended = [state isEqualToString:CTCallStateDisconnected];
            AxsCallRecorderRecordLog(@"cellular event connected=%d ended=%d", connected, ended);
            if (connected) [recorder axs_callrecorder_handleCallStatus:1];
            else if (ended) {
                BOOL otherConnected = NO;
                for (CTCall *current in recorder->_axs_callrecorder_cellularCenter.currentCalls) {
                    if ([current.callState isEqualToString:CTCallStateConnected]) { otherConnected = YES; break; }
                }
                if (!otherConnected) [recorder axs_callrecorder_handleCallStatus:5];
            }
        };
        AxsCallRecorderRecordLog(@"module loaded; cellular fallback installed; enabled=%d", AxsCallRecorderOn(@"callRecordingEnabled"));
        void *handle = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_LAZY | RTLD_LOCAL);
        AxsCallRecorderCTGetDefault getDefault = handle ? (AxsCallRecorderCTGetDefault)dlsym(handle, "CTTelephonyCenterGetDefault") : NULL;
        AxsCallRecorderCTAddObserver addObserver = handle ? (AxsCallRecorderCTAddObserver)dlsym(handle, "CTTelephonyCenterAddObserver") : NULL;
        CFStringRef *statusName = handle ? (CFStringRef *)dlsym(handle, "kCTCallStatusChangeNotification") : NULL;
        CFStringRef *identificationName = handle ? (CFStringRef *)dlsym(handle, "kCTCallIdentificationChangeNotification") : NULL;
        AxsCallRecorderCallStatusNotification = statusName ? *statusName : NULL;
        AxsCallRecorderCallIdentificationNotification = identificationName ? *identificationName : NULL;
        if (!getDefault || !addObserver || !AxsCallRecorderCallStatusNotification) {
            AxsCallRecorderRecordLog(@"CoreTelephony observer unavailable");
            return;
        }
        CFNotificationCenterRef center = getDefault();
        addObserver(center, NULL, (AxsCallRecorderCTCallback)AxsCallRecorderCallNotification,
                    AxsCallRecorderCallStatusNotification, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        if (AxsCallRecorderCallIdentificationNotification)
            addObserver(center, NULL, (AxsCallRecorderCTCallback)AxsCallRecorderCallNotification,
                        AxsCallRecorderCallIdentificationNotification, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        AxsCallRecorderRecordLog(@"CoreTelephony observer installed");
    });
}

- (void)axs_callrecorder_handleCallStatus:(int)status {
    AxsCallRecorderRecordLog(@"telephony status=%d", status);
    dispatch_async(_axs_callrecorder_queue, ^{
        if (status == 1) {
            [self axs_callrecorder_startLocked];
            [self->_axs_callrecorder_namingContext axs_callrecorder_sample:self->_axs_callrecorder_cellularCenter];
        } else if (status == 2 || status == 5) {
            // A rejected second call must not stop an already connected call.
            for (CTCall *current in self->_axs_callrecorder_cellularCenter.currentCalls) {
                if ([current.callState isEqualToString:CTCallStateConnected]) {
                    AxsCallRecorderRecordLog(@"end deferred: cellular call still connected");
                    return;
                }
            }
            [self axs_callrecorder_stopLockedWithReason:nil];
        }
    });
}

- (void)axs_callrecorder_probeGeneration:(NSUInteger)generation {
    if (generation != _axs_callrecorder_generation || !_axs_callrecorder_active) return;
    [_axs_callrecorder_namingContext axs_callrecorder_sample:_axs_callrecorder_cellularCenter];
    NSDictionary *attributes=[NSFileManager.defaultManager attributesOfItemAtPath:_axs_callrecorder_statusPath error:NULL];
    NSString *value=[NSString stringWithContentsOfFile:_axs_callrecorder_statusPath encoding:NSUTF8StringEncoding error:NULL];
    BOOL progress=value.longLongValue>0;
    NSTimeInterval now=NSDate.date.timeIntervalSince1970;
    NSDate *date=attributes[NSFileModificationDate];
    if (progress && date && now-date.timeIntervalSince1970<5.) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self->_axs_callrecorder_indicator axs_callrecorder_showRecording]; });
    } else if (now-_axs_callrecorder_startedAt>6.) {
        _axs_callrecorder_failed=YES;
        AxsCallRecorderRecordLog(@"realtime helper has no recent paired PCM progress; aborting");
        [_axs_callrecorder_worker axs_callrecorder_requestAbort];
        _axs_callrecorder_active=NO;_axs_callrecorder_finishing=YES;
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),_axs_callrecorder_queue, ^{ [self axs_callrecorder_probeGeneration:generation]; });
}
- (void)axs_callrecorder_startLocked {
    if (_axs_callrecorder_active || _axs_callrecorder_finishing || !AxsCallRecorderOn(@"callRecordingEnabled")) return;
    NSString *helper=AxsCallRecorderResolveHelper(@"AxsCallRecorderRealtime");
    NSString *directory=axs_callrecorder_recordingDirectory();
    if (!helper || ![NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:NULL]) {
        AxsCallRecorderRecordLog(@"realtime helper unavailable or data directory unwritable");
        dispatch_async(dispatch_get_main_queue(), ^{ [self->_axs_callrecorder_indicator axs_callrecorder_showFailure:@"组件或目录不可用"]; });return;
    }
    NSString *name=[NSString stringWithFormat:@"AxsSpringTwelve-%@.mp3",NSUUID.UUID.UUIDString];
    NSString *output=[directory stringByAppendingPathComponent:name];
    _axs_callrecorder_outputPath=output;
    _axs_callrecorder_statusPath=[[directory stringByAppendingPathComponent:@"Diagnostics"] stringByAppendingPathComponent:[name stringByAppendingString:@".status"]];
    pid_t pid=0;int error=0;
    if (!AxsCallRecorderSpawn(helper,@[output],&pid,&error)) {
        AxsCallRecorderRecordLog(@"realtime spawn failed errno=%d",error);
        dispatch_async(dispatch_get_main_queue(), ^{ [self->_axs_callrecorder_indicator axs_callrecorder_showFailure:@"无法启动采集"]; });return;
    }
    AxsCallRecorderRecordingWorker *worker=[AxsCallRecorderRecordingWorker new];worker.axs_callrecorder_pid=pid;
    worker.axs_callrecorder_readyPath=[[directory stringByAppendingPathComponent:@"Diagnostics"] stringByAppendingPathComponent:[name stringByAppendingString:@".ready"]];
    _axs_callrecorder_worker=worker;_axs_callrecorder_active=YES;_axs_callrecorder_failed=NO;
    _axs_callrecorder_startedAt=NSDate.date.timeIntervalSince1970;
    NSDate *recordingDate=[NSDate dateWithTimeIntervalSince1970:_axs_callrecorder_startedAt];
    AxsCallRecorderNamingContext *namingContext=[AxsCallRecorderNamingContext new];
    _axs_callrecorder_namingContext=namingContext;
    [namingContext axs_callrecorder_sample:_axs_callrecorder_cellularCenter];
    NSUInteger generation=++_axs_callrecorder_generation;
    dispatch_async(dispatch_get_main_queue(), ^{ [self->_axs_callrecorder_indicator axs_callrecorder_showText:@"正在启动实时录音" color:[UIColor colorWithWhite:.12 alpha:.94] hideAfter:0.]; });
    [self axs_callrecorder_probeGeneration:generation];
    AxsCallRecorderRecordLog(@"one realtime helper spawned pid=%d",pid);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        pid_t waited=0;int status=[worker axs_callrecorder_wait:&waited];
        dispatch_async(self->_axs_callrecorder_queue, ^{
            if (generation!=self->_axs_callrecorder_generation) return;
            BOOL stoppedNormally=!self->_axs_callrecorder_active && !self->_axs_callrecorder_failed;
            BOOL valid=stoppedNormally && waited==pid && WIFEXITED(status) && WEXITSTATUS(status)==0;
            struct stat info={};valid=valid && lstat(output.fileSystemRepresentation,&info)==0 && S_ISREG(info.st_mode) && info.st_size>0;
            if(valid){AVAudioFile *audio=[[AVAudioFile alloc]initForReading:[NSURL fileURLWithPath:output] error:NULL];valid=audio&&audio.length>0;}
            AxsCallRecorderRecordLog(@"realtime waited=%d exit=%d signal=%d valid=%d",waited,WIFEXITED(status)?WEXITSTATUS(status):-1,WIFSIGNALED(status)?WTERMSIG(status):0,valid);
            NSDictionary *naming=[namingContext axs_callrecorder_finish];
            if(valid) {
                @try {
                    self->_axs_callrecorder_outputPath=AxsCallRecorderPublishReadableRecording(output,naming[@"number"],naming[@"contact"],recordingDate);
                } @catch (__unused NSException *namingException) {
                    // Name enrichment must never turn a valid recording into a failure.
                    AxsCallRecorderRecordLog(@"readable naming unavailable; original recording retained");
                }
            }
            self->_axs_callrecorder_namingContext=nil;
            self->_axs_callrecorder_worker=nil;self->_axs_callrecorder_active=NO;self->_axs_callrecorder_finishing=NO;
            dispatch_async(dispatch_get_main_queue(), ^{
                if(valid){[self->_axs_callrecorder_indicator axs_callrecorder_showSaved];[[NSNotificationCenter defaultCenter]postNotificationName:AxsCallRecorderRecordingStateChanged object:nil];}
                else [self->_axs_callrecorder_indicator axs_callrecorder_showFailure:@"实时采集未完成，请查诊断"];
            });
        });
    });
}
- (void)axs_callrecorder_stopLockedWithReason:(NSString *)reason {
    if (!_axs_callrecorder_active) return;
    _axs_callrecorder_active=NO;_axs_callrecorder_finishing=YES;
    [_axs_callrecorder_namingContext axs_callrecorder_finish];
    [_axs_callrecorder_worker axs_callrecorder_requestStop];
    AxsCallRecorderRecordLog(@"normal-stop control finalize requested %@",reason?:@"");
    dispatch_async(dispatch_get_main_queue(), ^{ [self->_axs_callrecorder_indicator axs_callrecorder_showText:@"正在完成MP3" color:[UIColor colorWithWhite:.12 alpha:.94] hideAfter:0.]; });
}

@end

static void AxsCallRecorderCallNotification(CFNotificationCenterRef center, void *observer,
                                             CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    if (!userInfo || !AxsCallRecorderCallStatusNotification ||
        !CFEqual(name, AxsCallRecorderCallStatusNotification)) return;
    CFTypeRef value = CFDictionaryGetValue(userInfo, CFSTR("kCTCallStatus"));
    if (!value) return;
    int status = [(__bridge id)value intValue];
    [[AxsCallRecorderCallRecorder axs_callrecorder_shared] axs_callrecorder_handleCallStatus:status];
}

%ctor {
    @autoreleasepool {
        if ([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"])
            dispatch_async(dispatch_get_main_queue(), ^{
                [[AxsCallRecorderCallRecorder axs_callrecorder_shared] axs_callrecorder_installTelephonyObserver];
            });
    }
}
#pragma clang diagnostic pop
