#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#include <net/if.h>
#include <string.h>

// ============================================================
//  高德 CarPlay TBT 抓取器 v5.3 —— 全量导航数据诊断
//  v5.2: 从 instructionVariants 提取真实中文指令（已验证）
//  v5.3: 目标 = 摸清高德是否有 ETA / 剩余总距离 / 剩余时间
//        【新增】dumpAll 转储所有 ivar（含 double/int 标量）
//        【新增】dump CPTrip / CPRoute / routeChoices 结构
//        【新增】hook updateTravelEstimates:forTrip:（若存在）
//        【新增】尽力取 timeRemaining，发包增加 time/total 字段
// ============================================================

static NSString *const kTitle = @"高德TBT v5.3 全量诊断";
static const int kUDPPort = 8899;

#pragma mark - 全局状态
static UILabel *hudLabel = nil;

static NSInteger estHits = 0;
static NSInteger tripHits = 0;
static NSInteger setterHits = 0;
static NSInteger typeHits = 0;
static NSInteger lastType = -1;

static NSString *estDump = @"(未dump)";
static NSString *maneuverDump = @"(未dump)";
static NSString *tripDump = @"(未dump)";
static NSString *symbolDump = @"(未dump)";

static NSString *cachedInstruction = @"-";
static NSInteger cachedTurnType = -1;
static double cachedDist = -1;
static double cachedTime = -1;
static double cachedTotal = -1;

static NSInteger sentCount = 0;
static NSString *lastJson = @"尚未发送";
static NSMutableString *hookStatus = nil;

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

static NSString *flatten(id obj, int depth) {
    if (!obj || depth > 5) return @"";
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;
    if ([obj isKindOfClass:[NSAttributedString class]]) return [(NSAttributedString *)obj string];
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj stringValue];
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *parts = [NSMutableArray array];
        for (id x in (NSArray *)obj) {
            NSString *s = flatten(x, depth + 1);
            if (s.length > 0) [parts addObject:s];
        }
        return [parts componentsJoinedByString:@"|"];
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableArray *parts = [NSMutableArray array];
        for (id k in (NSDictionary *)obj) {
            NSString *s = flatten([(NSDictionary *)obj objectForKey:k], depth + 1);
            if (s.length > 0) [parts addObject:s];
        }
        return [parts componentsJoinedByString:@"|"];
    }
    return [obj description];
}

// 按返回类型正确取数值（NSMeasurement / NSNumber / double / NSTimeInterval）
static double numOf(id obj) {
    if (!obj) return -1;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj doubleValue];
    SEL sel = @selector(doubleValue);
    if ([obj respondsToSelector:sel]) {
        NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
        const char *ret = [sig methodReturnType];
        if (ret && strcmp(ret, "d") == 0) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setSelector:sel];
            [inv invokeWithTarget:obj];
            double d = -1;
            [inv getReturnValue:&d];
            return d;
        }
    }
    return -1;
}

// 【v5.3 核心】转储所有 ivar，含对象 + double/int/bool 标量
static NSString *dumpAll(id obj, int maxLen) {
    if (!obj) return @"(nil)";
    NSMutableString *s = [NSMutableString string];
    unsigned int n = 0;
    Ivar *ivars = class_copyIvarList([obj class], &n);
    for (unsigned int i = 0; i < n; i++) {
        const char *cn = ivar_getName(ivars[i]);
        if (!cn) continue;
        NSString *name = [NSString stringWithUTF8String:cn];
        const char *enc = ivar_getTypeEncoding(ivars[i]);
        char t = enc ? enc[0] : '?';
        NSString *vs = @"";
        if (t == '@') {
            id val = nil;
            @try { val = object_getIvar(obj, ivars[i]); }
            @catch (__unused NSException *e) { val = @"<err>"; }
            vs = flatten(val, 0);
        } else if (t == 'd' || t == 'f') {
            // KVC 取标量会装箱成 NSNumber
            id val = nil;
            @try { val = [obj valueForKey:name]; } @catch (__unused NSException *e) {}
            vs = val ? strOf(val) : @"?";
        } else if (t == 'i' || t == 'l' || t == 'q' || t == 'I' || t == 'L' || t == 'Q' || t == 's' || t == 'B' || t == 'c') {
            id val = nil;
            @try { val = [obj valueForKey:name]; } @catch (__unused NSException *e) {}
            vs = val ? strOf(val) : @"?";
        } else {
            vs = [NSString stringWithFormat:@"<%c>", t];
        }
        if (vs.length > 40) vs = [[vs substringToIndex:40] stringByAppendingString:@"…"];
        [s appendFormat:@"%@=%@  ", name, vs];
        if (s.length > maxLen) break;
    }
    free(ivars);
    if (s.length == 0) [s appendFormat:@"<%@ 无ivar>", NSStringFromClass([obj class])];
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
            hudLabel.font = [UIFont fontWithName:@"Menlo" size:8];
            hudLabel.textColor = [UIColor whiteColor];
            hudLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.80];
            hudLabel.layer.cornerRadius = 6;
            hudLabel.clipsToBounds = YES;
            hudLabel.tag = 882377;
        }
        [hudLabel removeFromSuperview];
        [win addSubview:hudLabel];
        CGFloat top = win.safeAreaInsets.top + 6;
        hudLabel.frame = CGRectMake(8, top, win.bounds.size.width - 16, 600);
        hudLabel.text = @"等待 hook 触发…\n(启动高德 CarPlay 导航后自动刷新)";
    });
}

static void refreshHUD(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ensureHUD();
        if (!hudLabel) return;
        NSMutableString *t = [NSMutableString string];
        [t appendFormat:@"✅ 高德TBT v5.3 全量诊断\n"];
        [t appendFormat:@"est×%ld trip×%ld type×%ld=%ld\n",
            (long)estHits, (long)tripHits, (long)typeHits, (long)lastType];
        [t appendFormat:@"dist=%.0f time=%.0f total=%.0f\n",
            cachedDist, cachedTime, cachedTotal];
        [t appendFormat:@"指令:%@\n", cachedInstruction];
        [t appendFormat:@"━━ 发包×%ld ━━\n%@\n", (long)sentCount, lastJson];
        [t appendFormat:@"━━ estimates ━━\n%@\n", estDump];
        [t appendFormat:@"━━ maneuver ━━\n%@\n", maneuverDump];
        [t appendFormat:@"━━ symbolSet ━━\n%@\n", symbolDump];
        [t appendFormat:@"━━ trip ━━\n%@\n", tripDump];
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
        // 增加 time(剩余秒) / total(剩余总距离m) / type(转向)
        NSString *json = [NSString stringWithFormat:
            @"{\"inst\":\"%@\",\"type\":%ld,\"dist\":%.0f,\"time\":%.0f,\"total\":%.0f,\"src\":\"amap\",\"ts\":%lld}",
            esc, (long)cachedTurnType, cachedDist, cachedTime, cachedTotal, ts];
        lastJson = [NSString stringWithFormat:@"%@ | %@", trigger, json];
        NSLog(@"[AMapTBT] v5.3 emit(%@) %@", trigger, json);
        sendTBTUDP(json);
        refreshHUD();
    }
}

#pragma mark - Hook: forManeuver（机动级）
static void hook_updateEstimates(id self, SEL _cmd, id estimates, id maneuver) {
    @autoreleasepool {
        estHits++;

        // 距离（已验证）
        id distObj = safeGet(estimates, @"distanceRemaining");
        double dist = numOf(distObj);
        if (dist >= 0) cachedDist = dist;

        // 【v5.3 尽力取】timeRemaining（剩余时间）
        id timeObj = safeGet(estimates, @"timeRemaining");
        double time = numOf(timeObj);
        if (time < 0) {
            NSNumber *n = safeGet(estimates, @"timeRemaining");
            if ([n isKindOfClass:[NSNumber class]]) time = n.doubleValue;
        }
        if (time >= 0) cachedTime = time;

        // 指令（v5.2 已验证）
        NSString *iv = flatten(safeGet(maneuver, @"instructionVariants"), 0);
        NSString *aiv = flatten(safeGet(maneuver, @"attributedInstructionVariants"), 0);
        NSString *best = iv.length >= aiv.length ? iv : aiv;
        if (best.length == 0) best = flatten(safeGet(maneuver, @"attributedInstruction"), 0);
        if (best.length == 0) best = flatten(safeGet(maneuver, @"instruction"), 0);
        if (best.length > 0) cachedInstruction = best;

        // 首次全量转储
        if ([estDump isEqualToString:@"(未dump)"]) {
            estDump = dumpAll(estimates, 500);
            maneuverDump = dumpAll(maneuver, 700);
            id sym = safeGet(maneuver, @"symbolSet");
            symbolDump = sym ? dumpAll(sym, 300) : @"(symbolSet=nil)";
            // trip 结构：self 可能是 CPNavigationSession / CPMapTemplate
            id trip = safeGet(self, @"trip");
            if (!trip) trip = safeGet(self, @"currentTrip");
            tripDump = trip ? dumpAll(trip, 800) : @"(self无trip属性)";
            NSLog(@"[AMapTBT] v5.3 estimates=%@", estDump);
            NSLog(@"[AMapTBT] v5.3 maneuver=%@", maneuverDump);
            NSLog(@"[AMapTBT] v5.3 symbol=%@", symbolDump);
            NSLog(@"[AMapTBT] v5.3 trip=%@", tripDump);
        }

        NSLog(@"[AMapTBT] v5.3 est dist=%.0f time=%.0f inst=%@", dist, time, cachedInstruction);
        emitTBT(@"estimates");
    }
}

#pragma mark - Hook: forTrip（全程级，若存在）
static void hook_updateEstimatesTrip(id self, SEL _cmd, id estimates, id trip) {
    @autoreleasepool {
        tripHits++;
        id distObj = safeGet(estimates, @"distanceRemaining");
        double d = numOf(distObj);
        if (d >= 0) cachedTotal = d;
        id timeObj = safeGet(estimates, @"timeRemaining");
        double tm = numOf(timeObj);
        if (tm >= 0) cachedTime = tm;
        if ([tripDump isEqualToString:@"(未dump)"] || tripHits == 1) {
            tripDump = [NSString stringWithFormat:@"trip=%@ | est=%@",
                        trip ? dumpAll(trip, 500) : @"nil", dumpAll(estimates, 400)];
        }
        NSLog(@"[AMapTBT] v5.3 forTrip dist=%.0f time=%.0f", d, tm);
        emitTBT(@"forTrip");
    }
}

static void hook_setInstruction(id self, SEL _cmd, id value) {
    @autoreleasepool {
        setterHits++;
        NSString *s = flatten(value, 0);
        if (s.length > 0) cachedInstruction = s;
        NSLog(@"[AMapTBT] v5.3 setter=[%@]", s);
    }
}

static void hook_setManeuverType(id self, SEL _cmd, NSInteger type) {
    typeHits++;
    lastType = type;
    if (type >= 0 && type <= 30) cachedTurnType = type;
    NSLog(@"[AMapTBT] v5.3 maneuverType=%ld", (long)type);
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
    } else {
        method_setImplementation(m, newImp);
    }
    [hookStatus appendFormat:@"%@✓ ", selName];
    NSLog(@"[AMapTBT] hook 成功: %@ %@", className, selName);
}

#pragma mark - 入口
__attribute__((constructor)) static void AMapTBTInit(void) {
    hookStatus = [NSMutableString string];
    NSLog(@"[AMapTBT] v5.3 dylib loaded (UDP %d)", kUDPPort);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        dlopen("/System/Library/Frameworks/CarPlay.framework/CarPlay", RTLD_LAZY);
        swizzleMethod(@"CPNavigationSession", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);
        swizzleMethod(@"CPMapTemplate", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);
        swizzleMethod(@"CPNavigationSession", @"updateTravelEstimates:forTrip:", (IMP)hook_updateEstimatesTrip);
        swizzleMethod(@"CPMapTemplate", @"updateTravelEstimates:forTrip:", (IMP)hook_updateEstimatesTrip);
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
        NSLog(@"[AMapTBT] v5.3 hooks installed: %@", hookStatus);
        refreshHUD();
    });
}
