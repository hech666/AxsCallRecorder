#pragma once

#import <Foundation/Foundation.h>
#import "AxsCallRecorderConfig.h"

static inline BOOL AxsCallRecorderOn(NSString *key) {
    id value = [[AxsCallRecorderConfig axs_callrecorder_shared]
        axs_callrecorder_valueForKey:key defaultValue:@NO];
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}
