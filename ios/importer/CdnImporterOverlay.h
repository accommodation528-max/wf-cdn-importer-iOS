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

/// 弹系统弹窗（文档选择器 / 分享面板）之前调用：把承载悬浮球与面板的窗口（可能是别人的
/// 悬浮层窗口 —— 同层共存时我们的面板就挂在登录插件的窗口里）全部降到普通窗口之下并关掉
/// 交互，让系统弹窗露出来、点得到。看门狗 / 窗口通知在让路期间不会把层级抬回去。
- (void)suspendForSystemModal;

/// 系统弹窗收起（选中 / 取消 / 失败）后调用，恢复让路前的窗口层级与交互。
- (void)resumeAfterSystemModal;

@end

NS_ASSUME_NONNULL_END
