#pragma once

#import <Foundation/Foundation.h>

@interface AxsCallRecorderConfig : NSObject
+ (instancetype)axs_callrecorder_shared;
- (id)axs_callrecorder_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (void)axs_callrecorder_reload;
@end
