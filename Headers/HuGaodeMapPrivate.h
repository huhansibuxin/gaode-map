#pragma once

#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>

// 按名取用的 MapKit 类（不链接 MapKit，避免给目标 App 增加依赖）。
// 只声明本插件用到的方法/属性，运行时用 respondsToSelector 防御。

@interface MKPlacemark : NSObject
@property (nonatomic, readonly) CLLocationCoordinate2D coordinate;
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly, copy) NSString *title;
@end

@interface MKMapItem : NSObject
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly) MKPlacemark *placemark;
- (BOOL)openInMapsWithLaunchOptions:(NSDictionary *)launchOptions;
@end
