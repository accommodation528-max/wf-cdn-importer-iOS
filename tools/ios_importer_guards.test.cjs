"use strict"

// 这一组是「被真机/使用者反馈逼出来」的两条不变量，用源码断言钉住，防止以后改回去：
//   ① 解压之前先验内容：输入里混进别版本 / 别平台（安卓那 677 个）的分卷时，
//      必须在清空目标目录之前就停下 —— 一个字节都别动。
//   ② 悬浮球只在「没成功导入过」的时候自己出现：游戏自己补下载额外资源会留下
//      partial_downloaded*，旧口径据此判「不完整」，于是球在游戏下载时冒回来 —— 不能再这样。

const assert = require("node:assert/strict")
const fs = require("node:fs")
const path = require("node:path")
const test = require("node:test")

const IMPORTER_DIR = path.resolve(__dirname, "../ios/importer")
const read = (name) => fs.readFileSync(path.join(IMPORTER_DIR, name), "utf8")

/// 取出一个函数/方法的函数体（从签名后第一个 `{` 起做花括号配对）。
/// 只为「这段逻辑里有没有提到 X」服务：取不到时返回空串，让断言自己失败。
function sliceFunction(source, signature) {
    const start = source.indexOf(signature)
    if (start < 0) return ""
    const open = source.indexOf("{", start)
    if (open < 0) return ""
    let depth = 0
    for (let index = open; index < source.length; index++) {
        const character = source[index]
        if (character === "{") depth++
        else if (character === "}") {
            depth--
            if (depth === 0) return source.slice(open, index + 1)
        }
    }
    return source.slice(open)
}

test("解压之前先验内容，而且校验排在清空目标目录之前", () => {
    const engine = read("CdnImportEngine.m")
    const header = read("CdnImportEngine.h")

    assert.match(engine, /- \(BOOL\)verifyContentWithIndex:\(CdnArchiveIndex \*\)index/)
    assert.match(header, /CdnImportStageVerifying/)
    assert.match(header, /@property \(nonatomic\) BOOL verifyContent;/)
    assert.doesNotMatch(engine, /self\.deepVerify/)

    const verifyCall = engine.indexOf("[self verifyContentWithIndex:")
    const clearLine = "        CdnImporterRemoveItem(downloadDir);"
    const clearCall = engine.indexOf(clearLine)
    assert.ok(verifyCall > 0, "没有调用内容校验（verifyContentWithIndex:）")
    assert.ok(clearCall > 0, `没找到清空目标目录的那行：${clearLine}`)
    assert.ok(verifyCall < clearCall, "内容校验必须排在清空目标目录之前（否则已经毁掉旧资源）")
    assert.match(engine, /if \(self\.verifyContent\) \{/)
})

test("内容校验默认开：新键优先、历史键回退、都没设过 → YES", () => {
    const config = read("CdnImporterConfig.m")
    const body = sliceFunction(config, "BOOL CdnImporterVerifyContentEnabled(void)")
    assert.ok(body.length > 0, "没找到 CdnImporterVerifyContentEnabled 的实现")
    assert.match(body, /CdnImporterVerifyContentKey/)
    assert.match(body, /CdnImporterDeepVerifyKey/)
    assert.match(body, /return CdnImporterDeepVerifyEnabled\(\)/)
    assert.match(body, /return YES;/)

    const header = read("CdnImporterConfig.h")
    assert.match(header, /extern NSString \*const CdnImporterVerifyContentKey;/)
    assert.match(header, /BOOL CdnImporterVerifyContentEnabled\(void\);/)
})

test("悬浮球的收球判据不再被 partial_downloaded* 翻转", () => {
    const config = read("CdnImporterConfig.m")
    const overlay = read("CdnImporterOverlay.m")

    const shouldHide = sliceFunction(config, "BOOL CdnImporterBallShouldHide(void)")
    assert.ok(shouldHide.length > 0, "没找到 CdnImporterBallShouldHide 的实现")
    assert.match(shouldHide, /CdnImporterImportedTracesIntact\(\)/)
    assert.match(shouldHide, /CdnImporterAssetsAreComplete\(\)/)

    // 「导入成功的成果还在」只认 download/ + info.json 的版本，不看 partial 与恢复信息
    const traces = sliceFunction(config, "static BOOL CdnImporterImportedTracesIntact(void)")
    assert.ok(traces.length > 0, "没找到 CdnImporterImportedTracesIntact 的实现")
    assert.doesNotMatch(traces, /CdnImporterPartialFilePaths|partial_downloaded|assetRecoveryInfo/)

    const refresh = sliceFunction(overlay, "- (void)refreshBallVisibilityForCompleteness")
    assert.ok(refresh.length > 0, "没找到 refreshBallVisibilityForCompleteness 的实现")
    assert.match(refresh, /CdnImporterBallShouldHide\(\)/)
    assert.doesNotMatch(refresh, /CdnImporterAssetsAreComplete\(\)/)

    const header = read("CdnImporterConfig.h")
    assert.match(header, /BOOL CdnImporterBallShouldHide\(void\);/)
    assert.match(header, /extern NSNotificationName const CdnImporterBallStateChangedNotification;/)
})

test("导入成功留下标记；面板切「强制」会广播给 overlay", () => {
    const engine = read("CdnImportEngine.m")
    const panel = read("CdnImporterPanelViewController.m")
    const overlay = read("CdnImporterOverlay.m")

    assert.match(engine, /CdnImporterWriteImportedMarker\(marker, &markerError\)/)
    assert.match(panel, /CdnImporterClearImportedMarker\(\)/)
    assert.match(panel, /postNotificationName:CdnImporterBallStateChangedNotification/)
    assert.match(overlay, /name:CdnImporterBallStateChangedNotification/)
    assert.match(engine, /CdnImporterImportedMarkerPath\(\)/)
    assert.match(panel, /@\[@"悬浮球\(自动\)", @"handleToggleForceBall:"\]/)
})

//   ③ 弹系统弹窗（选文件 / 选文件夹 / 分享面板）时必须把**承载面板的那块窗口**降下去：
//      同层共存时面板挂在登录插件的窗口（level = statusBar + 100）里，只降自己的窗口没用；
//      而且 syncHostWindow / 看门狗会在弹窗出现的那一瞬间把层级抬回去 —— 用户看到的就是
//      「选择器被面板盖住、点不到、关不掉」。
test("系统弹窗让路：降级的是宿主窗口，而且让路期间看门狗不会把层级抬回去", () => {
    const overlay = read("CdnImporterOverlay.m")
    const overlayHeader = read("CdnImporterOverlay.h")
    const panel = read("CdnImporterPanelViewController.m")

    assert.match(overlayHeader, /- \(void\)suspendForSystemModal;/)
    assert.match(overlayHeader, /- \(void\)resumeAfterSystemModal;/)

    const suspend = sliceFunction(overlay, "- (void)suspendForSystemModal")
    assert.ok(suspend.length > 0, "没找到 suspendForSystemModal 的实现")
    assert.match(overlay, /add\(self\.ball\.superview\.window\)/)
    assert.match(overlay, /add\(self\.panel\.view\.superview\.window\)/)
    assert.match(suspend, /UIWindowLevelNormal - 1\.0/)
    assert.match(suspend, /self\.modalSuspended = YES;/)
    assert.ok(!/self\.modalSuspended = YES;/.test(sliceFunction(overlay, "- (void)resumeAfterSystemModal")),
        "resumeAfterSystemModal 不该把 modalSuspended 置 YES")

    const sync = sliceFunction(overlay, "- (void)syncHostWindow")
    assert.ok(sync.length > 0, "没找到 syncHostWindow 的实现")
    assert.match(sync, /if \(!shared && !self\.modalSuspended\) \{/)
    assert.match(sync, /setWindowLevel:UIWindowLevelStatusBar \+ kCdnOverlayLevelOffset/)

    // 面板只管「请求让路 / 请求恢复」，不再自己去改 overlay 的 windowLevel
    const panelSuspend = sliceFunction(panel, "- (void)cdn_suspendOverlayForModal")
    assert.match(panelSuspend, /suspendForSystemModal\]/)
    assert.doesNotMatch(panelSuspend, /windowLevel/)
    const panelRestore = sliceFunction(panel, "- (void)cdn_restoreOverlayAfterModal")
    assert.match(panelRestore, /resumeAfterSystemModal\]/)

    // 弹窗宿主不选悬浮层窗口（自己的和登录插件的都不行）
    const presenter = sliceFunction(panel, "- (nullable UIViewController *)cdn_presenter")
    assert.match(presenter, /window\.windowLevel > UIWindowLevelNormal/)
})

//   ④ 导入完成后球被收起、面板也关了，屏幕上那块覆盖窗口必须让出触摸：
//      只在根视图上做穿透不够 —— UIWindow.hitTest: 在所有子视图都不认领时会返回窗口自己，
//      整屏触摸就被空窗口吃掉（真机表现：导入完退出面板，整个界面点不动）。
test("没有内容时覆盖窗口必须让出触摸：窗口命中自身返回 nil + 球与面板都没显示时整窗隐藏", () => {
    const overlay = read("CdnImporterOverlay.m")

    // ① 覆盖窗口是 UIWindow 子类，命中窗口自身时返回 nil
    assert.match(overlay, /@interface CdnImporterOverlayWindow : UIWindow/)
    const windowImpl = overlay.slice(overlay.indexOf("@implementation CdnImporterOverlayWindow"))
    assert.ok(windowImpl.length > 0, "没找到 CdnImporterOverlayWindow 的实现")
    const windowHit = sliceFunction(windowImpl, "- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event")
    assert.ok(windowHit.length > 0, "覆盖窗口没重写 hitTest:")
    assert.match(windowHit, /return hit == self \? nil : hit;/)
    assert.match(windowImpl, /- \(BOOL\)canBecomeKeyWindow \{\s*return NO;/)

    // ② buildWindowWithScene 建的就是这块窗口（根视图的穿透仍然保留）
    const build = sliceFunction(overlay, "- (void)buildWindowWithScene")
    assert.ok(build.length > 0, "没找到 buildWindowWithScene 的实现")
    assert.match(build, /\[\[CdnImporterOverlayWindow alloc\] initWithWindowScene:scene\]/)
    assert.match(overlay, /@interface CdnImporterPassthroughView : UIView/)
    assert.match(sliceFunction(overlay, "- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event"),
        /return hit == self \? nil : hit;/)

    // ③ 没有内容（既没显示球也没开面板）或者同层共存时，整块窗口 hidden
    const update = sliceFunction(overlay, "- (void)updateOwnWindowVisibility")
    assert.ok(update.length > 0, "没找到 updateOwnWindowVisibility 的实现")
    assert.match(update, /BOOL shared = \(self\.ball\.superview != nil && self\.ball\.superview != self\.window\);/)
    assert.match(update, /BOOL panelOpen = \(self\.panel != nil/)
    assert.match(update, /BOOL ballShown = \(self\.ball != nil && !self\.ball\.hidden\);/)
    assert.match(update, /BOOL shouldHide = shared \|\| \(!panelOpen && !ballShown\);/)
    assert.match(update, /self\.window\.hidden = shouldHide;/)

    // ④ 四条状态变化路径都要立刻重算窗口可见性（不能只等看门狗那 2 秒）
    assert.match(sliceFunction(overlay, "- (void)syncHostWindow"), /\[self updateOwnWindowVisibility\];/)
    assert.match(sliceFunction(overlay, "- (void)setBallVisible:"), /\[self updateOwnWindowVisibility\];/)
    assert.match(sliceFunction(overlay, "- (void)showPanel"), /\[self updateOwnWindowVisibility\];/)
    assert.match(sliceFunction(overlay, "- (void)hidePanel"), /\[self updateOwnWindowVisibility\];/)
})

//   ⑥ 导入进行中「关闭」也得能点（关闭只是收起面板，导入在后台继续）；
//      恢复让路时把窗口原本的交互状态还回去（不是一律 YES）；已有弹窗时导出日志别硬弹。
test("导入进行中「关闭」也可用；恢复让路还回原来的交互状态；已有弹窗时导出日志不乱弹", () => {
    const panel = read("CdnImporterPanelViewController.m")
    const updateButtons = sliceFunction(panel, "- (void)updateButtons")
    assert.ok(updateButtons.length > 0, "没找到 updateButtons 的实现")
    assert.match(updateButtons, /enabled = \(index == 4 \|\| index == 5\);/)

    const close = sliceFunction(panel, "- (void)handleClose:(UIButton *)sender")
    assert.ok(close.length > 0, "没找到 handleClose: 的实现")
    assert.match(close, /if \(self\.busy\) \{\s*\[self appendLog:@"面板已收起，导入仍在后台继续/)

    const exportLog = sliceFunction(panel, "- (void)handleExportLog:(UIButton *)sender")
    assert.ok(exportLog.length > 0, "没找到 handleExportLog: 的实现")
    assert.match(exportLog, /presenter\.presentedViewController != nil/)

    const overlay = read("CdnImporterOverlay.m")
    assert.match(overlay, /NSArray<NSNumber \*> \*suspendedInteractions;/)
    assert.match(sliceFunction(overlay, "- (void)suspendForSystemModal"), /self\.suspendedInteractions = interactions;/)
    const resume = sliceFunction(overlay, "- (void)resumeAfterSystemModal")
    assert.ok(resume.length > 0, "没找到 resumeAfterSystemModal 的实现")
    assert.match(resume, /BOOL interaction = index < interactions\.count \? interactions\[index\]\.boolValue : YES;/)
    assert.match(resume, /window\.userInteractionEnabled = interaction;/)
})
