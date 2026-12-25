#import "HuGaodeMapConfig.h"
#import "HuGaodeMapPreferences.h"

@interface HuGaodeMapConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void hu_gaodemap_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    HuGaodeMapConfig *config = (__bridge HuGaodeMapConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config hu_gaodemap_reload];
    });
}

@implementation HuGaodeMapConfig

+ (instancetype)hu_gaodemap_shared {
    static HuGaodeMapConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.huhansibuxin.gaodemap.preferences", DISPATCH_QUEUE_SERIAL);
        [self hu_gaodemap_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, hu_gaodemap_preferencesDidChange,
            (__bridge CFStringRef)HuGaodeMapPreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self hu_gaodemap_reload]; });
    }
    return self;
}

- (void)hu_gaodemap_reload {
    self.snapshot = hu_gaodemap_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:HuGaodeMapPreferencesChanged object:self];
    });
}

- (id)hu_gaodemap_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (BOOL)hu_gaodemap_isEnabled {
    id value = [self hu_gaodemap_valueForKey:@"enabled" defaultValue:@(YES)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
