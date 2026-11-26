#import "AxsCallRecorderConfig.h"
#import "AxsCallRecorderPreferences.h"

@interface AxsCallRecorderConfig ()
@property (atomic, copy) NSDictionary *axs_callrecorder_snapshot;
@property (nonatomic, strong) dispatch_queue_t axs_callrecorder_reloadQueue;
@end

static void axs_callrecorder_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    AxsCallRecorderConfig *config = (__bridge AxsCallRecorderConfig *)observer;
    dispatch_async(config.axs_callrecorder_reloadQueue, ^{
        [config axs_callrecorder_reload];
    });
}

@implementation AxsCallRecorderConfig

+ (instancetype)axs_callrecorder_shared {
    static AxsCallRecorderConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _axs_callrecorder_reloadQueue = dispatch_queue_create("com.axs.callrecorder.preferences", DISPATCH_QUEUE_SERIAL);
        [self axs_callrecorder_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, axs_callrecorder_preferencesDidChange,
            (__bridge CFStringRef)AxsCallRecorderPreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_axs_callrecorder_reloadQueue, ^{ [self axs_callrecorder_reload]; });
    }
    return self;
}

- (void)axs_callrecorder_reload {
    self.axs_callrecorder_snapshot = axs_callrecorder_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:AxsCallRecorderPreferencesChanged object:self];
    });
}

- (id)axs_callrecorder_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.axs_callrecorder_snapshot[key] ?: defaultValue;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
