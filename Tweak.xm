#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#include <net/if.h>

// ============================================================
//  高德 CarPlay TBT 抓取器 v3
//  v1: 证实 iOS16.2 无 metadata 通道
//  v2: 证实 hook CPManeuver 能抓到真实 TBT（用户截图验证）
//  v3: 结构化 TBT + UDP 广播自适应发送到车机（无需预知车机 IP）
//      端口 8899，广播 + 各网段网关 .1 单播
// ============================================================

static NSString *const kTitle = @"高德 TBT 转发 v3";
static const int kUDPPort = 8899;

#pragma mark - 全局状态
static UILabel *hudLabel = nil;
static NSInteger capturedCount = 0;
static NSInteger sentCount = 0;
static NSInteger cachedTurnType = -1;      // 从 setManeuverType: 缓存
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
        [targets addObject:[NSString stringWithFormat:@"%@(广播)", [NSString stringWithUTF8String:inet_ntoa(*(struct in_addr *)&dst.sin_addr.s_addr)]]];

        dst.sin_addr.s_addr = htonl(gw);
        sendto(sock, payload, len, 0, (struct sockaddr *)&dst, sizeof(dst));
        [targets addObject:[NSString stringWithFormat:@"%@(网关)", [NSString stringWithUTF8String:inet_ntoa(*(struct in_addr *)&dst.sin_addr.s_addr)]]];
    }
    close(sock);
    freeifaddrs(ifaddr);
    sentCount++;
    lastSendInfo = [NSString stringWithFormat:@"UDP→%@:%d", [targets componentsJoinedByString:@","], kUDPPort];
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
            NSString *head = [NSString stringWithFormat:@"✅ TBT×%ld 发送×%ld\n", (long)capturedCount, (long)sentCount];
            NSString *tail = [NSString stringWithFormat:@"\n%@\n%@", tbtLine, lastSendInfo];
            hudLabel.text = [[head stringByAppendingString:@"━━━━━━━━\n"] stringByAppendingString:tail];
        }
    });
}

#pragma mark - Hook 实现
static void captureTBT(id estimates, id maneuver) {
    @autoreleasepool {
        NSString *instruction = strOf(safeGet(maneuver, @"instruction"));
        NSString *attributed = strOf(safeGet(maneuver, @"attributedInstruction"));
        NSString *inst = (instruction.length > 1 && ![instruction isEqualToString:@"-"]) ? instruction : attributed;
        double dist = numOf(safeGet(estimates, @"distanceRemaining"));
        double eta  = numOf(safeGet(estimates, @"timeRemaining"));
        NSInteger type = cachedTurnType;

        NSString *line = [NSString stringWithFormat:@"指令:%@ | type:%ld\n距离:%.0fm | 时间:%.0fs",
                          inst, (long)type, dist, eta];

        // JSON 转义
        NSString *esc = [[inst stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                          stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
        long long ts = (long long)([[NSDate date] timeIntervalSince1970] * 1000);
        NSString *json = [NSString stringWithFormat:
            @"{\"inst\":\"%@\",\"type\":%ld,\"dist\":%.0f,\"src\":\"amap\",\"ts\":%lld}",
            esc, (long)type, dist, ts];

        NSLog(@"[AMapTBT] %@ json=%@", line, json);
        sendTBTUDP(json);
        refreshHUD(line);
    }
}

static void hook_updateEstimates(id self, SEL _cmd, id estimates, id maneuver) {
    captureTBT(estimates, maneuver);
}

static void hook_setManeuverType(id self, SEL _cmd, NSInteger type) {
    cachedTurnType = type;
    NSLog(@"[AMapTBT] maneuverType=%ld", (long)type);
}

#pragma mark - Hook 安装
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
    NSLog(@"[AMapTBT] v3 dylib loaded (UDP broadcast %d)", kUDPPort);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        dlopen("/System/Library/Frameworks/CarPlay.framework/CarPlay", RTLD_LAZY);
        swizzleMethod(@"CPNavigationSession", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);
        swizzleMethod(@"CPMapTemplate", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);
        swizzleMethod(@"CPManeuver", @"setManeuverType:", (IMP)hook_setManeuverType);
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:[NSOperationQueue mainQueue]
                   usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ ensureHUD(); });
        }];
        ensureHUD();
        NSLog(@"[AMapTBT] hooks installed");
    });
}
