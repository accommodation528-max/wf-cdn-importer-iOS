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
