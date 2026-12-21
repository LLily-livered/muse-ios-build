# Muse Gecko Spike — 叠号 iOS 换 Gecko 内核最小验证

目标：验证叠号 App（Tauri，iOS 16.2 + TrollStore）打开 Muse 账号页时
用 GeckoSession 渲染 muse.ai（不再 WKWebView 黑屏），且两账号
contextId 隔离、杀进程重启保持。

## 结构
- `app/` 叠号定制源码副本（无锁、自建同步默认
  https://diehao-sync-server.lip965098291.workers.dev、显示名 Muse），
  仅 iOS 插件有改动，Rust 核心/前端未动。
- `app/src-tauri/plugins/account-session/ios/Sources/GeckoView/`
  Reynard 的 GeckoView Swift 层（58 文件）+ ExtensionBridge +
  TSUtils（Utils.m 改名），编进插件同一模块。
- `.../Sources/GeckoAccountViewController.swift` 最小 Gecko 账号页
  （打开/返回/刷新/标题，contextId=账号 UUID）。
- `.../Sources/GeckoBootstrap.swift` 沙盒扩展 env + ts_ptrace_jit
  子进程 JIT attach，插件 load 时启动。
- `gecko/` Helper 源码、JIT、entitlements（参考/打包用）。
- `ci/build-spike.sh` + `.github/workflows/gecko-spike.yml` CI。

## 已做改动（相对 maam-muse-v094）
1. `GeckoSession` 新增 `contextId` 参数，透传
   `sessionContextId`（原写死 nil）。
2. 协调器抽象 `AccountSessionControlling` 协议，WK/Gecko 两 VC 共用。
3. `openAccountSession` 改走 `GeckoAccountViewController`；
   冷启动 profile 存在性检查对 Gecko 分区不适用，已旁路。
4. `Package.swift` 增加 Gecko 头文件/链接设置，引擎 dist 由 CI
   软链到 `Sources/gecko-dist`。
5. 未实现（spike 明确 stub/保留旧路）：Cookie 导出导入、JS 桥/
   身份额度探测、下载、弹窗、每号代理。旧 WK VC 代码保留未删。

## 此前 CI 失败（exit 101）诊断
日志未取，以下为对照官方 workflow 的差异推断，按可能性排序：
1. 官方 iOS job 装 `xcodegen libimobiledevice cocoapods`，我们只装
   了 xcodegen；`tauri ios init` 依赖 CocoaPods，缺失会在 Rust
   build.rs / Tauri 构建阶段以 101 退出。
2. 官方用 actions v6/v7 + rust-cache，我们无缓存但不应致命。
3. 我们自加的 app_lock/lib.rs iOS 改动未经 iOS 目标编译验证，
   也可能是 Rust 编译错误（101 是 cargo 典型退出码）。
4. mobile-sing-box 的 Go 构建在 build.rs 里跑，Go 版本已对齐
   1.25.x，可能性较低。
新 CI 已对齐官方依赖并保存 build-ios.log artifact，先编本体
再合并引擎，失败可定位到阶段。

## 构建（CI，勿本地跑 iOS 部分）
前置：把 spike 推到 GitHub 仓库，并把已知可用的
`Reynard-TrollStore.tipa` 放到仓库 `engine/` 下（108MB，
可能需要 Git LFS 或 release asset；它提供预编译
Helper.appex 与 GeckoView.framework 二进制，Helper 进程链接它）。
然后手动触发 workflow `Muse Gecko Spike`。
预计时长：Gecko 引擎冷编 60–120 分钟（sccache 命中后大幅缩短），
叠号本体 10–20 分钟，合并签名数分钟。产物
`Muse-gecko-spike.tipa`（约 130–160MB）。

本地已验证：前端 `npm ci && npm run build` 通过；shell/yaml
语法通过；Swift 仅静态检查（本机无 swiftc，未编译）。

## 真机验证清单（iOS 16.2 + 巨魔）
1. 巨魔安装 tipa，打开 App 应进叠号账号列表（无软件锁）。
2. 打开账号 A（未绑代理或先解绑），muse.ai 应正常渲染、
   可登录（对比 WK 版黑屏）。
3. 返回，切账号 B，应是未登录/另一账号，登录 B。
4. 切回 A，仍是 A 的登录态（隔离）。
5. 划掉 App 重开，A/B 各自保持登录（持久化）。
6. 记录：页面是否黑屏、登录跳转/验证码是否正常、键盘/输入、
   崩溃与否、内存发热。截图回传。

## 风险与未完成项（按严重度）
1. **运行时主进程归属**：Gecko `MainProcessInit` 期望自己调
   `UIApplicationMain(AppShellDelegate)`，Tauri 也拥有 UIKit
   生命周期。spike 当前在插件 load 时只做 bootstrap，未调
   GeckoRuntime.main；若 session 打开时引擎未初始化会失败。
   CI 脚本会 dump 生成的 main.swift/Info.plist 供下一步把
   入口改成 Gecko 拥有 main、Tauri scene delegate 接管界面。
   这是第一真机卡点预期。
2. Helper.appex/GeckoView.framework 用预编译二进制，bundle id
   已改 com.ldjx.accountmanager.Helper 并 ldid 重签；子进程
   XPC 握手是否认新 id 待验。
3. contextId 分区在 iOS 移植引擎上是否真隔离/落盘，本地无
   引擎源码可证，只能真机验（本 spike 目的）。
4. Cookie 同步、JS 桥、代理、下载/弹窗未做，验证通过后再排。
5. 包体积 ~150MB，每次 CI 迭代以小时计。

## 2026-12-20 三次 CI 失败修复
- 根因判断：workflow job 级 `IPHONEOS_DEPLOYMENT_TARGET=16.0`（官方
  workflow 无此 env）+ build-spike.sh 在引擎阶段 export，污染 Mozilla
  host 工具编译/链接，host_nsinstall 未定义 libc 符号。三次运行
  （macos-15/26、env CC/LD 有无）同错，与此一致。
- 默认改走预编译引擎：CI 下载 Reynard tipa，bin 取 Frameworks 的
  XUL/dylibs + GeckoView.framework/Frameworks 资源，头文件从 firefox
  子模块复制（widget/uikit/GeckoViewSwiftSupport.h、
  toolkit/xre/IOSBootstrap.h、xpcom/base/nsError.h），
  mozilla-config.h 只生成 MOZILLA_VERSION。checkout 改 muse-fix 分支，
  不再拉 idevice 子模块，去掉 rust-cache/sccache。
- 冷编保留：BUILD_GECKO_FROM_SOURCE=1，且 env -u
  IPHONEOS_DEPLOYMENT_TARGET 后再编。

## 2026-12-21 选账号页闪退修复（#11 后）
- 实证：#11 能进界面，点+选 Muse 闪退，栈为 XUL
  GeckoViewOpenWindow ← bindSessionSpec ← viewDidLoad，空指针。
  根因：spike 从未调用 GeckoRuntime.main（MainProcessInit ->
  XRE_main），引擎主进程未初始化就开窗。Reynard 在 main.swift
  先 bootstrap 再 GeckoRuntime.main，XRE_main 内 nsAppShell::Run
  调 UIApplicationMain(AppShellDelegate)；tao 则断言
  UIApplication 不存在后调 UIApplicationMain(AppDelegate)，
  两边都不能排第二。
- 修复：CI 覆盖生成的 main.mm，先装 GOT hook 再走
  spike_gecko_main（Gecko 先初始化，同 Reynard 顺序）。hook
  改写 XUL 数据段中 UIApplicationMain 的 GOT 槽；nsAppShell::Run
  调到它时转交 Tauri start_app 做唯一一次真实
  UIApplicationMain，并把 UIKit 生命周期通知转发给手动创建的
  AppShellDelegate。hook 装不上则回退旧入口，账号页因
  runtime-not-ready 拒绝打开而不再闪退。
- spike-diag.log 新增标记：main enter / gecko-main-hook * /
  gecko-main * / runtime-ready / plugin-load / open-account /
  account-vc viewDidLoad / bind-session *。

## 2026-12-21 选 Muse 崩溃修复（#12 后）
- 实证：#12 引擎初始化过（spike-diag.log runtime-ready、
  bind-session runtime-ready open-window），随后 EXC_BREAKPOINT/
  SIGTRAP，栈 _assertionFailure <- GeckoSession.open <-
  bindSessionSpec <- viewDidLoad。open() 两处 fatalError 中，
  新建 session 不可能 already-open，崩的是
  window?.view() 为 nil 一处。
- 根因：spike 把账号 UUID 原样（带连字符）作 sessionContextId
  传入；引擎 GeckoViewNavigation.sys.mjs 只接受
  /^gvctx(-)?([a-f0-9]+)$/，否则抛
  "sessionContextId has illegal format"，geckoview.xhtml
  模块初始化中断、原生窗口未建成，view() 为 nil。
  Reynard 原 app 传 nil，故不触发；这是 spike 与 Reynard
  GeckoSession 的唯一实质差异。
- 修复：GeckoSession init 统一把 contextId 规范化为
  gvctx + 小写 hex（去掉连字符等非 hex 字符），分区隔离
  语义不变。open() 前后加 spike-diag.log 标记区分两处
  fatalError：gecko-session open enter / calling
  GeckoViewOpenWindow / window-returned window= view= /
  fatal already-open / fatal window-has-no-view / open done。

## 2026-12-21 点创建闪退修复（#13 后）
- 实证：#13 spike-diag.log 到 gecko-session open
  window-returned window=present view=present（首次 open 成功），
  用户点创建后闪退、日志无后续；崩溃日志
  AccountManager-2026-12-21-104750_3_2pec.ips 为
  EXC_BREAKPOINT/SIGTRAP Swift 断言，主线程
  _assertionFailure ← GeckoSession.open(windowId:) ←
  GeckoAccountViewController.bindSessionSpec ← viewDidLoad ←
  present ← AccountSessionPlugin.openAccountSession。
- 代码核对更正推断：bindSessionSpec 每次都新建 GeckoSession 并
  close() 旧的，同一 session 实例二次 open 不可能；崩的是创建
  流程再次 present 账号页时，对同一 sessionContextId 开第二个
  引擎窗口（首个仍 open 或仍在 closing），命中 open() 的
  fatalError（already-open / window-has-no-view 二选一）。
- 修复：① GeckoAccountViewController 按账号 UUID 缓存 warm
  session，二次 bind/present 直接复用已 open 的 session 与
  engineView，不再 close()/open()；切账号只摘 view、session
  保温，切回同样复用；同账号同入口复用不重载页面。
  ② GeckoSession.open 改幂等：已 open 直接复用返回，window
  无 view 返回 false 不再 fatalError，bind 失败走
  emitSessionFailed。③ openAccountSession 已有 VC 时复用
  （在屏 re-bind、已 dismiss 重新 present 同一实例），不再叠
  第二个账号页。④ spike-diag.log 加 bind 计数与标记：
  bind-session #n enter/reuse-open-session/first-open/
  reuse-no-reload、open-account existing/rebind/represent/
  present-new，区分首次/二次 bind。

## 2026-12-21 同一断言第三次闪退根因更正（#15 后，#16 修复）
- 实证：#15 日志 AccountManager-2026-12-21-121448_8_dvft.ips，
  EXC_BREAKPOINT _assertionFailure ← GeckoSession.open
  (symbolLocation 3900) ← bindSessionSpec ← viewDidLoad；
  spike-diag.log 停在 bind-session #1 first-open、
  window-returned window=present view=present 后无后续。
  即首次 bind、open 已拿到 engineView 后崩，与二次 open /
  gvctx 格式无关（前两轮推断更正：那两处改动保留无害，但
  不是这三次的崩点；#12/#13/#15 同一 trap 点）。
- 真根因：open() 本体已无 fatalError；其最后一行
  autofillHandler.attach(to: engineView) 被内联进 open，
  attach 在 engineView 不响应 setAutofillDelegate: 时
  fatalError("Unimplemented")。预编译 tipa 引擎的
  engineView 无此 selector（Swift 层比引擎新），故每次
  首次打开必崩，日志恰停在 window-returned 之后、
  open done 之前。
- 修复：autofill 四处（attach/detach/setInputDelegate/
  activatePasswordInputForAutofill）fatalError 改写
  spike-diag.log 区分标记后安全返回（autofill-attach/
  detach/discard-input/activate unsupported-selector
  skipped，attach 另记 viewClass）；open 加
  autofill-attach enter/returned 标记。顺带消除同签名
  trap：modules 字典 uniqueKeysWithValues 改
  uniquingKeysWith、NavigationDelegate assertionFailure
  改日志返回、GeckoView 重复 assign 改 reparent。
  CI 包校验新增 b'autofill-attach' 标记。
- 预期真机日志：bind-session #1 … window-returned
  present/present → open autofill-attach enter →
  autofill-attach unsupported-selector skipped →
  autofill-attach returned → open done → window-ready →
  load。自动填充不可用（spike 不需要），页面应正常打开。

## 2026-12-21 账号页转圈不加载修复（#16 后，#17）
- 实证：#16 不闪退，spike-diag.log 到 bind-session #1 load
  reused=false 后无后续；代理开着、刷新无效、黑屏转圈，
  返回/刷新按钮点不动。
- 对比 Reynard 原 app 三处实质差异（GeckoView Swift 层本身
  与原版基本一致，load 参数/模块注册无差异）：
  1. 从未 setActive/setFocused。geckoview.js 的 browser 是
     manualactiveness=true，Reynard SessionManager.activate()
     对选中 tab 必调 setActive(true)+setFocused(true)；
     spike session 一直 inactive，load 不推进、不绘制、无
     delegate 回调。
  2. 子进程 JIT 只 spawn ts_ptrace_jit、从未回报。Reynard
     JITController 对每个子进程必调 ReportJITStatusForChild
     （tab 在 ptrace attach 完成后报 true、其余报 false），
     引擎子进程等该回报（XUL 内 sChildJITPipeWriters）；
     spike 不回报，tab 子进程可能卡在跑 JS 之前。
  3. bind 在 viewDidLoad（未上屏、bounds 为零）就 load，且
     直接加 engineView；Reynard 用 GeckoView 包装、tab 已
     显示并 activate 后才 load。刷新走 reload，未开始加载
     的页面 reload 是 no-op，故刷新无效。
- 修复：改 GeckoView 包装嵌入、header 置顶；load 延到
  viewDidAppear（真实尺寸）并先 setActive/setFocused，
  viewWillDisappear/close 时 deactivate；刷新在未
  onPageStart 时重发 entry load；bootstrap 对所有子进程
  回报 JIT 状态（tab 等 helper waitpid 干净退出后报 true）。
- 新增标记：account-vc viewDidAppear/set-active/back/reload
  tapped、load-uri dispatch、gecko-session load/setActive
  dispatcher 状态、dispatcher attach/activate、child-process
  started、jit-attach/jit-status、navigation
  onLocationChange/onLoadError/onCanGoBack、progress
  onPageStart/onProgressChange/onPageStop、content
  onTitleChange/onCrash/onKill。CI 包校验加 b'load-uri'、
  b'jit-status'。
- 仍与 Reynard 不同（未改）：只注册 content/progress/
  navigation 三个 delegate，其余模块（prompt/permission/
  history 等）保持 disabled；若 #17 仍不加载，看日志停在
  dispatcher activate / child-process / onPageStart 哪一步
  再定。

## 2026-12-21 load deferred 未触发修复（#17 后，#18）
- 实证：#17 spike-diag.log 到 bind-session #1 load deferred
  until viewDidAppear 后无后续，viewDidAppear 未触发，load
  没发出，页面仍转圈。present 为 animated:true fullScreen；
  动画转场在 Tauri/Gecko 主进程下疑似不完成，同时解释
  viewDidAppear 不触发与返回/刷新按钮点不动（转场期 UIKit
  禁用交互）。
- 修复：present/dismiss 改 animated:false（新开与 re-present
  均 fullScreen，present 完成回调记 inWindow/presenting）；
  load 不再只依赖 viewDidAppear：viewWillAppear、下一
  runloop、0.4s、1.2s 兜底多路 flushPendingLoad，只发一次，
  bounds 为零时先按屏幕尺寸 layout；load-uri 记 trigger。
- 按钮：#17 已含 header 置顶与刷新重发 load；本轮补 header/
  按钮显式 isUserInteractionEnabled、44pt 高点击区、标题与
  spinner 不拦截触摸。
- 冷启动：#17 未含完整修复（移动端 startup candidate 已为
  None，但启动门控 last 非 Muse 时仍 switch_account 自动
  开账号页）；本轮去掉该自动 switch，只 select_provider，
  冷启动回账号列表，用户点账号才打开。不清登录数据。
- 新增标记：load-fallback、present-no-animation、account-vc
  viewWillAppear、open-account present/present-done；
  CI 包校验加 b'load-fallback'、b'present-no-animation'。
- 预期真机日志：present-no-animation → present-done
  inWindow=true → viewWillAppear → load-fallback flush
  trigger=viewWillAppear（或 next-runloop）→ load-uri →
  progress onPageStart。

## 2026-12-21 load 无回调/按钮无效深挖修复（#18 后，#19）
- 实证：#18 load-uri host=muse.ai 已 dispatch、viewDidAppear、
  setActive true、presenting=true，但无 navigation/progress
  回调、页面转圈，返回/刷新仍点不动。
- 对照 Reynard 原 app 逐项核对结论：
  1. GeckoView Swift 层与原版基本一致（仅 contextId/幂等
     open/autofill 跳过/标记差异），EventDispatcher 本体未改。
  2. delegate/模块启用是实质差异：Reynard
     SessionManager.bindDelegates 在 open 前绑定全部 11 个
     delegate，所有模块 enabled；spike 只绑 content/
     progress/navigation，其余 history/permission/prompt/
     contentBlocking/scroll/print/selection/media 模块
     disabled。disabled 的 prompter/permission/history 可让
     导航请求等一个永不回答的模块。
  3. dispatcher activate 是引擎 JS 就绪后才回调的
     （GeckoViewSwiftSupport.h 注释）；activate 不来则
     LoadUri/SetActive 永远排队、无任何回调，与 #18 吻合，
     但此前日志分不清排队还是已发出。
  4. AppShellDelegate 的 scene 观察者在它自己的
     didFinishLaunching 里注册；转发链任一环失效，引擎就
     收不到 geckoview-initial-foreground/application-active。
  5. 按钮：header 已置顶，但 engineView 若自改 frame 溢出
     容器仍可盖住 header 吞触摸；且无 frame/触摸日志。
- 修复：① open 前绑定全部 delegate（日志型默认实现，
  prompt 返回 nil、media 权限拒绝、content 权限 prompt）；
  ② dispatcher 全量日志（out/in/hasListener + 队列状态），
  load 后 4 秒无 onPageStart 时 watchdog 强制 activate
  冲队列并重发一次 load；③ 主线程/后台心跳标记区分
  主线程阻塞与引擎无回调；④ contentContainer/geckoView
  clipsToBounds、header zPosition 置顶、viewDidAppear 记
  header/按钮 frame 与 windowKey，按钮点击加纯字面标记；
  ⑤ GeckoMainHook 增加 scene 前台/活跃通知直转
  handleForegroundTransition/handleActiveTransition
  （幂等，双投无害）。
- 新增标记：all-delegates-bound、dispatcher-out/in/
  has-listener、dispatcher-force-activate、load-watchdog、
  heartbeat-main/bg、button-back/reload-tapped、
  gecko-delegate scene-*。CI 包校验同步加标记。
- 预期真机日志：all-delegates-bound → dispatcher-out
  LoadUri state=active（或 queued 后 dispatcher activate/
  force-activate）→ dispatcher-in PageStart/LocationChange
  → progress onPageStart。若仍转圈，看 heartbeat-main 是否
  停（主线程阻塞）、dispatcher-out state 是否 queued、
  child-process/jit-status 是否出现，三者必居其一。

## 2026-12-21 主线程阻塞修复（#19 后，#20）
- 实证：#19 dispatcher-out 全部 state=queued(12-16)、
  localListeners=0，heartbeat-bg 有、heartbeat-main 无，
  黑屏、按钮无效。主线程在 load 后停摆，Gecko dispatcher
  从未 activate。
- 对照 Reynard：main.swift 先 JITController.start() 再
  GeckoRuntime.main；JITController 的 ChildProcessDidStart
  观察者无 queue、同步投递，且 tab attach 有 5 秒
  preflight watchdog 超时回报 false。spike 两处都不同：
  观察者 queue:.main 异步投递、无 watchdog。若 Gecko
  主线程同步等子进程初始化、子进程等
  ReportJITStatusForChild，回报块排在主队列被堵死的主
  线程之后自锁；ts_ptrace_jit 挂住同样永不回报。两者都
  与 #19 签名吻合（heartbeat-main 停、dispatcher 排队、
  触摸无效）。
- 修复：① 子进程观察者改同步投递（queue:nil，同
  Reynard，handler 无 UI、tab attach 仍后台完成）；
  ② JIT 回报每 pid 只报一次 + 5 秒 watchdog 超时回报
  false 释放等待；③ 主 runloop BeforeWaiting observer
  （common modes）记 runloop-pump count/mode，区分
  runloop 在转但主队列饿死 vs 主线程真堵；④ 后台
  CFRunLoopWakeUp 泵送（bootstrap 与每次 load 后各
  120 秒）防 nsAppShell CFRunLoopSource 唤醒丢失被
  tao run loop 饿死。heartbeat/dispatcher 标记保留。
- 新增标记：mainthread-fix、child-process-sync、
  jit-watchdog、runloop-pump、runloop-wake。CI 包校验
  同步加标记。
- 预期真机日志：child-process-sync → child-process
  started onMainThread=true → jit-status report →
  dispatcher activate → dispatcher-out state=active →
  progress onPageStart，heartbeat-main/runloop-pump
  持续。若仍堵，看 child-process-sync 是否出现、
  jit-watchdog 是否超时、runloop-pump 是否停，三者
  定位堵点。
- #20（run 50760626452）BUILD SUCCEEDED、tipa 已生成，
  但包校验 missing hook marker b'mainthread-fix' 失败：
  Swift 小字符串（≤15 字节）内联编码、不以连续字节进
  二进制（同 #14 标记问题）。标记改嵌长字面量
  （mainthread-fix synchronous-child-observer 等）后
  重打 #21，校验清单不变。

## 2026-12-21 Cookie 同步与账号状态显示（#21 后，#22）
- 实证：#21 账号页能打开并登录 muse.ai，但首页两个账号都
  显示待登录账号/登录态失效请重登。原因：spike 未做 Cookie
  抓取回写，叠号本体 exportProfileCookies 只读
  WKWebsiteDataStore/LegacyCookieVault，探不到 Gecko 分区
  （sessionContextId=gvctx+账号UUID hex）登录态，也从未发
  identityDetected。
- 修复：新增 GeckoCookieSync 直读引擎 profile 的
  cookies.sqlite（沙盒内扫描定位、复制 db+wal+shm 后只读
  查询，避免 WAL 未 checkpoint 漏行），按 originAttributes
  含本账号 UUID hex 过滤 moz_cookies，只导出本账号分区
  （两号不串），回写 LegacyCookieVault；exportProfileCookies/
  copyProfileCookie 执行前先抓取，故 Rust 协议身份/额度
  探针、复制 Cookie、云同步都拿到 Gecko 登录态，冷启动
  未开账号页也能导出（profile 落盘，重启保持）。
- 账号页：page-stop/地址变化/5 秒定时/返回/关闭时抓取
  （登录跳转后 2/5/12 秒重试，等引擎批量写盘）；抓到
  allowedHosts Cookie 且不在登录路径时，Muse 先用抓到的
  Cookie 请求 /api/profile 校验（401/403 不发、继续等
  登录；200 取 email/name；网络异常不阻断），再发
  identityDetected（身份优先 profile email，其次 Cookie
  值/JWT 里的邮箱提示），首页更新账号名与已登录状态，
  Rust 随即用导出 Cookie 跑协议额度探针。
- 标记：cookie-sync-captured（CI 包校验）、cookie-sync
  capture count/totalRows/partitions/dbFound、db-found
  rel 路径、profile-check status、identity-emitted
  hasIdentity。只记条数，不记 Cookie 值/身份原文。
- 边界：session-only Cookie 不在 cookies.sqlite（引擎内存
  中），只导出持久 Cookie（muse.ai 登录 Cookie 为持久）；
  Cookie 导入进 Gecko 分区、删除账号清 Gecko 分区未做；
  登出后旧 vault Cookie 靠合并保留、靠协议探针判失效。
- 待真机验证：登录后回首页账号名/状态更新、两号各登各的
  不串、杀进程重启后首页状态保持（或点同步后恢复）、
  spike-diag.log 中 cookie-sync capture count>0。
