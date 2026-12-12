#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#include <net/if.h>
#include <string.h>

// ============================================================
//  高德 CarPlay TBT 抓取器 v5.4 —— 转向箭头修复 + 全量导航数据
//  v5.3: 全量 dump 找到 maneuverType=<C>(unsigned char) 与 routeChoices
//  v5.4:
//    【修复转向】KVC/ivar 直读 maneuverType 真值(0-30)，按 CarPlay 枚举映射成车机 turnId
//    【修复 type=255】不再用 NSInteger 读 setManeuverType: 参数(读错位)
//    【深挖 ETA】dump CPRouteChoice.expectedTravelTime(全程预计用时) + route.totalDistance
//    【深挖 total】dump routeChoices / initialTravelEstimates 全部字段
//    【保留】指令文字(v5.2)、距离(v5.1)、symbolSet、estimates 全量 dump
// ============================================================

static NSString *const kTitle = @"高德TBT v5.6 折叠HUD";
static const int kUDPPort = 8899;

#pragma mark - 全局状态
static UILabel *hudLabel = nil;
static UIButton *hudToggleBtn = nil;   // 展开/收起切换按钮
static BOOL hudExpanded = NO;          // 默认收起，避免挡屏幕
static BOOL hudUserClosed = NO;        // 用户主动隐藏后不再自动弹出

static NSInteger estHits = 0;
static NSInteger tripHits = 0;
static NSInteger setterHits = 0;
static NSInteger typeHits = 0;
static NSInteger lastType = -1;

static NSString *estDump = @"(未dump)";
static NSString *maneuverDump = @"(未dump)";
static NSString *tripDump = @"(未dump)";
static NSString *symbolDump = @"(未dump)";
static NSString *routeDump = @"(未dump)";

static NSString *cachedInstruction = @"-";
static NSInteger cachedTurnType = -1;      // 已映射成车机 turnId
static NSInteger cachedRawManeuver = -1;   // CarPlay 原始 maneuverType(0~30)
static double cachedDist = -1;
static double cachedTime = -1;
static double cachedTotal = -1;
static double cachedETA = -1;              // 全程预计剩余秒

static NSInteger sentCount = 0;
static NSString *lastJson = @"尚未发送";
static NSMutableString *hookStatus = nil;

// 【v5.5 核心】保存原始 IMP，hook 必须先调原方法再旁路抓数据
// 否则会吃掉高德对 CarPlay 屏幕的更新，导致卡片距离不动 / 时间错乱
static IMP origEstManeuver = NULL;   // CPNavigationSession or CPMapTemplate
static IMP origEstTrip = NULL;
static IMP origSetInstruction = NULL;
static IMP origSetAttributedInstruction = NULL;
static IMP origSetManeuverType = NULL;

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

// KVC 读标量(会装箱成 NSNumber)，专治 unsigned char / double / int ivar
static double numKVC(id obj, NSString *key) {
    if (!obj) return -1;
    id v = nil;
    @try { v = [obj valueForKey:key]; }
    @catch (__unused NSException *e) { return -1; }
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v doubleValue];
    return -1;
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

// 按返回类型正确取数值（NSMeasurement / NSNumber）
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

// 【v5.4 核心1】读 CPManeuver.maneuverType 真值
//  ivar 编码是 'C'(unsigned char)，performSelector 按 NSInteger 读会得到 255 垃圾；
//  用 KVC 装箱 或 直接按 unsigned char 读 ivar 偏移。
static int maneuverTypeOf(id maneuver) {
    if (!maneuver) return -1;
    // 1) KVC 优先（CPManeuver 有公开 maneuverType 属性）
    double k = numKVC(maneuver, @"maneuverType");
    if (k >= 0 && k < 256) return (int)k;
    // 2) ivar 直按 unsigned char 读
    Ivar iv = class_getInstanceVariable([maneuver class], "maneuverType");
    if (!iv) iv = class_getInstanceVariable([maneuver class], "_maneuverType");
    if (iv) {
        unsigned char *base = (unsigned char *)(__bridge void *)maneuver;
        unsigned char c = *(base + ivar_getOffset(iv));
        return (int)c;
    }
    return -1;
}

// 【v5.4 核心2】CarPlay CPManeuverType(0~30) -> 车机 turnId
//  车机 turnId: 0x66左 0x67右 0x68靠左 0x69靠右 0x6a掉头左 0x6b掉头右
//               0x6d直行 0x6f出口左 0x70出口右 0x73环岛
static int cpTypeToTurnId(int t) {
    switch (t) {
        case 1: case 3: case 5: case 8: case 10:  return 0x66; // 左/靠左/并左/进左
        case 2: case 4: case 6: case 9: case 11:  return 0x67; // 右/靠右/并右/进右
        case 7: case 12: case 0:                return 0x6d; // 中/继续/无 = 直行
        case 13:                                 return 0x6a; // 掉头左
        case 14:                                 return 0x6b; // 掉头右
        case 15: case 16:                        return 0x73; // 环岛
        case 17:                                 return 0x6c; // 分叉左
        case 18:                                 return 0x6d; // 分叉右(近似)
        default:                                 return -1;
    }
}

// 转储所有 ivar，含对象 + 全标量(unsigned/signed char/int/double)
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
        } else if (t == 'd' || t == 'f' || t == 'i' || t == 'l' || t == 'q' ||
                   t == 'I' || t == 'L' || t == 'Q' || t == 's' || t == 'B' ||
                   t == 'c' || t == 'C') {
            // KVC 对 char/unsigned char/double 都会装箱成 NSNumber
            id val = nil;
            @try { val = [obj valueForKey:name]; } @catch (__unused NSException *e) {}
            vs = val ? strOf(val) : @"?";
        } else {
            vs = [NSString stringWithFormat:@"<%c>", t];
        }
        if (vs.length > 60) vs = [[vs substringToIndex:60] stringByAppendingString:@"…"];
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

#pragma mark - 悬浮窗（可折叠）
// 布局：收起 = 右上角一个小圆标（不挡视线）；展开 = 卡片面板，点按钮收起

static void applyHUDLayout(void) {
    if (!hudLabel || !hudLabel.superview) return;
    UIView *win = hudLabel.superview;
    CGFloat top = win.safeAreaInsets.top + 6;
    CGFloat w = win.bounds.size.width;

    if (hudExpanded) {
        hudLabel.hidden = NO;
        hudToggleBtn.backgroundColor = [UIColor colorWithRed:0.0 green:0.45 blue:0.85 alpha:0.92];
        [hudToggleBtn setTitle:@"收起" forState:UIControlStateNormal];
        hudLabel.frame = CGRectMake(8, top, w - 16, MIN(600, win.bounds.size.height - top - 40));
        hudToggleBtn.frame = CGRectMake(w - 8 - 54, top + 4, 50, 26);
    } else {
        // 收起：文字隐藏，只留一个小胶囊按钮
        hudLabel.hidden = YES;
        hudToggleBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
        [hudToggleBtn setTitle:@"TBT" forState:UIControlStateNormal];
        hudToggleBtn.frame = CGRectMake(w - 8 - 46, top, 42, 24);
    }
    [hudToggleBtn removeFromSuperview];
    [win addSubview:hudToggleBtn];   // 保证按钮在文字之上
}

static void refreshHUD(void);   // 前向声明

static void toggleHUDAction(id self, SEL _cmd) {
    hudExpanded = !hudExpanded;
    hudUserClosed = !hudExpanded;
    applyHUDLayout();
    if (hudExpanded) refreshHUD();
    NSLog(@"[AMapTBT] HUD %@", hudExpanded ? @"展开" : @"收起");
}

// 把 toggleHUDAction 注册成 @selector(TBT_toggleHUD) ，让按钮能直接触发
static void registerToggleSelector(void) {
    Class c = [UIButton class];
    SEL s = sel_registerName("TBT_toggleHUD");
    if (!class_getInstanceMethod(c, s)) {
        class_addMethod(c, s, (IMP)toggleHUDAction, "v@:");
    }
}

static void ensureHUD(void) {
    if (hudLabel && hudLabel.superview && hudToggleBtn && hudToggleBtn.superview) {
        applyHUDLayout();
        return;
    }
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
            hudLabel.userInteractionEnabled = NO;
        }
        if (!hudToggleBtn) {
            registerToggleSelector();
            hudToggleBtn = [UIButton buttonWithType:UIButtonTypeCustom];
            hudToggleBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
            [hudToggleBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            hudToggleBtn.layer.cornerRadius = 12;
            hudToggleBtn.clipsToBounds = YES;
            hudToggleBtn.tag = 882378;
            [hudToggleBtn addTarget:hudToggleBtn
                              action:sel_registerName("TBT_toggleHUD")
                    forControlEvents:UIControlEventTouchUpInside];
        }
        [hudLabel removeFromSuperview];
        [win addSubview:hudLabel];
        if (hudLabel.text.length == 0) {
            hudLabel.text = @"等待 hook 触发…\n(启动高德 CarPlay 导航后自动刷新)";
        }
        applyHUDLayout();
    });
}

static void refreshHUD(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        ensureHUD();
        if (!hudLabel) return;
        NSMutableString *t = [NSMutableString string];
        [t appendFormat:@"✅ 高德TBT v5.6 折叠HUD\n"];
        [t appendFormat:@"est×%ld trip×%ld rawType=%ld type=%ld\n",
            (long)estHits, (long)tripHits, (long)cachedRawManeuver, (long)cachedTurnType];
        [t appendFormat:@"dist=%.0f time=%.0f total=%.0f eta=%.0f\n",
            cachedDist, cachedTime, cachedTotal, cachedETA];
        [t appendFormat:@"指令:%@\n", cachedInstruction];
        [t appendFormat:@"━━ 发包×%ld ━━\n%@\n", (long)sentCount, lastJson];
        [t appendFormat:@"━━ route ━━\n%@\n", routeDump];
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
        // type = 车机 turnId(0x66左/0x67右/0x6d直行...)；rawType = CarPlay 原值(诊断)
        NSString *json = [NSString stringWithFormat:
            @"{\"inst\":\"%@\",\"type\":%ld,\"raw\":%ld,\"dist\":%.0f,\"time\":%.0f,\"total\":%.0f,\"eta\":%.0f,\"src\":\"amap\",\"ts\":%lld}",
            esc, (long)cachedTurnType, (long)cachedRawManeuver,
            cachedDist, cachedTime, cachedTotal, cachedETA, ts];
        lastJson = [NSString stringWithFormat:@"%@ | %@", trigger, json];
        NSLog(@"[AMapTBT] v5.6 emit(%@) %@", trigger, json);
        sendTBTUDP(json);
        refreshHUD();
    }
}

#pragma mark - 深挖 routeChoices：CPRouteChoice.expectedTravelTime = 真实全程时间
static void digRoutes(id trip) {
    NSMutableString *r = [NSMutableString string];
    id choices = nil;
    @try { choices = [trip valueForKey:@"routeChoices"]; } @catch (__unused NSException *e) {}
    if ([choices isKindOfClass:[NSArray class]]) {
        int idx = 0;
        for (id rc in (NSArray *)choices) {
            double ett = numKVC(rc, @"expectedTravelTime");       // 全程预计用时(秒)
            NSString *desc = strOf(safeGet(rc, @"routeDescription"));
            NSString *ud = flatten(safeGet(rc, @"userInfo"), 0);
            [r appendFormat:@"#%d ett=%.0f desc=%@ info=%@  ", idx, ett, desc, ud];
            if (ett > 0 && cachedETA < 0) cachedETA = ett;
            // 内层 CPRoute 的总距离
            id route = safeGet(rc, @"route");
            if (route) {
                double rd = numKVC(route, @"distance");
                [r appendFormat:@"route.dist=%.0f ", rd];
            }
            idx++;
            if (idx >= 4) break;
        }
    } else {
        [r appendFormat:@"routeChoices=%@", choices ? strOf(choices) : @"nil"];
    }
    if (r.length == 0) [r appendString:@"(无 routeChoices)"];
    routeDump = r;
}

#pragma mark - Hook: forManeuver（机动级）
static void hook_updateEstimates(id self, SEL _cmd, id estimates, id maneuver) {
    // 【v5.5】先调用原方法，保证 CarPlay 屏幕导航卡片正常更新
    if (origEstManeuver) {
        ((void (*)(id, SEL, id, id))origEstManeuver)(self, _cmd, estimates, maneuver);
    }
    @autoreleasepool {
        estHits++;

        // 距离（已验证 v5.1）
        id distObj = safeGet(estimates, @"distanceRemaining");
        double dist = numOf(distObj);
        if (dist >= 0) cachedDist = dist;

        // 【v5.4 修复转向】从 maneuver 对象直读 maneuverType 真值 + 映射车机 turnId
        int mt = maneuverTypeOf(maneuver);
        if (mt >= 0 && mt <= 30) {
            cachedRawManeuver = mt;
            int tid = cpTypeToTurnId(mt);
            if (tid > 0) cachedTurnType = tid;
        }

        // 指令（v5.2 已验证）
        NSString *iv = flatten(safeGet(maneuver, @"instructionVariants"), 0);
        NSString *aiv = flatten(safeGet(maneuver, @"attributedInstructionVariants"), 0);
        NSString *best = iv.length >= aiv.length ? iv : aiv;
        if (best.length == 0) best = flatten(safeGet(maneuver, @"attributedInstruction"), 0);
        if (best.length == 0) best = flatten(safeGet(maneuver, @"instruction"), 0);
        if (best.length > 0) cachedInstruction = best;

        // ETA 深挖（首次）
        if ([routeDump isEqualToString:@"(未dump)"]) {
            id trip = safeGet(self, @"trip");
            if (!trip) trip = safeGet(self, @"currentTrip");
            if (trip) digRoutes(trip);
        }

        // 首次全量转储
        if ([estDump isEqualToString:@"(未dump)"]) {
            estDump = dumpAll(estimates, 600);
            maneuverDump = dumpAll(maneuver, 1200);
            id sym = safeGet(maneuver, @"symbolSet");
            symbolDump = sym ? dumpAll(sym, 500) : @"(symbolSet=nil)";
            id trip = safeGet(self, @"trip");
            if (!trip) trip = safeGet(self, @"currentTrip");
            tripDump = trip ? dumpAll(trip, 900) : @"(self无trip属性)";
            NSLog(@"[AMapTBT] v5.6 mt=%d turnId=%d est=%@", mt, (int)cachedTurnType, estDump);
            NSLog(@"[AMapTBT] v5.6 maneuver=%@", maneuverDump);
            NSLog(@"[AMapTBT] v5.6 route=%@", routeDump);
        }

        emitTBT(@"estimates");
    }
}

#pragma mark - Hook: forTrip（全程级）
static void hook_updateEstimatesTrip(id self, SEL _cmd, id estimates, id trip) {
    // 【v5.5】先调用原方法，保证 CarPlay 全程导航卡片正常更新
    if (origEstTrip) {
        ((void (*)(id, SEL, id, id))origEstTrip)(self, _cmd, estimates, trip);
    }
    @autoreleasepool {
        tripHits++;
        // 全程剩余距离(若 estimates 真带)
        double d = numOf(safeGet(estimates, @"distanceRemaining"));
        if (d > 2 && d >= cachedDist) cachedTotal = d;  // 过滤假值 2
        // 全程预计时间
        double tm = numKVC(estimates, @"timeRemaining");
        if (tm > 0 && cachedETA < 0) cachedETA = tm;
        // 深挖 routeChoices
        if (trip) digRoutes(trip);
        if ([tripDump isEqualToString:@"(未dump)"] || tripHits == 1) {
            tripDump = [NSString stringWithFormat:@"trip=%@ | est=%@",
                        trip ? dumpAll(trip, 600) : @"nil", dumpAll(estimates, 500)];
        }
        emitTBT(@"forTrip");
    }
}

static void hook_setInstruction(id self, SEL _cmd, id value) {
    // 【v5.5】先调原方法，保证 maneuver 指令正常设置
    if (origSetInstruction) {
        ((void (*)(id, SEL, id))origSetInstruction)(self, _cmd, value);
    }
    @autoreleasepool {
        setterHits++;
        NSString *s = flatten(value, 0);
        if (s.length > 0) cachedInstruction = s;
        NSLog(@"[AMapTBT] v5.6 setter=[%@]", s);
    }
}

static void hook_setAttributedInstruction(id self, SEL _cmd, id value) {
    // 【v5.5】先调原方法
    if (origSetAttributedInstruction) {
        ((void (*)(id, SEL, id))origSetAttributedInstruction)(self, _cmd, value);
    }
    @autoreleasepool {
        setterHits++;
        NSString *s = flatten(value, 0);
        if (s.length > 0) cachedInstruction = s;
    }
}

static void hook_setManeuverType(id self, SEL _cmd, NSInteger type) {
    // 【v5.5】先调原方法，保证转向指令正常设置到 CarPlay
    if (origSetManeuverType) {
        ((void (*)(id, SEL, NSInteger))origSetManeuverType)(self, _cmd, type);
    }
    // 仅计数，不采信（参数按 NSInteger 读会错位成 255，真值从对象读）
    typeHits++;
    lastType = type;
}

#pragma mark - Hook 安装
static void swizzleMethod(NSString *className, NSString *selName, IMP newImp, IMP *outOrig) {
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
    // 【v5.5】保存原始 IMP（优先父类实现，避免重复 swizzle 覆盖）
    IMP orig = method_getImplementation(m);
    if (class_getSuperclass(cls)) {
        Method pm = class_getInstanceMethod(class_getSuperclass(cls), sel);
        if (pm) orig = method_getImplementation(pm);
    }
    if (outOrig) *outOrig = orig;
    if (class_addMethod(cls, sel, newImp, types)) {
    } else {
        method_setImplementation(m, newImp);
    }
    [hookStatus appendFormat:@"%@✓ ", selName];
    NSLog(@"[AMapTBT] hook 成功: %@ %@ orig=%p", className, selName, orig);
}

#pragma mark - 入口
__attribute__((constructor)) static void AMapTBTInit(void) {
    hookStatus = [NSMutableString string];
    NSLog(@"[AMapTBT] v5.6 dylib loaded (UDP %d)", kUDPPort);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        dlopen("/System/Library/Frameworks/CarPlay.framework/CarPlay", RTLD_LAZY);
        // 【v5.5】先取出原始 IMP（hook 内先调原方法），再 swizzle
        IMP tmp = NULL;
        // forManeuver: 两个类都装，orig 取第一个成功取到的
        swizzleMethod(@"CPNavigationSession", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates, &tmp);
        if (tmp) origEstManeuver = tmp;
        swizzleMethod(@"CPMapTemplate", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates, &tmp);
        if (tmp && !origEstManeuver) origEstManeuver = tmp;
        // forTrip
        tmp = NULL;
        swizzleMethod(@"CPNavigationSession", @"updateTravelEstimates:forTrip:", (IMP)hook_updateEstimatesTrip, &tmp);
        if (tmp) origEstTrip = tmp;
        swizzleMethod(@"CPMapTemplate", @"updateTravelEstimates:forTrip:", (IMP)hook_updateEstimatesTrip, &tmp);
        if (tmp && !origEstTrip) origEstTrip = tmp;
        // setters
        swizzleMethod(@"CPManeuver", @"setInstruction:", (IMP)hook_setInstruction, &origSetInstruction);
        swizzleMethod(@"CPManeuver", @"setAttributedInstruction:", (IMP)hook_setAttributedInstruction, &origSetAttributedInstruction);
        swizzleMethod(@"CPManeuver", @"setManeuverType:", (IMP)hook_setManeuverType, &origSetManeuverType);
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                   usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ ensureHUD(); });
        }];
        ensureHUD();
        NSLog(@"[AMapTBT] v5.6 hooks installed: %@", hookStatus);
        refreshHUD();
    });
}
