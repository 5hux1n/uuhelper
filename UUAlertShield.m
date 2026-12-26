// UUAlertShield.m
// 默认启用，屏蔽 UU 远程进程中的“运行环境有安全风险”类提示。
// 纯 Objective-C Runtime 交换，不修改任何 __TEXT 代码页。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <limits.h>
#import <string.h>

static IMP gOriginalPresent = NULL;
static IMP gOriginalAlertViewShow = NULL;

static BOOL UUTextLooksLikeRiskWarning(NSString *text) {
    if (text.length == 0) return NO;
    NSString *normalized = [[text lowercaseString]
        stringByReplacingOccurrencesOfString:@" " withString:@""];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"\n" withString:@""];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"\r" withString:@""];

    BOOL mentionsEnvironment =
        [normalized containsString:@"运行环境"] ||
        [normalized containsString:@"使用环境"] ||
        [normalized containsString:@"设备环境"] ||
        [normalized containsString:@"当前环境"] ||
        [normalized containsString:@"越狱环境"] ||
        [normalized containsString:@"jailbreakenvironment"] ||
        [normalized containsString:@"unsafeenvironment"];

    BOOL mentionsRisk =
        [normalized containsString:@"安全风险"] ||
        [normalized containsString:@"存在风险"] ||
        [normalized containsString:@"有风险"] ||
        [normalized containsString:@"风险环境"] ||
        [normalized containsString:@"环境异常"] ||
        [normalized containsString:@"异常环境"] ||
        [normalized containsString:@"不安全"] ||
        [normalized containsString:@"越狱"] ||
        [normalized containsString:@"jailbreak"] ||
        [normalized containsString:@"unsafe"] ||
        [normalized containsString:@"untrusted"];

    if (mentionsEnvironment && mentionsRisk) return YES;

    // 兼容只写“检测到越狱/调试/注入”而省略“运行环境”的短提示。
    BOOL mentionsDetection =
        [normalized containsString:@"检测到"] ||
        [normalized containsString:@"detected"] ||
        [normalized containsString:@"found"];
    BOOL mentionsThreat =
        [normalized containsString:@"越狱"] ||
        [normalized containsString:@"jailbreak"] ||
        [normalized containsString:@"frida"] ||
        [normalized containsString:@"substrate"] ||
        [normalized containsString:@"代码注入"] ||
        [normalized containsString:@"调试器"];
    return mentionsDetection && mentionsThreat;
}

static void UUCollectViewTexts(UIView *view, NSMutableArray<NSString *> *texts, NSUInteger depth) {
    if (!view || depth > 12) return;
    if ([view isKindOfClass:UILabel.class]) {
        NSString *text = ((UILabel *)view).text;
        if (text.length) [texts addObject:text];
    } else if ([view isKindOfClass:UITextView.class]) {
        NSString *text = ((UITextView *)view).text;
        if (text.length) [texts addObject:text];
    }
    for (UIView *subview in view.subviews) {
        UUCollectViewTexts(subview, texts, depth + 1);
    }
}

static BOOL UURiskShieldShouldSuppressController(UIViewController *controller) {
    if (!controller) return NO;

    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    if ([controller isKindOfClass:UIAlertController.class]) {
        UIAlertController *alert = (UIAlertController *)controller;
        if (alert.title.length) [texts addObject:alert.title];
        if (alert.message.length) [texts addObject:alert.message];
    }

    NSString *className = NSStringFromClass(controller.class);
    NSString *lowerClass = className.lowercaseString;
    BOOL alertLike =
        [lowerClass containsString:@"alert"] ||
        [lowerClass containsString:@"dialog"] ||
        [lowerClass containsString:@"popup"] ||
        [lowerClass containsString:@"prompt"] ||
        [lowerClass containsString:@"notice"] ||
        [lowerClass containsString:@"warning"];
    if (alertLike || controller.isViewLoaded) {
        // 自定义弹窗通常要到 present 时才 loadView；提前触发加载，才能读取
        // 其中的 UILabel / UITextView 文案并判断是否为环境风险提示。
        UIView *view = controller.view;
        if (view) UUCollectViewTexts(view, texts, 0);
    }

    for (NSString *text in texts) {
        if (UUTextLooksLikeRiskWarning(text)) {
            NSLog(@"[uuhelper] [AlertShield] suppress controller=%@ title=%@ message=%@",
                  className, texts.firstObject ?: @"", text);
            return YES;
        }
    }
    return NO;
}

static BOOL UURiskShieldShouldSuppressAlertView(UIAlertView *alert) {
    if (!alert) return NO;
    if (UUTextLooksLikeRiskWarning(alert.title) ||
        UUTextLooksLikeRiskWarning(alert.message)) {
        NSLog(@"[uuhelper] [AlertShield] suppress UIAlertView title=%@ message=%@", alert.title, alert.message);
        return YES;
    }
    return NO;
}

@interface UIViewController (UUAlertShield)
- (void)uu_presentViewController:(UIViewController *)viewControllerToPresent
                        animated:(BOOL)flag
                      completion:(void (^)(void))completion;
@end

@implementation UIViewController (UUAlertShield)
- (void)uu_presentViewController:(UIViewController *)viewControllerToPresent
                        animated:(BOOL)flag
                      completion:(void (^)(void))completion {
    if (UURiskShieldShouldSuppressController(viewControllerToPresent)) {
        // 故意不调用 completion：等待用户点“确定”的异步检测流程会保持挂起，
        // 从而不会走到后面的退出逻辑。
        return;
    }
    ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))gOriginalPresent)(
        self, _cmd, viewControllerToPresent, flag, completion);
}
@end

@interface UIAlertView (UUAlertShield)
- (void)uu_show;
@end

@implementation UIAlertView (UUAlertShield)
- (void)uu_show {
    if (UURiskShieldShouldSuppressAlertView(self)) return;
    ((void (*)(id, SEL))gOriginalAlertViewShow)(self, _cmd);
}
@end

static BOOL UUInstallAlertMethodHook(Class cls, SEL originalSelector, SEL replacementSelector, IMP *originalOut) {
    Method original = class_getInstanceMethod(cls, originalSelector);
    Method replacement = class_getInstanceMethod(cls, replacementSelector);
    if (!original || !replacement) return NO;
    IMP previous = method_setImplementation(original, method_getImplementation(replacement));
    if (!previous) return NO;
    if (originalOut) *originalOut = previous;
    return YES;
}

static BOOL UUIsUUProcess(void) {
    if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.netease.uuremote"]) return YES;
    char executablePath[PATH_MAX * 2];
    uint32_t size = sizeof(executablePath);
    if (_NSGetExecutablePath(executablePath, &size) != 0) return NO;
    return strstr(executablePath, "/nrd-ios-client.app/nrd-ios-client") != NULL;
}

__attribute__((constructor))
static void UUAlertShieldInit(void) {
    @autoreleasepool {
        if (!UUIsUUProcess()) return;

        BOOL hookedPresent = UUInstallAlertMethodHook(
            UIViewController.class,
            @selector(presentViewController:animated:completion:),
            @selector(uu_presentViewController:animated:completion:),
            &gOriginalPresent);

        BOOL hookedAlertView = NO;
        Class alertViewClass = NSClassFromString(@"UIAlertView");
        if (alertViewClass) {
            hookedAlertView = UUInstallAlertMethodHook(
                alertViewClass,
                @selector(show),
                @selector(uu_show),
                &gOriginalAlertViewShow);
        }

        NSLog(@"[uuhelper] [AlertShield] loaded, present=%@ alertView=%@",
              hookedPresent ? @"yes" : @"no",
              hookedAlertView ? @"yes" : @"no");
    }
}
