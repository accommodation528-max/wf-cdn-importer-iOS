//
//  CdnImporterOverlay.m
//

#import "CdnImporterOverlay.h"

#import "CdnImporterConfig.h"
#import "CdnImporterPanelViewController.h"

static const CGFloat kCdnBallSize = 56.0;
static const CGFloat kCdnBallMargin = 12.0;
/// 自己建窗口时的等级：**低于**登录插件（SpLogin）的悬浮层（`UIWindowLevelStatusBar + 100`）。
/// 别人的悬浮层永远压在我们上面，我们绝不抢它们的层。
static const CGFloat kCdnOverlayLevelOffset = 90.0;
/// 登录插件悬浮球的 `accessibilityLabel`（现成、稳定的识别标志；它自己的球是 UIButton + 这个标签）。
static NSString *const kCdnForeignBallAccessibilityLabel = @"SpLogin 服务器绑定";

#pragma mark - 与别的插件共存（同层规则）

// 这个进程里可能同时挂着别的悬浮插件（本项目成例：登录插件 SpLogin 的覆盖窗口，
// `windowLevel = UIWindowLevelStatusBar + 100`，rootViewController 是 SpLoginOverlayRootViewController，
// 根视图 SpLoginPassView，球是右上角 52×52 的 UIButton）。
//
// 两家各建一个全屏透明窗口时，谁的 windowLevel 高谁在上面：等级高的一方会把自己的球压在对方球身上，
// 对方的球就点不动了（表现为「另一个插件没法用了」）。所以规则定成两条：
//   ① 发现对方的悬浮层窗口时——**把我们的球挂进对方的窗口**（真·同一图层），并且默认落在左边，
//      必要时自动避让对方球的位置；我们自己的窗口这时整体 hidden（不留一个多余的透明窗口）。
//   ② 对方窗口不在（例如登录插件的出货配置是「进游戏后整套覆盖层停用」）——才用我们自己的窗口，
//      等级 `UIWindowLevelStatusBar + 90`，仍低于对方的悬浮层。
// 两条路都由看门狗每 2s 复查一次，窗口可见性变化（UIWindowDidBecome*）也会立即复查，可来回切换。

static BOOL CdnViewIsBallLike(UIView *view) {
    if (view == nil) {
        return NO;
    }
    CGSize size = view.bounds.size;
    CGFloat delta = size.width >= size.height ? size.width - size.height : size.height - size.width;
    return size.width >= 36.0 && size.width <= 88.0 && delta <= 6.0;
}

static BOOL CdnWindowLooksLikeFloatingLayer(UIWindow *window, UIWindow *ownWindow) {
    if (window == nil || window == ownWindow || window.hidden) {
        return NO;
    }
    CGFloat level = window.windowLevel;
    if (level <= UIWindowLevelNormal || level >= UIWindowLevelAlert) {
        return NO;      // 游戏自己的窗口、系统弹窗（alert 级）都不算
    }
    if (CGRectIsEmpty(window.bounds)) {
        return NO;
    }
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    [names addObject:NSStringFromClass([window class])];
    if (window.rootViewController != nil) {
        [names addObject:NSStringFromClass([window.rootViewController class])];
        if (window.rootViewController.view != nil) {
            [names addObject:NSStringFromClass([window.rootViewController.view class])];
        }
    }
    for (NSString *name in names) {
        for (NSString *needle in @[ @"Overlay", @"SpLogin", @"Floating", @"Ball", @"Pass" ]) {
            if ([name containsString:needle]) {
                return YES;
            }
        }
    }
    return NO;
}

#pragma mark - 穿透宿主 VC

/// 是否有视图控制器正弹着系统界面（文档选择器 / 分享面板 / 相册 / 相机……）。
///
/// iOS 16 起这些系统界面会自建窗口，并且不再容忍上面压着更高层级的窗口：我们的覆盖层
/// 一旦把命中测试截走，屏幕上就只剩悬浮球能点，选择器收不到任何触摸（玩家报的
/// 「点了选文件夹之后整个界面点不动」）。所以只要有系统弹窗在，整层直接让路。
static BOOL CdnImporterAnyModalPresented(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
    }
    [windows addObjectsFromArray:[UIApplication sharedApplication].windows];
    for (UIWindow *window in windows) {
        if (window.isHidden) continue;
        UIViewController *controller = window.rootViewController;
        while (controller != nil) {
            if (controller.presentedViewController != nil) return YES;
            controller = controller.presentedViewController;
        }
    }
    return NO;
}

/// 命中自身时返回 nil，让触摸继续传给下层（游戏）窗口；子视图（球 / 面板）正常命中。
@interface CdnImporterPassthroughView : UIView
@end

@implementation CdnImporterPassthroughView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (CdnImporterAnyModalPresented()) {
        return nil;
    }
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

@end

@interface CdnImporterPassthroughViewController : UIViewController
@end

@implementation CdnImporterPassthroughViewController

- (void)loadView {
    self.view = [[CdnImporterPassthroughView alloc] initWithFrame:CGRectZero];
    self.view.backgroundColor = [UIColor clearColor];
}

- (BOOL)prefersStatusBarHidden {
    return NO;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

@end

#pragma mark - 覆盖窗口

/// 自己那块覆盖窗口。空处命中窗口自身时返回 nil，让 UIKit 把触摸继续交给下层的游戏窗口。
///
/// 只在根视图（CdnImporterPassthroughView）上做穿透是不够的：UIWindow.hitTest: 在所有子视图
/// 都不认领这次触摸时会**返回窗口自己**，UIKit 于是把触摸算给覆盖窗口，下面的游戏一个事件都
/// 收不到。真机表现就是「导入完成、退出导入面板之后，整个界面点不动」——那时候球被收起、
/// 面板也关了，屏幕上只剩这块没有内容的透明窗口还压在游戏上面。用户报的「层太高了」就是它。
/// 两道保险：这里命中窗口自身返回 nil；另外没有内容时 syncHostWindow 把整块窗口 hidden 掉。
@interface CdnImporterOverlayWindow : UIWindow
@end

@implementation CdnImporterOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

/// 覆盖窗口不抢 key：抢了会把游戏窗口的 key 状态来回折腾（退出游戏自己的弹窗后可能不再收键盘/触摸）。
- (BOOL)canBecomeKeyWindow {
    return NO;
}

@end

#pragma mark - 悬浮球

@interface CdnImporterBallView : UIView
@end

@implementation CdnImporterBallView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.backgroundColor = [UIColor colorWithRed:0.09 green:0.36 blue:0.66 alpha:0.92];
        self.layer.cornerRadius = frame.size.width / 2.0;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.65].CGColor;
        self.layer.borderWidth = 1.5;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.35;
        self.layer.shadowRadius = 4;
        self.layer.shadowOffset = CGSizeMake(0, 2);

        UILabel *label = [[UILabel alloc] initWithFrame:self.bounds];
        label.text = @"CDN";
        label.textColor = [UIColor whiteColor];
        label.textAlignment = NSTextAlignmentCenter;
        label.font = [UIFont boldSystemFontOfSize:15];
        label.userInteractionEnabled = NO;
        [self addSubview:label];
    }
    return self;
}

@end

#pragma mark - 覆盖层

@interface CdnImporterOverlay ()
@property (nonatomic, strong, nullable) UIWindow *window;
@property (nonatomic, strong, nullable) CdnImporterBallView *ball;
@property (nonatomic, strong, nullable) CdnImporterPanelViewController *panel;
@property (nonatomic, strong, nullable) NSTimer *watchdog;
@property (nonatomic, strong) NSMutableArray<NSLayoutConstraint *> *ballConstraints;
/// 资源已经完整 → 把球收起来（用户建议：资源齐了就别再挡着屏幕）。
/// 只记「是不是因为完整而藏起来」，免得别的原因藏球被这里翻回去。
@property (nonatomic) BOOL completenessHidesBall;
/// 看门狗每 2s 一跳，攒够 15 跳（≈30s）复查一次资源完整度。
@property (nonatomic) NSUInteger watchdogTicks;
/// 正在给系统弹窗让路：为 YES 时 syncHostWindow 不再把窗口层级抬回去（否则弹窗一出现，
/// UIWindowDidBecomeKey / 看门狗就会把我们重新抬到选择器上面，用户看到的还是被面板盖住）。
@property (nonatomic) BOOL modalSuspended;
/// 让路时被降级的窗口及各自原来的层级 / 交互状态（自己的窗口 + 同层宿主窗口可能都在里面）。
@property (nonatomic, copy, nullable) NSArray<UIWindow *> *suspendedWindows;
@property (nonatomic, copy, nullable) NSArray<NSNumber *> *suspendedLevels;
@property (nonatomic, copy, nullable) NSArray<NSNumber *> *suspendedInteractions;
/// 看门狗连续发现「没有系统弹窗在显示」的跳数（≥3 就自动恢复悬浮层）。
@property (nonatomic) NSUInteger modalAbsentTicks;
@end

@implementation CdnImporterOverlay

+ (instancetype)sharedOverlay {
    static CdnImporterOverlay *overlay = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        overlay = [[CdnImporterOverlay alloc] init];
    });
    return overlay;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _ballConstraints = [NSMutableArray array];
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserver:self
                   selector:@selector(handleWindowBecameKey:)
                       name:UIWindowDidBecomeKeyNotification
                     object:nil];
        // 别的悬浮层窗口被隐藏 / 重新显示时立刻复查宿主（看门狗 2s 是兜底）
        [center addObserver:self
                   selector:@selector(handleWindowVisibilityChanged:)
                       name:UIWindowDidBecomeHiddenNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(handleWindowVisibilityChanged:)
                       name:UIWindowDidBecomeVisibleNotification
                     object:nil];
        // 回到前台时复查一次资源完整度（刚在别处删过 info.json / 游戏自己清过资源都能立刻反映）
        [center addObserver:self
                   selector:@selector(handleApplicationDidBecomeActive:)
                       name:UIApplicationDidBecomeActiveNotification
                     object:nil];
        // 面板改了「强制显示 / 自动」之后立刻复查，不用等看门狗那 30 秒
        [center addObserver:self
                   selector:@selector(handleBallStateChanged:)
                       name:CdnImporterBallStateChangedNotification
                     object:nil];
    }
    return self;
}

- (void)dealloc {
    [_watchdog invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

+ (nullable UIWindow *)overlayWindow {
    return [CdnImporterOverlay sharedOverlay].window;
}

#pragma mark - 安装

- (void)install {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self install];
        });
        return;
    }

    UIWindowScene *scene = [self activeWindowScene];
    if (scene == nil) {
        // 场景还没就绪：稍后重试（App 启动早期会走到这里）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self install];
        });
        return;
    }

    if (self.window == nil || self.window.windowScene != scene) {
        [self buildWindowWithScene:scene];
    }

    [self syncHostWindow];
    [self startWatchdog];
    [self refreshBallVisibilityForCompleteness];
    CdnImporterLog(@"[overlay] 悬浮球已就位（window=%@ scene=%@ 宿主=%@）",
                   self.window, NSStringFromClass(scene.class), [self describeHostContainer]);
}

- (nullable UIWindowScene *)activeWindowScene {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive) return (UIWindowScene *)scene;
    }
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) return (UIWindowScene *)scene;
    }
    return nil;
}

- (void)buildWindowWithScene:(UIWindowScene *)scene {
    [self.watchdog invalidate];
    self.watchdog = nil;

    UIWindow *window = [[CdnImporterOverlayWindow alloc] initWithWindowScene:scene];
    window.windowLevel = UIWindowLevelStatusBar + kCdnOverlayLevelOffset;
    window.backgroundColor = [UIColor clearColor];
    window.rootViewController = [[CdnImporterPassthroughViewController alloc] init];
    if (self.modalSuspended) {
        // 重建窗口发生在系统弹窗让路期间：别再按默认高等级建出来盖住弹窗
        window.windowLevel = UIWindowLevelNormal - 1.0;
        window.userInteractionEnabled = NO;
    }
    window.hidden = NO;

    self.window = window;

    if (self.ball == nil) {
        CdnImporterBallView *ball = [[CdnImporterBallView alloc] initWithFrame:CGRectMake(0, 0, kCdnBallSize, kCdnBallSize)];
        ball.translatesAutoresizingMaskIntoConstraints = NO;
        ball.userInteractionEnabled = YES;
        [ball addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleBallPan:)]];
        [ball addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleBallTap:)]];
        self.ball = ball;
    }
}

#pragma mark - 宿主窗口（与别的悬浮插件同层）

/// 场景里已存在的第三方悬浮层窗口（现在只有登录插件会建）；没有就返回 nil。
- (nullable UIWindow *)foreignFloatingWindow {
    NSMutableArray<UIWindow *> *candidates = [NSMutableArray array];
    if (self.window.windowScene != nil) {
        [candidates addObjectsFromArray:self.window.windowScene.windows];
    }
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        [candidates addObjectsFromArray:((UIWindowScene *)scene).windows];
    }
    [candidates addObjectsFromArray:[UIApplication sharedApplication].windows];
    for (UIWindow *candidate in candidates) {
        if (CdnWindowLooksLikeFloatingLayer(candidate, self.window)) {
            return candidate;
        }
    }
    return nil;
}

/// 对方窗口里那颗球（按 accessibilityLabel 认；认不到就退化成「尺寸像球的方形子视图」）。
- (nullable UIView *)foreignFloatingBallInWindow:(nullable UIWindow *)window {
    if (window == nil) {
        return nil;
    }
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:window];
    NSUInteger visited = 0;
    UIView *fallback = nil;
    while (queue.count > 0 && visited < 400) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited += 1;
        if (view != self.ball) {
            NSString *label = view.accessibilityLabel;
            if ([label isEqualToString:kCdnForeignBallAccessibilityLabel]) {
                return view;
            }
            if (fallback == nil && view != window && CdnViewIsBallLike(view) && view.window == window) {
                fallback = view;
            }
        }
        [queue addObjectsFromArray:view.subviews];
    }
    return fallback;
}

/// 球此刻应该挂在哪个视图上：优先「对方的悬浮层」，否则自己的窗口。
- (nullable UIView *)hostContainerView {
    UIWindow *foreign = [self foreignFloatingWindow];
    if (foreign != nil) {
        return foreign.rootViewController.view ?: foreign;
    }
    return self.window;
}

- (NSString *)describeHostContainer {
    UIView *container = self.ball.superview ?: [self hostContainerView];
    if (container == nil) {
        return @"(无)";
    }
    if (container == self.window) {
        return [NSString stringWithFormat:@"自己的窗口 lvl=%.0f", self.window.windowLevel];
    }
    return [NSString stringWithFormat:@"%@（同层，lvl=%.0f）",
            NSStringFromClass([container class]), container.window.windowLevel];
}

/// 把球放到正确的宿主里；自己的窗口只在「没跟别人同层」时显示。
/// 幂等：宿主没变就什么都不做（只保证约束还在）。
- (void)syncHostWindow {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self syncHostWindow];
        });
        return;
    }
    if (self.window == nil) {
        [self install];
        return;
    }
    if (self.ball == nil) {
        [self buildWindowWithScene:self.window.windowScene];
    }

    UIView *container = [self hostContainerView];
    if (container == nil) {
        return;
    }
    BOOL shared = (container != self.window);

    if (self.ball.superview != container) {
        UIView *previous = self.ball.superview;
        [self.ball removeFromSuperview];
        [container addSubview:self.ball];
        if (previous != nil) {
            CdnImporterLog(@"[overlay] 悬浮球换宿主：%@ → %@", NSStringFromClass([previous class]), [self describeHostContainer]);
        }
    }

    // 自己的窗口：同层时整体收起来（不留多余透明窗口）；用自己的窗口时显示出来、等级低于对方悬浮层。
    // 注意：系统弹窗让路期间（modalSuspended）不许把层级抬回去 —— 选择器一出现就会触发
    // UIWindowDidBecomeKey，看门狗也每 2s 调一次本方法，之前就是这样把降级瞬间撤销掉的。
    if (!shared && !self.modalSuspended) {
        [self.window setWindowLevel:UIWindowLevelStatusBar + kCdnOverlayLevelOffset];
    }
    [self updateOwnWindowVisibility];
    [self layoutBall];
}

/// 自己的窗口此刻要不要露面：
///   · 跟别人同层（球挂在别的悬浮层里）→ 整体收起，不留多余透明窗口；
///   · 既没显示球、也没开面板 → 也收起（没有内容就别压在游戏上面）。
/// 这是「导入完退出面板后无法触控」的最硬一道保证：空窗口就算命中测试写对了也不该留在屏幕上。
/// 球回来 / 面板打开时会立刻重新显示；看门狗每 2s 也会复查一次。
- (void)updateOwnWindowVisibility {
    if (self.window == nil) {
        return;
    }
    BOOL shared = (self.ball.superview != nil && self.ball.superview != self.window);
    BOOL panelOpen = (self.panel != nil && self.panel.view != nil &&
                      !self.panel.view.hidden && self.panel.view.superview != nil);
    BOOL ballShown = (self.ball != nil && !self.ball.hidden);
    BOOL shouldHide = shared || (!panelOpen && !ballShown);
    if (self.window.hidden != shouldHide) {
        self.window.hidden = shouldHide;
        CdnImporterLog(@"[overlay] 覆盖窗口%@（同层=%@ 球=%@ 面板=%@）",
                       shouldHide ? @"收起" : @"显示",
                       shared ? @"是" : @"否",
                       ballShown ? @"显示" : @"隐藏",
                       panelOpen ? @"显示" : @"关闭");
    }
}

- (void)layoutBall {
    UIView *container = self.ball.superview ?: self.window;
    CdnImporterBallView *ball = self.ball;
    if (container == nil || ball == nil) {
        return;
    }

    [NSLayoutConstraint deactivateConstraints:self.ballConstraints];
    [self.ballConstraints removeAllObjects];

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    CGFloat size = kCdnBallSize;
    CGRect bounds = container.bounds;
    CGFloat maxX = MAX(0, bounds.size.width - size);
    CGFloat maxY = MAX(0, bounds.size.height - size);
    BOOL shared = (container != self.window);

    // 默认位置：自己独占屏幕时贴右边；跟登录插件同层时贴**左边**（它的球默认在右上角）
    CGFloat defaultX = shared ? kCdnBallMargin : MAX(0, bounds.size.width - size - kCdnBallMargin);
    CGFloat x = [defaults objectForKey:CdnImporterBallXKey] != nil
        ? (CGFloat)[defaults doubleForKey:CdnImporterBallXKey]
        : defaultX;
    CGFloat y = [defaults objectForKey:CdnImporterBallYKey] != nil
        ? (CGFloat)[defaults doubleForKey:CdnImporterBallYKey]
        : bounds.size.height * 0.35;
    x = MIN(MAX(0, x), maxX);
    y = MIN(MAX(0, y), maxY);

    // 避让对方的球：重叠就让到左边，左边也重叠就退到它下面（只在本次布局生效，不写进默认值）
    UIView *foreignBall = [self foreignFloatingBallInWindow:[self foreignFloatingWindow]];
    if (foreignBall != nil && foreignBall != ball && foreignBall.window == container.window) {
        CGRect theirs = [foreignBall convertRect:foreignBall.bounds toView:container];
        CGRect padded = CGRectInset(theirs, -8.0, -8.0);
        if (CGRectIntersectsRect(padded, CGRectMake(x, y, size, size))) {
            CGFloat mirrored = kCdnBallMargin;
            if (!CGRectIntersectsRect(padded, CGRectMake(mirrored, y, size, size))) {
                x = mirrored;
                CdnImporterLog(@"[overlay] 悬浮球与登录插件的球重叠，自动让到左侧");
            } else {
                CGFloat below = CGRectGetMaxY(theirs) + kCdnBallMargin;
                if (below <= maxY) {
                    y = below;
                    CdnImporterLog(@"[overlay] 悬浮球与登录插件的球重叠，自动让到其下方");
                }
            }
        }
    }

    [self.ballConstraints addObject:[ball.widthAnchor constraintEqualToConstant:size]];
    [self.ballConstraints addObject:[ball.heightAnchor constraintEqualToConstant:size]];
    [self.ballConstraints addObject:[ball.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:x]];
    [self.ballConstraints addObject:[ball.topAnchor constraintEqualToAnchor:container.topAnchor constant:y]];
    [NSLayoutConstraint activateConstraints:self.ballConstraints];
}

- (void)setBallVisible:(BOOL)visible {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBallVisible:visible];
        });
        return;
    }
    self.ball.hidden = !visible;
    [self updateOwnWindowVisibility];
}

#pragma mark - 给系统弹窗让路

/// 弹系统弹窗时要降级的窗口：自己的覆盖窗口，以及球 / 面板此刻实际所在的窗口。
/// 同层共存时（登录插件在场）球和面板都挂在对方的窗口里（level = statusBar + 100），
/// 只降自己的窗口根本没用 —— 直接表现就是「选择器被面板盖住、点不到」。
- (NSArray<UIWindow *> *)modalWindows {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    void (^add)(UIWindow *) = ^(UIWindow *window) {
        if (window == nil) return;
        if ([windows containsObject:window]) return;
        [windows addObject:window];
    };
    add(self.window);
    add(self.ball.superview.window);
    add(self.panel.view.superview.window);
    return windows;
}

- (void)suspendForSystemModal {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self suspendForSystemModal];
        });
        return;
    }
    if (self.modalSuspended) return;
    NSArray<UIWindow *> *windows = [self modalWindows];
    if (windows.count == 0) return;
    NSMutableArray<NSNumber *> *levels = [NSMutableArray array];
    NSMutableArray<NSNumber *> *interactions = [NSMutableArray array];
    for (UIWindow *window in windows) {
        [levels addObject:@(window.windowLevel)];
        [interactions addObject:@(window.userInteractionEnabled)];
    }
    self.suspendedWindows = windows;
    self.suspendedLevels = levels;
    self.suspendedInteractions = interactions;
    self.modalSuspended = YES;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSUInteger index = 0;
    for (UIWindow *window in windows) {
        window.windowLevel = UIWindowLevelNormal - 1.0;
        window.userInteractionEnabled = NO;
        [parts addObject:[NSString stringWithFormat:@"%@ %.1f→%.1f",
                          NSStringFromClass(window.class), levels[index].doubleValue, window.windowLevel]];
        index++;
    }
    CdnImporterLog(@"[overlay] 给系统弹窗让路：%lu 块窗口降级（%@）",
                   (unsigned long)windows.count, [parts componentsJoinedByString:@"，"]);
}

- (void)resumeAfterSystemModal {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self resumeAfterSystemModal];
        });
        return;
    }
    if (!self.modalSuspended) return;
    NSArray<UIWindow *> *windows = self.suspendedWindows;
    NSArray<NSNumber *> *levels = self.suspendedLevels;
    NSArray<NSNumber *> *interactions = self.suspendedInteractions;
    self.modalSuspended = NO;
    self.suspendedWindows = nil;
    self.suspendedLevels = nil;
    self.suspendedInteractions = nil;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSUInteger index = 0;
    for (UIWindow *window in windows) {
        CGFloat level = index < levels.count
            ? levels[index].doubleValue
            : UIWindowLevelStatusBar + kCdnOverlayLevelOffset;
        window.windowLevel = level;
        BOOL interaction = index < interactions.count ? interactions[index].boolValue : YES;
        window.userInteractionEnabled = interaction;
        [parts addObject:[NSString stringWithFormat:@"%@→%.1f",
                          NSStringFromClass(window.class), window.windowLevel]];
        index++;
    }
    [self syncHostWindow];
    CdnImporterLog(@"[overlay] 系统弹窗结束，悬浮层恢复：%@",
                   parts.count > 0 ? [parts componentsJoinedByString:@"，"] : @"(无)");
}

#pragma mark - 该收球就收球

/// 收球判据见 CdnImporterBallShouldHide()：导入成功过（成果还在）或资源本来就完整。
/// 关键点：游戏自己补下载额外资源时会留下 partial_downloaded*，旧口径据此判「不完整」把球放回来 ——
/// 现在只有「导入成功过」这个事实能决定，不再被游戏的一次下载翻转。
/// 触发路径：install 之后、看门狗每 ≈30s、App 回到前台、面板改开关；状态没翻转时不记日志。
- (void)refreshBallVisibilityForCompleteness {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshBallVisibilityForCompleteness];
        });
        return;
    }
    if (CdnImporterForceBallEnabled()) {
        if (self.completenessHidesBall) {
            self.completenessHidesBall = NO;
            [self setBallVisible:YES];
            CdnImporterLog(@"[overlay] CdnImporterForceBall 已打开，强制显示悬浮球");
        }
        return;
    }
    BOOL shouldHide = CdnImporterBallShouldHide();
    if (shouldHide == self.completenessHidesBall) {
        return;
    }
    self.completenessHidesBall = shouldHide;
    [self setBallVisible:!shouldHide];
    if (shouldHide) {
        [self hidePanel];
        CdnImporterLog(@"[overlay] 收起悬浮球：%@", CdnImporterBallVisibilityNote());
    } else {
        CdnImporterLog(@"[overlay] 悬浮球回来了：%@", CdnImporterBallVisibilityNote());
    }
}

- (void)handleBallStateChanged:(NSNotification *)note {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshBallVisibilityForCompleteness];
        });
        return;
    }
    [self refreshBallVisibilityForCompleteness];
}

- (void)handleApplicationDidBecomeActive:(NSNotification *)note {
    if (![NSThread isMainThread]) return;
    [self refreshBallVisibilityForCompleteness];
}

#pragma mark - 保活（三条路幂等：定时器 + 窗口变 key + 手动 install）

- (void)startWatchdog {
    if (self.watchdog != nil) return;
    self.watchdog = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                    repeats:YES
                                                      block:^(NSTimer *timer) {
        if (self.window == nil) {
            [self install];
            return;
        }
        // 每 2s 复查宿主：登录插件的覆盖层起来/收掉都能在 2s 内切过去（同层 ↔ 自己的窗口）
        [self syncHostWindow];
        // 让路期间看门狗盯着：系统弹窗若已经不在（回调漏掉的极端情况），连续 ≈6s 没弹窗
        // 就自动把悬浮层恢复回来，免得球和面板永远沉在普通窗口下面点不到。
        if (self.modalSuspended) {
            if (CdnImporterAnyModalPresented()) {
                self.modalAbsentTicks = 0;
            } else {
                self.modalAbsentTicks++;
                if (self.modalAbsentTicks >= 3) {
                    self.modalAbsentTicks = 0;
                    CdnImporterLog(@"[overlay] 看门狗：系统弹窗已不在，自动恢复悬浮层");
                    [self resumeAfterSystemModal];
                }
            }
        } else {
            self.modalAbsentTicks = 0;
        }
        // 每 15 跳（≈30s）复查一次资源完整度：导完 / 版本变了 / 手动删了 info.json 都能自愈
        self.watchdogTicks++;
        if (self.watchdogTicks % 15 == 0) {
            [self refreshBallVisibilityForCompleteness];
        }
    }];
}

- (void)handleWindowBecameKey:(NSNotification *)note {
    if (![NSThread isMainThread]) return;
    if (self.window == nil) {
        [self install];
        return;
    }
    [self syncHostWindow];
}

- (void)handleWindowVisibilityChanged:(NSNotification *)note {
    if (![NSThread isMainThread]) return;
    if (self.window == nil) return;
    [self syncHostWindow];
}

#pragma mark - 交互

- (void)handleBallPan:(UIPanGestureRecognizer *)gesture {
    CdnImporterBallView *ball = self.ball;
    UIView *container = ball.superview ?: self.window;
    if (container == nil || ball == nil) return;

    CGPoint translation = [gesture translationInView:container];
    [gesture setTranslation:CGPointZero inView:container];

    CGPoint center = ball.center;
    center.x += translation.x;
    center.y += translation.y;
    CGFloat half = kCdnBallSize / 2.0;
    center.x = MIN(MAX(half, center.x), MAX(half, container.bounds.size.width - half));
    center.y = MIN(MAX(half, center.y), MAX(half, container.bounds.size.height - half));
    ball.center = center;

    if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        CGRect frame = ball.frame;
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setDouble:frame.origin.x forKey:CdnImporterBallXKey];
        [defaults setDouble:frame.origin.y forKey:CdnImporterBallYKey];
    }
}

- (void)handleBallTap:(UITapGestureRecognizer *)gesture {
    [self showPanel];
}

- (void)showPanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showPanel];
        });
        return;
    }
    UIWindow *window = self.window;
    if (window == nil) {
        [self install];
        return;
    }

    // 面板跟球挂在同一个容器上（球在别人的悬浮层里时，面板也在那一层）
    UIView *container = self.ball.superview ?: self.window;
    if (container == nil) {
        [self install];
        return;
    }

    if (self.panel == nil) {
        CdnImporterPanelViewController *panel = [[CdnImporterPanelViewController alloc] init];
        __weak typeof(self) weakSelf = self;
        panel.closeHandler = ^{
            [weakSelf hidePanel];
        };
        self.panel = panel;
    }

    CGFloat width = MIN(container.bounds.size.width - 24.0, 380.0);
    CGFloat height = MIN(container.bounds.size.height - 80.0, 560.0);
    self.panel.view.frame = CGRectMake((container.bounds.size.width - width) / 2.0,
                                       (container.bounds.size.height - height) / 2.0,
                                       width, height);
    self.panel.view.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    if (self.panel.view.superview != container) {
        [self.panel.view removeFromSuperview];
        [container addSubview:self.panel.view];
    }
    self.panel.view.hidden = NO;
    [self updateOwnWindowVisibility];
    [self.panel refreshFromDisk];
}

- (void)hidePanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self hidePanel];
        });
        return;
    }
    self.panel.view.hidden = YES;
    [self updateOwnWindowVisibility];
    // 关面板时顺手复查一次：导入刚成功的话，球这次就收起来了
    [self refreshBallVisibilityForCompleteness];
    [self updateOwnWindowVisibility];
}

@end
