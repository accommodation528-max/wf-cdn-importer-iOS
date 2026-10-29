//
//  CdnImporterOverlay.h
//  CdnImporter
//
//  独立覆盖窗口 + 可拖动悬浮球（不依赖 MobileSubstrate；本 dylib 直接被注入 app 进程）。
//  窗口只在游戏之上挂一个 56pt 的球；点球才展开面板。触摸默认穿透到游戏。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CdnImporterOverlay : NSObject

+ (instancetype)sharedOverlay;

/// 幂等安装（可重复调用：窗口丢了会重建）。必须在主线程调用。
- (void)install;

- (void)setBallVisible:(BOOL)visible;

/// 悬浮层自己的那块覆盖窗口。
/// 面板要弹系统 UI（UIDocumentPicker / UIActivityViewController）时必须避开它：
/// 从非 key 的覆盖窗口弹 UIDocumentPicker，在 iOS 26 上会出现「点了『打开』但 delegate 不回调」。
+ (nullable UIWindow *)overlayWindow;

@end

NS_ASSUME_NONNULL_END
