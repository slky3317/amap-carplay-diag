#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#include <net/if.h>

// ============================================================
//  高德 CarPlay TBT 抓取器 v4
//  v1: 证实 iOS16.2 无 metadata 通道
//  v2: 证实 hook CPManeuver 能抓到真实 TBT（用户截图验证 859m/←）
//  v3: 结构化 TBT + UDP 广播自适应发送，但误删 setter hook → 全程空值
//  v4: 恢复 v2 全量抓取(setInstruction/setAttributedInstruction) + v3 UDP 发送
//      任一 hook 拿到真数据即发包，指令/距离/转向分别缓存后组合
// ============================================================

static NSString *const kTitle = @"高德 TBT 转发 v4";
static const int kUDPPort = 8899;

#pragma mark - 全局状态
static UILabel *hudLabel = nil;
static NSInteger capturedCount = 0;
static NSInteger sentCount = 0;
static NSInteger cachedTurnType = -1;      // setManeuverType:
static NSString *cachedInstruction = @"-"; // setInstruction:/setAttributedInstruction: 抓到的真指令
static double cachedDist = -1;             // updateTravelEstimates: 的距离
static double cachedETA = -1;
static NSString *lastSendInfo = @"尚未发送";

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

// NSMeasurement → double
static double numOf(id obj) {
    if (!obj) return -1;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj doubleValue];
    id v = safeGet(obj, @"doubleValue");
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v doubleValue];
    return -1;
}

#pragma mark - UDP 自适应发送（保持 v3）
static void sendTBTUDP(NSString *json) {
    const char *payload = [json UTF8String];
    size_t len = strlen(payload);
    struct ifaddrs *ifaddr = NULL, *ifa = NULL;
    if (getifaddrs(&ifaddr) == -1) return;

    int sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) { freeifaddrs(ifaddr); return; }
    int on = 1;
    setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &on, sizeof(on));

    NSMutableArray *targets = [NSMutableArray array];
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
    lastSendInfo = [NSString stringWithFormat:@"UDP→8899 (广播+网关) 发送×%ld", (long)sentCount];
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
            hudLabel.font = [UIFont fontWithName:@"Menlo" size:10];
            hudLabel.textColor = [UIColor whiteColor];
            hudLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
            hudLabel.layer.cornerRadius = 6;
            hudLabel.clipsToBounds = YES;
            hudLabel.tag = 882377;
        }
        [hudLabel removeFromSuperview];
        [win addSubview:hudLabel];
        CGFloat top = win.safeAreaInsets.top + 6;
        hudLabel.frame = CGRectMake(8, top, win.bounds.size.width - 16, 170);
        hudLabel.text = @"等待导航数据…\n(启动高德 CarPlay 导航后自动刷新)";
    });
}

static void refreshHUD(NSString *tbtLine) {
    capturedCount++;
    dispatch_async(dispatch_get_main_queue(), ^{
        ensureHUD();
        if (hudLabel) {
            NSString *head = [NSString stringWithFormat:@"✅ 高德TBT v4\n抓取×%ld 发送×%ld\n", (long)capturedCount, (long)sentCount];
            NSString *tail = [NSString stringWithFormat:@"\n%@\n%@", tbtLine, lastSendInfo];
            hudLabel.text = [[head stringByAppendingString:@"━━━━━━━━\n"] stringByAppendingString:tail];
        }
    });
}

#pragma mark - 统一发包（读全局缓存）
static void emitTBT(NSString *trigger) {
    @autoreleasepool {
        NSString *inst = (cachedInstruction.length > 1) ? cachedInstruction : @"-";
        NSInteger type = cachedTurnType;
        double dist = cachedDist;

        NSString *esc = [[inst stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                          stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
        long long ts = (long long)([[NSDate date] timeIntervalSince1970] * 1000);
        NSString *json = [NSString stringWithFormat:
            @"{\"inst\":\"%@\",\"type\":%ld,\"dist\":%.0f,\"src\":\"amap\",\"ts\":%lld}",
            esc, (long)type, dist, ts];

        NSString *line = [NSString stringWithFormat:@"指令:%@ | type:%ld\n距离:%.0fm | 来源:%@",
                          inst, (long)type, dist, trigger];
        NSLog(@"[AMapTBT] v4 emit(%@) json=%@", trigger, json);
        sendTBTUDP(json);
        refreshHUD(line);
    }
}

#pragma mark - Hook 实现

// CPNavigationSession / CPMapTemplate: updateTravelEstimates:forManeuver:
// 距离/时间主要来源；指令有时也在这里
static void hook_updateEstimates(id self, SEL _cmd, id estimates, id maneuver) {
    @autoreleasepool {
        double dist = numOf(safeGet(estimates, @"distanceRemaining"));
        double eta  = numOf(safeGet(estimates, @"timeRemaining"));
        if (dist >= 0) cachedDist = dist;
        if (eta >= 0) cachedETA = eta;

        NSString *instruction = strOf(safeGet(maneuver, @"instruction"));
        NSString *attributed = strOf(safeGet(maneuver, @"attributedInstruction"));
        NSString *inst = (instruction.length > 1 && ![instruction isEqualToString:@"-"]) ? instruction : attributed;
        if (inst.length > 1 && ![inst isEqualToString:@"-"] && ![inst isEqualToString:cachedInstruction]) {
            cachedInstruction = inst;
        }
        NSLog(@"[AMapTBT] estimates dist=%.0f eta=%.0f inst=%@", dist, eta, inst);
        emitTBT(@"estimates");
    }
}

// CPManeuver: setInstruction: / setAttributedInstruction: —— v2 抓到真指令的关键 hook
static void hook_setInstruction(id self, SEL _cmd, id value) {
    @autoreleasepool {
        NSString *s = strOf(value);
        if (s.length > 1 && ![s isEqualToString:@"-"]) {
            if (![s isEqualToString:cachedInstruction]) {
                cachedInstruction = s;
                NSLog(@"[AMapTBT] setter指令=%@", s);
                emitTBT(@"setter指令");
            }
        }
    }
}

// CPManeuver: setManeuverType:
static void hook_setManeuverType(id self, SEL _cmd, NSInteger type) {
    cachedTurnType = type;
    NSLog(@"[AMapTBT] maneuverType=%ld", (long)type);
}

#pragma mark - Hook 安装（安全 swizzle）
static void swizzleMethod(NSString *className, NSString *selName, IMP newImp) {
    Class cls = NSClassFromString(className);
    if (!cls) { NSLog(@"[AMapTBT] 类不存在: %@", className); return; }
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { NSLog(@"[AMapTBT] 方法不存在: %@ %@", className, selName); return; }
    const char *types = method_getTypeEncoding(m);
    if (class_addMethod(cls, sel, newImp, types)) {
        // 方法来自父类，无需替换
    } else {
        method_setImplementation(m, newImp);
    }
    NSLog(@"[AMapTBT] hook 成功: %@ %@", className, selName);
}

#pragma mark - 入口
__attribute__((constructor)) static void AMapTBTInit(void) {
    NSLog(@"[AMapTBT] v4 dylib loaded (UDP %d)", kUDPPort);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        dlopen("/System/Library/Frameworks/CarPlay.framework/CarPlay", RTLD_LAZY);
        swizzleMethod(@"CPNavigationSession", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);
        swizzleMethod(@"CPMapTemplate", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);
        // v4 恢复这两个被 v3 误删的 hook（v2 抓真指令的关键）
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
        NSLog(@"[AMapTBT] v4 hooks installed");
    });
}
