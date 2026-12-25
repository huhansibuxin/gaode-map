#pragma once

#import <Foundation/Foundation.h>

@interface HuGaodeMapConfig : NSObject
+ (instancetype)hu_gaodemap_shared;
- (BOOL)hu_gaodemap_isEnabled;
- (id)hu_gaodemap_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (void)hu_gaodemap_reload;
@end
