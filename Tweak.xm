#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#include <net/if.h>
#include <string.h>

// ============================================================
//  高德 CarPlay TBT 抓取器 v5.2
//  v5.1: 修好距离（NSInvocation 取 NSMeasurement.doubleValue），仪表已显示 32m
//  v5.2: 根据 HUD 转储发现 —— 指令藏在 CPManeuver 的
//        instructionVariants / attributedInstructionVariants（数组套 NSAttributedString）
//        转向图标在 symbolSet(CPImageSet)，type=255 是高德自定义图标不是标准枚举
//        【新增】flatten 递归展开字符串/富文本/数组/字典，取真实中文指令
//        【新增】dump symbolSet 内部图像，定位转向箭头
// ============================================================

static NSString *const kTitle = @"高德TBT v5.2 诊断";
static const int kUDPPort = 8899;

#pragma mark - 全局状态
static UILabel *hudLabel = nil;

static NSInteger setterHits = 0;
static NSString *setterRaw = @"(未触发)";
static NSInteger estHits = 0;
static NSString *estRawDist = @"-";
static NSString *estRawInst = @"-";
static NSInteger typeHits = 0;
static NSInteger lastType = -1;

static NSString *maneuverDump = @"(未dump)";
static NSString *estimatesDump = @"(未dump)";
static NSString *variantsText = @"(未提取)";
static NSString *symbolDump = @"(未dump)";

static NSMutableString *hookStatus = nil;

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

// 【v5.2 核心】递归展开：NSString / NSAttributedString / NSNumber / NSArray / NSDictionary
// 把 "U8fdb\U5165" 这类 description 转义还原成真实中文「进入」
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

// NSMeasurement → double（v5.1 已验证可用）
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
        if (ret && ret[0] == '@') {
            id v = safeGet(obj, @"doubleValue");
            if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v doubleValue];
        }
    }
    return -1;
}

// 转储对象内部对象型 ivar，用 flatten 展开（避免中文变 \U 转义）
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
        NSString *vs = flatten(val, 0);
        if (vs.length > 40) vs = [[vs substringToIndex:40] stringByAppendingString:@"…"];
        [s appendFormat:@"%@=%@  ", name, vs];
    }
    free(ivars);
    if (s.length == 0) [s appendFormat:@"<%@ 无对象ivar>", NSStringFromClass([obj class])];
    if (s.length > 500) s = [NSMutableString stringWithString:[s substringToIndex:500]];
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
        hudLabel.frame = CGRectMake(8, top, win.bounds.size.width - 16, 460);
        hudLabel.text = @"等待 hook 触发…\n(启动高德 CarPlay 导航后自动刷新)";
    });
}

static void refreshHUD(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ensureHUD();
        if (!hudLabel) return;
        NSMutableString *t = [NSMutableString string];
        [t appendFormat:@"✅ 高德TBT v5.2 诊断\n"];
        [t appendFormat:@"est×%ld dist=%@ type×%ld=%ld\n",
            (long)estHits, estRawDist, (long)typeHits, (long)lastType];
        [t appendFormat:@"指令展开: %@\n", variantsText];
        [t appendFormat:@"━━ 发包 ×%ld ━━\n", (long)sentCount];
        [t appendFormat:@"指令:%@ type:%ld 距:%.0fm\n",
            cachedInstruction, (long)cachedTurnType, cachedDist];
        [t appendFormat:@"%@\n", lastJson];
        [t appendFormat:@"━━ symbol ━━\n%@\n", symbolDump];
        [t appendFormat:@"━━ maneuver ━━\n%@\n", maneuverDump];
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
        NSLog(@"[AMapTBT] v5.2 emit(%@) json=%@", trigger, json);
        sendTBTUDP(json);
        refreshHUD();
    }
}

#pragma mark - Hook 实现
static void hook_updateEstimates(id self, SEL _cmd, id estimates, id maneuver) {
    @autoreleasepool {
        estHits++;
        id distObj = safeGet(estimates, @"distanceRemaining");
        double dist = numOf(distObj);
        estRawDist = (dist >= 0) ? [NSString stringWithFormat:@"%.0fm", dist] : strOf(distObj);

        // 【v5.2 核心】从 variants 提取真实中文指令
        NSString *iv = flatten(safeGet(maneuver, @"instructionVariants"), 0);
        NSString *aiv = flatten(safeGet(maneuver, @"attributedInstructionVariants"), 0);
        NSString *best = iv.length >= aiv.length ? iv : aiv;   // 取信息量更大的
        if (best.length > 0) {
            variantsText = best.length > 60 ? [best substringToIndex:60] : best;
            cachedInstruction = best;
        }

        // 首次转储 maneuver / symbolSet / estimates
        if ([maneuverDump isEqualToString:@"(未dump)"]) {
            maneuverDump = dumpObject(maneuver);
            id sym = safeGet(maneuver, @"symbolSet");
            symbolDump = sym ? dumpObject(sym) : @"(symbolSet=nil)";
            // 再取 attributedInstruction/instruction 原始值兜底
            NSString *rawI = flatten(safeGet(maneuver, @"instruction"), 0);
            NSString *rawA = flatten(safeGet(maneuver, @"attributedInstruction"), 0);
            if (best.length == 0 && rawA.length > 0) {
                variantsText = rawA; cachedInstruction = rawA;
            } else if (best.length == 0 && rawI.length > 0) {
                variantsText = rawI; cachedInstruction = rawI;
            }
            NSLog(@"[AMapTBT] v5.2 maneuver dump: %@", maneuverDump);
            NSLog(@"[AMapTBT] v5.2 symbol dump: %@", symbolDump);
        }
        if ([estimatesDump isEqualToString:@"(未dump)"]) {
            estimatesDump = dumpObject(estimates);
        }

        if (dist >= 0) cachedDist = dist;
        NSLog(@"[AMapTBT] v5.2 estimates dist=%.0f inst=%@", dist, cachedInstruction);
        emitTBT(@"estimates");
    }
}

static void hook_setInstruction(id self, SEL _cmd, id value) {
    @autoreleasepool {
        NSString *s = flatten(value, 0);
        setterHits++;
        setterRaw = (s.length > 0) ? s : @"(空)";
        if (s.length > 0 && ![s isEqualToString:@"-"]) cachedInstruction = s;
        if ([maneuverDump isEqualToString:@"(未dump)"]) maneuverDump = dumpObject(self);
        NSLog(@"[AMapTBT] v5.2 setter指令=[%@]", s);
        emitTBT(@"setter");
    }
}

static void hook_setManeuverType(id self, SEL _cmd, NSInteger type) {
    typeHits++;
    lastType = type;
    // 不再直接当有效 type 用：高德 type=255 是自定义图标
    if (type >= 0 && type <= 30) cachedTurnType = type;
    NSLog(@"[AMapTBT] v5.2 maneuverType=%ld", (long)type);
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
        // 父类方法，子类覆盖
    } else {
        method_setImplementation(m, newImp);
    }
    [hookStatus appendFormat:@"%@✓ ", selName];
    NSLog(@"[AMapTBT] hook 成功: %@ %@", className, selName);
}

#pragma mark - 入口
__attribute__((constructor)) static void AMapTBTInit(void) {
    hookStatus = [NSMutableString string];
    NSLog(@"[AMapTBT] v5.2 dylib loaded (UDP %d)", kUDPPort);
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
        NSLog(@"[AMapTBT] v5.2 hooks installed: %@", hookStatus);
        refreshHUD();
    });
}
