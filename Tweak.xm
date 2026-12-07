#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>

// ============================================================
//  高德 CarPlay TBT 抓取器 v2
//  v1 已证实：iOS 16.2 无 metadata 通道（setter/ivar/官方API全无）
//  v2 目标：hook CPManeuver / CPTravelEstimates，抓屏幕导航 TBT
//           用悬浮窗实时显示，验证数据源可用后才做传输
//  纯 Objective-C，method_setImplementation，无 %hook，可 clang 直编
// ============================================================

static NSString *const kTitle = @"高德 TBT 抓取 v2";

#pragma mark - 全局状态

static UILabel *hudLabel = nil;
static NSInteger capturedCount = 0;

#pragma mark - 安全读取属性（避免依赖具体 SDK header）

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

// NSMeasurement<NSUnitLength> → "123 m"
static NSString *distanceOf(id obj) {
    if (!obj) return @"-";
    id value = safeGet(obj, @"doubleValue");
    id unit = safeGet(obj, @"unit");
    NSString *symbol = unit ? strOf(safeGet(unit, @"symbol")) : @"m";
    if (!value) return @"-";
    double d = [(NSNumber *)value doubleValue];
    return [NSString stringWithFormat:@"%.0f %@", d, symbol ?: @"m"];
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
            hudLabel.font = [UIFont fontWithName:@"Menlo" size:11];
            hudLabel.textColor = [UIColor whiteColor];
            hudLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
            hudLabel.layer.cornerRadius = 6;
            hudLabel.clipsToBounds = YES;
            hudLabel.tag = 882377;
        }
        [hudLabel removeFromSuperview];
        [win addSubview:hudLabel];
        CGFloat top = win.safeAreaInsets.top + 6;
        hudLabel.frame = CGRectMake(8, top, win.bounds.size.width - 16, 150);
        hudLabel.text = @"等待导航数据…\n(启动高德 CarPlay 导航后自动刷新)";
    });
}

static void updateHUD(NSString *line) {
    capturedCount++;
    NSString *head = [NSString stringWithFormat:@"✅ 已抓到 TBT ×%ld\n", (long)capturedCount];
    dispatch_async(dispatch_get_main_queue(), ^{
        ensureHUD();
        if (hudLabel) {
            hudLabel.text = [head stringByAppendingString:line];
        }
    });
    NSLog(@"[AMapTBT] %@", line);
}

#pragma mark - Hook 实现

// CPNavigationSession / CPMapTemplate: updateTravelEstimates:forManeuver:
// 参数: (self, _cmd, CPTravelEstimates *estimates, CPManeuver *maneuver)
static void hook_updateEstimates(id self, SEL _cmd, id estimates, id maneuver) {
    @autoreleasepool {
        NSMutableString *s = [NSMutableString string];
        NSString *instruction = strOf(safeGet(maneuver, @"instruction"));
        NSString *attributed = strOf(safeGet(maneuver, @"attributedInstruction"));
        id mType = safeGet(maneuver, @"maneuverType");
        id distRemain = safeGet(estimates, @"distanceRemaining");
        id timeRemain = safeGet(estimates, @"timeRemaining");
        [s appendFormat:@"指令: %@\n", (instruction.length > 2 ? instruction : attributed)];
        [s appendFormat:@"转向type: %@ | 距下一: %@ | 剩余: %@秒\n",
            strOf(mType), distanceOf(distRemain), strOf(timeRemain)];
        updateHUD(s);
    }
}

// CPManeuver: setInstruction: / setAttributedInstruction:
static void hook_setInstruction(id self, SEL _cmd, id value) {
    @autoreleasepool {
        NSString *line = [NSString stringWithFormat:@"[Maneuver指令] %@\n类: %@", strOf(value), NSStringFromClass([self class])];
        updateHUD(line);
    }
}

// CPManeuver: setManeuverType:
static void hook_setManeuverType(id self, SEL _cmd, NSInteger type) {
    @autoreleasepool {
        NSString *line = [NSString stringWithFormat:@"[转向type] %ld\n类: %@", (long)type, NSStringFromClass([self class])];
        updateHUD(line);
    }
}

#pragma mark - Hook 安装（安全 swizzle）

static void swizzleMethod(NSString *className, NSString *selName, IMP newImp) {
    Class cls = NSClassFromString(className);
    if (!cls) { NSLog(@"[AMapTBT] 类不存在: %@", className); return; }
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { NSLog(@"[AMapTBT] 方法不存在: %@ %@", className, selName); return; }
    const char *types = method_getTypeEncoding(m);
    IMP orig = method_getImplementation(m);
    if (class_addMethod(cls, sel, newImp, types)) {
        Class sup = class_getSuperclass(cls);
        Method sm = sup ? class_getInstanceMethod(sup, sel) : NULL;
        orig = sm ? method_getImplementation(sm) : NULL;
    } else {
        orig = method_setImplementation(m, newImp);
    }
    (void)orig;
    NSLog(@"[AMapTBT] hook 成功: %@ %@", className, selName);
}

#pragma mark - 入口

__attribute__((constructor)) static void AMapTBTInit(void) {
    NSLog(@"[AMapTBT] v2 dylib loaded");

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        dlopen("/System/Library/Frameworks/CarPlay.framework/CarPlay", RTLD_LAZY);

        // 主 hook：导航会话更新估计 + maneuver
        swizzleMethod(@"CPNavigationSession", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);
        swizzleMethod(@"CPMapTemplate", @"updateTravelEstimates:forManeuver:", (IMP)hook_updateEstimates);

        // 兜底 hook：maneuver 属性 setter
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

        NSLog(@"[AMapTBT] hooks installed");
    });
}
