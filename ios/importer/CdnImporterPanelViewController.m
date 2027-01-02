//
//  CdnImporterPanelViewController.m
//

#import "CdnImporterPanelViewController.h"

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import "CdnArchiveIndex.h"
#import "CdnImportEngine.h"
#import "CdnImporterConfig.h"
#import "CdnImporterOverlay.h"

static const NSUInteger kCdnPanelMaxLogLines = 400;

/// 「文件」App 不能一次多选（尤其 SMB/iCloud 里的文件夹），所以每次选择都是**追加**：
/// 用户一个一个加、加完再导入。这里只按名字与字节数做体检，真正的识别由引擎在预检/导入时完成。
static uint64_t CdnPanelFileSizeAtPath(NSString *path) {
    NSDictionary<NSFileAttributeKey, id> *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    return [attributes[NSFileSize] unsignedLongLongValue];
}

static BOOL CdnPanelNameLooksLikeZip(NSString *name) {
    return [name.lowercaseString hasSuffix:@".zip"];
}

static BOOL CdnPanelNameLooksLikeTar(NSString *name) {
    if ([name rangeOfString:@".tar.part." options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return [name.lowercaseString hasSuffix:@".tar"];
}

@interface CdnImporterPanelViewController () <UIDocumentPickerDelegate>

@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) NSMutableArray<UIButton *> *actionButtons;
@property (nonatomic, strong) NSMutableArray<NSString *> *logLines;

@property (nonatomic, strong) NSMutableArray<NSURL *> *inputURLs;      ///< 累积的输入（追加式选择）
@property (nonatomic, strong) NSMutableSet<NSString *> *inputPaths;    ///< 路径去重
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSURL *> *scopedURLs;  ///< 已 start 过安全作用域的输入（撤销/清空时归还）
@property (nonatomic, strong, nullable) NSArray<NSURL *> *lastBatchURLs;  ///< 供「撤销上次」
/// 选择器本体要留个强引用：iOS 26 里 picker 一旦被释放，系统侧的「打开」回调会静默丢掉。
@property (nonatomic, strong, nullable) UIDocumentPickerViewController *activePicker;
@property (nonatomic) NSUInteger pickBatchCount;
@property (nonatomic, strong, nullable) CdnImportEngine *engine;
@property (nonatomic, strong, nullable) CdnImportResult *lastResult;
@property (nonatomic, strong, nullable) NSString *lastStageText;
@property (nonatomic) BOOL busy;
@property (nonatomic) BOOL previousIdleTimerDisabled;
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, strong) NSDateFormatter *timeFormatter;

@end

@implementation CdnImporterPanelViewController

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _logLines = [NSMutableArray array];
        _actionButtons = [NSMutableArray array];
        _inputURLs = [NSMutableArray array];
        _inputPaths = [NSMutableSet set];
        _scopedURLs = [NSMutableDictionary dictionary];
        _workQueue = dispatch_queue_create("com.starpoint.cdnimporter.work", DISPATCH_QUEUE_SERIAL);
        _timeFormatter = [[NSDateFormatter alloc] init];
        _timeFormatter.dateFormat = @"HH:mm:ss";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.97];
    self.view.layer.cornerRadius = 14.0;
    self.view.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.view.layer.borderWidth = 1.0;
    self.view.clipsToBounds = YES;

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.text = @"CDN 本地导入器";
    _titleLabel.textColor = [UIColor whiteColor];
    _titleLabel.font = [UIFont boldSystemFontOfSize:15];

    _statusLabel = [[UILabel alloc] init];
    _statusLabel.textColor = [UIColor colorWithWhite:0.82 alpha:1.0];
    _statusLabel.font = [UIFont systemFontOfSize:11];
    _statusLabel.numberOfLines = 0;

    _progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _progressView.progressTintColor = [UIColor colorWithRed:0.24 green:0.62 blue:0.96 alpha:1.0];
    _progressView.trackTintColor = [UIColor colorWithWhite:0.28 alpha:1.0];
    _progressView.progress = 0.0;

    _logView = [[UITextView alloc] init];
    _logView.editable = NO;
    _logView.backgroundColor = [UIColor colorWithWhite:0.04 alpha:1.0];
    _logView.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    _logView.font = [UIFont monospacedSystemFontOfSize:9.5 weight:UIFontWeightRegular];
    _logView.layer.cornerRadius = 6.0;
    _logView.textContainerInset = UIEdgeInsetsMake(6, 5, 6, 5);

    [self.view addSubview:_titleLabel];
    [self.view addSubview:_statusLabel];
    [self.view addSubview:_progressView];
    [self.view addSubview:_logView];

    NSArray<NSArray *> *specs = @[
        @[@"选文件夹", @"handlePickFolder:"],
        @[@"选文件(可多选)", @"handlePickFiles:"],
        @[@"预检", @"handleDryRun:"],
        @[@"开始导入", @"handleImport:"],
        @[@"取消", @"handleCancel:"],
        @[@"关闭", @"handleClose:"],
        @[@"内容校验", @"handleToggleVerifyContent:"],
        @[@"导出日志", @"handleExportLog:"],
        @[@"撤销上次", @"handleUndoLastPick:"],
        @[@"清空选择", @"handleClearPicks:"],
        @[@"悬浮球(自动)", @"handleToggleForceBall:"],
        @[@"从文档目录导入", @"handleImportFromDocuments:"],
    ];
    for (NSArray *spec in specs) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:spec[0] forState:UIControlStateNormal];
        [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [button setTitleColor:[UIColor colorWithWhite:0.6 alpha:1.0] forState:UIControlStateDisabled];
        button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        button.backgroundColor = [UIColor colorWithWhite:0.30 alpha:1.0];
        button.layer.cornerRadius = 8.0;
        SEL action = NSSelectorFromString(spec[1]);
        [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
        [self.actionButtons addObject:button];
        [self.view addSubview:button];
    }
    // 「开始导入」用醒目色
    self.actionButtons[3].backgroundColor = [UIColor colorWithRed:0.15 green:0.47 blue:0.85 alpha:1.0];
    [self updateVerifyContentButton];
    [self updateForceBallButton];

    [self appendLog:[NSString stringWithFormat:@"导入计划：%@ → %@，%lu 个归档，压缩态 %@",
                     [CdnImportPlan sharedPlan].baselineVersion,
                     [CdnImportPlan sharedPlan].targetVersion,
                     (unsigned long)[CdnImportPlan sharedPlan].items.count,
                     CdnImporterHumanBytes([CdnImportPlan sharedPlan].totalCompressedBytes)]];
    [self appendLog:[NSString stringWithFormat:@"目标目录：%@", CdnImporterAssetDownloadDir()]];
    [self appendLog:@"选择输入是追加式的：可反复点「选文件夹」/「选文件」，每次都追加到列表；"];
    [self appendLog:@"全部加完后先「预检」（只读）确认识别 N/N，再「开始导入」。"];
    [self refreshFromDisk];
    [self updateButtons];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGFloat pad = 12.0;
    CGFloat width = self.view.bounds.size.width;
    CGFloat height = self.view.bounds.size.height;
    CGFloat contentWidth = width - 2 * pad;
    CGFloat y = pad;

    self.titleLabel.frame = CGRectMake(pad, y, contentWidth, 20.0);
    y += 24.0;
    // 状态区行数随内容变化（追加式选择要显示「已选 / 对上计划 / 还缺多少」），
    // 但不能无限长，否则日志区会被挤没。
    CGFloat statusHeight = [self.statusLabel sizeThatFits:CGSizeMake(contentWidth, CGFLOAT_MAX)].height;
    statusHeight = MAX(46.0, MIN(statusHeight, 132.0));
    self.statusLabel.frame = CGRectMake(pad, y, contentWidth, statusHeight);
    y += statusHeight + 4.0;
    self.progressView.frame = CGRectMake(pad, y, contentWidth, 6.0);
    y += 14.0;

    CGFloat buttonHeight = 32.0;
    CGFloat gap = 8.0;
    CGFloat columnWidth = (contentWidth - gap) / 2.0;
    for (NSUInteger index = 0; index < self.actionButtons.count; index++) {
        NSUInteger row = index / 2;
        NSUInteger column = index % 2;
        self.actionButtons[index].frame = CGRectMake(pad + column * (columnWidth + gap),
                                                     y + row * (buttonHeight + gap),
                                                     columnWidth, buttonHeight);
    }
    y += ((self.actionButtons.count + 1) / 2) * (buttonHeight + gap) + 2.0;

    self.logView.frame = CGRectMake(pad, y, contentWidth, MAX(60.0, height - y - pad));
}

#pragma mark - 日志

- (void)appendLog:(NSString *)line {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self appendLog:line];
        });
        return;
    }
    NSString *stamp = [self.timeFormatter stringFromDate:[NSDate date]];
    [self.logLines addObject:[NSString stringWithFormat:@"%@ %@", stamp, line]];
    while (self.logLines.count > kCdnPanelMaxLogLines) {
        [self.logLines removeObjectAtIndex:0];
    }
    self.logView.text = [self.logLines componentsJoinedByString:@"\n"];
    if (self.logView.text.length > 0) {
        NSRange end = NSMakeRange(self.logView.text.length - 1, 1);
        [self.logView scrollRangeToVisible:end];
    }
}

#pragma mark - 状态刷新

- (void)refreshFromDisk {
    NSMutableString *text = [NSMutableString string];
    CdnImportPlan *plan = [CdnImportPlan sharedPlan];

    NSDictionary *info = CdnImporterJSONFromFile(CdnImporterInfoJsonPath(), NULL);
    if (info != nil) {
        [text appendFormat:@"已装 info.json：version=%@ totalSize=%@ recovery=%@\n",
                           info[@"version"] ?: @"?", info[@"totalSize"] ?: @"?",
                           [(NSArray *)info[@"assetRecoveryInfo"] count] == 0 ? @"[]" : @"非空"];
    } else {
        [text appendString:@"尚无 info.json（未导入过，或导入未完成）\n"];
    }
    [text appendFormat:@"资源完整度：%@\n", CdnImporterAssetCompletenessNote()];
    [text appendFormat:@"悬浮球：%@\n", CdnImporterBallVisibilityNote()];

    NSString *dummyDir = CdnImporterAssetDummyDir();
    BOOL downloadExists = [[NSFileManager defaultManager] fileExistsAtPath:CdnImporterAssetDownloadDir()];
    [text appendFormat:@"目标目录：%@ %@\n", CdnImporterTargetDirectoryNote(),
                       CdnImporterTargetDirectoryIsEvidenceBacked() ? @"[已确证]" : @"[推断]"];
    [text appendFormat:@"Local Store：%@\n", CdnImporterStorageRootNote()];
    [text appendFormat:@"download 目录：%@\n", downloadExists ? @"存在" : @"不存在（首次导入会创建）"];

    NSError *spaceError = nil;
    NSString *probeDir = CdnImporterNearestExistingPath(dummyDir);
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfFileSystemForPath:probeDir error:&spaceError];
    if (attributes == nil) {
        attributes = [[NSFileManager defaultManager] attributesOfFileSystemForPath:NSHomeDirectory() error:&spaceError];
    }
    unsigned long long freeBytes = [attributes[NSFileSystemFreeSize] unsignedLongLongValue];
    [text appendFormat:@"可用空间：%@（需要 %@ + 1GB）\n",
                       CdnImporterHumanBytes(freeBytes),
                       CdnImporterHumanBytes(plan.expectedTotalBytes)];

    NSArray<NSString *> *partials = CdnImporterPartialFilePaths();
    NSUInteger existingPartials = 0;
    for (NSString *path in partials) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) existingPartials++;
    }
    [text appendFormat:@"残留 partial 文件：%lu / %lu\n", (unsigned long)existingPartials, (unsigned long)partials.count];
    [self appendInputSummaryTo:text];

    self.statusLabel.text = text;
    [self setNeedsStatusLayout];
}

/// 状态区行数会变（多一行少一行），重新排版一次。
- (void)setNeedsStatusLayout {
    [self.view setNeedsLayout];
}

/// 追加式选择的汇总：只说「选了多少、按名字对上多少、还缺多少」，
/// 真正的识别（tar 成员、整包 zip、改名兜底）由引擎在预检/导入时做。
- (void)appendInputSummaryTo:(NSMutableString *)text {
    CdnImportPlan *plan = [CdnImportPlan sharedPlan];
    NSUInteger zipCount = 0;
    NSUInteger tarCount = 0;
    NSUInteger otherCount = 0;
    NSUInteger mismatched = 0;
    NSMutableSet<NSString *> *matchedNames = [NSMutableSet set];
    for (NSURL *url in self.inputURLs) {
        NSString *name = url.lastPathComponent;
        if (name.length == 0) {
            otherCount++;
            continue;
        }
        if (CdnPanelNameLooksLikeZip(name)) {
            zipCount++;
            CdnImportPlanItem *item = plan.itemsByBasename[name];
            if (item == nil) continue;
            [matchedNames addObject:name];
            if (CdnPanelFileSizeAtPath(url.path) != item.size) mismatched++;
            continue;
        }
        if (CdnPanelNameLooksLikeTar(name)) {
            tarCount++;
            continue;
        }
        otherCount++;
    }

    [text appendFormat:@"已选输入：%lu 项（zip %lu / tar %lu / 其他 %lu）\n",
                       (unsigned long)self.inputURLs.count,
                       (unsigned long)zipCount, (unsigned long)tarCount, (unsigned long)otherCount];
    if (matchedNames.count > 0) {
        NSUInteger total = plan.items.count;
        if (matchedNames.count >= total) {
            [text appendFormat:@"按名字对上计划：%lu / %lu ✅ 齐了\n",
                               (unsigned long)matchedNames.count, (unsigned long)total];
        } else {
            [text appendFormat:@"按名字对上计划：%lu / %lu（还缺 %lu 个 zip）\n",
                               (unsigned long)matchedNames.count, (unsigned long)total,
                               (unsigned long)(total - matchedNames.count)];
        }
    } else if (tarCount > 0) {
        [text appendString:@"按名字对上计划：0（tar 成员要点「预检」时才解析）\n"];
    }
    if (mismatched > 0) {
        [text appendFormat:@"⚠️ %lu 个 zip 字节数与计划不符（传输可能没传完）\n", (unsigned long)mismatched];
    }
}

/// 单个新输入的体检结论（只看名字与字节数，不读内容）。
- (NSString *)describeAddedInput:(NSURL *)url {
    NSString *name = url.lastPathComponent ?: (url.absoluteString ?: @"(无名字)");
    if (CdnPanelNameLooksLikeZip(name)) {
        CdnImportPlanItem *item = [CdnImportPlan sharedPlan].itemsByBasename[name];
        if (item == nil) {
            return [NSString stringWithFormat:@"  + %@ ？（基名不在计划里：改名包/整包 zip 会在导入时按字节数+sha256 认领）", name];
        }
        uint64_t size = CdnPanelFileSizeAtPath(url.path);
        if (size == item.size) {
            return [NSString stringWithFormat:@"  + %@ ✓ %@（%@ %@）", name,
                    CdnImporterHumanBytes(item.size), item.layer, item.kind];
        }
        return [NSString stringWithFormat:@"  + %@ ⚠️ 字节数不符：本地 %llu / 计划 %llu", name, size, item.size];
    }
    if (CdnPanelNameLooksLikeTar(name)) {
        return [NSString stringWithFormat:@"  + %@（tar 分卷/整包 tar，点「预检」时解析成员）", name];
    }
    return [NSString stringWithFormat:@"  + %@ ？（不是 zip/tar，很可能不会被识别）", name];
}

- (void)updateButtons {
    for (NSUInteger index = 0; index < self.actionButtons.count; index++) {
        BOOL enabled = YES;
        if (self.busy) {
            enabled = (index == 4 || index == 5);   // 忙时可用「取消」和「关闭」（关闭只是收起面板，导入继续在后台跑）
        } else {
            enabled = (index != 4);   // 不忙时「取消」不可用
        }
        if ((index == 2 || index == 3) && self.inputURLs.count == 0 && !self.busy) {
            enabled = NO;
        }
        if ((index == 8 || index == 9) && self.inputURLs.count == 0 && !self.busy) {
            enabled = NO;   // 没选任何东西时，「撤销上次」「清空选择」没意义
        }
        if (index == 7) enabled = YES;   // 「导出日志」任何时刻可用（导入中也能抓日志）
        self.actionButtons[index].enabled = enabled;
        self.actionButtons[index].alpha = enabled ? 1.0 : 0.45;
    }
}

- (void)updateProgress:(CdnImportProgress *)progress {
    NSString *stage = CdnImportStageName(progress.stage);
    if (progress.stage == CdnImportStageIdle || progress.stage == CdnImportStageFinished ||
        progress.stage == CdnImportStageFailed || progress.stage == CdnImportStageCancelled) {
        self.progressView.progress = (progress.stage == CdnImportStageFinished) ? 1.0 : 0.0;
    } else {
        self.progressView.progress = (float)MAX(0.0, MIN(1.0, progress.fraction));
    }

    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"%@ · %@\n", stage, progress.statusText ?: @""];
    [text appendFormat:@"归档 %lu/%lu · 压缩态 %@/%@\n",
                       (unsigned long)progress.archivesDone, (unsigned long)progress.archivesTotal,
                       CdnImporterHumanBytes(progress.compressedDone), CdnImporterHumanBytes(progress.compressedTotal)];
    [text appendFormat:@"已写文件 %lu", (unsigned long)progress.filesWritten];
    if (progress.elapsed > 0.5) {
        [text appendFormat:@" · 用时 %.0fs", progress.elapsed];
        if (progress.remaining >= 0.0) [text appendFormat:@" · 剩余约 %.0fs", progress.remaining];
    }
    self.statusLabel.text = text;
}

#pragma mark - 弹窗（先找对「由谁来 present」）

/// 弹系统弹窗（文件选择器 / 分享面板）之前让悬浮层让路。降级统一由 CdnImporterOverlay
/// 做：同层共存时面板挂在登录插件的窗口里（level = statusBar + 100），只降「自己的窗口」
/// 没用；而且看门狗 / 窗口通知之前会立刻把降级撤销（见 syncHostWindow 的 modalSuspended）。
- (void)cdn_suspendOverlayForModal {
    [[CdnImporterOverlay sharedOverlay] suspendForSystemModal];
    CdnImporterLog(@"[panel] 请求悬浮层给系统弹窗让路");
}

/// 弹窗结束（选中 / 取消 / 失败）时把悬浮层恢复回原来的层级。
- (void)cdn_restoreOverlayAfterModal {
    [[CdnImporterOverlay sharedOverlay] resumeAfterSystemModal];
    CdnImporterLog(@"[panel] 系统弹窗收尾，请求恢复悬浮层");
}

/// 面板的 view 是直接 addSubview 到容器上的（同层共存时还挂在登录插件的窗口里），
/// 面板 VC 自己并不在 VC 层级里 —— 直接 [self presentViewController:] 有时会被 UIKit
/// 静默丢掉（分享面板尤其明显：点了没反应、日志里也只有一行「导出日志：…」）。
/// 所以统一改成「当前最上层可见窗口的 rootViewController」来 present。
- (nullable UIViewController *)cdn_presenter {
    if (self.presentingViewController != nil || self.parentViewController != nil) {
        return self;
    }
    // iOS 26 的坑：从我们自己的覆盖窗口（level = statusBar + 90、非 key）弹 UIDocumentPicker，
    // 用户点「打开」后 delegate 可能一次都不回调 —— 界面看着正常，但等于没反应。
    // 所以先排除自己的窗口，优先用 App 主窗口（key window）的顶层 VC 来 present。
    UIWindow *overlayWindow = [CdnImporterOverlay overlayWindow];
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
    }
    UIViewController *keyController = nil;
    UIViewController *fallback = nil;
    for (UIWindow *window in windows) {
        if (window.hidden || window.alpha < 0.01) continue;
        if (window == overlayWindow) continue;
        // 别的悬浮层窗口（登录插件，level = statusBar + 100）同样不能当宿主：它的窗口马上会被
        // 我们降级到普通窗口之下，从它弹出来的选择器就会跟着沉底、看不见。
        if (window.windowLevel > UIWindowLevelNormal) continue;
        UIViewController *controller = window.rootViewController;
        if (controller == nil) continue;
        while (controller.presentedViewController != nil) {
            controller = controller.presentedViewController;
        }
        if (window.isKeyWindow && keyController == nil) {
            keyController = controller;
        }
        if (fallback == nil) {
            fallback = controller;
        }
    }
    UIViewController *chosen = keyController ?: fallback;
    if (chosen != nil) {
        UIWindow *hostWindow = chosen.view.window;
        CdnImporterLog(@"[panel] 弹窗宿主：%@（窗口 %@ level=%.1f key=%@）",
                       NSStringFromClass(chosen.class),
                       hostWindow ? NSStringFromClass(hostWindow.class) : @"?",
                       hostWindow ? hostWindow.windowLevel : 0.0,
                       (hostWindow != nil && hostWindow.isKeyWindow) ? @"YES" : @"NO");
    } else {
        CdnImporterLog(@"[panel] 找不到可用的宿主任 VC（overlay=%p）", overlayWindow);
    }
    return chosen;
}

/// 用 cdn_presenter 弹窗；没有可用窗口时记一行日志（调用方自己决定还要不要兜底）。
/// iOS 16+ 的两个坑都在这里兜：①覆盖窗口抢点击、盖住选择器 → 先把悬浮层降级（含同层宿主窗口）；
/// ②present 被静默丢弃（宿主任 VC 不在窗口层级里）→ 0.8 秒后复查 presentingViewController，
/// 没挂上就换另一块普通窗口的顶层 VC 再弹一次，并把两次结果都写进日志。
- (BOOL)cdn_present:(UIViewController *)controller note:(NSString *)note {
    UIViewController *presenter = [self cdn_presenter];
    if (presenter == nil) {
        [self appendLog:[NSString stringWithFormat:@"⚠️ 没有可用的窗口来弹出「%@」", note]];
        return NO;
    }
    if (presenter.presentedViewController != nil) {
        [self appendLog:[NSString stringWithFormat:@"⚠️ 当前已有弹窗在显示，先关掉它再点「%@」", note]];
        return NO;
    }
    [self cdn_suspendOverlayForModal];
    [presenter presentViewController:controller animated:YES completion:^{
        CdnImporterLog(@"[panel] 「%@」已显示（presenter=%@）", note, NSStringFromClass(presenter.class));
    }];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self == nil) return;
        if (controller.presentingViewController != nil) {
            CdnImporterLog(@"[panel] 「%@」已挂到 %@ 上",
                           note, NSStringFromClass(controller.presentingViewController.class));
            return;
        }
        // 换宿主：不再用悬浮窗口自己的 rootViewController —— 它正被降级到普通窗口之下，
        // 从它弹出来的选择器会跟着沉底、用户根本看不见。改找另一块普通窗口的顶层 VC。
        UIWindow *overlay = [CdnImporterOverlay overlayWindow];
        UIViewController *retryHost = nil;
        NSMutableArray<UIWindow *> *retryWindows = [NSMutableArray array];
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            [retryWindows addObjectsFromArray:((UIWindowScene *)scene).windows];
        }
        for (UIWindow *window in retryWindows) {
            if (window.hidden || window.alpha < 0.01) continue;
            if (window == overlay || window.windowLevel > UIWindowLevelNormal) continue;
            UIViewController *candidate = window.rootViewController;
            if (candidate == nil) continue;
            while (candidate.presentedViewController != nil) {
                candidate = candidate.presentedViewController;
            }
            if (candidate == presenter) continue;
            if (retryHost == nil || window.isKeyWindow) {
                retryHost = candidate;
            }
        }
        CdnImporterLog(@"[panel] 「%@」没挂上（presenter=%@ 被静默丢弃），改用另一块普通窗口的宿主=%@",
                       note, NSStringFromClass(presenter.class),
                       retryHost != nil ? NSStringFromClass(retryHost.class) : @"?");
        if (retryHost == nil || retryHost.presentedViewController != nil) {
            [self appendLog:[NSString stringWithFormat:@"⚠️ 「%@」没能弹出来，换宿主也失败", note]];
            [self cdn_restoreOverlayAfterModal];
            return;
        }
        [retryHost presentViewController:controller animated:YES completion:^{
            CdnImporterLog(@"[panel] 「%@」已显示（retry presenter=%@）", note, NSStringFromClass(retryHost.class));
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (controller.presentingViewController == nil) {
                CdnImporterLog(@"[panel] 「%@」二次尝试仍未挂上，放弃并恢复悬浮层", note);
                [self cdn_restoreOverlayAfterModal];
            }
        });
    });
    return YES;
}

#pragma mark - 选择输入

- (void)handlePickFolder:(UIButton *)sender {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
    picker.allowsMultipleSelection = NO;
    picker.shouldShowFileExtensions = YES;
    picker.delegate = self;
    self.activePicker = picker;
    [self appendLog:@"选文件夹：进到放归档的目录后点右上角「打开」/「选取」即选中当前目录（结果会追加到输入列表）"];
    [self cdn_present:picker note:@"文件选择器"];
}

- (void)handlePickFiles:(UIButton *)sender {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:NO];
    picker.allowsMultipleSelection = YES;
    picker.shouldShowFileExtensions = YES;
    picker.delegate = self;
    self.activePicker = picker;
    [self appendLog:@"选文件：能多选就多选，不能多选就一个一个加（每次都追加到输入列表）"];
    [self cdn_present:picker note:@"文件选择器"];
}

/// 把一批 URL 追加进输入列表（选择器回调、「从文档目录导入」共用）。
- (void)appendInputURLs:(NSArray<NSURL *> *)urls {
    NSMutableArray<NSURL *> *added = [NSMutableArray array];
    NSUInteger duplicates = 0;
    for (NSURL *url in urls) {
        NSString *key = url.path ?: url.absoluteString;
        if (key.length == 0 || [self.inputPaths containsObject:key]) {
            duplicates++;
            continue;
        }
        [self.inputPaths addObject:key];
        [self.inputURLs addObject:url];
        // 追加式选择要跨多批保持可读：这里先把安全作用域打开并留着（引擎跑导入时还会自己
        // start/stop，系统按引用计数，不冲突）。返回值 NO 一般只说明它不是作用域 URL（本地沙盒文件），
        // 不是错误。撤销/清空时归还。
        if ([url startAccessingSecurityScopedResource]) {
            self.scopedURLs[key] = url;
        }
        [added addObject:url];
    }
    self.lastBatchURLs = [added copy];
    if (added.count > 0) self.pickBatchCount++;

    [self appendLog:[NSString stringWithFormat:@"第 %lu 次选择：新增 %lu 项%@，累计 %lu 项",
                     (unsigned long)self.pickBatchCount, (unsigned long)added.count,
                     duplicates > 0 ? [NSString stringWithFormat:@"（重复忽略 %lu 项）", (unsigned long)duplicates] : @"",
                     (unsigned long)self.inputURLs.count]];
    for (NSURL *url in added) {
        [self appendLog:[self describeAddedInput:url]];
    }
    if (added.count == 0) {
        [self appendLog:@"（这一批全是已加过的，输入列表没有变化）"];
    }
    [self refreshFromDisk];
    [self updateButtons];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    CdnImporterLog(@"[panel] 选择器多选回调：%lu 个 URL（picker=%@）",
                   (unsigned long)urls.count,
                   controller != nil ? NSStringFromClass(controller.class) : @"?");
    for (NSURL *url in urls) {
        CdnImporterLog(@"[panel]   拿到 %@", url.path ?: url.absoluteString);
    }
    self.activePicker = nil;
    [self cdn_restoreOverlayAfterModal];
    [self appendInputURLs:urls];
}

/// 老回调（只带一个 URL）。iOS 26 选目录/单选时可能只走这条。
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentAtURL:(NSURL *)url {
    CdnImporterLog(@"[panel] 选择器单选回调：%@", url.path ?: url.absoluteString);
    self.activePicker = nil;
    [self cdn_restoreOverlayAfterModal];
    if (url != nil) {
        [self appendInputURLs:@[url]];
    }
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    CdnImporterLog(@"[panel] 选择器被取消（picker=%@）",
                   controller != nil ? NSStringFromClass(controller.class) : @"?");
    self.activePicker = nil;
    [self cdn_restoreOverlayAfterModal];
    [self appendLog:@"文件选择已取消"];
}

/// 绕开系统选择器：直接扫 App 自己的 Documents / Caches，把归档文件加进来。
/// 用法：用「文件」App（我的 iPhone → 本 App 的文件夹）或电脑端「文件共享」把分卷拷进来，再点这个。
- (void)handleImportFromDocuments:(UIButton *)sender {
    if (self.busy) return;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSMutableArray<NSURL *> *found = [NSMutableArray array];
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    NSString *documents = CdnImporterDocumentsDirectory();
    if (documents.length > 0) [roots addObject:documents];
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    if (caches.length > 0 && ![roots containsObject:caches]) [roots addObject:caches];

    for (NSString *root in roots) {
        NSURL *rootURL = [NSURL fileURLWithPath:root isDirectory:YES];
        NSDirectoryEnumerator<NSURL *> *enumerator =
            [fileManager enumeratorAtURL:rootURL
              includingPropertiesForKeys:@[ NSURLIsRegularFileKey, NSURLFileSizeKey ]
                                 options:(NSDirectoryEnumerationSkipsHiddenFiles |
                                          NSDirectoryEnumerationSkipsPackageDescendants)
                            errorHandler:nil];
        NSUInteger seen = 0;
        for (NSURL *url in enumerator) {
            seen += 1;
            if (seen > 5000) break;
            NSString *name = url.lastPathComponent;
            if (name.length == 0) continue;
            if (!(CdnPanelNameLooksLikeTar(name) || CdnPanelNameLooksLikeZip(name))) continue;
            if ([[url path] isEqualToString:CdnImporterLogPath()]) continue;
            [found addObject:url];
        }
    }

    [found sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent compare:b.lastPathComponent options:NSNumericSearch];
    }];
    [self appendLog:[NSString stringWithFormat:@"扫描文档目录：%@（另外 %lu 个根），找到 %lu 个 tar/zip",
                     documents.length > 0 ? documents : @"?",
                     (unsigned long)(roots.count > 0 ? roots.count - 1 : 0),
                     (unsigned long)found.count]];
    if (found.count == 0) {
        [self appendLog:@"（没找到。把 cn-cdn.tar.part.00…05 放进「文件」App →「我的 iPhone」→ 本 App 的文件夹，再点这个按钮；或者用上面的选择器）"];
        return;
    }
    [self appendInputURLs:found];
}

- (void)handleUndoLastPick:(UIButton *)sender {
    if (self.busy) return;
    NSArray<NSURL *> *batch = self.lastBatchURLs;
    if (batch.count == 0) {
        [self appendLog:@"没有可撤销的选择"];
        return;
    }
    for (NSURL *url in batch) {
        [self.inputURLs removeObject:url];
        NSString *key = url.path ?: url.absoluteString;
        if (key.length == 0) continue;
        [self.inputPaths removeObject:key];
        [self releaseSecurityScopeForPath:key];
    }
    [self appendLog:[NSString stringWithFormat:@"已撤销上次选择 %lu 项，累计 %lu 项",
                     (unsigned long)batch.count, (unsigned long)self.inputURLs.count]];
    self.lastBatchURLs = nil;
    [self refreshFromDisk];
    [self updateButtons];
}

- (void)handleClearPicks:(UIButton *)sender {
    if (self.busy) return;
    NSUInteger count = self.inputURLs.count;
    for (NSString *key in [self.scopedURLs.allKeys copy]) {
        [self releaseSecurityScopeForPath:key];
    }
    [self.inputURLs removeAllObjects];
    [self.inputPaths removeAllObjects];
    self.lastBatchURLs = nil;
    self.pickBatchCount = 0;
    [self appendLog:[NSString stringWithFormat:@"已清空输入列表（原有 %lu 项）", (unsigned long)count]];
    [self refreshFromDisk];
    [self updateButtons];
}

/// 归还某个输入占用的安全作用域（只有真的 start 过才 stop）。
- (void)releaseSecurityScopeForPath:(NSString *)key {
    NSURL *url = self.scopedURLs[key];
    if (url == nil) return;
    [url stopAccessingSecurityScopedResource];
    [self.scopedURLs removeObjectForKey:key];
}

#pragma mark - 运行

- (void)handleDryRun:(UIButton *)sender {
    [self runWithDryRun:YES];
}

- (void)handleImport:(UIButton *)sender {
    if (self.busy) return;
    CdnImportPlan *plan = [CdnImportPlan sharedPlan];
    NSString *message = [NSString stringWithFormat:
        @"已选输入 %lu 项。\n将先清空\n%@\n再按计划顺序解压 %lu 个归档（压缩态 %@，终态约 %@）。\n\n"
         "若不确定选全了没有，先点「预检」：它只读不写，会告出缺哪几个归档。\n"
         "导入时请保持本界面在前台、不要锁屏；中途可点「取消」。",
        (unsigned long)self.inputURLs.count,
        CdnImporterAssetDownloadDir(), (unsigned long)plan.items.count,
        CdnImporterHumanBytes(plan.totalCompressedBytes), CdnImporterHumanBytes(plan.expectedTotalBytes)];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"开始导入？"
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        // 确认框本身也是「系统弹窗」：点掉之后要立刻把悬浮层恢复回来
        [weakSelf cdn_restoreOverlayAfterModal];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"开始导入" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [weakSelf cdn_restoreOverlayAfterModal];
        [weakSelf runWithDryRun:NO];
    }]];
    [self cdn_present:alert note:@"开始导入确认"];
}

- (void)handleCancel:(UIButton *)sender {
    if (self.engine == nil) return;
    [self appendLog:@"请求取消…"];
    [self.engine cancel];
}

- (void)handleClose:(UIButton *)sender {
    if (self.busy) {
        [self appendLog:@"面板已收起，导入仍在后台继续（点悬浮球可再打开看进度）"];
    }
    if (self.closeHandler != nil) self.closeHandler();
}

#pragma mark - 开关与日志导出

- (void)updateVerifyContentButton {
    if (self.actionButtons.count < 8) return;
    BOOL on = CdnImporterVerifyContentEnabled();
    [self.actionButtons[6] setTitle:(on ? @"内容校验(开)" : @"内容校验(关)") forState:UIControlStateNormal];
    self.actionButtons[6].backgroundColor = on
        ? [UIColor colorWithRed:0.55 green:0.33 blue:0.10 alpha:1.0]
        : [UIColor colorWithWhite:0.30 alpha:1.0];
}

- (void)handleToggleVerifyContent:(UIButton *)sender {
    if (self.busy) {
        [self appendLog:@"导入进行中，内容校验开关在下次导入生效"];
    }
    BOOL now = !CdnImporterVerifyContentEnabled();
    [[NSUserDefaults standardUserDefaults] setBool:now forKey:CdnImporterVerifyContentKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self updateVerifyContentButton];
    [self appendLog:[NSString stringWithFormat:@"内容校验（解压前逐包比 sha256）已%@%@",
                     now ? @"开启" : @"关闭",
                     now ? @"：混进别版本 / 别平台的分卷会在动目标目录之前就被拦下"
                         : @"：省一遍全量读取，但可能写出半对半错的数据"]];
}

- (void)updateForceBallButton {
    if (self.actionButtons.count < 11) return;
    BOOL on = CdnImporterForceBallEnabled();
    [self.actionButtons[10] setTitle:(on ? @"悬浮球(强制)" : @"悬浮球(自动)") forState:UIControlStateNormal];
    self.actionButtons[10].backgroundColor = on
        ? [UIColor colorWithRed:0.55 green:0.33 blue:0.10 alpha:1.0]
        : [UIColor colorWithWhite:0.30 alpha:1.0];
}

- (void)handleToggleForceBall:(UIButton *)sender {
    BOOL now = !CdnImporterForceBallEnabled();
    [[NSUserDefaults standardUserDefaults] setBool:now forKey:CdnImporterForceBallKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    if (now) {
        // 「强制」= 重新接管显示：清掉「已导入过」标记，下次导入成功还会再写回来
        CdnImporterClearImportedMarker();
    }
    [self updateForceBallButton];
    [self appendLog:[NSString stringWithFormat:@"悬浮球：%@", now
                     ? @"改为强制显示（资源完整 / 已导入过也留着球，方便再点「开始导入」）"
                     : @"改回自动（已导入过或资源完整就自动收起；缺资源时自己出现）"]];
    [self refreshFromDisk];
    [[NSNotificationCenter defaultCenter] postNotificationName:CdnImporterBallStateChangedNotification object:nil];
}

- (void)handleExportLog:(UIButton *)sender {
    NSString *path = CdnImporterLogPath();
    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager fileExistsAtPath:path]) {
        [self appendLog:[NSString stringWithFormat:@"日志文件还不存在：%@", path]];
        return;
    }

    // ① 复制一份到 Documents：固定的好找落点（以后开了文件共享也能直接从电脑取）
    NSString *exportPath = CdnImporterExportedLogPath();
    BOOL copied = NO;
    if (CdnImporterEnsureDirectory([exportPath stringByDeletingLastPathComponent], NULL)) {
        [manager removeItemAtPath:exportPath error:NULL];
        copied = [manager copyItemAtPath:path toPath:exportPath error:NULL];
    }

    // ② 整份日志塞剪贴板：这是最稳的一条路（分享面板在某些窗口层级下弹不出来）
    NSString *text = CdnImporterLogTail(0);
    const NSUInteger maxPasteboardChars = 512 * 1024;
    BOOL truncated = text.length > maxPasteboardChars;
    NSString *paste = truncated ? [text substringFromIndex:(text.length - maxPasteboardChars)] : text;
    [UIPasteboard generalPasteboard].string = paste ?: @"";
    [self appendLog:[NSString stringWithFormat:@"日志已复制到剪贴板（%lu 字符%@）：随便找个输入框长按 → 粘贴 就能发出来",
                     (unsigned long)paste.length, truncated ? @"，只保留最后 512 KB" : @""]];

    // ③ 分享面板：必须用 cdn_presenter —— 面板的 view 是 addSubview 进来的，
    //    面板 VC 自己不在 VC 层级里，直接 present 会被 UIKit 静默丢掉。
    UIViewController *presenter = [self cdn_presenter];
    if (presenter == nil) {
        [self appendLog:@"没有可用的窗口来弹分享面板，用上面的剪贴板方式取日志"];
    } else if (presenter.presentedViewController != nil) {
        // 已有弹窗在显示时再 present 会被 UIKit 静默丢掉，而且会让悬浮层一直降级到看门狗兜底
        [self appendLog:@"当前已有弹窗在显示，先关掉它再点「导出日志」（剪贴板里已经有一份）"];
    } else {
        NSURL *url = [NSURL fileURLWithPath:path];
        UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                                              applicationActivities:nil];
        activity.popoverPresentationController.sourceView = sender;
        activity.popoverPresentationController.sourceRect = sender.bounds;
        // 分享面板同属系统弹窗：先降级悬浮层，收起后恢复。
        [self cdn_suspendOverlayForModal];
        __weak typeof(self) weakSelf = self;
        activity.completionWithItemsHandler = ^(UIActivityType _Nullable activityType, BOOL completed,
                                                NSArray * _Nullable returnedItems, NSError * _Nullable activityError) {
            __strong typeof(weakSelf) self = weakSelf;
            [self cdn_restoreOverlayAfterModal];
        };
        [presenter presentViewController:activity animated:YES completion:nil];
        [self appendLog:[NSString stringWithFormat:@"导出日志：%@（分享面板由 %@ 弹出）",
                         path, NSStringFromClass([presenter class])]];
    }
    if (copied) {
        [self appendLog:[NSString stringWithFormat:@"日志副本：%@", exportPath]];
    }
}

- (void)runWithDryRun:(BOOL)dryRun {
    if (self.busy) return;
    if (self.inputURLs.count == 0) {
        [self appendLog:@"还没有选择输入"];
        return;
    }

    self.busy = YES;
    self.lastResult = nil;
    [self updateButtons];

    if (!dryRun) {
        self.previousIdleTimerDisabled = [UIApplication sharedApplication].isIdleTimerDisabled;
        [UIApplication sharedApplication].idleTimerDisabled = YES;
    }

    CdnImportEngine *engine = [[CdnImportEngine alloc] init];
    engine.dryRun = dryRun;
    __weak typeof(self) weakSelf = self;
    engine.logHandler = ^(NSString *line) {
        [weakSelf appendLog:line];
    };
    engine.progressHandler = ^(CdnImportProgress *progress) {
        [weakSelf updateProgress:progress];
    };
    self.engine = engine;

    NSArray<NSURL *> *urls = [self.inputURLs copy];
    dispatch_async(self.workQueue, ^{
        NSError *error = nil;
        CdnImportResult *result = [engine runWithInputURLs:urls error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.busy = NO;
            strongSelf.engine = nil;
            if (!dryRun) {
                [UIApplication sharedApplication].idleTimerDisabled = strongSelf.previousIdleTimerDisabled;
            }
            [strongSelf updateButtons];
            if (result == nil) {
                [strongSelf presentError:error];
            } else {
                strongSelf.lastResult = result;
                [strongSelf presentResult:result dryRun:dryRun];
            }
        });
    });
}

- (void)presentError:(NSError *)error {
    NSString *message = error.localizedDescription ?: @"未知错误";
    [self appendLog:[NSString stringWithFormat:@"失败：%@", message]];
    NSArray<NSString *> *details = error.userInfo[CdnImporterDetailsKey];
    for (NSString *line in details) {
        [self appendLog:[NSString stringWithFormat:@"  · %@", line]];
    }
    [self refreshFromDisk];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"导入未完成"
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf cdn_restoreOverlayAfterModal];
    }]];
    [self cdn_present:alert note:@"导入未完成提示"];
}

- (void)presentResult:(CdnImportResult *)result dryRun:(BOOL)dryRun {
    NSString *title = dryRun ? @"预检完成" : @"导入完成";
    NSString *message = result.summaryText ?: @"";
    [self appendLog:[NSString stringWithFormat:@"%@：%@", title, message]];
    for (NSString *warning in result.warnings) {
        [self appendLog:[NSString stringWithFormat:@"⚠️ %@", warning]];
    }
    for (NSString *problem in result.problems) {
        [self appendLog:[NSString stringWithFormat:@"❌ %@", problem]];
    }
    [self refreshFromDisk];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf cdn_restoreOverlayAfterModal];
    }]];
    [self cdn_present:alert note:@"结果提示"];
}

@end
