# iOS CDN 导入器（非越狱线）

把自建 CDN 目录里的 634 个归档**在设备本机**解压导入到游戏的沙盒资源目录，
让客户端启动时认为「资源已下载完成」，从而跳过官方 CDN 的 10.7GB 下载。

- 目标目录：`<容器>/Library/Application Support/<app id>/Local Store/asset/asset_download/<子目录>/`
  （`download/**` 放解压出来的资源，`info.json` 描述版本与规模）。国服是 `com.leiting.wf`，但
  **导入器不要求任何特定 bundle id / app id**：`Local Store` 按磁盘证据探测（哪个目录有
  `asset/asset_download` 就用哪个），bundle id 只在没有证据时兜底 —— 见 §9。
- 交付形态：**一支注入游戏进程的 dylib**（`CdnImporter.dylib`）。非越狱设备上没有第二个进程能写进游戏的
  `Application Support`，所以导入器必须运行在游戏进程内；dylib 通过往 IPA 主二进制追加一条
  `LC_LOAD_DYLIB` + 重签侧载进入设备。注入器同样不认包名：主二进制按 `Payload/<X>.app/<X>` 自动探测。
- 数据来源：**iOS 文件 App**（`UIDocumentPickerViewController`）。用户在文件 App 里选「文件夹」或「多个文件」，
  导入器拿到 security-scoped URL 后读取，归档本身留在 SMB / iCloud Drive / On My iPhone 原地，不占容器空间。

> 目录内容：ObjC 源码（`*.h` / `*.m`）+ 6 个 Node 工具（`tools/`，含 `tools/lib/`）+ 计划清单与生成表 + 非越狱注入器。
> 越狱注入线不在本仓库（本线**不使用** MobileSubstrate / Theos）。

## 1. 数据契约（634 归档 → 137,820 文件）

| 项目 | 值 |
| --- | --- |
| 基线段版本 | `1.4.0`（`full.archive[]`，`/asset/get_path` 快照） |
| 目标版本 | `1.4.54`（沿 `original_version → version` 逐级叠加 54 步 diff） |
| 归档数 | 634 = common 401（322 full + 79 diff）/ medium 218（164 + 54）/ ios 15（5 + 10） |
| 压缩态合计 | 10,748,428,364 字节 |
| 解压终态 | **137,820 个文件 / 10,191,161,030 字节**（= `info.json.totalSize`） |
| 解压顺序 | 严格按 `full.archive[]` 数组序 + diff 链顺序；**后解压的同名文件覆盖先解压的** |
| 跳过规则 | 条目名以 `/` 结尾（目录）、`.empty`、`.hash` 结尾的条目不解压 |
| 单条目校验 | 逐块累计 CRC32 与 zip 中央目录比对 |
| 归档校验 | 来源字节数必须等于计划字节数；**解压前默认**逐包比整包 sha256（base64，与计划表比对；面板可关掉） |

`info.json` 写入内容（客户端只读其中 `version` / `assetRecoveryInfo` / `totalSize` / `assetSizeKind` / `baseUrl`）：

```json
{
  "version": "1.4.54",
  "assetRecoveryInfo": [],
  "totalSize": 10191161030,
  "assetSizeKind": "fulfill",
  "baseUrl": "http://<自建服务器>/patch/cn/",
  "latestModifiedTimeOfArchive": "Sat, 09 Aug 2025 09:35:28 GMT"
}
```

导入成功后会删除 4 个标记文件：`<dummy>/{partial_downloaded.json,partial_downloaded.platform,partial_downloaded_android_thread.json}`
与 `<Local Store>/partial_downloaded.json`（客户端用它们判断「正在下载中」，留着会一票否决本地资源）。

### 1.1 客户端怎么利用这套文件（决定导入器「做到哪一步就够」）

客户端启动时走 `GlobalLoading.applyLoad(rightAfterSignUp, serverAssetVersion)`（`pinball/loading/global/GlobalLoading.as:392-432`），
三个判定的结果决定它走 ZIP 下载流 / Recovery 流 / 直接进游戏：

| 判定 | 依据 | 导入器要满足的条件 |
| --- | --- | --- |
| `isDownloaded()` | `partial_downloaded.json` 存在 ⇒ false；否则比 `info.json.version` 与服务器版本 | 删掉 4 个 partial + `version` 写成服务器当前版本（本项目 = `1.4.54`） |
| `isAssetComplete()` | `info.json.assetRecoveryInfo == []` | 写空数组（字段缺失会被判为不完整） |
| `needsDownloadAsset()` | iOS（`tutorialBundleKind.index == 1`）返回 `!isBeforeTutorialDownload()` | 与导入内容无关，教学进度正常推进即可 |

- 客户端另有一次 **sufficiency check**：下载服务端 `files_list`（当前是零字节的 `recovery/empty.csv`）逐行
  `fileExists(<dummy>/<path>)`，缺失项会写回 `assetRecoveryInfo` 并触发 Recovery 流（URL = `baseUrl + <hash>`）。
  导入完整时该表为空 ⇒ 这里不会拦。
- `totalSize` 只用于**空间检查**，`assetSizeKind` 决定下载模式（`fulfill`/`shortened`），`baseUrl`/`files_list`
  只服务 Recovery；`latestModifiedTimeOfArchive` 客户端只写不判。
- 因此导入器**只需**：按序铺好 `<dummy>/download/**` + 写 `info.json` + 删 4 个 partial。
  代价是每次启动客户端仍会向服务器要 `/asset/get_path` 之类的接口来拿「服务器版本」——所以要么跑本仓库的
  自建服务（`npm run dev` / `启动CN服-8001.bat`），要么用主项目/交付包里的改址脚本（`patch-ipa.mjs`，不在本仓库）把域名改到自建服务。

## 2. 构建（三种方式：WSL + theos / CI / macOS）

### 2.1 本地编译（WSL + theos，推荐）

Windows 上不需要 macOS：WSL 里装好 theos，一条命令出 dylib。

```bash
# WSL 内（Ubuntu），仓库在 /mnt/d/... 下也一样能跑
cd /path/to/wf-cdn-importer
bash ios/importer/tools/build-wsl.sh            # release 构建；加 --debug 出带符号版本
# 产物默认在 $PWD/out/CdnImporter.dylib
```

脚本做的事：把 `ios/importer/*.{h,m}` 拷进临时目录 → 生成一份最小 `Makefile`
（`ARCHS = arm64`、`TARGET = iphone:clang:latest:14.0`、`-fobjc-arc`、
`-Wl,-install_name,@executable_path/Frameworks/CdnImporter.dylib`）→ `make FINALPACKAGE=1`
→ 把 `.theos/obj/CdnImporter.dylib` 拷到 `OUT`，并打印字节数、sha256 与 `otool -L` 依赖。

- 环境变量：`THEOS`（默认 `$HOME/theos`）、`SRC`（默认 `ios/importer`）、`OUT`（默认 `$PWD/out`）、`BUILD`（中间目录）。
- 和 CI 产物**不是同一份字节**：本地 theos 用 clang-11 + iPhoneOS 16.5 SDK，CI 用 Xcode 的 clang + 最新 SDK，
  所以体积与 sha256 不同；两者功能等价，导入逻辑完全一致。
- 坑：`-install_name` 必须走 `-Wl,` 前缀（`-Wl,-install_name,@executable_path/Frameworks/CdnImporter.dylib`）。
  直接把 `-install_name,<path>` 交给 clang-11 会报 `unknown argument: '-install_name,...'`。

### 2.2 走 CI（没有 WSL 时用）

`.github/workflows/ios-importer.yml`：`workflow_dispatch` 手动派发，或向 `ios/importer/**` push 时自动跑。

- `test` 作业：ObjC 静态自检 + `node tools/run-tests.cjs`（ZIP 解析护栏、计划一致性、注入器断言、lint 自身）。
- `build` 作业：用 iPhoneOS SDK 编译 `CdnImporter.dylib` → ad-hoc 签名 → 合成迷你 IPA 端到端冒烟注入 →
  产物上传 artifact（`CdnImporter-dylib` / `clang-log` / `injection-smoke`），同时把日志与产物推到
  `ci-diag/<run_id>` 一次性分支（只保留最近一条，新的一条推送时会自动删掉旧的），编译失败时把 clang
  错误按 `::error` 注解贴到运行页；成功时也会 emit `::notice`：`dylib-evidence`（架构/字节数/sha256）
  与 `inject-smoke`（注入断言条数）。**从运行页下载 `CdnImporter-dylib` artifact 即得可侧载的 dylib**。
- 同一次构建还会把 dylib 发到 **release 滚动标签 `cdn-importer-latest`**（`gh release upload --clobber`），
  因为 release 资产对公开仓库**匿名可取**，而 artifact 下载必须带 token。稳定直链：
  `https://github.com/accommodation528-max/wf-cdn-importer-iOS/releases/download/cdn-importer-latest/CdnImporter.dylib`
  （同目录还挂着 `clang.log` 与 `inject-report.json`）。
- **兜底通道（不依赖 release 写权限）**：同一次构建还会用同一个 token 把产物提交到一次性分支
  `cdn-artifacts/<run_id>`，`raw` 直链无需任何凭据即可下载，且 `run_id` 保证不会命中 CDN 缓存：
  ```
  https://raw.githubusercontent.com/accommodation528-max/wf-cdn-importer-iOS/cdn-artifacts/<run_id>/CdnImporter.dylib
  # 同分支：clang.log / inject-report.json / meta.txt（含 dylib 字节数与 sha256）
  ```
  该分支与 `ci-diag/*` 一样滚动清理（新的一次构建会删掉旧的），所以**取到就本地保存**。
  命令行取回（不需要 token、不需要 SSH 私钥）：
  ```bash
  curl -fLO https://raw.githubusercontent.com/accommodation528-max/wf-cdn-importer-iOS/cdn-artifacts/<run_id>/CdnImporter.dylib
  shasum -a 256 CdnImporter.dylib   # 与 meta.txt 里的 dylib_sha256 对照
  ```
  注：**SSH 密钥不能用来下载 artifact/release**——SSH 只对 `git` 传输生效，artifact 与 release 走 HTTPS
  API（artifact 必须带 token；release 与 `raw` 分支匿名可取）。
- 派发时可传 `patch_base`（写进 `info.json` 的 `baseUrl`；默认是 hygiene 占位地址 `http://192.168.1.10:8001/patch/cn/`，
  真实局域网地址只在派发参数里传，不要写进仓库文件）。

### 2.3 本地 Mac 手编

```bash
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun -sdk iphoneos clang -arch arm64 -dynamiclib \
  -isysroot "$SDK" -miphoneos-version-min=14.0 -fobjc-arc -O2 -Wall \
  -install_name @executable_path/Frameworks/CdnImporter.dylib \
  ios/importer/*.m \
  -framework UIKit -framework Foundation -framework UniformTypeIdentifiers -framework CoreGraphics -lz \
  -o CdnImporter.dylib
codesign --force --sign - CdnImporter.dylib
```

## 3. 部署到设备（三步）

```bash
# ① 服务器改址（可选但常用）：把官方域名改写到自建服务器。它自带硬断言「ncmds/sizeofcmds 不变」，
#    所以必须在注入之前跑。
# 改址脚本不在本仓库：先用它把游戏服务器地址改到自建服务（它断言 ncmds/sizeofcmds 不变），再注入 —— 顺序不能反
#    产出的中间包下面写作 step1.ipa（未改址就直接用官方 IPA 也行，只是游戏会连官方服务器）

# ② 注入导入器：追加 LC_LOAD_DYLIB + 把 dylib 放进 Payload/<App>.app/Frameworks/
node ios/importer/tools/inject-dylib.mjs --ipa step1.ipa --dylib CdnImporter.dylib --out step2.ipa
#    加 --dry-run 可只做断言不落盘（推荐先干跑一次看 16 条断言）

# ③ 侧载：Sideloadly（Windows 可用）拖入 step2.ipa，用你自己的 Apple ID 重签并安装。
#    它会连带重签嵌套 dylib。免费账号签名 7 天到期，重签是原地覆盖安装，游戏数据容器保留，
#    已导入的 10.19GB 资源**不需要重做**。
```

注入器做了什么、保证了什么（`tools/inject-dylib.mjs`，纯 Node，Windows 可跑）：

- 定位主二进制（`Payload/<X>.app/<X>` **自动探测**，不要求任何 app 名 / bundle id；目录名与可执行名不同时
  读 `Info.plist` 的 `CFBundleExecutable` 兜底；IPA 里有多个候选才需要 `--app=<名>` 显式指定）。
- 在**命令区末尾**（`32 + sizeofcmds`）写入一条 `LC_LOAD_DYLIB`（`cmdsize` 8 字节对齐，34 字符 install name → 72 字节），
  `ncmds+1`、`sizeofcmds+72`；段与所有 section 的文件偏移/尺寸**一个都不动**。
- dylib 条目写入 `Payload/<App>.app/Frameworks/<install name 的基名>`（默认也就是 `CdnImporter.dylib`），mode `0755`，紧跟主二进制条目。
  **条目名跟 install name 对齐、不跟本地文件名对齐**：`--dylib` 传的是叫别的名字的文件也照样按 install name 命名，
  因为 dyld 是按 `LC_LOAD_DYLIB` 里的路径找库的（名字对不上，注入完的 IPA 一启动就 `Library not loaded`）；两者不一致时会打印一行提示。
- 落盘前 16 条断言（任一条失败就抛错、不写文件），关键几条：主二进制 `cryptid=0`、头部余量足够、
  **待写入的 72 字节原本全为 0**、文件长度不变、原有 load command 逐字节不变、所有 section 偏移不变、
  回读主二进制与 dylib 与内存一致、其余条目内容不变。报告写到 `<out>.build-report.json`。
- 幂等：对已注入过的 IPA 再跑一次不会重复写命令、不会重复加条目。

## 4. 在设备上使用

1. 先把 634 个归档准备好并送到设备可访问的位置（见第 5 节）。
2. 进游戏（导入器随进程加载，屏幕边缘会出现一个蓝色悬浮球「CDN」；拖动可换位置，位置记在 `NSUserDefaults`。
   默认贴右边；若检测到别的悬浮插件（见 4.1）则默认贴左边，并挂在**同层**）。
   **导过一次之后球就不自动出现了**：判据是 `CdnImporterBallShouldHide()` ——
   「**导入成功过且成果还在**」（`download/` 在、`info.json` 能解析、版本不早于计划目标 1.4.54）
   **或**「资源本来就完整」（`assetRecoveryInfo` 为空 + 4 个 `partial_downloaded*` 都不在）。
   关键点：游戏自己补下载时会留下 `partial_downloaded*`，而旧口径只看「资源是否完整」，
   于是球会在游戏下载期间冒回来；现在决定权只在「导入成功过」这个事实上，不再被一次下载翻转。
   想再导入：点面板 **「悬浮球(强制)」**（= `CdnImporterForceBall`），或删掉 `info.json`；
   导入成功后球会在关掉面板那一刻收起来，别误判成「注入失败」。
3. 点球打开面板 → **选文件夹**（推荐，一次授权整棵子树）或**选文件**。
   **每次选择都是「追加」**：iOS 的「文件」App 常常不给多选，所以可以一个一个加、也可以分几次把
   六个归档目录分别选进来，列表会累积（按路径自动去重，重复选同一个不会加两遍）。
   每加一项日志会给出体检结论：`✓ 计划内`（显示层/kind/字节数）、`⚠️ 字节数不符`、`？基名不在计划里`。
   加错了用 **撤销上次**（只回滚最近一批）或 **清空选择**。
   面板状态区会实时显示「按名字对上计划：N / 634（还缺 M 个 zip）」——**注意这只是按名字的快速体检，
   权威识别以预检为准**（tar 分卷的成员、改名包、整包 zip 都要预检时才解析）。
4. 点**预检**：只做索引与匹配，不动任何文件；会列出「识别到的归档数 / 缺失清单 / 目标目录现状 / 可用空间」。
   预检若报「缺失 M 个归档」，按缺的基名补齐后再预检，直到「识别 634 / 缺失 0」。
   预检**不做内容校验**（保持只读且快），日志会提醒「点『开始导入』时会先逐包比 sha256，全对才开始清目录解压」。
   面板另有 **内容校验(开/关)**（默认「开」：解压前把每个归档整包比一遍 sha256，见第 6 节）、
   **悬浮球(自动/强制)**（切到「强制」会清掉「导入成功」标记，让球一直留着方便再点「开始导入」）
   与 **导出日志**（三条腿：整份日志进剪贴板、写一份到 `<容器>/Documents/CdnImporter.log`、再弹分享面板，见第 7 节）。
5. 确认无误后点**开始导入**并保持游戏在前台（面板会自动禁用息屏）。进度条显示归档进度、已写文件数、
   压缩态已读字节与预估剩余时间；导入期间可**取消**（取消保留 partial 标记，游戏下次会自己走下载流）。
6. 完成后面板显示终态统计。若显示 `137820 个文件 / 10191161030 字节` 即与权威终态完全一致；
   随后**重启游戏**（本工具不 hook 客户端启动逻辑，重启后客户端读 `info.json` 判定资源已就绪）。
   导入成功会写下标记 `<App Support>/CdnImporter/imported.json`，关掉面板那一刻球就收起来，
   之后不再自动出现（游戏自己补下载也不会把它顶回来）；想再导入点面板 **「悬浮球(强制)」**。

> 输入列表只活在**本次游戏运行**里：游戏被杀掉/重启后要重新选（列表不落盘）。
> 好处是不会因为上一次选漏了而悄悄沿用旧列表。

### 4.1 与别的悬浮插件共存（同层规则）

同一个进程里可能同时挂着别的悬浮插件的覆盖窗口，
`windowLevel = UIWindowLevelStatusBar + 100`，球是右上角 52×52 的 Button，
`accessibilityLabel = @"SpLogin 服务器绑定"`）。两家各建一个全屏透明窗口时，
**等级高的一方会把自己的球压在对方球身上**，对方那颗球就点不动了（表现为「另一个插件没法用了」），
所以定成两条规则：

| 情况 | 我们怎么做 |
| --- | --- |
| 发现对方的悬浮层窗口（未 `hidden`、等级在 `UIWindowLevelNormal` 与 `UIWindowLevelAlert` 之间、窗口/根 VC/根视图类名含 `Overlay`/`SpLogin`/`Floating`/`Ball`/`Pass`） | **把球挂进对方的窗口**（真·同一图层），默认落在**左边**；与对方的球重叠时自动让到左侧、再不行让到对方下方；我们自己的窗口这时整体 `hidden`，不留多余的透明窗口 |
| 对方窗口不在（登录插件的出货配置是「进游戏后整套覆盖层停用」） | 才用我们自己的窗口，等级 `UIWindowLevelStatusBar + 90`（=1090），**仍低于**对方的悬浮层，任何时候都不抢它们的层 |

识别对方的球优先用 `accessibilityLabel = @"SpLogin 服务器绑定"`（现成、稳定的标志），认不到才退化成
「尺寸 36–88pt 的方形子视图」。看门狗每 2s 复查一次宿主，`UIWindowDidBecomeKeyNotification` /
`UIWindowDidBecomeVisibleNotification` / `UIWindowDidBecomeHiddenNotification` 也会立即复查，
所以两边的覆盖层来回起落都能在 2s 内切换宿主。日志里写清当前宿主：
`宿主=SpLoginPassView（同层，lvl=1100）` 或 `宿主=自己的窗口 lvl=1090`；重叠避让也会各写一行。

### 4.2 弹系统弹窗时给选择器让路（v1.9.1 修正）

系统弹窗（`UIDocumentPicker` 选文件 / 选文件夹、`UIActivityViewController` 分享面板）自建的窗口
等级在普通窗口（0）附近，而我们的悬浮层窗口是 1090，同层共存时面板还挂在登录插件的窗口里
（1100）—— 不降级的话，选择器界面会被面板**整个盖住、点不到也关不掉**。

`CdnImporterOverlay` 的 `-suspendForSystemModal` / `-resumeAfterSystemModal` 负责这件事：

- 降级的窗口 = 自己的覆盖窗口 + **球/面板此刻实际所在的宿主窗口**（`ball.superview.window`、
  `panel.view.superview.window`）—— 之前只降 `overlayWindow` 一块，同层共存时那块窗口是
  `hidden` 的，等于没降；
- 降级期间 `modalSuspended = YES`，`syncHostWindow` 不再把窗口层级抬回去 —— 之前选择器一出现
  就触发 `UIWindowDidBecomeKey`、看门狗每 2s 又调一次 `syncHostWindow`，刚降下去就被抬回 1090；
- 弹窗收起（选中 / 取消 / 失败）恢复原层级与交互；如果回调漏了，看门狗连续 ≈6s 看不到任何
  `presentedViewController` 会自动恢复；
- 弹窗宿主 `cdn_presenter` 排除所有等级 > `UIWindowLevelNormal` 的窗口（别的悬浮层也不选）。

日志：`[overlay] 给系统弹窗让路：1 块窗口降级（SpLoginPassView所属窗口 1100.0→-1.0）`、
`[overlay] 系统弹窗结束，悬浮层恢复：…`、`[panel] 请求悬浮层给系统弹窗让路`。

自己的提示框（「开始导入？」「导入完成」「导入未完成」）同样算系统弹窗：确认 / 知道 / 好
三个按钮的 handler 里立刻恢复悬浮层（以前 handler 是 nil，要等看门狗 ≈6s 才恢复）。

### 4.3 覆盖窗口必须让出触摸（v1.9.1 修正：导入完退出面板后整屏点不动）

只在根视图 `CdnImporterPassthroughView` 上做穿透**不够**：`UIWindow.hitTest:withEvent:` 在所有子视图
都不认领触摸时会**返回窗口自己**，UIKit 于是把触摸算给这块透明覆盖窗口（1090 层），下面的游戏
一个事件都收不到。真机表现就是「导入完成、球被收起、退出导入面板之后，整个游戏点不动」——
那时屏幕上只剩一块没有内容的空窗口压在游戏上面（用户报的「层太高了」就是它）。

两道保险（`CdnImporterOverlay.m`）：

1. `CdnImporterOverlayWindow : UIWindow`（`buildWindowWithScene` 建的就是它）：
   - `hitTest:withEvent:` —— `[super hitTest:]` 返回窗口自身时返回 `nil`，触摸继续交给下层窗口；
   - `canBecomeKeyWindow` 返回 `NO` —— 不抢游戏的 key 窗口（key 来回变会惊动游戏 / AIR）。
2. `-updateOwnWindowVisibility` —— 球没显示、面板也没开（或者同层共存、球挂在登录插件窗口里）
   时把整块覆盖窗口 `hidden` 掉；球回来 / 面板打开时立刻重新显示。调用点：`syncHostWindow`、
   `setBallVisible:`、`showPanel`、`hidePanel`，看门狗每 2s 再兜一次。
   日志（只在状态翻转时写）：`[overlay] 覆盖窗口收起（同层=否 球=隐藏 面板=关闭）` /
   `[overlay] 覆盖窗口显示（同层=否 球=显示 面板=打开）`。

## 5. 怎么把资源送到设备

| 途径 | 做法 | 备注 |
| --- | --- | --- |
| SMB / NAS（推荐） | 文件 App → 连接服务器 → 挂载共享，把 CDN 归档目录共享出去 | 归档原地读取，容器只占解压后的 10.19GB |
| iCloud Drive | 把归档拖进 iCloud Drive（需 10.7GB 云空间，或只拷一部分） | 逐卷传输，可分批导入 |
| On My iPhone | 用「文件」App 从电脑拷进设备本地 | 设备本地要腾出 10.7GB + 10.19GB |
| tar 分卷 | `node ios/importer/tools/build-tar.mjs --cdn <你的 cdn 目录> --out ./cdn-tar --volume-bytes 2000000000` | 把 634 个 zip 打成分卷 tar，传输时只需几个文件；导入器支持 `.tar` 与 `.tar.part.NN` |
| 整包 zip | 把若干归档再套一层 zip | 导入器会把内层 zip 当输入（stored 直接取窗口，deflate 先物化到临时文件） |

导入器按**基名**认领归档，所以归档放在哪个子目录、外层包了几层都不影响；
基名不命中时会尝试「按字节数唯一命中」的兜底认领，并在日志里记明。
因为选择是追加式的，**六个归档目录可以分六次「选文件夹」加进来**（或把 CDN 目录
整个共享出来一次选完），不必强求一次选中所有归档。

若手上已有 Android 的 `cn-cdn.tar.part.00…05`（约 10.88GB，677 个归档），它包含 common + medium 层，
可覆盖本计划的 619/634 个归档；另有 iOS 的 `ios-cdn.tar.part.00…05`（约 10.75GB）覆盖全部 634 个。
缺的归档必须补齐后重新预检：导入器是**严格模式**（缺任一归档就不动目标目录、不写 `info.json`，
错误码 `MissingArchives`），面板上没有「允许缺包继续」开关（`CdnImportEngine.allowMissingArchives`
默认 `NO` 且未暴露到 UI）。

## 6. 失败与校验

- **空间预检**：要求可用空间 ≥ `10,191,161,030 + 1GB`，不足直接拒绝，不动任何文件。
- **缺归档**：默认严格模式 —— 有任一归档未识别就不动目标目录，只报出缺失清单（错误码 `MissingArchives`，
  `NSError.userInfo` 里带最多 50 条明细）。可在面板上改用「允许缺包继续」。
- **顺序覆盖**：始终按计划顺序解压（不是按用户选择顺序），保证「后覆盖先」的语义正确。
- **覆盖统计**：内部按「相对路径 → 已写字节」记账，覆盖同名文件时用 `新 - 旧` 修正终态总量，
  因此 `totalsMatch` 能真实反映终态是否等于权威值。
- **条目级校验**：每个条目解压时逐块累计 CRC32，与 zip 中央目录比对；不符即中止且**不写 `info.json`**。
- **内容校验**（面板「内容校验(开/关)」；键 `CdnImporterVerifyContent`，没设过时回退历史键
  `CdnImporterDeepVerify`，两个都没设 ⇒ **默认开**）：**在解压之前**把整个归档文件的 sha256（base64）
  与计划表逐个比对，所以阶段顺序是「索引输入 → 缺包检查 → 校验内容 → 解压导入 → 收尾」
  （进度条阶段名多了「校验内容」，`CdnImportStageVerifying`）。任何一包对不上就中止，**不写 `info.json`、
  一个字节都不动目标目录**：日志形如
  `内容校验失败：N 个归档与计划对不上（已核对 M 个，用时 X 分钟）——这套数据不是 1.4.54 的 iOS 套装，未写 info.json、未动目标目录`，
  明细最多点名 10 个归档（`xxx.zip：sha256 不符（计划 abcd… 实际 efgh…，来源 …）`）；
  全对时写 `内容校验通过：634/634 个归档 sha256 与计划一致（用时 X 分钟，内存 …）`。
  关掉能省一遍全量读取（约一半时间），代价是「名字对、字节数对、内容不对」要等到解压之后才发现
  （解压阶段仍有归档字节数与逐条目 CRC32 校验）。预检（`dryRun`）**不做**内容校验，保持只读且快。
- **zip-slip 防护**：条目名净化，拒绝绝对路径、`..`、`:`，写盘路径必须落在 `<dummy>/download/` 之内。
- **半成品清理**：解压失败会删掉失败条目的半成品文件；成功的归档则保留（可断点重来）。

## 7. 日志与排查

- 日志文件：`<容器>/Library/Application Support/CdnImporter/CdnImporter.log`（同一份内容也走 `NSLog`，
  可用 `idevicesyslog` 或 Xcode 看）。超过 4MB 轮转为 `.log.1`。
- 面板右侧就是实时日志。点**导出日志**会同时做三件事，任何一条成功都能把日志拿出来：
  ① 整份日志写进**剪贴板**（最后 512KB）——在游戏的聊天/公告等任意输入框长按「粘贴」即可发出来（最稳）；
  ② 复制一份到 `<容器>/Documents/CdnImporter.log`（固定落点，日志里会打印完整路径）；
  ③ 弹系统**分享面板**（AirDrop 到 Mac / 存进「文件」App），由当前最上层窗口的 rootViewController 弹出。
  分享面板拿不到窗口时日志里会写「没有可用的窗口来弹分享面板」，此时用 ① 或 ②。
- 常见问题：
  - 「没识别到任何归档」：确认选的是**文件夹**（不要选到只有外层压缩包的父目录）或直接选 zip/tar 文件；
    若归档被重命名过，看日志里是否有「按字节数认领」记录。
  - 加了几项后状态区显示「还缺 M 个 zip」：正常（追加式选择就是一个个加），继续加到 634 或直接预检；
    tar 分卷不参与这个按名字的计数，会统一显示「tar N 项」。
  - 「这一批全是已加过的」：同一路径重复选会被去重忽略（不会出错）；想重选就先「撤销上次」或「清空选择」。
  - 「识别到的归档数少于 634」：预检里会列出缺失基名，补齐后重新预检。
  - 导入中断后游戏开始下载：说明 partial 标记还在（取消是合法的），删掉 4 个 partial 或重新完成一次导入。
  - 悬浮球不出现：确认 dylib 注入成功（`otool -l worldflipper | grep -A2 LC_LOAD_DYLIB` 应能看到
    `@executable_path/Frameworks/CdnImporter.dylib`）且已被重签。**先排除「已经导入过所以收起来了」**
    （日志是 `[overlay] 收起悬浮球：已导入过（…），不再自动出现；想再导入点面板「悬浮球(强制)」`，
    面板状态区另有一行 `悬浮球：…`）；此时点面板「悬浮球(强制)」，或删掉 `info.json` 即可找回。
  - 「失败：无法读取磁盘可用空间（…）」：这条报错在 v1.3 已修 —— 「清空目标目录」会把目录本身删掉，
    而 `attributesOfFileSystemForPath:` 对不存在的路径会直接报错，所以现在先重建目录再检查，并且检查前
    会向上找最近的已存在目录（日志里会写「注意：… 不存在，按最近的已存在目录统计可用空间：…」）。
  - 两个悬浮球里只有一个点得动 / 登录插件的球被压住：见 4.1。日志里搜 `宿主=` 与 `重叠`，
    若一直写「自己的窗口」说明没认出对方的悬浮层（对方窗口可能还没建：等 2s 看门狗复查，或看它的日志）。
  - 「读 … 失败(off=…): Bad address」（v1.4 已修）：`EFAULT` 是两种原因的同一张面孔 ——
    ① 解压长循环里攒下的 autoreleased 分块把内存顶到上限，缓冲区根本没拿到（`dataWithLength:` 返回 nil 时
    `mutableBytes` 就是 NULL，把 NULL 交给 `pread` 就是「Bad address」）；② 分卷放在「文件」App 的
    iCloud / File Provider 位置，本地副本被系统回收后，长时间开着的 fd 读不到内容。
    v1.4 的对策：逐条目 `@autoreleasepool`（分配失败会如实报「内存不足：…」）、遇到 `EFAULT/EIO/ESTALE`
    按路径重开文件重试 3 次（日志里会写「按路径重开文件后重试」）。
    为躲开②：**别把分卷放在 iCloud Drive**，复制到「我的 iPhone」本地目录（或直接用 SMB 连电脑），
    并尽量把 6 卷的选择、预检、导入放在同一次前台运行里做完。
  - 判断内存是不是瓶颈：每条归档收尾那行日志末尾有「内存 X」（`phys_footprint`，就是 jetsam 的判据）。
    正常情况它应该一路平稳；若在导入过程中持续爬升到几百 MB 以上，说明还有没排空的自动释放对象。

## 8. 自检与测试

```bash
node ios/importer/tools/lint-objc.mjs --stats      # ObjC 静态自检（括号/@interface↔@end 配对/声明↔实现）
node ios/importer/tools/verify-plan.mjs --sha256   # 计划 vs 本地 CDN 全量核对（缺失/字节数/sha256/实体表对账）
node ios/importer/tools/verify-plan.mjs --emit     # 重新生成 CdnImportPlan.generated.{h,m} 与 wanted-archives-ios.txt
node tools/run-tests.cjs                            # 5 个测试文件（ZIP 护栏 / 计划一致性 / 静态自检 / 注入器 / 行为守卫）
```

`verify-plan.mjs` 支持 `--cdn <归档目录>` / `--snapshot <path 快照>` / `--entities <csv>`；
对着本地 CDN 目录核对的结果：缺失 0 / 字节数不符 0 / sha256 不符 0 / 实体表对账 0 差异。
**改了 `tools/plan-lib.mjs` 之后必须重跑 `--emit`**，否则生成表与工具会漂移（`ios_importer_plan.test.cjs` 会拦住）。

## 9. 已知限制

- 不 hook 客户端原生/AS3 的下载流程（`AssetDownloadAne`、`GlobalLoading`）：本工具只负责「把文件铺好 + 写
  `info.json` + 清 partial」，导入完成后需要**重启游戏**让客户端重新判定。
- 导入必须前台执行（10.19GB 写入，后台会被系统挂起）。
- 免费开发者账号 7 天重签一次；重签不丢数据。
- 目标目录名 `dummy` 是从 Android 参考实现与主项目的客户端消费流程文档得到的；**这个子目录是客户端开始联网
  下载资源时才创建的**，所以游戏还没跑过资源下载的手机上它不存在。导入器按下面的顺序探测（进程内只解析一次）：
  ① 某子目录含 `info.json` 或 `download/`（客户端正在用它）→ 采用并记日志；
  ② 某子目录含 `partial_downloaded*`（已开始下载、还没解压）→ 采用；
  ③ `asset_download` 下只有一个子目录（游戏建过，哪怕还空着）→ 采用；
  ④ 以上都没有 → 回退 `dummy`，并在面板把该行标成「**[推断]**」（①②③ 标「[已确证]」）。
  要消除这最后一点不确定性：**先让游戏跑一次资源检查/下载（几秒即可，让它把目录建出来）再导入**。
- **不要求 bundle id / app id**（v1.5）：`Local Store` 上层的目录名，在 iOS 上既可能是 Info.plist 的
  `CFBundleIdentifier`，也可能是 SWF 描述符里的 AIR app id —— 重签名换个 bundle id 之后两者就可能不一致。
  所以导入器不认包名，按**磁盘证据**选：候选 = bundle id 目录 + `Application Support` 下所有目录，
  打分（有 `asset/asset_download` +8、有 `asset` +2、目录存在 +1、bundle id 相符 +1）取最高分；
  一个都没有（游戏还没跑过）才按 bundle id 预置目录并创建。面板与日志会打印这一行，例如
  `Local Store：com.leiting.wf（与 bundle id 一致）`、
  `Local Store：com.leiting.wf（bundle id 是 com.foo.bar，但游戏把资产写在这个目录）`。
  要手工指定就设 `NSUserDefaults` 键 `CdnImporterStorageRoot`（绝对路径）。
  自检里也有规则盯着这件事：把包名写死进 `Application Support` 路径、或用 `stringByAppendingPathComponent:@"com.x.y"`
  这种写法，`lint-objc.mjs` 直接报错。
- 越狱机不需要本线（越狱线的 MobileSubstrate 注入不在本仓库）。
- 输入列表（追加式选择的结果）只存在于**本次进程内**，不落盘：游戏重启后要重新选。面板在选每一项时就会
  `startAccessingSecurityScopedResource` 并在「撤销上次 / 清空选择」时归还，所以分多批加进来的目录在
  预检与导入时都还能读；但也正因为如此，**不要在多批选择之间杀掉游戏**。
- 「同层共存」（4.1）靠两条约定认对方：窗口等级落在 `UIWindowLevelNormal` 与 `UIWindowLevelAlert` 之间，
  且窗口/根 VC/根视图类名含 `Overlay`/`SpLogin`/`Floating`/`Ball`/`Pass`。以后若有第三个悬浮插件既不用
  这些命名、又把等级压到 `StatusBar + 90` 以下，我们不会识别它（但也不会抢它的层：我们自己的窗口只在
  等级更低的对方不存在时才显示，且只到 1090）。
- 导入成功过就**不再自动显示悬浮球**（用户要求：资源齐了就别再挡着屏幕）。复查时机：装好窗口时、
  看门狗每 ≈30s、App 回到前台、以及关面板时；判据只看 `imported.json` + `info.json` + 4 个 partial 的
  存在性，不扫 137,820 个文件（那是 10GB 级 IO，不能每 30s 做一次）。所以要「强行再导一次」只有两个办法：
  点面板 **「悬浮球(强制)」**（= `NSUserDefaults` 的 `CdnImporterForceBall`），或删掉 `info.json`。
- 为什么不再拿「资源是否完整」当判据：游戏自己补下载额外资源时必然留下 `partial_downloaded*`，
  旧口径据此判定「不完整」，球就会在游戏下载期间冒回来；现在只有「导入成功过且成果还在」这个事实
  能让球收起来，一次下载翻不动它。
- 长循环的内存纪律（v1.4）：解压是唯一的长循环（十几万条目 × 256KB 读取），每个条目都套
  `@autoreleasepool`；`CdnSHA256Base64OfSource`（内容校验读 10.7GB）按 1MB 分块排空。自检里有规则
  盯着这件事（`lint-objc.mjs`：调用 `extractEntry:` 却不含 `@autoreleasepool` 直接报错），
  防止以后改动时把池弄丢。
- 输入源的读取容错（v1.4）：`CdnFileSource` 遇到 `EFAULT/EIO/ESTALE` 会按路径重开文件重试 3 次
  （每次间隔 300ms，给 File Provider 把内容放回来的时间），仍然失败就带着「Bad address」的提示中止。
  中止时不写 `info.json`、保留 4 个 partial（客户端照旧认为资源没下完），已解开的文件留在原地等下次覆盖。
- tar 分卷必须**六个卷都在同一次运行里选进来**（`CdnConcatSource` 按 `.part.NN` 番号拼流）；
  分卷放在 iCloud Drive 上有被系统回收本地副本的风险，本机目录 / SMB 更稳。

## 10. 文件清单

| 文件 | 作用 |
| --- | --- |
| `CdnImporterConfig.{h,m}` | 构建期宏、NSUserDefaults 键、错误与错误码、日志、路径解析、JSON 读写、条目名净化、资源完整度判断 |
| `CdnArchiveSource.{h,m}` | 随机访问抽象（文件 / 内存 / 多源拼接 / 子窗口）+ 定长读 + sha256(base64) |
| `CdnZipArchive.{h,m}` | zip 中央目录解析（含 ZIP64）、流式 inflate + CRC32、条目物化 |
| `CdnTarIndex.{h,m}` | tar / tar 分卷成员索引（只读头，不解压；支持 GNU 长名与 pax） |
| `CdnImportPlan.{h,m}` + `CdnImportPlan.generated.{h,m}` | 634 条计划表（编译进 dylib）、按基名/字节数检索、权威终态常量 |
| `CdnArchiveIndex.{h,m}` | 把用户选择的输入识别成「计划基名 → 归档句柄」（散装 zip / tar 成员 / 整包 zip 成员） |
| `CdnImportEngine.{h,m}` | 四阶段导入：索引 → 缺包检查 → 按计划顺序解压 → 写 `info.json` + 清 partial |
| `CdnImporterOverlay.{h,m}` | 穿透式覆盖窗口 + 可拖动悬浮球 + 保活看门狗 + 与别的悬浮插件同层共存（4.1）+ 资源完整时自动收球 |
| `CdnImporterPanelViewController.{h,m}` | 面板 UI：选文件夹/选文件（追加式，带去重与撤销/清空）/预检/开始/取消/关闭/内容校验开关/悬浮球(自动·强制)/导出日志（三条腿） |
| `CdnImporterEntry.m` | `__attribute__((constructor))` 入口（非越狱线没有 MobileSubstrate 的 `%ctor`） |
| `tools/verify-plan.mjs` + `tools/plan-lib.mjs` | 计划推导/核对/生成（Node，跨平台） |
| `tools/inject-dylib.mjs` | 非越狱注入器（LC_LOAD_DYLIB + dylib 入 bundle，16 条断言） |
| `tools/build-wsl.sh` | 在 WSL + theos 里编译 dylib（一条命令出件，见 §2.1） |
| `tools/ipa_tools.py` | IPA 工具：改 Info.plist 键、核对注入结果（条目/CRC/LC_LOAD_DYLIB/内嵌 dylib 哈希） |
| `tools/make-mini-ipa.mjs` | 合成迷你 IPA（CI 冒烟与测试用，不依赖官方包） |
| `tools/build-tar.mjs` | 把归档打成分卷 tar（便于传输），自带回读校验 |
| `tools/lint-objc.mjs` | ObjC 静态自检 |
| `tools/lib/zip-ipa.mjs` + `tools/lib/ios-macho.mjs` | ZIP 与 Mach-O 的最小实现（被注入器与迷你 IPA 生成器 import，本仓库自带，不依赖其它工程） |
| `assets/wanted-archives-ios.txt` | 634 行计划清单（人读用；设备侧读的是编译进 dylib 的 C 表） |
