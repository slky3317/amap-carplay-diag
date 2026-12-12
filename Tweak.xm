#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#include <net/if.h>
#include <string.h>

// ============================================================
//  高德 CarPlay TBT 抓取器 v5.1  (诊断版)
//  v1: 证实 iOS16.2 无 metadata 通道
//  v2: hook CPManeuver 抓到真实 TBT（859m寺慈线 / 指令←）
//  v3: +UDP 发送，但误删 setter hook
//  v4: 恢复 setter hook，但 length>1 把单字符指令"←"当空值过滤
//  v5: length>1 → length>0；HUD 分项诊断
//  v5.1【核心修复】numOf 用 NSInvocation 取 NSMeasurement.doubleValue
//       —— v5 用 performSelector 取 C double 标量恒失败 → dist=-1
//       实测原始数据 value:174/130/87 unit:m 是真值，只是没取出来
//  v5.1【诊断增强】转储 maneuver / estimates 对象内部 ivar，
//       一次装机即可定位 instruction 到底藏在哪个字段
// ============================================================

static NSString *const kTitle = @"高德TBT v5.1 诊断";
static const int kUDPPort = 8899;

#pragma mark - 全局状态（分项诊断）
static UILabel *hudLabel = nil;

static NSInteger setterHits = 0;
static NSString *setterRaw = @"(未触发)";
static NSInteger estHits = 0;
static NSString *estRawDist = @"-";
static NSString *estRawInst = @"-";
static NSInteger typeHits = 0;
static NSInteger lastType = -1;

// v5.1 对象内部转储
static NSString *maneuverDump = @"(未dump)";
static NSString *estimatesDump = @"(未dump)";

// hook 安装状态
static NSMutableString *hookStatus = nil;

// 实际发包用
static NSString *cachedInstruction = @"-";
static NSInteger cachedTurnType = -1;
static double cachedDist = -1;

static NSInteger sentCount = 0;
static NSString *lastJson = @"尚未发送";

#pragma mark - 安全读取
static id safeGet(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    return [obj performSelector:sel];
#pragma clang diagnostic pop
}

static NSString *strOf(id obj) {
    if (!obj) return @"-";
    if ([obj isKindOfClass:[NSString class]]) return obj;
    if ([obj isKindOfClass:[NSAttributedString class]]) return [(NSAttributedString *)obj string];
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj stringValue];
    return [obj description];
}

// 【v5.1 核心修复】取数值：兼容 NSMeasurement(doubleValue 返回 C double)
// 以及 NSNumber / 返回对象型 doubleValue 的情况
static double numOf(id obj) {
    if (!obj) return -1;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj doubleValue];
    SEL sel = @selector(doubleValue);
    if ([obj respondsToSelector:sel]) {
        NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
        const char *ret = [sig methodReturnType];
        if (ret && strcmp(ret, "d") == 0) {
            // NSMeasurement.doubleValue → C double（v5 用 performSelector 取不到）
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setSelector:sel];
            [inv invokeWithTarget:obj];
            double d = -1;
            [inv getReturnValue:&d];
            return d;
        }
        if (ret && ret[0] == '@') {
            id v = safeGet(obj, @"doubleValue");
            if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v doubleValue];
        }
    }
    return -1;
}

// 【v5.1 诊断】转储对象内部对象型 ivar（只取 '@' 类型，避免非对象 ivar 崩溃）
static NSString *dumpObject(id obj) {
    if (!obj) return @"(nil)";
    NSMutableString *s = [NSMutableString string];
    unsigned int n = 0;
    Ivar *ivars = class_copyIvarList([obj class], &n);
    for (unsigned int i = 0; i < n; i++) {
        const char *enc = ivar_getTypeEncoding(ivars[i]);
        if (!enc || enc[0] != '@') continue;
        const char *cn = ivar_getName(ivars[i]);
        if (!cn) continue;
        NSString *name = [NSString stringWithUTF8String:cn];
        id val = nil;
        @try { val = object_getIvar(obj, ivars[i]); }
        @catch (__unused NSException *e) { val = @"<读取失败>"; }
        NSString *vs = strOf(val);
        if (vs.length > 22) vs = [[vs substringToIndex:22] stringByAppendingString:@"…"];
        [s appendFormat:@"%@=%@  ", name, vs];
    }
    free(ivars);
    if (s.length == 0) [s appendFormat:@"<%@ 无对象ivar>", NSStringFromClass([obj class])];
    if (s.length > 360) s = [NSMutableString stringWithString:[s substringToIndex:360]];
    return s;
}

#pragma mark - UDP 自适应发送
static void sendTBTUDP(NSString *json) {
    const char *payload = [json UTF8String];
    size_t len = strlen(payload);
    struct ifaddrs *ifaddr = NULL, *ifa = NULL;
    if (getifaddrs(&ifaddr) == -1) return;

    int sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) { freeifaddrs(ifaddr); return; }
    int on = 1;
    setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &on, sizeof(on));

    for (ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (strncmp(ifa->ifa_name, "lo", 2) == 0) continue;
        struct sockaddr_in *a = (struct sockaddr_in *)ifa->ifa_addr;
        struct sockaddr_in *m = (struct sockaddr_in *)ifa->ifa_netmask;
        if (!m) continue;
        uint32_t ip = ntohl(a->sin_addr.s_addr);
        uint32_t mask = ntohl(m->sin_addr.s_addr);
        if (ip == 0) continue;
        uint32_t bcast = ip | (~mask);
        uint32_t gw = (ip & mask) | 1;

        struct sockaddr_in dst;
        memset(&dst, 0, sizeof(dst));
        dst.sin_family = AF_INET;
        dst.sin_port = htons(kUDPPort);
        dst.sin_addr.s_addr = htonl(bcast);
        sendto(sock, payload, len, 0, (struct sockaddr *)&dst, sizeof(dst));
        dst.sin_addr.s_addr = htonl(gw);
        sendto(sock, payload, len, 0, (struct sockaddr *)&dst, sizeof(dst));
    }
    close(sock);
    freeifaddrs(ifaddr);
    sentCount++;
}

#pragma mark - 悬浮窗
static void ensureHUD(void) {
    if (hudLabel && hudLabel.superview) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = nil;
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (scene.activationState == UISceneActivationStateForegroundActive &&
                    [scene isKindOfClass:[UIWindowScene class]]) {
                    for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                        if (w.isKeyWindow) { win = w; break; }
                    }
                }
            }
        } else {
            win = [UIApplication sharedApplication].keyWindow;
        }
        if (!win) return;
        if (!hudLabel) {
            hudLabel = [[UILabel alloc] init];
            hudLabel.numberOfLines = 0;
            hudLabel.font = [UIFont fontWithName:@"Menlo" size:9];
            hudLabel.textColor = [UIColor whiteColor];
            hudLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.80];
            hudLabel.layer.cornerRadius = 6;
            hudLabel.clipsToBounds = YES;
            hudLabel.tag = 882377;
        }
        [hudLabel removeFromSuperview];
        [win addSubview:hudLabel];
        CGFloat top = win.safeAreaInsets.top + 6;
        hudLabel.frame = CGRectMake(8, top, win.bounds.size.width - 16, 420);
        hudLabel.text = @"等待 hook 触发…\n(启动高德 CarPlay 导航后自动刷新)";
    });
}

static void refreshHUD(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ensureHUD();
        if (!hudLabel) return;
        NSMutableString *t = [NSMutableString string];
        [t appendFormat:@"✅ 高德TBT v5.1 诊断\n"];
        [t appendFormat:@"setter×%ld [%@]\n", (long)setterHits, setterRaw];
        [t appendFormat:@"estimates×%ld\n  dist=%@\n", (long)estHits, estRawDist];
        [t appendFormat:@"type×%ld = %ld\n", (long)typeHits, (long)lastType];
        [t appendFormat:@"━━ 发包 ━━\n"];
        [t appendFormat:@"×%ld 指令:%@ type:%ld 距:%.0fm\n",
            (long)sentCount, cachedInstruction, (long)cachedTurnType, cachedDist];
        [t appendFormat:@"%@\n", lastJson];
        [t appendFormat:@"━━ maneuver ━━\n%@\n", maneuverDump];
        [t appendFormat:@"━━ estimates ━━\n%@\n", estimatesDump];
        hudLabel.text = t;
    });
}

#pragma mark - 统一发包
static void emitTBT(NSString *trigger) {
    @autoreleasepool {
        NSString *inst = (cachedInstruction.length > 0) ? cachedInstruction : @"-";
        NSString *esc = [[inst stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                          stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
        long long ts = (long long)([[NSDate date] timeIntervalSince1970] * 1000);
        NSString *json = [NSString stringWithFormat:
            @"{\"inst\":\"%@\",\"type\":%ld,\"dist\":%.0f,\"src\":\"amap\",\"ts\":%lld}",
            esc, (long)cachedTurnType, cachedDist, ts];
        lastJson = [NSString stringWithFormat:@"来源:%@ | %@", trigger, json];
        NSLog(@"[AMapTBT] v5.1 emit(%@) json=%@", trigger, json);
        sendTBTUDP(json);
        refreshHUD();
    }
}

#pragma mark - Hook 实现

// CPNavigationSession / CPMapTemplate: updateTravelEstimates:forManeuver:
static void hook_updateEstimates(id self, SEL _cmd, id estimates, id maneuver) {
    @autoreleasepool {
        estHits++;
        id distObj = safeGet(estimates, @"distanceRemaining");
        double dist = numOf(distObj);           // 【v5.1 修复】真实距离
        estRawDist = (dist >= 0) ? [NSString stringWithFormat:@"%.0fm ←%@", dist, NSStringFromClass([distObj class])]
                                 : strOf(distObj);

        // 【v5.1 诊断】首次转储对象内部，定位 instruction 字段
        if ([maneuverDump isEqualToString:@"(未dump)"]) {
            maneuverDump = dumpObject(maneuver);
            NSLog(@"[AMapTBT] v5.1 maneuver dump: %@", maneuverDump);
        }
        if ([estimatesDump isEqualToString:@"(未dump)"]) {
            estimatesDump = dumpObject(estimates);
            NSLog(@"[AMapTBT] v5.1 estimates dump: %@", estimatesDump);
        }

        NSString *instruction = strOf(safeGet(maneuver, @"instruction"));
        NSString *attributed = strOf(safeGet(maneuver, @"attributedInstruction"));
        NSString *inst = (instruction.length > 0) ? instruction : attributed;
        estRawInst = inst;

        if (dist >= 0) cachedDist = dist;
        if (inst.length > 0 && ![inst isEqualToString:@"-"]) {
            cachedInstruction = inst;
        }
        NSLog(@"[AMapTBT] v5.1 estimates dist=%.0f inst=%@", dist, inst);
        emitTBT(@"estimates");
    }
}

// CPManeuver: setInstruction: / setAttributedInstruction:
static void hook_setInstruction(id self, SEL _cmd, id value) {
    @autoreleasepool {
        NSString *s = strOf(value);
        setterHits++;
        setterRaw = (s.length > 0) ? s : @"(空)";
        if ([maneuverDump isEqualToString:@"(未dump)"]) {
            maneuverDump = dumpObject(self);
        }
        if (s.length > 0 && ![s isEqualToString:@"-"]) {
            cachedInstruction = s;
        }
        NSLog(@"[AMapTBT] v5.1 setter指令=[%@]", s);
        emitTBT(@"setter");
    }
}

// CPManeuver: setManeuverType:
static void hook_setManeuverType(id self, SEL _cmd, NSInteger type) {
    typeHits++;
    lastType = type;
    cachedTurnType = type;
    NSLog(@"[AMapTBT] v5.1 maneuverType=%ld", (long)type);
    refreshHUD();
}

#pragma mark - Hook 安装
static void swizzleMethod(NSString *className, NSString *selName, IMP newImp) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        [hookStatus appendFormat:@"%@类无 ", className];
        NSLog(@"[AMapTBT] 类不存在: %@", className);
        return;
    }
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        [hookStatus appendFormat:@"%@.%@无 ", className, selName];
        NSLog(@"[AMapTBT] 方法不存在: %@ %@", className, selName);
        return;
    }
    const char *types = method_getTypeEncoding(m);
    if (class_addMethod(cls, sel, newImp, types)) {
        // 父类方法，子类新增覆盖
    } else {
        method_setImplementation(m, newImp);
    }
    [hookStatus appendFormat:@"%@✓ ", selName];
    NSLog(@"[AMapTBT] hook 成功: %@ %@", className, selName);
}

#pragma mark - 入口
__attribute__((constructor)) static void AMapTBTInit(void) {
    hookStatus = [NSMutableString string];
    NSLog(@"[AMapTBT] v5.1 dylib loaded (UDP %d)", kUDPPort);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        dlopen("/System/Library/Frameworks/CarPlay.framework/CarPlay", RTLD_LAZY);
        swizzleMethod(@"CPNavigationSession", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);
        swizzleMethod(@"CPMapTemplate", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);
        swizzleMethod(@"CPManeuver", @"setInstruction:", (IMP)hook_setInstruction);
        swizzleMethod(@"CPManeuver", @"setAttributedInstruction:", (IMP)hook_setInstruction);
        swizzleMethod(@"CPManeuver", @"setManeuverType:", (IMP)hook_setManeuverType);
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                   usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ ensureHUD(); });
        }];
        ensureHUD();
        NSLog(@"[AMapTBT] v5.1 hooks installed: %@", hookStatus);
        refreshHUD();
    });
}
