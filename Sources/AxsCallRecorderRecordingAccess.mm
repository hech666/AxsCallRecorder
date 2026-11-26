#import "AxsCallRecorderRecordingAccess.h"
#import "AxsCallRecorderPaths.h"
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

// ABI: Theos sandbox.h issue_file; WebKit SandboxSPI.h consume (int64_t).
// Resolved at runtime: no new entitlement, Mach service, or hard private-library dependency.
typedef char *(*AxsIssueFile)(const char *, const char *, uint32_t);
typedef int64_t (*AxsConsume)(const char *);
NSString * const AxsCallRecorderRecordingAccessReady = @"com.axs.callrecorder.access-local-ready";
static CFStringRef const AxsRequest = CFSTR("com.axs.callrecorder.recordings-access-request");
static CFStringRef const AxsReady = CFSTR("com.axs.callrecorder.recordings-access-ready");
static NSString * const AxsTokenFile = @"AxsCallRecorder-recordings.token";
static dispatch_queue_t AxsAccessQueue;
static BOOL AxsPhone;
static NSMutableArray<NSNumber *> *AxsHandles; // Intentionally never released before process exit.
static BOOL AxsConsumed;

static NSString *AxsPhoneCaches(void) {
    return NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
}
void axs_callrecorder_accessLog(const char *stage, int code) {
    // Only fixed stage labels + errno; NEVER paths, token, phone numbers, or audio.
    NSLog(@"[AxsCallRecorder:Access] stage=%s errno=%d (%s)", stage, code, strerror(code));
    NSString *path = AxsPhone ? [AxsPhoneCaches() stringByAppendingPathComponent:@"AxsCallRecorder-access.log"] :
        [axs_callrecorder_recordingDirectory() stringByAppendingPathComponent:@"Diagnostics/AxsCallRecorder-access.log"];
    if (!path) return;
    int fd = open(path.fileSystemRepresentation, O_WRONLY|O_CREAT|O_APPEND|O_NOFOLLOW|O_CLOEXEC, 0600);
    if (fd < 0) return;
    struct stat st;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_nlink == 1 && st.st_uid == getuid() && !(st.st_mode & 0077)) {
        if (st.st_size > 65536) ftruncate(fd, 0);
        char line[256];
        int n = snprintf(line, sizeof(line), "%.3f stage=%s errno=%d (%s)\n", NSDate.date.timeIntervalSince1970, stage, code, strerror(code));
        if (n > 0 && n < (int)sizeof(line)) write(fd, line, (size_t)n);
    }
    close(fd);
}
static void *AxsSandboxSymbol(const char *name) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    if (!symbol) {
        // iOS SDK libsystem_sandbox.tbd exports the extension SPI through libSystem.
        static void *library;
        if (!library) library = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_LAZY|RTLD_LOCAL);
        if (library) symbol = dlsym(library, name);
    }
    return symbol;
}
static NSString *AxsCanonical(NSString *path) {
    if (!path.isAbsolutePath) { errno = EINVAL; return nil; }
    char *resolved = realpath(path.fileSystemRepresentation, NULL);
    if (!resolved) return nil;
    NSString *result = [NSString stringWithUTF8String:resolved]; free(resolved);
    return result;
}

static void AxsIssueToPhone(void) {
    @autoreleasepool {
        // No caller-supplied path. Reject symlink redirection outside this exact real directory.
        NSString *mobile = AxsCanonical(@"/var/mobile");
        NSString *directory = AxsCanonical(axs_callrecorder_recordingDirectory());
        if (!mobile || !directory) { axs_callrecorder_accessLog("sb.realpath", errno); return; }
        if (![directory isEqualToString:[mobile stringByAppendingPathComponent:@"Documents/CallRecordings"]]) {
            axs_callrecorder_accessLog("sb.scope", EACCES); return;
        }
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        SEL lookup = NSSelectorFromString(@"applicationProxyForIdentifier:");
        SEL dataURL = NSSelectorFromString(@"dataContainerURL");
        if (![proxyClass respondsToSelector:lookup]) { axs_callrecorder_accessLog("sb.proxy-api", ENOSYS); return; }
        id proxy = ((id (*)(id, SEL, NSString *))[proxyClass methodForSelector:lookup])(proxyClass, lookup, @"com.apple.mobilephone");
        if (![proxy respondsToSelector:dataURL]) { axs_callrecorder_accessLog("sb.proxy-container", ENOENT); return; }
        NSURL *containerURL = ((id (*)(id, SEL))[proxy methodForSelector:dataURL])(proxy, dataURL);
        if (![containerURL isKindOfClass:NSURL.class] || !containerURL.isFileURL) { axs_callrecorder_accessLog("sb.container-url", EINVAL); return; }
        NSString *container = AxsCanonical(containerURL.path);
        if (!container) { axs_callrecorder_accessLog("sb.container-realpath", errno); return; }
        NSString *cachePath = [container stringByAppendingPathComponent:@"Library/Caches"];
        // Phone's existing Caches is required; do not create/alter an app container or its permissions.
        NSString *cache = AxsCanonical(cachePath);
        if (!cache) { axs_callrecorder_accessLog("sb.cache-realpath", errno); return; }
        if (![cache isEqualToString:cachePath]) { axs_callrecorder_accessLog("sb.cache-symlink", EACCES); return; }
        int parent = open(cache.fileSystemRepresentation, O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        if (parent < 0) { axs_callrecorder_accessLog("sb.cache-open", errno); return; }
        struct stat st;
        if (fstat(parent, &st)) { int code=errno; close(parent); axs_callrecorder_accessLog("sb.cache-stat", code); return; }
        AxsIssueFile issue = (AxsIssueFile)AxsSandboxSymbol("sandbox_extension_issue_file");
        if (!issue) { close(parent); axs_callrecorder_accessLog("sb.issue-symbol", ENOSYS); return; }
        const char * const *extensionClass = (const char * const *)AxsSandboxSymbol("APP_SANDBOX_READ_WRITE");
        if (!extensionClass || !*extensionClass) { close(parent); axs_callrecorder_accessLog("sb.class-symbol", ENOSYS); return; }
        struct stat existing;
        if (fstatat(parent, AxsTokenFile.fileSystemRepresentation, &existing, AT_SYMLINK_NOFOLLOW) == 0) {
            if (!S_ISREG(existing.st_mode) || existing.st_nlink != 1 || existing.st_uid != st.st_uid || (existing.st_mode & 0777) != 0600) {
                close(parent); axs_callrecorder_accessLog("sb.token-target", EACCES); return;
            }
        } else if (errno != ENOENT) { int code=errno; close(parent); axs_callrecorder_accessLog("sb.token-target-stat", code); return; }
        errno = 0;
        char *token = issue(*extensionClass, directory.fileSystemRepresentation, 0);
        int code = token ? 0 : (errno ?: EACCES);
        if (!token) { close(parent); axs_callrecorder_accessLog("sb.issue", code); return; }
        size_t length = strlen(token);
        NSString *temporary = [AxsTokenFile stringByAppendingFormat:@".%@", NSUUID.UUID.UUIDString];
        int fd = openat(parent, temporary.fileSystemRepresentation, O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC, 0600);
        const char *stage = "sb.token-create";
        if (fd < 0) code = errno;
        if (!code && fchown(fd, st.st_uid, st.st_gid)) { code=errno; stage="sb.token-owner"; }
        if (!code && fchmod(fd, 0600)) { code=errno; stage="sb.token-mode"; }
        if (!code && (!length || length > 65536)) { code=EOVERFLOW; stage="sb.token-size"; }
        size_t offset = 0;
        while (!code && offset < length) {
            ssize_t n = write(fd, token+offset, length-offset);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) { code=n < 0 ? errno : EIO; stage="sb.token-write"; break; }
            offset += (size_t)n;
        }
        if (!code && fsync(fd)) { code=errno; stage="sb.token-sync"; }
        if (fd >= 0 && close(fd) && !code) { code=errno; stage="sb.token-close"; }
        if (!code && renameat(parent, temporary.fileSystemRepresentation, parent, AxsTokenFile.fileSystemRepresentation)) { code=errno; stage="sb.token-publish"; }
        if (code) unlinkat(parent, temporary.fileSystemRepresentation, 0);
        close(parent); memset(token, 0, length); free(token);
        axs_callrecorder_accessLog(code ? stage : "sb.ready", code);
        if (!code) CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), AxsReady, NULL, NULL, YES);
    }
}

void axs_callrecorder_consumeRecordingAccess(void) {
    if (!AxsPhone) return;
    @synchronized (AxsHandles) {
        if (AxsConsumed) return;
        NSString *path = [AxsPhoneCaches() stringByAppendingPathComponent:AxsTokenFile];
        if (!path) { axs_callrecorder_accessLog("phone.cache-path", ENOENT); return; }
        int fd = open(path.fileSystemRepresentation, O_RDONLY|O_NOFOLLOW|O_CLOEXEC);
        if (fd < 0) { axs_callrecorder_accessLog("phone.token-open", errno); return; }
        struct stat st;
        int code=0; const char *stage="phone.token-stat";
        if (fstat(fd, &st)) code=errno;
        if (!code && (!S_ISREG(st.st_mode) || st.st_nlink!=1 || st.st_uid!=getuid() || (st.st_mode & 0777)!=0600 || st.st_size<=0 || st.st_size>65536)) { code=EACCES; stage="phone.token-metadata"; }
        char *token = !code ? (char *)calloc(1, (size_t)st.st_size+1) : NULL;
        if (!code && !token) { code=ENOMEM; stage="phone.token-memory"; }
        size_t offset=0;
        while (!code && offset < (size_t)st.st_size) {
            ssize_t n=read(fd,token+offset,(size_t)st.st_size-offset);
            if (n<0 && errno==EINTR) continue;
            if (n<=0) { code=n<0?errno:EIO; stage="phone.token-read"; break; }
            offset+=(size_t)n;
        }
        close(fd);
        if (!code) {
            AxsConsume consume=(AxsConsume)AxsSandboxSymbol("sandbox_extension_consume");
            if (!consume) { code=ENOSYS; stage="phone.consume-symbol"; }
            else {
                errno=0; int64_t handle=consume(token);
                if (handle<0) { code=errno?:EACCES; stage="phone.consume"; }
                else { [AxsHandles addObject:@(handle)]; AxsConsumed=YES; stage="phone.consumed"; }
            }
        }
        if (token) { memset(token,0,(size_t)st.st_size); free(token); }
        axs_callrecorder_accessLog(stage,code);
    }
}
void axs_callrecorder_requestRecordingAccess(void) {
    if (!AxsPhone) return;
    @synchronized (AxsHandles) { AxsConsumed=NO; } // Retain old handles; allow fresh token on failure.
    static NSTimeInterval last;
    @synchronized (AxsHandles) {
        NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
        if (last && now-last<1.0) return;
        last=now;
    }
    axs_callrecorder_accessLog("phone.request",0);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), AxsRequest, NULL, NULL, YES);
}
static void AxsAccessNotification(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    if (AxsPhone) {
        dispatch_async(AxsAccessQueue, ^{
            axs_callrecorder_consumeRecordingAccess();
            dispatch_async(dispatch_get_main_queue(), ^{ [NSNotificationCenter.defaultCenter postNotificationName:AxsCallRecorderRecordingAccessReady object:nil]; });
        });
    } else dispatch_async(AxsAccessQueue, ^{
        static NSTimeInterval last;
        NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
        if (last && now-last<0.5) return;
        last=now; AxsIssueToPhone();
    });
}
void axs_callrecorder_installRecordingAccess(void) {
    NSString *bundle=NSBundle.mainBundle.bundleIdentifier;
    AxsPhone=[bundle isEqualToString:@"com.apple.mobilephone"];
    if (!AxsPhone && ![bundle isEqualToString:@"com.apple.springboard"]) return;
    AxsAccessQueue=dispatch_queue_create("com.axs.callrecorder.recording-access", DISPATCH_QUEUE_SERIAL);
    AxsHandles=[NSMutableArray array];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, AxsAccessNotification,
        AxsPhone ? AxsReady : AxsRequest, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    // Issuer has no startup side effects; first Phone permission failure requests the fixed grant.
}
