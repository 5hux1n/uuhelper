#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/getsect.h>
#import <dlfcn.h>
#import <math.h>
#import "UUSettings.h"
#import "NativeFunctions.h"

extern void uuss_call_swift_method(void *fn, void *swiftSelf, void *arg0);
extern void uuss_call_key_sink(void *fn, void *sink, void *array, uint8_t action, void *type, void *wtable);
extern bool uu_send_key_array(const uint8_t *codes, intptr_t count, void *fn, void *sink, void *type,
                              void *wtable, void (*callback)(void *, void *, void *, uint8_t, void *, void *));
extern bool uu_send_wheel_packet(void *fn, int64_t delta, void *context,
                                 bool (*callback)(void *, void *, intptr_t));

#define UULog(fmt, ...) NSLog(@"[uuhelper] " fmt, ##__VA_ARGS__)

static const uint8_t kItemTypeShowDesktop      = 4;
static const uint8_t kItemTypeExpandAllWindows = 5;

static const char *kClsToolBar   = "_TtC14nrd_ios_client13RemoteToolBar";
static const char *kClsItem      = "_TtC14nrd_ios_clientP33_7245C1225B2709A2490E4B814BBC544E17RemoteToolBarItem";
static const char *kClsViewModel  = "_TtC14nrd_ios_client21ControlPanelViewModel";
static const char *kClsCombineKey = "_TtC14nrd_ios_client24CombineKeyViewController";
static const char *kClsMouse      = "_TtC14nrd_ios_client9MouseView";
static const char *kClsKeyButton  = "_TtC14nrd_ios_client18FullKeyboardButton";

static char kAssocDisplayIndex;   // NSNumber: 0 / 1 / -1(不处理)
static char kAssocActiveIndex;    // NSNumber: session 当前选中的屏幕索引兜底
static char kAssocToolBarWatcher; // UUToolBarWatcher: 定时同步多屏菜单切换状态

static char kAssocToolbarAppearance;
static IMP sOrigLayout, sOrigDidClick;
static void UUUpdateToolBar(UIView *toolBar);

static char kAssocShortcutIndex;     // NSNumber: 新增组合键行的序号
static char kAssocShortcutTemplate;  // UIView: 对应的原始符号键（只读取平台）
static char kAssocShortcutTarget;    // UUShortcutTarget
static char kAssocShortcutRow;       // UIView: 新增组合键行
static char kAssocOriginalFrames;    // NSMapTable: 本轮布局修改前的原始 frame
static char kAssocWheelState;        // UUWheelState: 虚拟鼠标滚轮转盘状态
static char kAssocWheelArtworkMask;  // UUWheelArtworkMask: 可恢复的原始绘制遮罩
static char kAssocWheelDial;         // UUWheelDialView: 双层圆圈底盘

static IMP sOrigCkLayout        = NULL;
static IMP sOrigCkDidLayout     = NULL;
static IMP sOrigMouseLayout     = NULL;
static IMP sOrigMousePress      = NULL;
static IMP sOrigMouseRelease    = NULL;
static IMP sOrigWheel           = NULL;

// ---- Helpers -----------------------------------------------------------------

static void *UUNativeEntry(UUNativeFunction function) {
    static const void *entries[UUNativeFunctionCount];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (uint32_t i = 0; i < _dyld_image_count(); i++) {
            const char *name = _dyld_get_image_name(i);
            size_t length = name ? strlen(name) : 0;
            if (length < 15 || strcmp(name + length - 15, "/nrd-ios-client")) continue;
            const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
            const struct section_64 *section = getsectbynamefromheader_64(header, "__TEXT", "__text");
            if (!section) break;
            const uint32_t *text = (const uint32_t *)(section->addr + _dyld_get_image_vmaddr_slide(i));
            for (int kind = 0; kind < UUNativeFunctionCount; kind++) {
                entries[kind] = UUResolveNativeFunction(text, section->size, kind);
                UULog(@"native entry %d: %@", kind, entries[kind] ? @"resolved" : @"unavailable");
            }
            break;
        }
    });
    return function >= 0 && function < UUNativeFunctionCount ? (void *)entries[function] : NULL;
}

static BOOL UUIsMainImagePointer(void *ptr) {
    if (!ptr) return NO;
    Dl_info info;
    if (!dladdr(ptr, &info) || !info.dli_fname) return NO;
    size_t len = strlen(info.dli_fname);
    return len >= 15 && strcmp(info.dli_fname + len - 15, "/nrd-ios-client") == 0;
}

static void UUSwiftRelease(void *object) {
    if (!object) return;
    static void (*release)(void *);
    static BOOL resolved;
    if (!resolved) {
        resolved = YES;
        release = (void (*)(void *))dlsym(RTLD_DEFAULT, "swift_bridgeObjectRelease");
    }
    if (release) release(object);
}

static Class UUItemClass(void) {
    static Class cls = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cls = objc_getClass(kClsItem);
        if (!cls) {
            int numClasses = objc_getClassList(NULL, 0);
            if (numClasses > 0) {
                Class *classes = (__unsafe_unretained Class *)malloc(sizeof(Class) * numClasses);
                numClasses = objc_getClassList(classes, numClasses);
                for (int i = 0; i < numClasses; i++) {
                    const char *name = class_getName(classes[i]);
                    if (strstr(name, "RemoteToolBarItem") != NULL) {
                        cls = classes[i];
                        break;
                    }
                }
                free(classes);
            }
        }
    });
    return cls;
}

static id UUObjectIvar(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    return iv ? object_getIvar(obj, iv) : nil;
}

static BOOL UURawIvar(id obj, const char *name, void *out, size_t size) {
    if (!obj || !out || size == 0) return NO;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return NO;
    ptrdiff_t offset = ivar_getOffset(iv);
    if (offset < 0 || (size_t)offset + size > class_getInstanceSize(object_getClass(obj))) return NO;
    memcpy(out, (const uint8_t *)(__bridge void *)obj + offset, size);
    return YES;
}

static UILabel *UUFirstLabel(UIView *v) {
    if ([v isKindOfClass:[UILabel class]]) return (UILabel *)v;
    for (UIView *sub in v.subviews) {
        UILabel *l = UUFirstLabel(sub);
        if (l) return l;
    }
    return nil;
}

static UIWindow *UUKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow) return w;
        }
    }
    return nil;
}

static void UUToast(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = UUKeyWindow();
        if (!win) return;
        UILabel *label = [[UILabel alloc] init];
        label.text = text;
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75];
        label.textAlignment = NSTextAlignmentCenter;
        label.layer.cornerRadius = 8;
        label.layer.masksToBounds = YES;
        [label sizeToFit];
        CGRect f = label.frame;
        f.size.width += 24;
        f.size.height += 16;
        label.frame = f;
        label.center = CGPointMake(win.bounds.size.width / 2.0, win.bounds.size.height - 100);
        label.alpha = 0;
        [win addSubview:label];
        [UIView animateWithDuration:0.2 animations:^{ label.alpha = 1.0; } completion:^(BOOL finished) {
            [UIView animateWithDuration:0.25 delay:1.2 options:0 animations:^{ label.alpha = 0; } completion:^(BOOL f2) {
                [label removeFromSuperview];
            }];
        }];
    });
}

static id UUViewModelFromVC(UIViewController *vc, Class vmCls) {
    id vm = UUObjectIvar(vc, "viewModel");
    return (vm && [vm isKindOfClass:vmCls]) ? vm : nil;
}

static id UUSearchVCTree(UIViewController *vc, Class vmCls, int depth) {
    if (!vc || depth > 12) return nil;
    id vm = UUViewModelFromVC(vc, vmCls);
    if (vm) return vm;
    for (UIViewController *child in vc.childViewControllers) {
        vm = UUSearchVCTree(child, vmCls, depth + 1);
        if (vm) return vm;
    }
    return UUSearchVCTree(vc.presentedViewController, vmCls, depth + 1);
}

static id UUFindViewModel(UIView *from) {
    Class vmCls = objc_getClass(kClsViewModel);
    if (!vmCls) return nil;
    id cvc = UUObjectIvar(from, "contentViewController");
    if ([cvc isKindOfClass:[UIViewController class]]) {
        id vm = UUViewModelFromVC((UIViewController *)cvc, vmCls);
        if (vm) return vm;
    }
    for (UIResponder *r = from; r; r = r.nextResponder) {
        if ([r isKindOfClass:[UIViewController class]]) {
            id vm = UUViewModelFromVC((UIViewController *)r, vmCls);
            if (vm) return vm;
        }
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            id vm = UUSearchVCTree(w.rootViewController, vmCls, 0);
            if (vm) return vm;
        }
    }
    return nil;
}

static int32_t UUScreenID(id screen) {
    if (!screen) return -1;
    SEL sel = sel_registerName("screen_id");
    if ([screen respondsToSelector:sel]) {
        return ((int32_t (*)(id, SEL))(void *)objc_msgSend)(screen, sel);
    }
    int32_t raw = -1;
    if (UURawIvar(screen, "screen_id", &raw, sizeof(raw)) && raw >= 0) return raw;
    return -1;
}

static int32_t UUCurrentScreenID(id session) {
    int32_t sid = -1;
    uint8_t optional[5] = {0, 0, 0, 0, 1};
    if (UURawIvar(session, "currentScreenID", optional, sizeof(optional)) && !(optional[4] & 1)) {
        memcpy(&sid, optional, sizeof(sid));
        if (sid >= 0) return sid;
    }
    sid = UUScreenID(UUObjectIvar(session, "$__lazy_storage_$_currentScreenInfo"));
    if (sid >= 0) return sid;
    uintptr_t raw = 0;
    if (UURawIvar(session, "screenInfos", &raw, sizeof(raw)) && raw && !(raw & 0xC000000000000001ULL)) {
        NSInteger count = *(NSInteger *)(raw + 0x10);
        if (count > 0 && count <= 16) return UUScreenID((__bridge id)(*(void **)(raw + 0x20)));
    }
    return -1;
}

static NSInteger UUCurrentDisplayIndex(UIView *toolBar) {
    id vm = UUFindViewModel(toolBar);
    if (!vm) return -1;
    id session = UUObjectIvar(vm, "session");
    if (!session) return -1;

    int32_t activeID = UUCurrentScreenID(session);

    uintptr_t raw = 0;
    if (!UURawIvar(session, "screenInfos", &raw, sizeof(raw)) || !raw) {
        NSNumber *saved = objc_getAssociatedObject(toolBar, &kAssocActiveIndex);
        return saved ? saved.integerValue : -1;
    }
    if (raw & 0xC000000000000001ULL) {
        NSNumber *saved = objc_getAssociatedObject(toolBar, &kAssocActiveIndex);
        return saved ? saved.integerValue : -1;
    }

    NSInteger count = *(NSInteger *)(raw + 0x10);
    if (count <= 0 || count > 16) {
        NSNumber *saved = objc_getAssociatedObject(toolBar, &kAssocActiveIndex);
        return saved ? saved.integerValue : -1;
    }

    void **items = (void **)(raw + 0x20);
    for (NSInteger i = 0; i < count; i++) {
        id screen = (__bridge id)items[i];
        if (activeID >= 0 && UUScreenID(screen) == activeID) {
            objc_setAssociatedObject(toolBar, &kAssocActiveIndex, @(i), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return i;
        }
    }

    if (activeID < 0) {
        NSNumber *saved = objc_getAssociatedObject(toolBar, &kAssocActiveIndex);
        return saved ? saved.integerValue : 0;
    }
    return -1;
}

typedef struct {
    uintptr_t start;
    uintptr_t end;
} UUAddrRange;

typedef struct {
    UUAddrRange text;
    UUAddrRange readable[16];
    size_t readableCount;
} UUImageRanges;

static BOOL UURangeContains(uintptr_t start, uintptr_t end, uintptr_t address, size_t length) {
    if (length == 0 || start >= end || address < start || address > end) return NO;
    return length <= (size_t)(end - address);
}

static BOOL UUImageContains(const UUImageRanges *ranges, uintptr_t address, size_t length) {
    for (size_t i = 0; i < ranges->readableCount; i++) {
        if (UURangeContains(ranges->readable[i].start, ranges->readable[i].end, address, length)) return YES;
    }
    return NO;
}

static BOOL UUTargetIsScreenIDSel(uintptr_t target, BOOL isLdr, const UUImageRanges *ranges, SEL screenIDSel) {
    if (isLdr) {
        if ((target & (sizeof(uintptr_t) - 1)) != 0) return NO;
        if (!UUImageContains(ranges, target, sizeof(uintptr_t))) return NO;
        uintptr_t loaded = *(const uintptr_t *)target;
        return (SEL)loaded == screenIDSel;
    }
    static const char kScreenID[] = "screen_id";
    if (!UUImageContains(ranges, target, sizeof(kScreenID))) return NO;
    return memcmp((const void *)target, kScreenID, sizeof(kScreenID)) == 0;
}

static BOOL UUStubLoadsScreenIDSel(const uint32_t *stub, const UUImageRanges *ranges, SEL screenIDSel) {
    uint32_t s0 = stub[0], s1 = stub[1];
    // Apple __objc_stubs: adrp x1, page; ldr x1, [x1, #selref_off]; adrp x16, ...; ldr x16, ...; br x16
    if ((s0 & 0x9f00001fu) != 0x90000001u || (s1 & 0xffc003ffu) != 0xf9400021u) return NO;
    int64_t immhi = (int32_t)((s0 >> 5) & 0x7ffffu);
    immhi = (immhi << 13) >> 13;
    int64_t immlo = (s0 >> 29) & 0x3u;
    int64_t pageOffset = (immhi << 2) | immlo;
    uintptr_t pcPage = ((uintptr_t)stub) & ~0xfffULL;
    uintptr_t target = pcPage + (uintptr_t)(pageOffset << 12) + (((s1 >> 10) & 0xfffu) << 3);
    return UUTargetIsScreenIDSel(target, YES, ranges, screenIDSel);
}

static BOOL UUFunctionLoadsScreenIDSel(const uint32_t *insns, const UUImageRanges *ranges, SEL screenIDSel) {
    for (size_t i = 0; i < 24; i++) {
        uint32_t insn = insns[i];
        if ((insn & 0xfc000000u) == 0x94000000u) {
            int64_t imm26 = (int32_t)((insn & 0x03ffffffu) << 6) >> 6;
            uintptr_t stub = (uintptr_t)&insns[i] + (uintptr_t)(imm26 << 2);
            if ((stub & 0x3u) == 0 &&
                UURangeContains(ranges->text.start, ranges->text.end, stub, 20) &&
                UUStubLoadsScreenIDSel((const uint32_t *)stub, ranges, screenIDSel)) {
                return YES;
            }
            continue;
        }
        if ((insn & 0x9f000000u) != 0x90000000u) continue;
        int64_t immhi = (int32_t)((insn >> 5) & 0x7ffffu);
        immhi = (immhi << 13) >> 13;
        int64_t immlo = (insn >> 29) & 0x3u;
        int64_t pageOffset = (immhi << 2) | immlo;
        uintptr_t pcPage = ((uintptr_t)&insns[i]) & ~0xfffULL;
        uintptr_t page = pcPage + (uintptr_t)(pageOffset << 12);
        uint32_t reg = insn & 0x1fu;

        for (size_t j = i + 1; j < i + 8 && j < 24; j++) {
            uint32_t next = insns[j];
            if ((next & 0xffc00000u) == 0x91000000u && ((next >> 5) & 0x1fu) == reg) {
                uintptr_t target = page + ((next >> 10) & 0xfffu);
                if (UUTargetIsScreenIDSel(target, NO, ranges, screenIDSel)) return YES;
            } else if ((next & 0xffc00000u) == 0xf9400000u && ((next >> 5) & 0x1fu) == reg) {
                uintptr_t target = page + (((next >> 10) & 0xfffu) << 3);
                if (UUTargetIsScreenIDSel(target, YES, ranges, screenIDSel)) return YES;
            }
        }
    }
    return NO;
}

static void *UUSwitchScreenFunction(void) {
    static void *fn = NULL;
    static BOOL resolved = NO;
    if (resolved) return fn;
    resolved = YES;

    const struct mach_header_64 *mh = NULL;
    intptr_t slide = 0;
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        size_t len = name ? strlen(name) : 0;
        if (len >= 15 && strcmp(name + len - 15, "/nrd-ios-client") == 0) {
            mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    if (!mh) { UULog(@"main image not found"); return NULL; }

    UUImageRanges ranges = {0};
    const uint8_t *cmdPtr = (const uint8_t *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cmdPtr;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmdPtr;
            if (seg->vmsize > 0 && strcmp(seg->segname, "__PAGEZERO") != 0 && strcmp(seg->segname, "__LINKEDIT") != 0) {
                uintptr_t segStart = (uintptr_t)(seg->vmaddr + slide);
                uintptr_t segEnd = segStart + (uintptr_t)seg->vmsize;
                if (segEnd > segStart) {
                    if (strcmp(seg->segname, "__TEXT") == 0) {
                        ranges.text.start = segStart;
                        ranges.text.end = segEnd;
                    }
                    if ((seg->initprot & VM_PROT_READ) && ranges.readableCount < 16) {
                        ranges.readable[ranges.readableCount++] = (UUAddrRange){segStart, segEnd};
                    }
                }
            }
        }
        cmdPtr += lc->cmdsize;
    }
    if (ranges.text.start == 0 || ranges.readableCount == 0) {
        UULog(@"main image segments unavailable");
        return NULL;
    }

    Class vmCls = objc_getClass(kClsViewModel);
    if (vmCls) {
        SEL screenIDSel = sel_registerName("screen_id");
        const uint8_t *meta = (const uint8_t *)(__bridge void *)vmCls;
        uint32_t classSize = 0, classAddressPoint = 0;
        memcpy(&classSize, meta + 0x38, sizeof(classSize));
        memcpy(&classAddressPoint, meta + 0x3C, sizeof(classAddressPoint));
        size_t positiveSize = (classSize > classAddressPoint) ? (size_t)(classSize - classAddressPoint) : 0;
        size_t scanLimit = (positiveSize >= 0x100 && positiveSize <= 0x4000) ? positiveSize : 0x1000;
        uintptr_t codeStart = (ranges.text.end - ranges.text.start > 0x4000) ? (ranges.text.start + 0x4000) : ranges.text.start;
        uintptr_t *words = (uintptr_t *)meta;
        for (size_t off = 0x50 / sizeof(uintptr_t); off < scanLimit / sizeof(uintptr_t); off++) {
            uintptr_t raw = words[off];
            uintptr_t candidate = raw & 0x0000ffffffffffffULL;
            if ((candidate & 0x3u) == 0 &&
                UURangeContains(codeStart, ranges.text.end, candidate, 96) &&
                UUFunctionLoadsScreenIDSel((const uint32_t *)candidate, &ranges, screenIDSel)) {
                fn = (void *)candidate;
                UULog(@"resolved switchScreen via vtable[+0x%zx] = %p", off * sizeof(uintptr_t), fn);
                return fn;
            }
        }
    }
    UULog(@"switchScreen not found in vtable");
    return NULL;
}

// ---- Keyboard Combination Shortcuts Row --------------------------------------

typedef struct {
    uint8_t macModifierHID;
    uint8_t winModifierHID;
    uint8_t keyHID;
    const char *macTitle;
    const char *winTitle;
} UUShortcut;

static const UUShortcut kShortcuts[6] = {
    { 0xe1, 0xe1, 0x28, "Shift+Enter", "Shift+Enter" },
    { 0xe3, 0xe0, 0x04, "⌘A", "Ctrl+A" },
    { 0xe3, 0xe0, 0x1d, "⌘Z", "Ctrl+Z" },
    { 0xe3, 0xe0, 0x1b, "⌘X", "Ctrl+X" },
    { 0xe3, 0xe0, 0x06, "⌘C", "Ctrl+C" },
    { 0xe3, 0xe0, 0x19, "⌘V", "Ctrl+V" },
};

static Class UUKeyboardButtonClass(void) {
    static Class cls = Nil;
    if (!cls) cls = objc_getClass(kClsKeyButton);
    return cls;
}

static NSArray<UIView *> *UUFirstPageButtons(id owner) {
    NSMutableArray<UIView *> *out = [NSMutableArray array];
    uintptr_t raw = 0;
    if (!UURawIvar(owner, "firstPageButtons", &raw, sizeof(raw))) return out;
    if (!raw || (raw & 0xC000000000000001ULL)) return out;
    NSInteger count = *(NSInteger *)(raw + 0x10);
    if (count <= 0 || count > 200) return out;

    Class btnCls = UUKeyboardButtonClass();
    for (NSInteger i = 0; i < count; i++) {
        id button = (__bridge id)(*(void **)(raw + 0x20 + (uintptr_t)i * sizeof(void *)));
        if (!button || !btnCls || ![button isKindOfClass:btnCls]) continue;
        [out addObject:button];
    }
    return out;
}

@interface UUShortcutTarget : NSObject
@property (nonatomic, weak) UIViewController *controller;
- (void)shortcutTapped:(UIButton *)sender;
@end

static UIImage *UUShiftEnterImage(void) {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightRegular];
        UIImage *shift = [UIImage systemImageNamed:@"shift" withConfiguration:config];
        UIImage *enter = [UIImage systemImageNamed:@"return" withConfiguration:config];
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(38, 16)];
        image = [[renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            [shift drawInRect:CGRectMake(0, 1, 15, 14)];
            [enter drawInRect:CGRectMake(23, 1, 15, 14)];
        }] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    });
    return image;
}

static UIButton *UUMakeShortcutButton(UIView *template, NSInteger index) {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    UIFont *font = nil;
    UIColor *textColor = nil;
    if ([template isKindOfClass:[UIButton class]]) {
        UIButton *t = (UIButton *)template;
        UIImage *bg = [t backgroundImageForState:UIControlStateNormal];
        UIImage *bgHi = [t backgroundImageForState:UIControlStateHighlighted];
        if (bg) {
            [btn setBackgroundImage:bg forState:UIControlStateNormal];
            if (bgHi) [btn setBackgroundImage:bgHi forState:UIControlStateHighlighted];
        }
        font = t.titleLabel.font;
        textColor = [t titleColorForState:UIControlStateNormal];
        if (!textColor) textColor = t.titleLabel.textColor;
        if (!font) {
            UILabel *label = UUFirstLabel(t);
            if (label) font = label.font;
        }
        if (!textColor) {
            UILabel *label = UUFirstLabel(t);
            if (label) textColor = label.textColor;
        }
        btn.backgroundColor = t.backgroundColor;
        btn.layer.cornerRadius = t.layer.cornerRadius;
        btn.layer.borderWidth = t.layer.borderWidth;
        btn.layer.borderColor = t.layer.borderColor;
        btn.contentEdgeInsets = t.contentEdgeInsets;
    }
    if (!btn.currentBackgroundImage) {
        BOOL lightText = YES;
        if (textColor) {
            CGFloat r = 0, g = 0, b = 0, a = 0;
            if ([textColor getRed:&r green:&g blue:&b alpha:&a]) {
                lightText = (0.299 * r + 0.587 * g + 0.114 * b) > 0.5;
            }
        } else {
            textColor = UIColor.whiteColor;
        }
        btn.backgroundColor = lightText ? [UIColor colorWithWhite:1.0 alpha:0.16]
                                       : [UIColor colorWithWhite:0.0 alpha:0.06];
        btn.layer.cornerRadius = 6.0;
        btn.layer.borderWidth = 1.0 / UIScreen.mainScreen.scale;
        btn.layer.borderColor = (lightText ? [UIColor colorWithWhite:1.0 alpha:0.12]
                                           : [UIColor colorWithWhite:0.0 alpha:0.10]).CGColor;
        btn.layer.masksToBounds = YES;
    }
    btn.layer.cornerRadius = 6.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.clipsToBounds = YES;
    if (!textColor) textColor = UIColor.whiteColor;
    [btn setTitleColor:textColor forState:UIControlStateNormal];
    btn.titleLabel.font = font ?: [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    btn.titleLabel.numberOfLines = 1;
    btn.titleLabel.textAlignment = NSTextAlignmentCenter;
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.42;
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    btn.titleEdgeInsets = UIEdgeInsetsZero;
    if (index == 0) {
        [btn setImage:UUShiftEnterImage() forState:UIControlStateNormal];
        btn.tintColor = textColor;
        btn.contentEdgeInsets = UIEdgeInsetsMake(2, 2, 2, 2);
        btn.imageView.contentMode = UIViewContentModeScaleAspectFit;
    }
    btn.tag = index;
    return btn;
}

static void UURestoreKeyboardFrames(UIViewController *vc) {
    NSMapTable<UIView *, NSValue *> *frames = objc_getAssociatedObject(vc, &kAssocOriginalFrames);
    for (UIView *view in frames) {
        BOOL autoresizes = view.autoresizesSubviews;
        view.autoresizesSubviews = NO;
        view.frame = [frames objectForKey:view].CGRectValue;
        view.autoresizesSubviews = autoresizes;
    }
    objc_setAssociatedObject(vc, &kAssocOriginalFrames, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void UUApplyKeyboardShortcuts(UIViewController *vc) {
    if (!UUFeatureEnabled(@"shortcuts")) {
        UURestoreKeyboardFrames(vc);
        for (UIView *button in objc_getAssociatedObject(vc, &kAssocShortcutRow)) [button removeFromSuperview];
        return;
    }
    NSArray<UIView *> *buttons = UUFirstPageButtons(vc);
    if (!buttons.count) return;
    UIView *first = nil;
    for (UIView *button in buttons) {
        uint8_t keyType = 0xff;
        if (UURawIvar(button, "keyType", &keyType, 1) && keyType == 0x48) first = button;
    }
    if (!first.superview) return;

    UIView *content = first.superview;
    for (UIView *button in buttons) {
        while (content && ![button isDescendantOfView:content]) content = content.superview;
    }
    if (!content) return;
    NSMutableArray<UIButton *> *shortcuts = objc_getAssociatedObject(vc, &kAssocShortcutRow);
    if (!shortcuts) {
        shortcuts = [NSMutableArray array];
        UUShortcutTarget *target = [UUShortcutTarget new];
        target.controller = vc;
        objc_setAssociatedObject(vc, &kAssocShortcutTarget, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        for (NSInteger i = 0; i < 6; i++) {
            UIButton *button = UUMakeShortcutButton(first, i);
            [button addTarget:target action:@selector(shortcutTapped:) forControlEvents:UIControlEventTouchUpInside];
            [shortcuts addObject:button];
        }
        objc_setAssociatedObject(vc, &kAssocShortcutRow, shortcuts, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIButton *button in shortcuts) {
        if (button.superview != content) [content addSubview:button];
    }

    NSMapTable<UIView *, NSValue *> *frames = objc_getAssociatedObject(vc, &kAssocOriginalFrames);
    if (frames) return;
    frames = [NSMapTable weakToStrongObjectsMapTable];
    CGFloat top = CGFLOAT_MAX, bottom = -CGFLOAT_MAX;
    CGFloat left = CGFLOAT_MAX, right = -CGFLOAT_MAX;
    CGRect symbolFrame = [first.superview convertRect:first.frame toView:content];
    for (UIView *button in buttons) {
        CGRect f = [button.superview convertRect:button.frame toView:content];
        if (CGRectIsEmpty(f)) continue;
        left = MIN(left, CGRectGetMinX(f));
        right = MAX(right, CGRectGetMaxX(f));
        top = MIN(top, CGRectGetMinY(f));
        bottom = MAX(bottom, CGRectGetMaxY(f));
    }
    if (top == CGFLOAT_MAX || bottom <= top || right <= left || CGRectIsEmpty(symbolFrame)) return;
    CGFloat gap = MAX(2.0, symbolFrame.size.height * 0.08);
    CGFloat scale = (bottom - top) / (bottom - top + symbolFrame.size.height + gap);
    CGFloat rowHeight = symbolFrame.size.height * scale;
    CGFloat shift = (symbolFrame.size.height + gap) * scale;
    NSMutableOrderedSet<UIView *> *views = [NSMutableOrderedSet orderedSet];
    for (UIView *button in buttons) {
        NSMutableArray<UIView *> *path = [NSMutableArray array];
        for (UIView *v = button; v && v != content; v = v.superview) [path addObject:v];
        for (UIView *v in path.reverseObjectEnumerator) [views addObject:v];
    }
    NSMapTable<UIView *, NSValue *> *destinations = [NSMapTable weakToStrongObjectsMapTable];
    for (UIView *v in views) {
        [frames setObject:[NSValue valueWithCGRect:v.frame] forKey:v];
        CGRect f = [v.superview convertRect:v.frame toView:content];
        f.origin.y = top + shift + (f.origin.y - top) * scale;
        f.size.height *= scale;
        [destinations setObject:[NSValue valueWithCGRect:f] forKey:v];
    }
    for (UIView *v in views) {
        BOOL autoresizes = v.autoresizesSubviews;
        v.autoresizesSubviews = NO;
        v.frame = [content convertRect:[destinations objectForKey:v].CGRectValue toView:v.superview];
        v.autoresizesSubviews = autoresizes;
    }
    objc_setAssociatedObject(vc, &kAssocOriginalFrames, frames, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGFloat width = (right - left - 5 * gap) / 6;
    uint8_t platform = 1;
    UURawIvar(first, "keyboardPlatform", &platform, 1);
    for (NSInteger i = 0; i < 6; i++) {
        UIButton *button = shortcuts[i];
        button.frame = CGRectMake(left + i * (width + gap), top, width, rowHeight);
        NSString *title = [NSString stringWithUTF8String:platform == 0 ? kShortcuts[i].winTitle : kShortcuts[i].macTitle];
        [button setTitle:i == 0 ? nil : title forState:UIControlStateNormal];
        button.accessibilityLabel = title;
        objc_setAssociatedObject(button, &kAssocShortcutIndex, @(i), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(button, &kAssocShortcutTemplate, first, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static BOOL UUSendKeyArray(UIViewController *vc, const uint8_t *codes, size_t count) {
    if (!UUFeatureEnabled(@"shortcuts") || !vc || !codes || count == 0 || count > 8) return NO;

    void *existential[2] = {0};
    if (!UURawIvar(vc, "keyboardEventSink", existential, sizeof(existential))) return NO;
    void *sink = existential[0];
    void *wtable = existential[1];
    if (!sink || !wtable) return NO;

    void *fn = *(void **)((uint8_t *)wtable + 8);
    if (!fn || !UUIsMainImagePointer(fn)) return NO;


    void *(*getType)(void *) = dlsym(RTLD_DEFAULT, "swift_getObjectType");
    if (!getType) return NO;
    void *type = getType(sink);
    return uu_send_key_array(codes, count, fn, sink, type, wtable, uuss_call_key_sink);
}

static void UUSendShortcut(UIViewController *vc, UIView *source, UIView *templateButton, NSInteger index) {
    if (index < 0 || index >= 6 || !vc) return;
    UIView *button = templateButton ?: source;
    if (!button) return;
    const UUShortcut *sc = &kShortcuts[index];

    uint8_t platform = 1;
    UURawIvar(button, "keyboardPlatform", &platform, 1);

    uint8_t codes[2] = {
        (platform == 0) ? sc->winModifierHID : sc->macModifierHID,
        sc->keyHID
    };
    UUSendKeyArray(vc, codes, 2);
}

@implementation UUShortcutTarget
- (void)shortcutTapped:(UIButton *)sender {
    NSNumber *idx = objc_getAssociatedObject(sender, &kAssocShortcutIndex);
    UIView *tpl = objc_getAssociatedObject(sender, &kAssocShortcutTemplate);
    if (!idx || !self.controller) return;
    @try {
        UUSendShortcut(self.controller, sender, tpl, idx.integerValue);
    } @catch (NSException *e) {
        UULog(@"shortcut exception: %@", e);
    }
}
@end

static void hook_ck_layout(UIViewController *self, SEL _cmd) {
    UURestoreKeyboardFrames(self);
    if (sOrigCkLayout) ((void (*)(id, SEL))sOrigCkLayout)(self, _cmd);
}

static void hook_ck_didLayout(UIViewController *self, SEL _cmd) {
    if (sOrigCkDidLayout) ((void (*)(id, SEL))sOrigCkDidLayout)(self, _cmd);
    @try {
        UUApplyKeyboardShortcuts(self);
    } @catch (NSException *e) {
        UULog(@"keyboard layout exception: %@", e);
    }
}

// ---- Virtual Mouse Circular Wheel Dial ---------------------------------------

static const double kWheelRadius = 46.0;
static const double kWheelDeadZone = 11.0;
static const double kWheelStep = 14.0 * M_PI / 180.0;

@interface UUWheelState : NSObject
@property (nonatomic, strong) UISelectionFeedbackGenerator *feedback;
@property (nonatomic) BOOL active;
@property (nonatomic) double lastAngle;
@property (nonatomic) double accumulated;
@property (nonatomic) double lastTime;
@property (nonatomic) NSInteger lastDirection;
@end
@implementation UUWheelState
@end

@interface UUWheelDialView : UIView
@property (nonatomic) CGFloat radius;
@property (nonatomic) BOOL rotating;
@property (nonatomic) CGFloat indicatorAngle;
@property (nonatomic) CGSize hostSize;
@end

@implementation UUWheelDialView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.layer.shadowColor = [UIColor colorWithWhite:0.05 alpha:1.0].CGColor;
        self.layer.shadowOpacity = 0;
        self.layer.shadowRadius = 10.0;
        self.layer.shadowOffset = CGSizeMake(0, 3);
    }
    return self;
}
- (void)setRadius:(CGFloat)radius {
    _radius = radius;
    [self setNeedsDisplay];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat r = self.radius;
    CGPoint c = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    self.layer.shadowPath = [UIBezierPath bezierPathWithArcCenter:c radius:r
                                                       startAngle:0 endAngle:M_PI * 2 clockwise:YES].CGPath;
}
- (void)setRotating:(BOOL)rotating {
    _rotating = rotating;
    [self setNeedsDisplay];
}
- (void)setIndicatorAngle:(CGFloat)indicatorAngle {
    _indicatorAngle = indicatorAngle;
    [self setNeedsDisplay];
}
- (void)drawRect:(CGRect)rect {
    CGPoint c = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    CGFloat outerRadius = self.radius + 12.0;
    CGFloat innerRadius = self.radius - 12.0;
    if (innerRadius <= 0) return;
    UIBezierPath *outer = [UIBezierPath bezierPathWithArcCenter:c radius:outerRadius
        startAngle:0 endAngle:2 * M_PI clockwise:YES];
    UIBezierPath *inner = [UIBezierPath bezierPathWithArcCenter:c radius:innerRadius
        startAngle:0 endAngle:2 * M_PI clockwise:YES];
    UIBezierPath *ring = [outer copy];
    [ring appendPath:inner];
    ring.usesEvenOddFillRule = YES;
    [[UIColor colorWithRed:0.65 green:0.73 blue:0.75 alpha:0.42] setFill];
    [ring fill];
    [[UIColor colorWithRed:0.38 green:0.45 blue:0.46 alpha:0.62] setStroke];
    outer.lineWidth = inner.lineWidth = 1.5;
    [outer stroke];
    [inner stroke];
    if (!self.rotating) {
        UIBezierPath *center = [UIBezierPath bezierPathWithArcCenter:c radius:24
            startAngle:0 endAngle:2 * M_PI clockwise:YES];
        [[UIColor colorWithRed:0.76 green:0.82 blue:0.83 alpha:0.65] setFill];
        [center fill];
        [[UIColor colorWithRed:0.38 green:0.45 blue:0.46 alpha:0.62] setStroke];
        center.lineWidth = 1.5;
        [center stroke];
    } else {
        CGPoint indicator = CGPointMake(c.x + self.radius * cos(self.indicatorAngle),
                                        c.y + self.radius * sin(self.indicatorAngle));
        CGContextRef ctx = UIGraphicsGetCurrentContext();
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeZero, 4, [UIColor colorWithRed:1 green:0.74 blue:0.25 alpha:0.8].CGColor);
        [[UIColor colorWithRed:1 green:0.75 blue:0.28 alpha:0.95] setFill];
        [[UIBezierPath bezierPathWithArcCenter:indicator radius:8 startAngle:0 endAngle:2 * M_PI clockwise:YES] fill];
        CGContextRestoreGState(ctx);
    }
}
@end

static BOOL UUWheelFunctions(void **build, void **send) {
    *build = UUNativeEntry(UUWheelBuild);
    *send = UUNativeEntry(UUWheelTransport);
    if (!*build) return NO;
    Class manager = objc_getClass("StreamerManager");
    return *send || (class_getClassMethod(manager, @selector(share)) &&
                     class_getInstanceMethod(manager, @selector(sendControlData:size:toHandle:)));
}

typedef struct {
    __unsafe_unretained id manager;
    uint64_t handle;
} UUWheelTransportContext;

static bool UUWheelSendPacket(void *rawContext, void *packet, intptr_t count) {
    UUWheelTransportContext *context = rawContext;
    if (!packet || count <= 0) return false;
    ((id (*)(id, SEL, id, uint64_t, uint64_t))(void *)objc_msgSend)(
        context->manager, @selector(sendControlData:size:toHandle:), (__bridge id)packet, count, context->handle);
    return true;
}

static BOOL UUWheelSend(UIView *view, NSInteger dy) {
    if (!UUFeatureEnabled(@"wheel")) return NO;
    void *buildFn = NULL, *sendFn = NULL;
    if (!UUWheelFunctions(&buildFn, &sendFn)) return NO;
    if (!sendFn) {
        id session = UUObjectIvar(UUFindViewModel(view), "session");
        uint64_t handle = 0;
        if (!UURawIvar(session, "connectionHandle", &handle, sizeof(handle)) || !handle) return NO;
        id manager = ((id (*)(id, SEL))(void *)objc_msgSend)(objc_getClass("StreamerManager"), @selector(share));
        if (![manager respondsToSelector:@selector(sendControlData:size:toHandle:)]) return NO;
        UUWheelTransportContext context = { manager, handle };
        return uu_send_wheel_packet(buildFn, dy, &context, UUWheelSendPacket);
    }
    typedef struct { uint64_t a, b; } UUSwiftString;
    UUSwiftString (*build)(int64_t, int64_t, int64_t, uint8_t) = buildFn;
    void (*send)(void *, void *, uint64_t, uint64_t) = sendFn;
    UUSwiftString packet = build(0, dy, 0, 7);
    if (!packet.b) return NO;
    uint64_t context[4] = { 0, 0, 1, 0 };
    send(context, context, packet.a, packet.b);
    // Swift String stores its bridge object in the second word.
    if (!(packet.b & 0x8000000000000000ULL)) UUSwiftRelease((void *)packet.b);
    return YES;
}

@interface UUWheelArtworkMask : NSObject
@property (nonatomic, strong) CALayer *original;
@property (nonatomic, strong) CALayer *empty;
@end
@implementation UUWheelArtworkMask
@end

static void UUSetWheelArtworkHidden(UIView *view, BOOL hidden) {
    if (!view) return;
    UUWheelArtworkMask *state = objc_getAssociatedObject(view, &kAssocWheelArtworkMask);
    if (hidden) {
        if (!state) {
            state = [UUWheelArtworkMask new];
            state.original = view.layer.mask;
            state.empty = [CALayer layer];
            objc_setAssociatedObject(view, &kAssocWheelArtworkMask, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        view.layer.mask = state.empty;
    } else if (state) {
        if (view.layer.mask == state.empty) view.layer.mask = state.original;
        objc_setAssociatedObject(view, &kAssocWheelArtworkMask, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static UUWheelDialView *UUEnsureDialForView(UIView *view) {
    UIView *mode = UUObjectIvar(view, "$__lazy_storage_$_mouseScrollModeView");
    UIView *button = UUObjectIvar(view, "$__lazy_storage_$_mouseScrollButton");
    UUWheelDialView *dial = objc_getAssociatedObject(view, &kAssocWheelDial);
    BOOL enabled = NO, folded = NO;
    UURawIvar(view, "enableScrollScreen", &enabled, 1);
    UURawIvar(view, "isFold", &folded, 1);
    if (!UUFeatureEnabled(@"wheel") || !enabled || folded || mode.hidden || !mode.superview || !button.superview) {
        UUSetWheelArtworkHidden(button, NO);
        UUSetWheelArtworkHidden(mode, NO);
        dial.hidden = YES;
        return dial;
    }

    CGFloat side = 2.0 * (kWheelRadius + 16.0);
    if (!dial) {
        dial = [[UUWheelDialView alloc] initWithFrame:CGRectMake(0, 0, side, side)];
        dial.radius = kWheelRadius;
        objc_setAssociatedObject(view, &kAssocWheelDial, dial, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BOOL place = dial.superview != view || dial.hidden || !CGSizeEqualToSize(dial.hostSize, view.bounds.size);
    [UIView performWithoutAnimation:^{
        dial.bounds = CGRectMake(0, 0, side, side);
        if (place) dial.center = [mode.superview convertPoint:mode.center toView:view];
    }];
    dial.hostSize = view.bounds.size;
    if (dial.superview != view) [view addSubview:dial];
    [view bringSubviewToFront:dial];
    UIView *close = UUObjectIvar(view, "$__lazy_storage_$_closeButton");
    if (close.superview == view) [view bringSubviewToFront:close];
    UUWheelState *state = objc_getAssociatedObject(view, &kAssocWheelState);
    dial.rotating = state.active;
    dial.indicatorAngle = state.lastAngle;
    dial.hidden = NO;
    dial.alpha = 1.0;
    UUSetWheelArtworkHidden(mode, YES);
    UUSetWheelArtworkHidden(button, YES);
    return dial;
}

static void UUWheelHandle(UIView *view, SEL cmd, UIGestureRecognizer *gesture, IMP original) {
    BOOL enabled = NO;
    void *build = NULL, *send = NULL;
    if (!UUFeatureEnabled(@"wheel") || !UURawIvar(view, "enableScrollScreen", &enabled, 1) || !enabled ||
        !UUWheelFunctions(&build, &send)) {
        if (original) ((void (*)(id, SEL, id))original)(view, cmd, gesture);
        return;
    }

    UIView *mode = UUObjectIvar(view, "$__lazy_storage_$_mouseScrollModeView");
    UIView *button = UUObjectIvar(view, "$__lazy_storage_$_mouseScrollButton");
    if (!mode || !mode.superview || !button || !button.superview) {
        if (original) ((void (*)(id, SEL, id))original)(view, cmd, gesture);
        return;
    }

    UUWheelState *state = objc_getAssociatedObject(view, &kAssocWheelState);
    if (!state) {
        state = [UUWheelState new];
        state.feedback = [UISelectionFeedbackGenerator new];
        objc_setAssociatedObject(view, &kAssocWheelState, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    UUWheelDialView *dial = UUEnsureDialForView(view);
    CGPoint center = dial && !dial.hidden
        ? [view convertPoint:dial.center toView:button.superview]
        : [mode.superview convertPoint:mode.center toView:button.superview];

    if (gesture.state == UIGestureRecognizerStateBegan) {
        id timer = UUObjectIvar(view, "sendScrollEventTimer");
        if ([timer respondsToSelector:@selector(invalidate)]) [timer invalidate];

        state.active = YES;
        state.accumulated = 0;
        state.lastDirection = 0;
        state.lastTime = CACurrentMediaTime();

        CGPoint p = [gesture locationInView:button.superview];
        state.lastAngle = atan2(p.y - center.y, p.x - center.x);

        UUEnsureDialForView(view);
        [state.feedback prepare];
        return;
    }

    if (gesture.state == UIGestureRecognizerStateChanged) {
        if (!state.active) {
            if (original) ((void (*)(id, SEL, id))original)(view, cmd, gesture);
            return;
        }

        CGPoint p = [gesture locationInView:button.superview];
        double dx = p.x - center.x;
        double dy = p.y - center.y;
        double radius = hypot(dx, dy);
        if (radius < kWheelDeadZone) {
            state.lastAngle = atan2(dy, dx);
            return;
        }

        double angle = atan2(dy, dx);
        double delta = atan2(sin(angle - state.lastAngle), cos(angle - state.lastAngle));
        state.lastAngle = angle;

        double now = CACurrentMediaTime();
        double dt = now - state.lastTime;
        if (dt < 0.001) dt = 0.001;
        state.lastTime = now;

        double omega = fabs(delta) / dt;
        double gain = 1.0 + 1.0 * MIN(MAX(omega - 1.0, 0.0), 6.0) / 6.0;
        double effective = delta * gain;

        NSInteger direction = effective > 0 ? 1 : -1;
        if (state.lastDirection != 0 && direction != state.lastDirection) state.accumulated = 0;
        state.lastDirection = direction;
        state.accumulated += effective;

        NSInteger sent = 0;
        while (fabs(state.accumulated) >= kWheelStep && sent < 4) {
            double sign = state.accumulated > 0 ? 1.0 : -1.0;
            if (!UUWheelSend(view, sign > 0 ? -120 : 120)) break;
            state.accumulated -= sign * kWheelStep;
            sent++;
            [state.feedback selectionChanged];
        }

        dial.indicatorAngle = angle;
        return;
    }

    if (gesture.state == UIGestureRecognizerStateEnded ||
        gesture.state == UIGestureRecognizerStateCancelled ||
        gesture.state == UIGestureRecognizerStateFailed) {
        state.active = NO;
        state.accumulated = 0;
        state.lastDirection = 0;

        UUWheelDialView *d = objc_getAssociatedObject(view, &kAssocWheelDial);
        d.rotating = NO;

        if (original) ((void (*)(id, SEL, id))original)(view, cmd, gesture);
        UUEnsureDialForView(view);
        return;
    }

    if (original) ((void (*)(id, SEL, id))original)(view, cmd, gesture);
}

static void hook_wheel(UIView *self, SEL _cmd, UIGestureRecognizer *sender) {
    @try {
        UUWheelHandle(self, _cmd, sender, sOrigWheel);
    } @catch (NSException *e) {
        UULog(@"wheel exception: %@", e);
        if (sOrigWheel) ((void (*)(id, SEL, id))sOrigWheel)(self, _cmd, sender);
    }
}

static void hook_mouse_layout(UIView *self, SEL _cmd) {
    if (sOrigMouseLayout) ((void (*)(id, SEL))sOrigMouseLayout)(self, _cmd);
    @try {
        UUEnsureDialForView(self);
    } @catch (NSException *e) {
        UULog(@"mouse layout exception: %@", e);
    }
}

static void hook_mouse_press(UIView *self, SEL _cmd) {
    if (sOrigMousePress) ((void (*)(id, SEL))sOrigMousePress)(self, _cmd);
    UUEnsureDialForView(self);
}

static void hook_mouse_release(UIView *self, SEL _cmd) {
    if (sOrigMouseRelease) ((void (*)(id, SEL))sOrigMouseRelease)(self, _cmd);
    UUEnsureDialForView(self);
}

static void UUSwitchToDisplay(UIView *toolBar, NSInteger index) {
    if (!UUFeatureEnabled(@"displaySwitch")) return;
    void *fn = UUSwitchScreenFunction();
    if (!fn) {
        UUToast(@"未找到切屏入口");
        return;
    }

    id vm = UUFindViewModel(toolBar);
    if (!vm) { UUToast(@"未找到远控会话"); return; }
    id session = UUObjectIvar(vm, "session");
    if (!session) { UUToast(@"会话未建立"); return; }

    uintptr_t raw = 0;
    if (!UURawIvar(session, "screenInfos", &raw, sizeof(raw)) || !raw) {
        UUToast(@"未读取到屏幕列表");
        return;
    }
    if (raw & 0xC000000000000001ULL) {
        UUToast(@"屏幕列表被锁定");
        return;
    }

    NSInteger count = *(NSInteger *)(raw + 0x10);
    if (count <= 0 || count > 16) {
        UUToast(@"屏幕列表数量异常");
        return;
    }

    if (index < 0 || index >= count) {
        UUToast([NSString stringWithFormat:@"当前仅检测到 %ld 台显示器", (long)count]);
        return;
    }

    void **items = (void **)(raw + 0x20);
    id targetScreen = (__bridge id)items[index];

    int32_t activeID = UUCurrentScreenID(session);
    if (activeID == UUScreenID(targetScreen)) {
        UUToast([NSString stringWithFormat:@"当前已是显示器%ld", (long)(index + 1)]);
        return;
    }

    uuss_call_swift_method(fn, (__bridge void *)vm, (__bridge void *)targetScreen);

    objc_setAssociatedObject(toolBar, &kAssocActiveIndex, @(index), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UUUpdateToolBar(toolBar);
}

// ---- Toolbar Replacement & Blue Indicator ------------------------------------

static UIColor *UUActiveBlueColor(void) {
    return [UIColor colorWithRed:0x3A / 255.0 green:0x7B / 255.0 blue:0xFB / 255.0 alpha:1.0];
}

static UIImageView *UUFirstImageView(UIView *v) {
    if ([v isKindOfClass:[UIImageView class]]) return (UIImageView *)v;
    for (UIView *sub in v.subviews) {
        UIImageView *iv = UUFirstImageView(sub);
        if (iv) return iv;
    }
    return nil;
}

static UILabel *UUItemLabel(UIView *item) {
    id l = UUObjectIvar(item, "$__lazy_storage_$_captionLabel") ?: UUObjectIvar(item, "textLabel");
    if ([l isKindOfClass:[UILabel class]]) return (UILabel *)l;
    return UUFirstLabel(item);
}

static UIImageView *UUItemIcon(UIView *item) {
    id iv = UUObjectIvar(item, "$__lazy_storage_$_icon") ?: UUObjectIvar(item, "iconImageView");
    if ([iv isKindOfClass:[UIImageView class]]) return (UIImageView *)iv;
    return UUFirstImageView(item);
}

static BOOL UUTextMatchesKeys(NSString *text, NSArray<NSString *> *keys) {
    if (!text.length) return NO;
    for (NSString *k in keys) {
        if ([text containsString:k]) return YES;
    }
    return NO;
}

static NSInteger UUClassifyItem(UIView *item) {
    uint8_t rawType = 0;
    if (UURawIvar(item, "type", &rawType, sizeof(rawType)) || UURawIvar(item, "itemType", &rawType, sizeof(rawType))) {
        if (rawType == kItemTypeExpandAllWindows) return 0;
        if (rawType == kItemTypeShowDesktop)      return 1;
        return -1;
    }
    UILabel *label = UUItemLabel(item);
    NSString *text = label.text ?: @"";
    if (UUTextMatchesKeys(text, @[@"展开所有窗口", @"展开全部窗口", @"展开", @"所有窗口", @"全部窗口", @"显示器1"])) return 0;
    if (UUTextMatchesKeys(text, @[@"显示桌面", @"回到桌面", @"桌面", @"显示器2"])) return 1;
    return -1;
}

static UIImage *UUDisplayIcon(NSInteger index, CGSize size, UIColor *color) {
    if (size.width <= 0 || size.height <= 0) size = CGSizeMake(24, 24);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = UIScreen.mainScreen.scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        [color setStroke];
        [color setFill];
        CGContextSetLineWidth(c, 1.5);
        CGContextSetLineJoin(c, kCGLineJoinRound);
        CGContextSetLineCap(c, kCGLineCapRound);

        CGRect screenRect = CGRectMake(2.5, 3.5, size.width - 5.0, size.height - 10.0);
        UIBezierPath *screenPath = [UIBezierPath bezierPathWithRoundedRect:screenRect cornerRadius:2.0];
        screenPath.lineWidth = 1.5;
        [screenPath stroke];

        CGFloat midX = size.width / 2.0;
        CGFloat standTop = CGRectGetMaxY(screenRect);
        CGFloat standBottom = size.height - 3.5;
        UIBezierPath *stand = [UIBezierPath bezierPath];
        [stand moveToPoint:CGPointMake(midX, standTop)];
        [stand addLineToPoint:CGPointMake(midX, standBottom)];
        [stand stroke];

        UIBezierPath *base = [UIBezierPath bezierPath];
        [base moveToPoint:CGPointMake(midX - 4.5, standBottom)];
        [base addLineToPoint:CGPointMake(midX + 4.5, standBottom)];
        [base stroke];

        NSString *numStr = (index == 0) ? @"1" : @"2";
        NSDictionary *attrs = @{
            NSFontAttributeName: [UIFont systemFontOfSize:9.0 weight:UIFontWeightBold],
            NSForegroundColorAttributeName: color,
        };
        CGSize strSize = [numStr sizeWithAttributes:attrs];
        CGRect strRect = CGRectMake(
            midX - strSize.width / 2.0,
            screenRect.origin.y + (screenRect.size.height - strSize.height) / 2.0 - 0.5,
            strSize.width,
            strSize.height
        );
        [numStr drawInRect:strRect withAttributes:attrs];
    }];
}

static void UUStyleItem(UIView *item, NSInteger index, BOOL active) {
    UILabel *label = UUItemLabel(item);
    UIImageView *icon = UUItemIcon(item);

    // A native press can temporarily turn the label blue; never cache that as the idle color.
    UIColor *normal = [UIColor colorNamed:@"white" inBundle:NSBundle.mainBundle compatibleWithTraitCollection:item.traitCollection] ?: UIColor.whiteColor;
    if (!objc_getAssociatedObject(item, &kAssocToolbarAppearance)) {
        NSDictionary *appearance = @{@"text": label.text ?: @"", @"color": normal,
            @"image": icon.image ?: NSNull.null, @"tint": normal};
        objc_setAssociatedObject(item, &kAssocToolbarAppearance, appearance, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UIColor *targetColor = active ? UUActiveBlueColor() : normal;

    NSString *title = (index == 0) ? @"显示器1" : @"显示器2";
    if (label) {
        if (![label.text isEqualToString:title]) {
            label.text = title;
            UUInvalidateNativeLabel(label);
            [item setNeedsLayout];
        }
        label.textColor = targetColor;
    }

    if (icon) {
        CGSize sz = icon.bounds.size;
        if (sz.width <= 0 || sz.height <= 0) sz = CGSizeMake(24, 24);
        icon.image = UUDisplayIcon(index, sz, targetColor);
        if ([icon respondsToSelector:@selector(setTintColor:)]) {
            icon.tintColor = targetColor;
        }
    }
}

static void UUCollectItems(UIView *v, Class itemCls, NSMutableArray *out, int depth) {
    if (!v || depth > 4) return;
    if (itemCls && [v isKindOfClass:itemCls]) {
        [out addObject:v];
        return;
    }
    for (UIView *sub in v.subviews) UUCollectItems(sub, itemCls, out, depth + 1);
}

@interface UUToolBarWatcher : NSObject
@property (nonatomic, weak) UIView *toolBar;
@property (nonatomic, strong) NSTimer *timer;
@end
@implementation UUToolBarWatcher
- (void)tick {
    UIView *tb = self.toolBar;
    if (!tb || !tb.window) {
        [self.timer invalidate];
        self.timer = nil;
        return;
    }
    UUUpdateToolBar(tb);
}
@end

static void UUEnsureWatcher(UIView *toolBar) {
    UUToolBarWatcher *w = objc_getAssociatedObject(toolBar, &kAssocToolBarWatcher);
    if (w.timer) return;
    if (!w) w = [UUToolBarWatcher new];
    w.toolBar = toolBar;
    w.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:w selector:@selector(tick) userInfo:nil repeats:YES];
    objc_setAssociatedObject(toolBar, &kAssocToolBarWatcher, w, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void UUUpdateToolBar(UIView *toolBar) {
    Class itemCls = UUItemClass();
    NSMutableArray *items = [NSMutableArray array];
    UUCollectItems(toolBar, itemCls, items, 0);

    if (!UUFeatureEnabled(@"displaySwitch")) {
        UUToolBarWatcher *watcher = objc_getAssociatedObject(toolBar, &kAssocToolBarWatcher);
        [watcher.timer invalidate]; watcher.timer = nil;
        for (UIView *item in items) {
            NSDictionary *appearance = objc_getAssociatedObject(item, &kAssocToolbarAppearance);
            if (!appearance) continue;
            UILabel *label = UUItemLabel(item);
            UIImageView *icon = UUItemIcon(item);
            label.text = appearance[@"text"]; label.textColor = appearance[@"color"];
            UUInvalidateNativeLabel(label); [item setNeedsLayout];
            icon.image = appearance[@"image"] == NSNull.null ? nil : appearance[@"image"];
            icon.tintColor = appearance[@"tint"] == NSNull.null ? nil : appearance[@"tint"];
            objc_setAssociatedObject(item, &kAssocToolbarAppearance, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(item, &kAssocDisplayIndex, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
    NSInteger activeIdx = UUCurrentDisplayIndex(toolBar);
    UUEnsureWatcher(toolBar);

    for (UIView *item in items) {
        NSInteger kind = UUClassifyItem(item);
        if (kind == 0 || kind == 1) {
            objc_setAssociatedObject(item, &kAssocDisplayIndex, @(kind), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UUStyleItem(item, kind, activeIdx == kind);
        } else {
            objc_setAssociatedObject(item, &kAssocDisplayIndex, @(-1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}

// ---- Hooks -------------------------------------------------------------------

static void hook_layoutSubviews(UIView *self, SEL _cmd) {
    if (sOrigLayout) ((void (*)(id, SEL))sOrigLayout)(self, _cmd);
    @try {
        UUUpdateToolBar(self);
    } @catch (NSException *e) {
        UULog(@"layout exception: %@", e);
    }
}

static void hook_didClickButton(UIView *self, SEL _cmd, id sender) {
    if (!UUFeatureEnabled(@"displaySwitch")) {
        if (sOrigDidClick) ((void (*)(id, SEL, id))sOrigDidClick)(self, _cmd, sender);
        return;
    }
    UIView *v = nil;
    if ([sender isKindOfClass:[UIGestureRecognizer class]]) v = ((UIGestureRecognizer *)sender).view;
    else if ([sender isKindOfClass:[UIView class]]) v = sender;

    Class itemCls = UUItemClass();
    for (int d = 0; v && v != self && d < 6; d++, v = v.superview) {
        if (itemCls && [v isKindOfClass:itemCls]) {
            NSNumber *idx = objc_getAssociatedObject(v, &kAssocDisplayIndex);
            if (idx && (idx.integerValue == 0 || idx.integerValue == 1)) {
                UUSwitchToDisplay(self, idx.integerValue);
                return;
            }
            break;
        }
    }
    if (sOrigDidClick) ((void (*)(id, SEL, id))sOrigDidClick)(self, _cmd, sender);
}

static void UURefreshFeatureTree(UIView *view) {
    if ([view isKindOfClass:objc_getClass(kClsToolBar)]) UUUpdateToolBar(view);
    if ([view isKindOfClass:objc_getClass(kClsMouse)]) UUEnsureDialForView(view);
    if ([view.nextResponder isKindOfClass:objc_getClass(kClsCombineKey)]) {
        UIViewController *vc = (UIViewController *)view.nextResponder;
        UURestoreKeyboardFrames(vc);
        [vc.view setNeedsLayout];
        if (!UUFeatureEnabled(@"shortcuts")) UUApplyKeyboardShortcuts(vc);
    }
    for (UIView *child in view.subviews) UURefreshFeatureTree(child);
}

// ---- Hooks Installation ------------------------------------------------------

static BOOL UUHook(Class cls, SEL sel, IMP imp, IMP *orig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { UULog(@"method not found: %@", NSStringFromSelector(sel)); return NO; }
    BOOL own = NO;
    unsigned int c = 0;
    Method *list = class_copyMethodList(cls, &c);
    for (unsigned int i = 0; i < c; i++) if (list[i] == m) { own = YES; break; }
    free(list);
    if (!own) {
        *orig = method_getImplementation(m);
        return class_addMethod(cls, sel, imp, method_getTypeEncoding(m));
    }
    *orig = method_setImplementation(m, imp);
    return YES;
}

static void UUInstall(void) {
    UUInstallSettings();
    static BOOL toolbarTried = NO;
    Class toolbar = objc_getClass(kClsToolBar);
    if (!toolbarTried && toolbar) {
        toolbarTried = YES;
        UUHook(toolbar, @selector(layoutSubviews), (IMP)hook_layoutSubviews, &sOrigLayout);
        UUHook(toolbar, @selector(didClickButton:), (IMP)hook_didClickButton, &sOrigDidClick);
    }
    static BOOL keyboardTried = NO, wheelTried = NO;

    Class ck = objc_getClass(kClsCombineKey);
    if (!keyboardTried && ck) {
        keyboardTried = YES;
        BOOL l = UUHook(ck, @selector(viewWillLayoutSubviews), (IMP)hook_ck_layout, &sOrigCkLayout);
        SEL didLayout = @selector(viewDidLayoutSubviews);
        Method method = class_getInstanceMethod(ck, didLayout);
        sOrigCkDidLayout = method_getImplementation(method);
        BOOL d = class_addMethod(ck, didLayout, (IMP)hook_ck_didLayout, method_getTypeEncoding(method));
        if (!d) d = UUHook(ck, didLayout, (IMP)hook_ck_didLayout, &sOrigCkDidLayout);
        UULog(@"keyboard hook: will=%d did=%d", l, d);
    }

    Class mouse = objc_getClass(kClsMouse);
    if (!wheelTried && mouse) {
        wheelTried = YES;
        void *build = NULL, *send = NULL;
        if (UUWheelFunctions(&build, &send)) {
            BOOL w = UUHook(mouse, @selector(mouseScrollActionWithSender:), (IMP)hook_wheel, &sOrigWheel);
            BOOL ml = UUHook(mouse, @selector(layoutSubviews), (IMP)hook_mouse_layout, &sOrigMouseLayout);
            BOOL p = UUHook(mouse, @selector(mouseScrollButtonPress), (IMP)hook_mouse_press, &sOrigMousePress);
            BOOL r = UUHook(mouse, @selector(mouseScrollButtonRelease), (IMP)hook_mouse_release, &sOrigMouseRelease);
            UULog(@"wheel hooks: gesture=%d layout=%d press=%d release=%d", w, ml, p, r);
        }
    }
}

__attribute__((constructor)) static void UUInit(void) {
    @autoreleasepool {
        NSString *bid = NSBundle.mainBundle.bundleIdentifier;
        if (![bid isEqualToString:@"com.netease.uuremote"]) return;
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:UUSettingsChangedNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *window in ((UIWindowScene *)scene).windows) UURefreshFeatureTree(window);
            }
        }];
        [nc addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            UUInstall();
        }];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
            UUInstall();
        }];
    }
}
