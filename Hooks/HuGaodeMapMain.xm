// HuGaodeMapMain.xm — 高德地图（GaodeMap）v1.0.0
//
// 独立的「调用方 App 进程内」地图链接重定向插件：
//   用 TrollFools 注入到哪个 App（抖音 / Soul / 其他），就在那个 App 内生效。
//   始终开启，不读任何设置开关。
//
// 拦截点（只在调用方进程内，不碰 SpringBoard）：
//   · -[UIApplication openURL:] / -openURL:options:completionHandler:
//   · -[LSApplicationWorkspace openURL:] / -openURL:withOptions: / -openSensitiveURL:withOptions:
//   · -[MKMapItem openInMapsWithLaunchOptions:(fromScene:completionHandler:)]
//   · +[MKMapItem openMapsWithItems:launchOptions:]
// 命中苹果地图 / 百度地图 → 换成 iosamap:// 再打开；其余 URL 原样放行。
//
// 日志（仅 log 版，-DHGMAP_NO_LOG=1 编译的 pure 版整段剥离）：
//   写到目标 App 自己的沙盒 Documents/gaodemap.log（绝不写 TMPDIR / 共享目录）。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import "HuGaodeMapPrivate.h"
#include <sys/time.h>
#include <time.h>

#ifndef HGMAP_ENABLE_LOGS
#define HGMAP_ENABLE_LOGS 1
#endif

static NSString * const hu_gaodemap_sourceApp = @"GaodeMap";

#pragma mark - 日志

#if HGMAP_ENABLE_LOGS
static NSString *hu_gaodemap_timestamp(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    localtime_r(&tv.tv_sec, &tmv);
    char buf[80], zone[8] = "+0000";
    if (strftime(buf, sizeof(buf), "%Y-%m-%d %H:%M:%S", &tmv) == 0) return @"(time?)";
    strftime(zone, sizeof(zone), "%z", &tmv);
    return [NSString stringWithFormat:@"%s.%03d %s", buf, (int)(tv.tv_usec / 1000), zone];
}

static void hu_gaodemap_log(NSString *line) {
    @try {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        NSString *path = [dir stringByAppendingPathComponent:@"gaodemap.log"];
        NSString *msg = [NSString stringWithFormat:@"[%@] %@\n",
                         hu_gaodemap_timestamp(), line ?: @""];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
            fh = [NSFileHandle fileHandleForWritingAtPath:path];
        }
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[msg dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) {}
}
#else
#define hu_gaodemap_log(...) ((void)0)
#endif

#pragma mark - 工具（与旧 AirPods MapRedirect 同一套转换语义）

static NSString *hu_gaodemap_trim(NSString *s) {
    return [s isKindOfClass:NSString.class]
        ? [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
}

static NSString *hu_gaodemap_enc(NSString *s) {
    if (![s isKindOfClass:NSString.class] || s.length == 0) return @"";
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
                   @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

// 非 ASCII（中文地址/空格等）会让 [NSURLComponents componentsWithString:] 直接返回 nil。
// 补一次安全编码：保留已有 % 转义（不让 % 被二次编码成 %25），其余非法字符转义后再解析。
static NSString *hu_gaodemap_sanitize(NSString *s) {
    if (![s isKindOfClass:NSString.class] || s.length == 0) return @"";
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *cs = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
        [cs addCharactersInString:@"%#[]"];
        allowed = [cs copy];
    });
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: s;
}

static BOOL hu_gaodemap_parsePair(NSString *raw, double *outLat, double *outLon) {
    if (![raw isKindOfClass:NSString.class] || raw.length == 0) return NO;
    NSArray<NSString *> *parts = [raw componentsSeparatedByString:@","];
    if (parts.count < 2) return NO;
    NSScanner *s1 = [NSScanner scannerWithString:hu_gaodemap_trim(parts[0])];
    s1.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    NSScanner *s2 = [NSScanner scannerWithString:hu_gaodemap_trim(parts[1])];
    s2.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    double a = 0, b = 0;
    if (![s1 scanDouble:&a] || !s1.isAtEnd) return NO;
    if (![s2 scanDouble:&b] || !s2.isAtEnd) return NO;
    if (a < -90.0 || a > 90.0 || b < -180.0 || b > 180.0) return NO;
    if (outLat) *outLat = a;
    if (outLon) *outLon = b;
    return YES;
}

// BD09 → GCJ02（百度坐标转高德坐标）
static void hu_gaodemap_bd09ToGCJ(double *lat, double *lon) {
    if (!lat || !lon) return;
    const double x_pi = M_PI * 3000.0 / 180.0;
    double x = *lon - 0.0065;
    double y = *lat - 0.006;
    double z = sqrt(x * x + y * y) - 0.00002 * sin(y * x_pi);
    double theta = atan2(y, x) - 0.000003 * cos(x * x_pi);
    *lon = z * cos(theta);
    *lat = z * sin(theta);
}

static NSDictionary<NSString *, NSString *> *hu_gaodemap_query(NSURLComponents *c) {
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionary];
    for (NSURLQueryItem *item in c.queryItems) {
        if (item.name.length == 0) continue;
        NSString *k = item.name.lowercaseString;
        NSString *v = item.value ?: @"";
        v = [v stringByReplacingOccurrencesOfString:@"+" withString:@" "];
        if (!out[k]) out[k] = v;
    }
    return out;
}

static NSString *hu_gaodemap_qv(NSDictionary<NSString *, NSString *> *q, NSString *key) {
    id v = q[key];
    return [v isKindOfClass:NSString.class] ? (NSString *)v : @"";
}

static NSString *hu_gaodemap_amapViewURL(NSString *name, double lat, double lon) {
    return [NSString stringWithFormat:
            @"iosamap://viewMap?sourceApplication=%@&poiname=%@&lat=%.7f&lon=%.7f&dev=0",
            hu_gaodemap_sourceApp, hu_gaodemap_enc(name.length ? name : @"位置"), lat, lon];
}

static NSString *hu_gaodemap_amapPoiURL(NSString *name) {
    return [NSString stringWithFormat:
            @"iosamap://poi?sourceApplication=%@&name=%@&dev=0",
            hu_gaodemap_sourceApp, hu_gaodemap_enc(name)];
}

static NSString *hu_gaodemap_amapPathURL(BOOL hasS, double sLat, double sLon, NSString *sName,
                                         BOOL hasD, double dLat, double dLon, NSString *dName, int t) {
    NSMutableString *u = [NSMutableString stringWithFormat:
                          @"iosamap://path?sourceApplication=%@&dev=0&t=%d",
                          hu_gaodemap_sourceApp, t];
    if (hasS) [u appendFormat:@"&sid=BGVIS1&slat=%.7f&slon=%.7f", sLat, sLon];
    if (sName.length) [u appendFormat:@"&sname=%@", hu_gaodemap_enc(sName)];
    if (hasD) [u appendFormat:@"&did=BGVIS2&dlat=%.7f&dlon=%.7f", dLat, dLon];
    if (dName.length) [u appendFormat:@"&dname=%@", hu_gaodemap_enc(dName)];
    return u;
}

static NSString *hu_gaodemap_appleShift(NSDictionary<NSString *, NSString *> *q) {
    NSString *daddr = hu_gaodemap_qv(q, @"daddr"), *saddr = hu_gaodemap_qv(q, @"saddr");
    if (daddr.length || saddr.length) {
        double sLat = 0, sLon = 0, dLat = 0, dLon = 0;
        BOOL hasS = NO, hasD = NO;
        NSString *sName = nil, *dName = nil;
        if (saddr.length) {
            if (hu_gaodemap_parsePair(saddr, &sLat, &sLon)) hasS = YES; else sName = saddr;
        }
        if (daddr.length) {
            if (hu_gaodemap_parsePair(daddr, &dLat, &dLon)) hasD = YES; else dName = daddr;
        }
        if (!hasD && dName.length) return hu_gaodemap_amapPoiURL(dName);
        int t = 0;
        NSString *flg = [hu_gaodemap_qv(q, @"dirflg") lowercaseString];
        if ([flg isEqualToString:@"w"]) t = 2;
        else if ([flg isEqualToString:@"r"]) t = 1;
        if (hasD) return hu_gaodemap_amapPathURL(hasS, sLat, sLon, sName, hasD, dLat, dLon, dName, t);
    }
    double lat = 0, lon = 0;
    BOOL has = NO;
    NSString *name = hu_gaodemap_qv(q, @"name");
    if (!name.length) name = hu_gaodemap_qv(q, @"address");
    NSString *qstr = hu_gaodemap_qv(q, @"q");
    NSString *ll = hu_gaodemap_qv(q, @"ll");
    if (!ll.length) ll = hu_gaodemap_qv(q, @"coordinate");
    if (!ll.length) ll = hu_gaodemap_qv(q, @"center");
    if (ll.length && hu_gaodemap_parsePair(ll, &lat, &lon)) has = YES;
    if (!has && qstr.length && hu_gaodemap_parsePair(qstr, &lat, &lon)) has = YES;
    if (has) {
        NSString *poiName = name.length ? name : (qstr.length && !hu_gaodemap_parsePair(qstr, NULL, NULL) ? qstr : @"位置");
        return hu_gaodemap_amapViewURL(poiName, lat, lon);
    }
    if (name.length) return hu_gaodemap_amapPoiURL(name);
    if (qstr.length) return hu_gaodemap_amapPoiURL(qstr);
    return [NSString stringWithFormat:@"iosamap://myLocation?sourceApplication=%@", hu_gaodemap_sourceApp];
}

static void hu_gaodemap_parseBaiduPlace(NSString *raw, NSString **nameOut, BOOL *hasOut,
                                        double *latOut, double *lonOut) {
    if (nameOut) *nameOut = nil;
    if (hasOut) *hasOut = NO;
    if (![raw isKindOfClass:NSString.class] || raw.length == 0) return;
    BOOL has = NO;
    double la = 0, lo = 0;
    NSString *nm = nil;
    if (hu_gaodemap_parsePair(raw, &la, &lo)) {
        has = YES;
    } else {
        for (NSString *part in [raw componentsSeparatedByString:@"|"]) {
            NSString *p = hu_gaodemap_trim(part);
            if (p.length == 0) continue;
            if ([p hasPrefix:@"latlng:"] || [p hasPrefix:@"location:"]) {
                NSRange colon = [p rangeOfString:@":"];
                double a = 0, b = 0;
                if (hu_gaodemap_parsePair([p substringFromIndex:colon.location + 1], &a, &b)) {
                    has = YES; la = a; lo = b;
                }
            } else if ([p hasPrefix:@"name:"] || [p hasPrefix:@"title:"]) {
                NSRange colon = [p rangeOfString:@":"];
                nm = [p substringFromIndex:colon.location + 1];
            } else {
                double a = 0, b = 0;
                if (hu_gaodemap_parsePair(p, &a, &b)) { has = YES; la = a; lo = b; }
                else if (!nm.length) nm = p;
            }
        }
    }
    if (nameOut) *nameOut = nm;
    if (hasOut) *hasOut = has;
    if (has) {
        if (latOut) *latOut = la;
        if (lonOut) *lonOut = lo;
    }
}

static NSString *hu_gaodemap_baiduShift(NSURLComponents *c, NSDictionary<NSString *, NSString *> *q) {
    NSString *path = (c.path ?: @"").lowercaseString;
    NSString *ct = [hu_gaodemap_qv(q, @"coord_type") lowercaseString];
    BOOL needConv = ![ct containsString:@"gcj"];
    NSString *origin = hu_gaodemap_qv(q, @"origin"), *dest = hu_gaodemap_qv(q, @"destination");
    if ([path containsString:@"direction"] || origin.length || dest.length) {
        NSString *sName = nil, *dName = nil;
        BOOL hasS = NO, hasD = NO;
        double sLat = 0, sLon = 0, dLat = 0, dLon = 0;
        hu_gaodemap_parseBaiduPlace(origin, &sName, &hasS, &sLat, &sLon);
        hu_gaodemap_parseBaiduPlace(dest, &dName, &hasD, &dLat, &dLon);
        if (needConv) {
            if (hasS) hu_gaodemap_bd09ToGCJ(&sLat, &sLon);
            if (hasD) hu_gaodemap_bd09ToGCJ(&dLat, &dLon);
        }
        if (!hasD && dName.length) return hu_gaodemap_amapPoiURL(dName);
        int t = 0;
        NSString *mode = [hu_gaodemap_qv(q, @"mode") lowercaseString];
        if ([mode containsString:@"walk"]) t = 2;
        else if ([mode containsString:@"transit"] || [mode containsString:@"bus"]) t = 1;
        if (hasD) return hu_gaodemap_amapPathURL(hasS, sLat, sLon, sName, hasD, dLat, dLon, dName, t);
    }
    NSString *loc = hu_gaodemap_qv(q, @"location");
    if (!loc.length) loc = hu_gaodemap_qv(q, @"latlng");
    if (!loc.length) loc = hu_gaodemap_qv(q, @"center");
    double lat = 0, lon = 0;
    BOOL has = NO;
    if (loc.length && hu_gaodemap_parsePair(loc, &lat, &lon)) {
        has = YES;
        if (needConv) hu_gaodemap_bd09ToGCJ(&lat, &lon);
    }
    NSString *name = hu_gaodemap_qv(q, @"title");
    if (!name.length) name = hu_gaodemap_qv(q, @"name");
    if (!name.length) name = hu_gaodemap_qv(q, @"content");
    if (has) {
        NSString *term = hu_gaodemap_qv(q, @"query");
        if (!term.length) term = hu_gaodemap_qv(q, @"address");
        return hu_gaodemap_amapViewURL(name.length ? name : (term.length ? term : @"位置"), lat, lon);
    }
    NSString *term = hu_gaodemap_qv(q, @"query");
    if (!term.length) term = hu_gaodemap_qv(q, @"address");
    if (!term.length) term = hu_gaodemap_qv(q, @"keyword");
    if (!term.length) term = hu_gaodemap_qv(q, @"q");
    if (term.length) return hu_gaodemap_amapPoiURL(term);
    if (name.length) return hu_gaodemap_amapPoiURL(name);
    return [NSString stringWithFormat:@"iosamap://myLocation?sourceApplication=%@", hu_gaodemap_sourceApp];
}

static NSURLComponents *hu_gaodemap_components(NSString *raw) {
    if (raw.length == 0) return nil;
    NSURLComponents *c = [NSURLComponents componentsWithString:raw];
    if (c && c.scheme.length > 0) return c;
    NSString *fixed = hu_gaodemap_sanitize(raw);
    if (fixed.length == 0) return nil;
    c = [NSURLComponents componentsWithString:fixed];
    return (c && c.scheme.length > 0) ? c : nil;
}

// 返回 nil 表示不是苹果/百度地图链接
static NSString *hu_gaodemap_convert(NSString *s) {
    if (![s isKindOfClass:NSString.class] || s.length == 0) return nil;
    NSString *trimmed = hu_gaodemap_trim(s);
    if (trimmed.length == 0 || trimmed.length > 4096) return nil;
    NSURLComponents *c = hu_gaodemap_components(trimmed);
    if (!c) {
        NSString *low = trimmed.lowercaseString;
        if ([low hasPrefix:@"maps:"] || [low hasPrefix:@"baidumap:"] ||
            [low hasPrefix:@"http://maps.apple.com"] || [low hasPrefix:@"https://maps.apple.com"] ||
            [low hasPrefix:@"http://map.baidu.com"] || [low hasPrefix:@"https://map.baidu.com"] ||
            [low hasPrefix:@"http://maps.baidu.com"] || [low hasPrefix:@"https://maps.baidu.com"])
            return [NSString stringWithFormat:@"iosamap://myLocation?sourceApplication=%@", hu_gaodemap_sourceApp];
        return nil;
    }
    NSString *scheme = c.scheme.lowercaseString;
    NSString *host = c.host.lowercaseString ?: @"";
    NSDictionary<NSString *, NSString *> *q = hu_gaodemap_query(c);
    BOOL isHTTP = [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
    BOOL apple = [scheme isEqualToString:@"maps"] ||
                 [scheme containsString:@"apple.maps"] || [scheme containsString:@"applemaps"] ||
                 (isHTTP && ([host hasPrefix:@"maps.apple."] ||
                             [host isEqualToString:@"maps.apple.com"] ||
                             [host isEqualToString:@"maps.apple.com.cn"] ||
                             ([host containsString:@"apple.com"] && [host containsString:@"map"])));
    if (apple) return hu_gaodemap_appleShift(q);
    BOOL baidu = [scheme containsString:@"baidumap"] || [scheme isEqualToString:@"bdmap"] ||
                 [scheme containsString:@"baidu.map"] ||
                 (isHTTP && [host containsString:@"baidu.com"] && [host containsString:@"map"]);
    if (baidu) return hu_gaodemap_baiduShift(c, q);
    return nil;
}

static NSURL *hu_gaodemap_urlWithString(NSString *s) {
    if (s.length == 0) return nil;
    return [NSURL URLWithString:s] ?: [NSURL URLWithString:hu_gaodemap_sanitize(s)];
}

static NSString *hu_gaodemap_desc(id obj) {
    if ([obj isKindOfClass:NSURL.class]) return [(NSURL *)obj absoluteString];
    if ([obj isKindOfClass:NSString.class]) return (NSString *)obj;
    return obj ? [obj description] : @"nil";
}

static NSURL *hu_gaodemap_rewriteURL(id obj) {
    if (![obj isKindOfClass:NSURL.class]) return nil;
    NSURL *url = (NSURL *)obj;
    NSString *raw = url.absoluteString;
    if (raw.length == 0) return nil;
    NSString *amap = nil;
    @try { amap = hu_gaodemap_convert(raw); } @catch (NSException *e) { amap = nil; }
    if (amap.length == 0) return nil;
    NSURL *out = hu_gaodemap_urlWithString(amap);
    if (!out) return nil;
    hu_gaodemap_log([NSString stringWithFormat:@"URL 重定向 %@ → %@", raw, amap]);
    return out;
}

// 取 MKMapItem / MKPlacemark 的坐标与名称（坐标原样传给高德）
static void hu_gaodemap_placeInfo(id item, double *latOut, double *lonOut, BOOL *hasOut, NSString **nameOut) {
    if (latOut) *latOut = 0;
    if (lonOut) *lonOut = 0;
    if (hasOut) *hasOut = NO;
    if (nameOut) *nameOut = nil;
    if (!item) return;
    @try {
        MKPlacemark *pm = nil;
        if ([item respondsToSelector:@selector(placemark)]) pm = [item placemark];
        double lat = 0, lon = 0;
        BOOL has = NO;
        if (pm && [pm respondsToSelector:@selector(coordinate)]) {
            CLLocationCoordinate2D c = [pm coordinate];
            if (c.latitude >= -90.0 && c.latitude <= 90.0 &&
                c.longitude >= -180.0 && c.longitude <= 180.0 &&
                (c.latitude != 0 || c.longitude != 0)) {
                lat = c.latitude; lon = c.longitude; has = YES;
            }
        }
        NSString *name = nil;
        if ([item respondsToSelector:@selector(name)]) name = [item name];
        if (!name.length && pm && [pm respondsToSelector:@selector(title)]) name = [pm title];
        if (!name.length && pm && [pm respondsToSelector:@selector(name)]) name = [pm name];
        if (hasOut) *hasOut = has;
        if (has) {
            if (latOut) *latOut = lat;
            if (lonOut) *lonOut = lon;
        }
        if (nameOut) *nameOut = name;
    } @catch (NSException *e) {}
}

static NSURL *hu_gaodemap_urlForMapItem(id item) {
    if (!item) return nil;
    double lat = 0, lon = 0;
    BOOL has = NO;
    NSString *name = nil;
    hu_gaodemap_placeInfo(item, &lat, &lon, &has, &name);
    NSString *amap = nil;
    if (has) amap = hu_gaodemap_amapViewURL(name.length ? name : @"位置", lat, lon);
    else if (name.length) amap = hu_gaodemap_amapPoiURL(name);
    if (amap.length == 0) return nil;
    NSURL *u = hu_gaodemap_urlWithString(amap);
    if (u) {
        hu_gaodemap_log([NSString stringWithFormat:@"MKMapItem 重定向 %@ lat=%.6f lon=%.6f has=%d",
                         name ?: @"-", lat, lon, (int)has]);
    }
    return u;
}

// +[MKMapItem openMapsWithItems:launchOptions:]：单点 → 查看；多个（起点,终点）→ 路线
static NSURL *hu_gaodemap_urlForMapItems(NSArray *items) {
    if (![items isKindOfClass:NSArray.class] || items.count == 0) return nil;
    if (items.count == 1) return hu_gaodemap_urlForMapItem(items[0]);
    double sLat = 0, sLon = 0, dLat = 0, dLon = 0;
    BOOL hasS = NO, hasD = NO;
    NSString *sName = nil, *dName = nil;
    hu_gaodemap_placeInfo(items[0], &sLat, &sLon, &hasS, &sName);
    hu_gaodemap_placeInfo(items[items.count - 1], &dLat, &dLon, &hasD, &dName);
    if (!hasD) return hu_gaodemap_urlForMapItem(items[items.count - 1]);
    NSString *amap = hu_gaodemap_amapPathURL(hasS, sLat, sLon, sName, hasD, dLat, dLon, dName, 0);
    NSURL *u = hu_gaodemap_urlWithString(amap);
    if (u) {
        hu_gaodemap_log([NSString stringWithFormat:@"MKMapItems(%lu) 重定向 %@ → %@",
                         (unsigned long)items.count, dName ?: @"-", amap]);
    }
    return u;
}

#pragma mark - 打开通道（v1.0.1：诊断 + 兜底）

// 兜底：UIApplication.openURL 回调失败/超时时改走 LSApplicationWorkspace
static void hu_gaodemap_fallbackOpen(NSURL *u, NSString *tag, NSString *why) {
    if (!u) return;
    hu_gaodemap_log([NSString stringWithFormat:@"[OPEN] fallback tag=%@ why=%@ url=%@",
                     tag, why, u.absoluteString]);
    @try {
        id wsObj = nil;
        Class lawCls = NSClassFromString(@"LSApplicationWorkspace");
        if (!lawCls) {
            hu_gaodemap_log(@"[OPEN] fallback: LSApplicationWorkspace 类不存在");
            return;
        }
        if ([(id)lawCls respondsToSelector:@selector(defaultWorkspace)]) {
            wsObj = [(id)lawCls defaultWorkspace];
        }
        if (!wsObj) {
            hu_gaodemap_log(@"[OPEN] fallback: defaultWorkspace=nil");
            return;
        }
        LSApplicationWorkspace *ws = (LSApplicationWorkspace *)wsObj;
        if ([ws respondsToSelector:@selector(openSensitiveURL:withOptions:)]) {
            BOOL r = [ws openSensitiveURL:u withOptions:@{}];
            hu_gaodemap_log([NSString stringWithFormat:@"[OPEN] fallback openSensitiveURL ret=%d", (int)r]);
            if (r) return;
        } else {
            hu_gaodemap_log(@"[OPEN] fallback: 不支持 openSensitiveURL:withOptions:");
        }
        if ([ws respondsToSelector:@selector(openURL:withOptions:)]) {
            BOOL r2 = [ws openURL:u withOptions:@{}];
            hu_gaodemap_log([NSString stringWithFormat:@"[OPEN] fallback openURL:withOptions: ret=%d", (int)r2]);
        }
    } @catch (NSException *e) {
        hu_gaodemap_log([NSString stringWithFormat:@"[OPEN] fallback 异常 %@", e]);
    }
}

// 实际发起一次 openURL，并记录回调结果；回调失败/1.2s 未回调则兜底
static void hu_gaodemap_openNow(NSURL *u, NSString *tag) {
    if (!u) return;
    UIApplication *app = [UIApplication sharedApplication];
    CFTimeInterval t0 = CFAbsoluteTimeGetCurrent();
    hu_gaodemap_log([NSString stringWithFormat:
                     @"[OPEN] begin tag=%@ mainThread=%d state=%ld url=%@",
                     tag, (int)[NSThread isMainThread], (long)app.applicationState, u.absoluteString]);
    __block BOOL finished = NO;
    __block BOOL okResult = NO;
    @try {
        [app openURL:u options:@{} completionHandler:^(BOOL ok) {
            finished = YES;
            okResult = ok;
            hu_gaodemap_log([NSString stringWithFormat:
                             @"[OPEN] result tag=%@ ok=%d elapsed=%.0fms",
                             tag, (int)ok, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0]);
            if (!ok) hu_gaodemap_fallbackOpen(u, tag, @"ok=0");
        }];
    } @catch (NSException *e) {
        hu_gaodemap_log([NSString stringWithFormat:@"[OPEN] begin 异常 %@", e]);
        hu_gaodemap_fallbackOpen(u, tag, @"exception");
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!finished) {
            hu_gaodemap_log([NSString stringWithFormat:
                             @"[OPEN] timeout1200 tag=%@ (completion 未回调)", tag]);
            hu_gaodemap_fallbackOpen(u, tag, @"timeout");
        }
    });
}

// 主线程上直接发起；非主线程再切主线程
static void hu_gaodemap_openAsync(NSURL *u, NSString *tag) {
    if (!u) return;
    if ([NSThread isMainThread]) {
        hu_gaodemap_openNow(u, tag);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ hu_gaodemap_openNow(u, tag); });
    }
}

#pragma mark - Hooks

%hook UIApplication

- (void)openURL:(NSURL *)url options:(NSDictionary *)options
        completionHandler:(void (^)(BOOL))completionHandler {
    NSURL *m = hu_gaodemap_rewriteURL(url);
    hu_gaodemap_log([NSString stringWithFormat:@"入口 UIApplication.openURL:options: %@%@",
                     hu_gaodemap_desc(url), m ? @" →已改写" : @""]);
    %orig(m ? m : url, options, completionHandler);
}

- (BOOL)openURL:(NSURL *)url {
    NSURL *m = hu_gaodemap_rewriteURL(url);
    hu_gaodemap_log([NSString stringWithFormat:@"入口 UIApplication.openURL: %@%@",
                     hu_gaodemap_desc(url), m ? @" →已改写" : @""]);
    return %orig(m ? m : url);
}

%end

%hook LSApplicationWorkspace

- (BOOL)openURL:(NSURL *)url {
    NSURL *m = hu_gaodemap_rewriteURL(url);
    hu_gaodemap_log([NSString stringWithFormat:@"入口 LSApplicationWorkspace.openURL: %@%@",
                     hu_gaodemap_desc(url), m ? @" →已改写" : @""]);
    return %orig(m ? m : url);
}

- (BOOL)openURL:(NSURL *)url withOptions:(NSDictionary *)options {
    NSURL *m = hu_gaodemap_rewriteURL(url);
    hu_gaodemap_log([NSString stringWithFormat:@"入口 LSApplicationWorkspace.openURL:withOptions: %@%@",
                     hu_gaodemap_desc(url), m ? @" →已改写" : @""]);
    return %orig(m ? m : url, options);
}

- (BOOL)openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options {
    NSURL *m = hu_gaodemap_rewriteURL(url);
    hu_gaodemap_log([NSString stringWithFormat:@"入口 LSApplicationWorkspace.openSensitiveURL:withOptions: %@%@",
                     hu_gaodemap_desc(url), m ? @" →已改写" : @""]);
    return %orig(m ? m : url, options);
}

%end

%hook MKMapItem

- (BOOL)openInMapsWithLaunchOptions:(NSDictionary *)launchOptions {
    NSURL *u = hu_gaodemap_urlForMapItem(self);
    if (u) {
        hu_gaodemap_openAsync(u, @"MKMapItem");
        return YES;
    }
    double lat = 0, lon = 0; BOOL has = NO; NSString *nm = nil;
    hu_gaodemap_placeInfo(self, &lat, &lon, &has, &nm);
    hu_gaodemap_log([NSString stringWithFormat:@"入口 MKMapItem.openInMapsWithLaunchOptions 未命中 name=%@ lat=%.6f lon=%.6f has=%d",
                     nm ?: @"-", lat, lon, (int)has]);
    return %orig(launchOptions);
}

- (void)openInMapsWithLaunchOptions:(NSDictionary *)launchOptions
                          fromScene:(id)scene
                  completionHandler:(void (^)(BOOL))completionHandler {
    NSURL *u = hu_gaodemap_urlForMapItem(self);
    if (u) {
        hu_gaodemap_openAsync(u, @"MKMapItem(fromScene)");
        if (completionHandler) completionHandler(YES);
        return;
    }
    double lat = 0, lon = 0; BOOL has = NO; NSString *nm = nil;
    hu_gaodemap_placeInfo(self, &lat, &lon, &has, &nm);
    hu_gaodemap_log([NSString stringWithFormat:@"入口 MKMapItem.openInMaps(fromScene) 未命中 name=%@ lat=%.6f lon=%.6f has=%d",
                     nm ?: @"-", lat, lon, (int)has]);
    %orig(launchOptions, scene, completionHandler);
}

+ (BOOL)openMapsWithItems:(NSArray *)mapItems launchOptions:(NSDictionary *)launchOptions {
    NSURL *u = hu_gaodemap_urlForMapItems(mapItems);
    if (u) {
        hu_gaodemap_openAsync(u, @"MKMapItems");
        return YES;
    }
    hu_gaodemap_log([NSString stringWithFormat:@"入口 MKMapItem.openMapsWithItems count=%lu 未命中",
                     (unsigned long)([mapItems isKindOfClass:NSArray.class] ? mapItems.count : 0)]);
    return %orig(mapItems, launchOptions);
}

%end
