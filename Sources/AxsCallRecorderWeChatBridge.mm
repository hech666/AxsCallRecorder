#import "AxsCallRecorderWeChatBridge.h"
#import "AxsCallRecorderPreferences.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach/mach_time.h>
#import <notify.h>
#include <dlfcn.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <limits.h>
#include <math.h>
#include <errno.h>

static NSString * const AxsCallRecorderWeChatBundle = @"com.tencent.xin";
static const char *AxsCallRecorderWeChatFile = "com.axs.callrecorder.wechat-request.plist";
static const char *AxsCallRecorderWeChatHint = "com.axs.callrecorder.wechat-request";
static const size_t AxsCallRecorderWeChatLimit = 4096;
static const double AxsCallRecorderWeChatTTL = 6.0;

static double AxsCallRecorderWeChatNow(void) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&timebase); });
    return (double)mach_continuous_time() * timebase.numer / timebase.denom / 1e9;
}
static uint64_t AxsCallRecorderWeChatBoot(void) {
    struct timeval boot = {};
    size_t size = sizeof(boot);
    return sysctlbyname("kern.boottime", &boot, &size, NULL, 0) == 0 &&
        size == sizeof(boot) && boot.tv_sec > 0 ? (uint64_t)boot.tv_sec : 0;
}
static BOOL AxsCallRecorderWeChatEnabled(void) {
    // No assumed YES defaults: unreadable/absent/malformed snapshots fail OFF.
    @try {
        id value = axs_callrecorder_readPreferences()[@"wechatCallRecordingEnabled"];
        return [value isKindOfClass:NSNumber.class] &&
            CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() && [value boolValue];
    } @catch (__unused NSException *e) { return NO; }
}
static BOOL AxsCallRecorderWeChatInteger(id value, uint64_t min, uint64_t max) {
    if (![value isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
    const char *type = [value objCType];
    if (!type || !strchr("cCsSiIlLqQ", type[0]) || type[1]) return NO;
    if (strchr("csilq", type[0]) && [value longLongValue] < 0) return NO;
    uint64_t n = [value unsignedLongLongValue];
    return n >= min && n <= max;
}
static BOOL AxsCallRecorderWeChatTime(id value, double *result) {
    if (![value isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
    *result = [value doubleValue];
    return isfinite(*result) && *result > 0;
}
static BOOL AxsCallRecorderWeChatBoolean(id value) {
    return [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}
static BOOL AxsCallRecorderWeChatUUID(id generation) {
    if (![generation isKindOfClass:NSString.class] || [generation length] != 36) return NO;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:generation];
    return uuid && [uuid.UUIDString isEqualToString:generation];
}
NSDictionary *axs_callrecorder_wechatParseRequest(NSData *data, NSTimeInterval now, uint64_t boot) {
    if (![data isKindOfClass:NSData.class] || !data.length || data.length > AxsCallRecorderWeChatLimit ||
        !isfinite(now) || now <= 0 || !boot) return nil;
    @try {
        id record = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable
                                                             format:NULL error:NULL];
        if (![record isKindOfClass:NSDictionary.class] || [record count] != 11) return nil;
        NSArray *keys = @[@"version", @"generation", @"sequence", @"pid", @"boot", @"began", @"heartbeat", @"state", @"video", @"incoming", @"finishReason"];
        for (id key in keys) if (!record[key]) return nil;
        if (!AxsCallRecorderWeChatBoolean(record[@"video"]) || !AxsCallRecorderWeChatBoolean(record[@"incoming"]) ||
            !AxsCallRecorderWeChatInteger(record[@"finishReason"], 0, AxsCallRecorderWeChatFinishStopped)) return nil;
        if (!AxsCallRecorderWeChatInteger(record[@"version"], 2, 2) ||
            !AxsCallRecorderWeChatInteger(record[@"boot"], boot, boot) ||
            !AxsCallRecorderWeChatInteger(record[@"sequence"], 1, INT64_MAX) ||
            !AxsCallRecorderWeChatInteger(record[@"pid"], 2, INT_MAX)) return nil;
        id generation = record[@"generation"], state = record[@"state"];
        if (!AxsCallRecorderWeChatUUID(generation)) return nil;
        if (![state isKindOfClass:NSString.class] ||
            (![(NSString *)state isEqualToString:@"active"] && ![(NSString *)state isEqualToString:@"end"])) return nil;
        if ([(NSString *)state isEqualToString:@"active"] && [record[@"finishReason"] unsignedIntegerValue] != AxsCallRecorderWeChatFinishNormal) return nil;
        double began, heartbeat;
        if (!AxsCallRecorderWeChatTime(record[@"began"], &began) ||
            !AxsCallRecorderWeChatTime(record[@"heartbeat"], &heartbeat) ||
            began > heartbeat || heartbeat > now || now - heartbeat > AxsCallRecorderWeChatTTL) return nil;
        return [record copy];
    } @catch (__unused NSException *e) { return nil; }
}

// Resolve only trusted roots; walk canonical components with O_NOFOLLOW. Child
// Library/Caches are never realpath-resolved: symlink parents fail closed.
static NSString *AxsCallRecorderWeChatCanonical(NSString *path) {
    char out[PATH_MAX];
    return path.length && realpath(path.fileSystemRepresentation, out) ?
        [[NSFileManager defaultManager] stringWithFileSystemRepresentation:out length:strlen(out)] : nil;
}
static int AxsCallRecorderWeChatOpenRoot(NSString *root) {
    if (!root.isAbsolutePath) return -1;
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    for (NSString *part in root.pathComponents) {
        if ([part isEqualToString:@"/"]) continue;
        if (!part.length || [part isEqualToString:@"."] || [part isEqualToString:@".."]) { if (fd >= 0) close(fd); return -1; }
        int next = fd < 0 ? -1 : openat(fd, part.fileSystemRepresentation,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (fd >= 0) close(fd);
        fd = next;
        if (fd < 0) return -1;
    }
    return fd;
}
static BOOL AxsCallRecorderWeChatDirectoryOK(int fd) {
    struct stat st;
    return fd >= 0 && !fstat(fd, &st) && S_ISDIR(st.st_mode) &&
        st.st_uid == 501 && !(st.st_mode & 0022);
}
static int AxsCallRecorderWeChatCaches(NSString *root) {
    int fd = AxsCallRecorderWeChatOpenRoot(root);
    if (!AxsCallRecorderWeChatDirectoryOK(fd)) { if (fd >= 0) close(fd); return -1; }
    const char *parts[] = {"Library", "Caches"};
    for (const char *part : parts) {
        int next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        close(fd); fd = next;
        if (!AxsCallRecorderWeChatDirectoryOK(fd)) { if (fd >= 0) close(fd); return -1; }
    }
    return fd;
}
static BOOL AxsCallRecorderWeChatFileOK(const struct stat &st) {
    return S_ISREG(st.st_mode) && st.st_nlink == 1 && st.st_uid == 501 &&
        (st.st_mode & 07777) == 0600 && st.st_size > 0 && st.st_size <= (off_t)AxsCallRecorderWeChatLimit;
}
static NSData *AxsCallRecorderWeChatRead(int dir) {
    int fd = openat(dir, AxsCallRecorderWeChatFile, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return nil;
    struct stat before, after;
    uint8_t bytes[AxsCallRecorderWeChatLimit + 1]; size_t count = 0;
    BOOL ok = !fstat(fd, &before) && AxsCallRecorderWeChatFileOK(before);
    while (ok && count < sizeof(bytes)) {
        ssize_t n = read(fd, bytes + count, sizeof(bytes) - count);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) { ok = NO; break; }
        if (!n) break;
        count += (size_t)n;
    }
    ok = ok && !fstat(fd, &after) && AxsCallRecorderWeChatFileOK(after) &&
        count == (size_t)before.st_size && before.st_size == after.st_size &&
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
        before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
        before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec &&
        before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec;
    close(fd);
    return ok ? [NSData dataWithBytes:bytes length:count] : nil;
}
static BOOL AxsCallRecorderWeChatWrite(int dir, NSDictionary *record) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:record
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!data.length || data.length > AxsCallRecorderWeChatLimit) return NO;
    struct stat old;
    if (!fstatat(dir, AxsCallRecorderWeChatFile, &old, AT_SYMLINK_NOFOLLOW)) {
        if (!AxsCallRecorderWeChatFileOK(old)) return NO;
    } else if (errno != ENOENT) return NO;
    NSString *temp = [@".com.axs.callrecorder.wechat-" stringByAppendingString:NSUUID.UUID.UUIDString];
    int fd = openat(dir, temp.fileSystemRepresentation,
        O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return NO;
    BOOL ok = !fchmod(fd, 0600); size_t count = 0;
    while (ok && count < data.length) {
        ssize_t n = write(fd, (const uint8_t *)data.bytes + count, data.length - count);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { ok = NO; break; }
        count += (size_t)n;
    }
    if (ok && fsync(fd)) ok = NO;
    if (close(fd)) ok = NO;
    if (ok && renameat(dir, temp.fileSystemRepresentation, dir, AxsCallRecorderWeChatFile)) ok = NO;
    if (!ok) unlinkat(dir, temp.fileSystemRepresentation, 0);
    if (ok) notify_post(AxsCallRecorderWeChatHint);
    return ok;
}

// No private @interface/prototype guessing. Only object-returning 0/1-object
// argument methods with checked runtime encodings may pass through NSInvocation.
static id AxsCallRecorderWeChatInvoke(id target, SEL selector, id argument, BOOL hasArgument, BOOL classMethod) {
    if (!target) return nil;
    Method method = classMethod ? class_getClassMethod((Class)target, selector) :
        class_getInstanceMethod(object_getClass(target), selector);
    if (!method || method_getNumberOfArguments(method) != (hasArgument ? 3u : 2u)) return nil;
    char result[128] = {}, selfType[32] = {}, selectorType[32] = {}, arg[128] = {};
    method_getReturnType(method, result, sizeof(result));
    method_getArgumentType(method, 0, selfType, sizeof(selfType));
    method_getArgumentType(method, 1, selectorType, sizeof(selectorType));
    if (result[0] != '@' || result[1] == '?' || selfType[0] != '@' || selectorType[0] != ':') return nil;
    if (hasArgument) {
        method_getArgumentType(method, 2, arg, sizeof(arg));
        if (arg[0] != '@' || arg[1] == '?') return nil;
    }
    @try {
        NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
        if (signature.methodReturnLength != sizeof(id)) return nil;
        id invocationClass = NSClassFromString(@"NSInvocation");
        if (!invocationClass) return nil;
        id invocation = ((id (*)(id, SEL, id))objc_msgSend)(
            invocationClass, @selector(invocationWithMethodSignature:), signature);
        [invocation setTarget:target]; [invocation setSelector:selector];
        if (hasArgument) [invocation setArgument:&argument atIndex:2];
        [invocation invoke];
        __unsafe_unretained id value = nil; [invocation getReturnValue:&value];
        return value;
    } @catch (__unused NSException *e) { return nil; }
}
static NSDictionary *AxsCallRecorderWeChatLocate(void) {
    Class cls = NSClassFromString(@"LSApplicationProxy");
    id proxy = AxsCallRecorderWeChatInvoke(cls, NSSelectorFromString(@"applicationProxyForIdentifier:"),
        AxsCallRecorderWeChatBundle, YES, YES);
    id bundle = AxsCallRecorderWeChatInvoke(proxy, NSSelectorFromString(@"bundleURL"), nil, NO, NO);
    id container = AxsCallRecorderWeChatInvoke(proxy, NSSelectorFromString(@"dataContainerURL"), nil, NO, NO);
    if (![bundle isKindOfClass:NSURL.class] || ![container isKindOfClass:NSURL.class] ||
        ![bundle isFileURL] || ![container isFileURL]) return nil;
    NSString *root = AxsCallRecorderWeChatCanonical([container path]);
    NSString *bundlePath = AxsCallRecorderWeChatCanonical([bundle path]);
    NSBundle *app = bundlePath ? [NSBundle bundleWithPath:bundlePath] : nil;
    if (!root || ![app.bundleIdentifier isEqualToString:AxsCallRecorderWeChatBundle]) return nil;
    NSString *executable = AxsCallRecorderWeChatCanonical(app.executablePath);
    if (!executable || ![executable.stringByDeletingLastPathComponent isEqualToString:bundlePath]) return nil;
    return @{@"root": root, @"executable": executable};
}
static BOOL AxsCallRecorderWeChatAlive(pid_t pid, NSString *executable) {
    // Official libproc ABI; missing symbol or sandbox denial fails closed.
    typedef int (*AxsCallRecorderWeChatProcPath)(int, void *, uint32_t);
    static AxsCallRecorderWeChatProcPath procPath;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ procPath = (AxsCallRecorderWeChatProcPath)dlsym(RTLD_DEFAULT, "proc_pidpath"); });
    char path[4096] = {};
    if (pid < 2 || !procPath || procPath(pid, path, sizeof(path)) <= 0 || !memchr(path, 0, sizeof(path))) return NO;
    NSString *actual = AxsCallRecorderWeChatCanonical(@(path));
    return actual && [actual isEqualToString:executable];
}

@interface AxsCallRecorderWeChatBridgeState : NSObject {
@public
    dispatch_queue_t axs_queue, axs_delivery;
    dispatch_source_t axs_timer;
    AxsCallRecorderWeChatBridgeBrokerCallback axs_callback;
    NSDictionary *axs_writer, *axs_active;
    id axs_writerSeen;
    NSString *axs_highGeneration, *axs_expectedExecutable;
    double axs_highBegan, axs_lastProgress, axs_lastCheck;
    BOOL axs_writerEnding, axs_stopPending, axs_stopInFlight;
    AxsCallRecorderWeChatBridgeStopReason axs_reason;
    int axs_notification;
}
@end
@implementation AxsCallRecorderWeChatBridgeState
@end

static BOOL AxsCallRecorderWeChatIsWriter(void) {
    return getuid() == 501 && [NSBundle.mainBundle.bundleIdentifier isEqualToString:AxsCallRecorderWeChatBundle];
}
static BOOL AxsCallRecorderWeChatIsBroker(void) {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.springboard"];
}
static NSString *AxsCallRecorderWeChatWriterRoot(void) {
    if (!AxsCallRecorderWeChatIsWriter()) return nil;
    NSString *root = AxsCallRecorderWeChatCanonical(NSHomeDirectory());
    NSURL *cache = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    // Do not accept a redirected cache API result or any caller path.
    NSString *canonicalCache = AxsCallRecorderWeChatCanonical(cache.path);
    NSString *expected = [root stringByAppendingPathComponent:@"Library/Caches"];
    return root && [canonicalCache isEqualToString:expected] ? root : nil;
}
static BOOL AxsCallRecorderWeChatPublish(NSDictionary *record) {
    int dir = AxsCallRecorderWeChatCaches(AxsCallRecorderWeChatWriterRoot());
    if (dir < 0) return NO;
    BOOL ok = AxsCallRecorderWeChatWrite(dir, record);
    close(dir); return ok;
}
static void AxsCallRecorderWeChatWriterFinishReason(AxsCallRecorderWeChatBridgeState *s, AxsCallRecorderWeChatFinishReason reason) {
    if (!s->axs_writer) return;
    if (!s->axs_writerEnding) {
        NSMutableDictionary *record = [s->axs_writer mutableCopy];
        record[@"state"] = @"end";
        record[@"finishReason"] = @(reason);
        uint64_t seq = [record[@"sequence"] unsignedLongLongValue];
        if (seq == INT64_MAX) { s->axs_writer = nil; return; } // Broker watchdog still closes it.
        record[@"sequence"] = @(seq + 1);
        record[@"heartbeat"] = @(AxsCallRecorderWeChatNow());
        s->axs_writer = [record copy]; s->axs_writerEnding = YES;
    }
    // Retry identical terminal bytes. Never renew a cancelled session's clock.
    if (AxsCallRecorderWeChatPublish(s->axs_writer)) {
        s->axs_writer = nil; s->axs_writerEnding = NO;
    }
}
static void AxsCallRecorderWeChatWriterFinish(AxsCallRecorderWeChatBridgeState *s) {
    AxsCallRecorderWeChatWriterFinishReason(s, AxsCallRecorderWeChatFinishNormal);
}
static NSString *AxsCallRecorderWeChatWriterBegin(AxsCallRecorderWeChatBridgeState *s, NSString *generation, BOOL video, BOOL incoming) {
    if (!AxsCallRecorderWeChatUUID(generation) || s->axs_writer ||
        [s->axs_writerSeen containsObject:generation] || [s->axs_writerSeen count] >= 4096) return nil;
    uint64_t boot = AxsCallRecorderWeChatBoot();
    if (!boot) return nil;
    double now = AxsCallRecorderWeChatNow();
    NSDictionary *record = @{@"version": @2, @"generation": generation,
        @"sequence": @1, @"pid": @(getpid()), @"boot": @(boot),
        @"began": @(now), @"heartbeat": @(now), @"state": @"active",
        @"video": (video ? @YES : @NO), @"incoming": (incoming ? @YES : @NO),
        @"finishReason": @(AxsCallRecorderWeChatFinishNormal)};
    if (!AxsCallRecorderWeChatPublish(record)) return nil;
    if (!s->axs_writerSeen) {
        id setClass = NSClassFromString(@"NSMutableSet");
        if (!setClass) return nil;
        s->axs_writerSeen = ((id (*)(id, SEL))objc_msgSend)(setClass, @selector(set));
        if (!s->axs_writerSeen) return nil;
    }
    [s->axs_writerSeen addObject:generation];
    s->axs_writer = record; s->axs_writerEnding = NO;
    return generation;
}
static AxsCallRecorderWeChatBridgeState *AxsCallRecorderWeChatWriter(void) {
    static AxsCallRecorderWeChatBridgeState *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [AxsCallRecorderWeChatBridgeState new];
        s->axs_queue = dispatch_queue_create("com.axs.callrecorder.wechat.writer", DISPATCH_QUEUE_SERIAL);
        s->axs_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s->axs_queue);
        dispatch_source_set_timer(s->axs_timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(s->axs_timer, ^{ @autoreleasepool {
            if (s->axs_writer && (s->axs_writerEnding ||
                AxsCallRecorderWeChatNow() - [s->axs_writer[@"heartbeat"] doubleValue] > AxsCallRecorderWeChatTTL))
                AxsCallRecorderWeChatWriterFinish(s);
        }});
        dispatch_resume(s->axs_timer);
    });
    return s;
}

static void AxsCallRecorderWeChatStop(AxsCallRecorderWeChatBridgeState *s, AxsCallRecorderWeChatBridgeStopReason reason) {
    if (!s->axs_active || s->axs_stopPending) return;
    s->axs_stopPending = YES; s->axs_reason = reason;
}
static void AxsCallRecorderWeChatDeliverStop(AxsCallRecorderWeChatBridgeState *s) {
    if (!s->axs_stopPending || s->axs_stopInFlight || !s->axs_active) return;
    s->axs_stopInFlight = YES;
    NSString *generation = s->axs_active[@"generation"];
    pid_t pid = [s->axs_active[@"pid"] intValue];
    AxsCallRecorderWeChatBridgeStopReason reason = s->axs_reason;
    dispatch_async(s->axs_delivery, ^{ @autoreleasepool {
        BOOL observed = NO;
        @try { observed = s->axs_callback(AxsCallRecorderWeChatBridgeEnd, generation, pid, reason); }
        @catch (__unused NSException *e) { observed = NO; }
        dispatch_async(s->axs_queue, ^{
            // Same-generation guard even though no new Begin may overtake End.
            if (![s->axs_active[@"generation"] isEqualToString:generation]) return;
            s->axs_stopInFlight = NO;
            if (observed) {
                s->axs_active = nil; s->axs_expectedExecutable = nil;
                s->axs_stopPending = NO;
                // highGeneration/highBegan remain terminal: no resurrection.
            }
        });
    }});
}
static void AxsCallRecorderWeChatBrokerTick(AxsCallRecorderWeChatBridgeState *s) {
    @autoreleasepool {
        double now = AxsCallRecorderWeChatNow();
        s->axs_lastCheck = now;
        BOOL enabled = AxsCallRecorderWeChatEnabled();
        if (s->axs_active && !s->axs_stopPending) {
            if (!enabled) AxsCallRecorderWeChatStop(s, AxsCallRecorderWeChatBridgeDisabled);
            else if (!AxsCallRecorderWeChatAlive([s->axs_active[@"pid"] intValue], s->axs_expectedExecutable))
                AxsCallRecorderWeChatStop(s, AxsCallRecorderWeChatBridgeProcessGone);
            else if (now - [s->axs_active[@"heartbeat"] doubleValue] > AxsCallRecorderWeChatTTL ||
                     now - s->axs_lastProgress > AxsCallRecorderWeChatTTL)
                AxsCallRecorderWeChatStop(s, AxsCallRecorderWeChatBridgeExpired);
        }
        if (s->axs_stopPending) { AxsCallRecorderWeChatDeliverStop(s); return; }
        if (!enabled) return;
        NSDictionary *location = AxsCallRecorderWeChatLocate();
        if (!location) return; // Active watchdog above still runs on failed discovery.
        int dir = AxsCallRecorderWeChatCaches(location[@"root"]);
        if (dir < 0) return;
        NSData *data = AxsCallRecorderWeChatRead(dir); close(dir);
        NSDictionary *record = data ? axs_callrecorder_wechatParseRequest(data, now, AxsCallRecorderWeChatBoot()) : nil;
        if (!record) return;
        NSString *generation = record[@"generation"];
        double began = [record[@"began"] doubleValue];
        BOOL ending = [record[@"state"] isEqualToString:@"end"];
        if (s->axs_active) {
            if (![s->axs_active[@"generation"] isEqualToString:generation]) {
                if (began > s->axs_highBegan && !ending &&
                    AxsCallRecorderWeChatAlive([record[@"pid"] intValue], location[@"executable"]))
                    AxsCallRecorderWeChatStop(s, AxsCallRecorderWeChatBridgeSuperseded);
            } else if ([record[@"pid"] isEqual:s->axs_active[@"pid"]] &&
                       [record[@"began"] isEqual:s->axs_active[@"began"]] &&
                       [record[@"video"] isEqual:s->axs_active[@"video"]] &&
                       [record[@"incoming"] isEqual:s->axs_active[@"incoming"]] &&
                       [record[@"sequence"] unsignedLongLongValue] > [s->axs_active[@"sequence"] unsignedLongLongValue] &&
                       [record[@"heartbeat"] doubleValue] >= [s->axs_active[@"heartbeat"] doubleValue] &&
                       (ending || [record[@"heartbeat"] doubleValue] > [s->axs_active[@"heartbeat"] doubleValue])) {
                // Ends only target the active UUID. Duplicate sequence/heartbeat
                // cannot reset either timeout, and pending stop never reaches here.
                s->axs_active = record; s->axs_lastProgress = now;
                if (ending) AxsCallRecorderWeChatStop(s, AxsCallRecorderWeChatBridgeNormal);
            }
            AxsCallRecorderWeChatDeliverStop(s); return;
        }
        if (ending || [generation isEqualToString:s->axs_highGeneration] || began <= s->axs_highBegan ||
            !AxsCallRecorderWeChatAlive([record[@"pid"] intValue], location[@"executable"])) return;
        s->axs_active = record; s->axs_expectedExecutable = location[@"executable"];
        s->axs_highGeneration = generation; s->axs_highBegan = began; s->axs_lastProgress = now;
        pid_t pid = [record[@"pid"] intValue];
        dispatch_async(s->axs_delivery, ^{ @autoreleasepool {
            BOOL accepted = NO;
            // Recheck freshness and OFF after queue latency, before recorder call.
            if (AxsCallRecorderWeChatEnabled() && AxsCallRecorderWeChatNow() - [record[@"heartbeat"] doubleValue] <= AxsCallRecorderWeChatTTL &&
                AxsCallRecorderWeChatAlive(pid, location[@"executable"])) {
                @try { accepted = s->axs_callback(AxsCallRecorderWeChatBridgeBegin, generation, pid, AxsCallRecorderWeChatBridgeNormal); }
                @catch (__unused NSException *e) { accepted = NO; }
            }
            dispatch_async(s->axs_queue, ^{
                if (!accepted && [s->axs_active[@"generation"] isEqualToString:generation]) {
                    AxsCallRecorderWeChatStop(s, AxsCallRecorderWeChatBridgeBeginRejected);
                    AxsCallRecorderWeChatDeliverStop(s);
                }
            });
        }});
    }
}
static AxsCallRecorderWeChatBridgeState *AxsCallRecorderWeChatBrokerState(void) {
    static AxsCallRecorderWeChatBridgeState *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [AxsCallRecorderWeChatBridgeState new];
        s->axs_queue = dispatch_queue_create("com.axs.callrecorder.wechat.broker", DISPATCH_QUEUE_SERIAL);
        s->axs_notification = -1;
    });
    return s;
}

@implementation AxsCallRecorderWeChatBridge
+ (void)axs_callrecorder_wechatBegin:(void (^)(NSString *))completion {
    if (!completion) return;
    if (!AxsCallRecorderWeChatIsWriter()) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); }); return;
    }
    AxsCallRecorderWeChatBridgeState *s = AxsCallRecorderWeChatWriter();
    dispatch_async(s->axs_queue, ^{ @autoreleasepool {
        NSString *result = AxsCallRecorderWeChatWriterBegin(s, NSUUID.UUID.UUIDString, NO, NO);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(result); });
    }});
}
+ (void)axs_callrecorder_wechatHeartbeat:(NSString *)generation {
    if (!AxsCallRecorderWeChatIsWriter() || ![generation isKindOfClass:NSString.class] || generation.length != 36) return;
    NSString *token = [generation copy];
    AxsCallRecorderWeChatBridgeState *s = AxsCallRecorderWeChatWriter();
    dispatch_async(s->axs_queue, ^{ @autoreleasepool {
        if (!s->axs_writer || s->axs_writerEnding || ![s->axs_writer[@"generation"] isEqualToString:token]) return;
        double now = AxsCallRecorderWeChatNow();
        uint64_t seq = [s->axs_writer[@"sequence"] unsignedLongLongValue];
        if (!AxsCallRecorderWeChatEnabled() || seq == INT64_MAX ||
            now - [s->axs_writer[@"heartbeat"] doubleValue] > AxsCallRecorderWeChatTTL) {
            AxsCallRecorderWeChatWriterFinish(s); return;
        }
        NSMutableDictionary *record = [s->axs_writer mutableCopy];
        record[@"sequence"] = @(seq + 1); record[@"heartbeat"] = @(now);
        if (AxsCallRecorderWeChatPublish(record)) s->axs_writer = [record copy];
    }});
}
+ (void)axs_callrecorder_wechatEnd:(NSString *)generation {
    if (!AxsCallRecorderWeChatIsWriter() || ![generation isKindOfClass:NSString.class] || generation.length != 36) return;
    NSString *token = [generation copy];
    AxsCallRecorderWeChatBridgeState *s = AxsCallRecorderWeChatWriter();
    dispatch_async(s->axs_queue, ^{ @autoreleasepool {
        if ([s->axs_writer[@"generation"] isEqualToString:token]) AxsCallRecorderWeChatWriterFinish(s);
    }});
}
+ (void)axs_callrecorder_wechatPreferencesChanged {
    if (!AxsCallRecorderWeChatIsWriter()) return;
    AxsCallRecorderWeChatBridgeState *s = AxsCallRecorderWeChatWriter();
    dispatch_async(s->axs_queue, ^{ @autoreleasepool {
        if (!AxsCallRecorderWeChatEnabled()) AxsCallRecorderWeChatWriterFinish(s);
    }});
}
+ (void)axs_callrecorder_startWeChatBrokerOnQueue:(dispatch_queue_t)callbackQueue
                                      callback:(AxsCallRecorderWeChatBridgeBrokerCallback)callback {
    if (!callback || !AxsCallRecorderWeChatIsBroker()) return;
    AxsCallRecorderWeChatBridgeState *s = AxsCallRecorderWeChatBrokerState();
    dispatch_async(s->axs_queue, ^{
        if (s->axs_callback) return;
        s->axs_callback = [callback copy];
        s->axs_delivery = dispatch_queue_create("com.axs.callrecorder.wechat.delivery", DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(s->axs_delivery, callbackQueue ?: dispatch_get_main_queue());
        // Darwin is an unauthenticated hint, bounded to four I/O scans/second.
        // The independent periodic check remains authoritative if hints are lost.
        notify_register_dispatch(AxsCallRecorderWeChatHint, &s->axs_notification, s->axs_queue, ^(int token) {
            (void)token;
            if (AxsCallRecorderWeChatNow() - s->axs_lastCheck >= 0.25)
                AxsCallRecorderWeChatBrokerTick(s);
        });
        s->axs_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s->axs_queue);
        dispatch_source_set_timer(s->axs_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(s->axs_timer, ^{ AxsCallRecorderWeChatBrokerTick(s); });
        dispatch_resume(s->axs_timer);
    });
}
+ (void)axs_callrecorder_wechatBrokerPreferencesChanged {
    if (!AxsCallRecorderWeChatIsBroker()) return;
    AxsCallRecorderWeChatBridgeState *s = AxsCallRecorderWeChatBrokerState();
    dispatch_async(s->axs_queue, ^{
        if (s->axs_callback) AxsCallRecorderWeChatBrokerTick(s);
    });
}
@end

void axs_callrecorder_wechat_begin(NSString *uuid, BOOL video, BOOL incoming) {
    if (!AxsCallRecorderWeChatIsWriter() || !AxsCallRecorderWeChatUUID(uuid)) return;
    NSString *token = [uuid copy];
    AxsCallRecorderWeChatBridgeState *s = AxsCallRecorderWeChatWriter();
    dispatch_async(s->axs_queue, ^{ @autoreleasepool {
        AxsCallRecorderWeChatWriterBegin(s, token, video, incoming);
    }});
}
void axs_callrecorder_wechat_finish(NSString *uuid, AxsCallRecorderWeChatFinishReason reason) {
    if (!AxsCallRecorderWeChatIsWriter() || !AxsCallRecorderWeChatUUID(uuid) ||
        (NSUInteger)reason > AxsCallRecorderWeChatFinishStopped) return;
    NSString *token = [uuid copy];
    AxsCallRecorderWeChatBridgeState *s = AxsCallRecorderWeChatWriter();
    dispatch_async(s->axs_queue, ^{ @autoreleasepool {
        if ([s->axs_writer[@"generation"] isEqualToString:token])
            AxsCallRecorderWeChatWriterFinishReason(s, reason);
    }});
}
void axs_callrecorder_wechat_heartbeat(NSString *uuid) {
    if (!AxsCallRecorderWeChatUUID(uuid)) return;
    [AxsCallRecorderWeChatBridge axs_callrecorder_wechatHeartbeat:uuid];
}
