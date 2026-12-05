#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>

// ============================================================
//  高德 CarPlay 导航元数据 · 诊断 dylib
//  作用：注入后打开高德，弹窗显示"0x14 能否打开"所需的全部探测结果
//  纯诊断，不 hook 任何方法，无崩溃风险
// ============================================================

static NSString *const kDiagTitle = @"高德 CarPlay 诊断 v1";

#pragma mark - 探测工具

static NSString *probeClass(NSString *className) {
    Class c = NSClassFromString(className);
    return c ? @"存在" : @"不存在";
}

static NSString *probeMethod(NSString *className, NSString *selName) {
    Class c = NSClassFromString(className);
    if (!c) return @"类不存在";
    SEL sel = NSSelectorFromString(selName);
    Method m = class_getInstanceMethod(c, sel);
    return m ? @"存在" : @"不存在";
}

static NSString *probeIvar(NSString *className, NSString *ivarName) {
    Class c = NSClassFromString(className);
    if (!c) return @"类不存在";
    Ivar iv = class_getInstanceVariable(c, ivarName.UTF8String);
    return iv ? @"存在" : @"不存在";
}

// 列出所有 ivar 名（找 sendsNavigationMetadata 的真实字段名）
static NSString *dumpIvars(NSString *className) {
    Class c = NSClassFromString(className);
    if (!c) return @"类不存在";
    NSMutableArray *hits = [NSMutableArray array];
    unsigned int count = 0;
    Ivar *list = class_copyIvarList(c, &count);
    for (unsigned int i = 0; i < count; i++) {
        NSString *name = [NSString stringWithUTF8String:ivar_getName(list[i])];
        if ([name rangeOfString:@"etadata" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [name rangeOfString:@"nstrument" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [name rangeOfString:@"uidance" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [name rangeOfString:@"oute" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [hits addObject:name];
        }
    }
    free(list);
    return hits.count ? [hits componentsJoinedByString:@", "] : @"(无相关 ivar)";
}

// 列出 CPNavigationSession 所有方法里含 metadata 关键字的
static NSString *dumpMetadataMethods(void) {
    Class c = NSClassFromString(@"CPNavigationSession");
    if (!c) return @"类不存在";
    NSMutableArray *hits = [NSMutableArray array];
    unsigned int count = 0;
    Method *list = class_copyMethodList(c, &count);
    for (unsigned int i = 0; i < count; i++) {
        NSString *name = NSStringFromSelector(method_getName(list[i]));
        if ([name rangeOfString:@"etadata" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [hits addObject:name];
        }
    }
    free(list);
    return hits.count ? [hits componentsJoinedByString:@", "] : @"(无 metadata 方法)";
}

// 找高德内置的 CarPlay App Extension bundle id
static NSString *findCarPlayExtensions(void) {
    NSMutableArray *result = [NSMutableArray array];
    NSURL *plugInsURL = [[NSBundle mainBundle] builtInPlugInsURL];
    if (!plugInsURL) return @"(无 PlugIns 目录)";
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:plugInsURL
                                                  includingPropertiesForKeys:nil
                                                                     options:0
                                                                       error:nil];
    for (NSURL *u in items) {
        NSBundle *b = [NSBundle bundleWithURL:u];
        NSString *bid = b.bundleIdentifier ?: @"(未知)";
        NSString *name = [u lastPathComponent];
        [result addObject:[NSString stringWithFormat:@"%@ → %@", name, bid]];
    }
    return result.count ? [result componentsJoinedByString:@"\n  "] : @"(未找到扩展)";
}

#pragma mark - 报告生成

static NSString *buildReport(void) {
    // 尝试加载 CarPlay 框架（若 App 尚未加载）
    dlopen("/System/Library/Frameworks/CarPlay.framework/CarPlay", RTLD_LAZY);

    UIDevice *dev = [UIDevice currentDevice];
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *bid = info[@"CFBundleIdentifier"] ?: @"?";
    NSString *ver = info[@"CFBundleShortVersionString"] ?: @"?";
    NSString *build = info[@"CFBundleVersion"] ?: @"?";

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";

    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"检测时间: %@\n", [df stringFromDate:[NSDate date]]];
    [r appendString:@"━━━━━━━━━━━━━━━━━━\n"];
    [r appendString:@"✅ dylib 已加载 —— 注入成功\n"];
    [r appendString:@"━━━━━━━━━━━━━━━━━━\n\n"];

    [r appendFormat:@"iOS: %@\n", dev.systemVersion];
    [r appendFormat:@"App: %@\n", bid];
    [r appendFormat:@"版本: %@ (%@)\n\n", ver, build];

    [r appendString:@"【CarPlay 类】\n"];
    [r appendFormat:@"  CPNavigationSession: %@\n", probeClass(@"CPNavigationSession")];
    [r appendFormat:@"  CPMapTemplate: %@\n", probeClass(@"CPMapTemplate")];
    [r appendFormat:@"  CPManeuver: %@\n", probeClass(@"CPManeuver")];
    [r appendFormat:@"  CPTravelEstimates: %@\n", probeClass(@"CPTravelEstimates")];
    [r appendFormat:@"  CPTrip: %@\n\n", probeClass(@"CPTrip")];

    [r appendString:@"【关键能力探测 · 决定 0x14 能否打开】\n"];
    [r appendFormat:@"  setSendsNavigationMetadata:: %@\n",
        probeMethod(@"CPNavigationSession", @"setSendsNavigationMetadata:")];
    [r appendFormat:@"  sendsNavigationMetadata (getter): %@\n",
        probeMethod(@"CPNavigationSession", @"sendsNavigationMetadata")];
    [r appendFormat:@"  ivar _sendsNavigationMetadata: %@\n",
        probeIvar(@"CPNavigationSession", @"_sendsNavigationMetadata")];
    [r appendFormat:@"  startNavigationSessionForTrip:: %@\n",
        probeMethod(@"CPMapTemplate", @"startNavigationSessionForTrip:")];
    [r appendFormat:@"  mapTemplateShouldProvideNavigationMetadata:: %@\n\n",
        probeMethod(@"CPMapTemplate", @"mapTemplateShouldProvideNavigationMetadata:")];

    [r appendString:@"【CPNavigationSession 相关 ivar】\n"];
    [r appendFormat:@"  %@\n\n", dumpIvars(@"CPNavigationSession")];

    [r appendString:@"【含 metadata 的方法】\n"];
    [r appendFormat:@"  %@\n\n", dumpMetadataMethods()];

    [r appendString:@"【CarPlay 扩展 bundle id】\n"];
    [r appendFormat:@"  %@\n\n", findCarPlayExtensions()];

    // 结论
    NSString *setter = probeMethod(@"CPNavigationSession", @"setSendsNavigationMetadata:");
    NSString *ivar = probeIvar(@"CPNavigationSession", @"_sendsNavigationMetadata");
    [r appendString:@"【结论】\n"];
    if ([setter isEqualToString:@"存在"]) {
        [r appendString:@"  ✅ setter 存在 → 可直接 hook 强制置 YES，方案可行"];
    } else if ([ivar isEqualToString:@"存在"]) {
        [r appendString:@"  ⚠️ 仅 ivar 存在 → 可用 KVC 直接改值，方案可行"];
    } else {
        [r appendString:@"  ❌ setter/ivar 都无 → 16.2 系统框架不支持，需走 TBT 组装方案"];
    }

    return r;
}

#pragma mark - 弹窗

static UIViewController *topViewController(void) {
    UIViewController *top = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (scene.activationState == UISceneActivationStateForegroundActive &&
                [scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w.isKeyWindow) { top = w.rootViewController; break; }
                }
            }
        }
    } else {
        top = [UIApplication sharedApplication].keyWindow.rootViewController;
    }
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}

static void showDiagnostic(void) {
    NSString *report = buildReport();
    NSLog(@"[AMapCarPlayDiag] >>> BEGIN\n%@\n<<< END", report);

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:kDiagTitle
                                                                  message:report
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"复制报告"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = report;
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"关闭"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];

    UIViewController *top = topViewController();
    if (top) {
        [top presentViewController:alert animated:YES completion:nil];
    } else {
        // 兜底：延迟再试一次
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIViewController *t2 = topViewController();
            if (t2) [t2 presentViewController:alert animated:YES completion:nil];
        });
    }
}

#pragma mark - 入口（无 %hook，纯 constructor，零崩溃风险）

__attribute__((constructor)) static void AMapCarPlayDiagInit(void) {
    NSLog(@"[AMapCarPlayDiag] dylib loaded, waiting for active...");
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                showDiagnostic();
            });
        });
    }];
}
