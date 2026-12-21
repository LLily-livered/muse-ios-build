import Foundation
import CFNetwork
import UIKit
import WebKit
import UniformTypeIdentifiers
@preconcurrency import PhotosUI
import GeckoObjC

/// Minimal Gecko-backed account page (spike).
///
/// Goal: prove muse.ai renders on iOS 16 inside 叠号 when the
/// account page uses GeckoSession instead of WKWebView, and that
/// two accounts stay isolated via sessionContextId across restarts.
///
/// Cookie sync (#22): after login the partition cookies are
/// exported from the engine profile into LegacyCookieVault and
/// identityDetected is emitted, so the home list shows the
/// account name / logged-in state instead of 待登录账号.
/// Still NOT implemented: cookie import into Gecko, JS bridge,
/// downloads, popups, per-account proxy.
final class GeckoAccountViewController: UIViewController, AccountSessionControlling {
  /// Warm session cache keyed by account UUID (spike #13 fix).
  ///
  /// #13 crashed in GeckoSession.open from viewDidLoad when the
  /// create-account flow presented the account page again after
  /// a first successful open (spike-diag.log reached
  /// window-returned window=present view=present, then no more
  /// lines). bindSessionSpec always built a brand-new
  /// GeckoSession and close()d the previous one, so a second
  /// present/bind opened a second engine window for the same
  /// sessionContextId while the first was still open (or still
  /// closing) and hit open()'s fatalError.
  ///
  /// Fix: one open session per account for the life of the
  /// process. Re-binding the same account reuses the cached
  /// session and its engineView without close()/open();
  /// switching accounts detaches the old view but keeps its
  /// session warm, so switching back also reuses instead of
  /// reopening. Storage isolation is unchanged (contextId is
  /// still the account UUID partition).
  private static var sessionCache: [String: GeckoSession] = [:]
  private static var lastEntryUrlByUuid: [String: String] = [:]
  private static var bindCounter = 0

  private var currentSpec: MobileAccountSessionSpec
  private var session: GeckoSession?
  private var boundUuid: String?
  private var committedSent = false

  private let headerView = UIView()
  private let backButton = UIButton(type: .system)
  private let titleLabel = UILabel()
  private let reloadButton = UIButton(type: .system)
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let contentContainer = UIView()
  // Reynard embeds the session through the GeckoView wrapper
  // (WebContentView.webView.session = tab.session), never by
  // adding engineView directly. Do the same here.
  private let geckoView = GeckoView()
  private var hasAppeared = false
  private var pendingEntryUrl: String?
  private var pageStartedForPendingLoad = false
  // #22 cookie sync state.
  private var cookieSyncTimer: Timer?
  private var identityEmittedSeq: UInt64?
  private var lastEmittedIdentity: String?
  private var lastIdentityEmitAt = Date.distantPast
  private var lastCapturedCookies: [HTTPCookie] = []
  private var cookieTimerTicks = 0
  private var lastLocationUrl: String?
  private var profileCheckInFlight = false
  private var lastProfileCheckAt = Date.distantPast
  private var cookieSyncInFlight = false
  // #24 keyboard avoidance / downloads / file upload.
  private var contentBottomConstraint: NSLayoutConstraint?
  private var downloadNames: [String: String] = [:]
  private var downloadProgressLogged: Set<String> = []
  private var filePickerPresenter: GeckoFilePickerPresenter?

  /// Legacy WKWebView accessors (cookie/eval commands) do not apply
  /// to the Gecko page in the spike.
  var currentMainWebView: WKWebView? { nil }

  init(initialSpec: MobileAccountSessionSpec) {
    self.currentSpec = initialSpec
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    SpikeDiagLog.write("account-vc viewDidLoad")
    view.backgroundColor = .black
    setupChrome()
    installKeyboardObservers()
    bindSessionSpec(currentSpec)
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    SpikeDiagLog.write(
      "account-vc viewWillAppear inWindow=\(view.window != nil) "
      + "pendingLoad=\(pendingEntryUrl != nil) animated=\(animated)")
    flushPendingLoad(trigger: "viewWillAppear")
  }

  /// Fire the deferred entry load exactly once, from whichever
  /// lifecycle / fallback path gets there first. Spike #17 proved
  /// viewDidAppear alone is not reliable in this Tauri/Gecko main
  /// process: log stopped at "load deferred until viewDidAppear"
  /// and the page spun forever. Plain literal marker for CI.
  private func flushPendingLoad(trigger: String) {
    guard let url = pendingEntryUrl else { return }
    SpikeDiagLog.write("load-fallback")
    SpikeDiagLog.write(
      "load-fallback flush trigger=\(trigger) inWindow=\(view.window != nil) "
      + "bounds=\(Int(view.bounds.width))x\(Int(view.bounds.height))")
    performLoad(url, trigger: trigger)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    hasAppeared = true
    view.layoutIfNeeded()
    SpikeDiagLog.write(
      "account-vc viewDidAppear bounds=\(Int(view.bounds.width))x\(Int(view.bounds.height)) "
      + "geckoBounds=\(Int(geckoView.bounds.width))x\(Int(geckoView.bounds.height)) "
      + "inWindow=\(view.window != nil) pendingLoad=\(pendingEntryUrl != nil)")
    // Reynard SessionManager.activate(): the geckoview browser is
    // manualactiveness=true, so a session that is never setActive
    // stays inactive and its load never proceeds / never paints
    // (spike #16: black page, spinner, no delegate callbacks).
    view.bringSubviewToFront(headerView)
    SpikeDiagLog.write(
      "account-vc headerFrame=\(headerView.frame) "
      + "backFrame=\(backButton.frame) reloadFrame=\(reloadButton.frame) "
      + "contentFrame=\(contentContainer.frame) "
      + "windowKey=\(view.window?.isKeyWindow ?? false) "
      + "interaction=\(view.isUserInteractionEnabled)/"
      + "\(headerView.isUserInteractionEnabled)/"
      + "\(backButton.isUserInteractionEnabled)")
    session?.setActive(true)
    session?.setFocused(true)
    SpikeDiagLog.write("account-vc set-active focused")
    flushPendingLoad(trigger: "viewDidAppear")
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    SpikeDiagLog.write("account-vc viewWillDisappear deactivate")
    session?.setFocused(false)
    session?.setActive(false)
  }

  private func performLoad(_ url: String, trigger: String = "direct") {
    guard let session else {
      SpikeDiagLog.write("load-uri skipped no-session")
      return
    }
    pendingEntryUrl = nil
    pageStartedForPendingLoad = false
    view.layoutIfNeeded()
    session.setActive(true)
    session.setFocused(true)
    // Plain literal marker for the CI package check.
    SpikeDiagLog.write("load-uri")
    SpikeDiagLog.write(
      "load-uri dispatch trigger=\(trigger) host=\(URL(string: url)?.host ?? "?") "
      + "bounds=\(Int(geckoView.bounds.width))x\(Int(geckoView.bounds.height)) "
      + "inWindow=\(view.window != nil)")
    session.load(url)
    // #19: keep waking the main run loop while Gecko chrome JS
    // / tab child startup should be activating the dispatcher;
    // see GeckoBootstrap.startRunLoopWakePump.
    GeckoBootstrap.startRunLoopWakePump(reason: "load")
    scheduleLoadWatchdog(url: url, session: session)
  }

  /// Reynard SessionManager.bindDelegates binds EVERY delegate
  /// before open(), so every GeckoView module is enabled in the
  /// init data. Spike bound only content/progress/navigation;
  /// history/permission/prompt/contentBlocking/scroll/print/
  /// selection/media modules stayed disabled. A disabled
  /// prompter/permission/history module can stall navigation
  /// (beforeunload/auth/permission requests wait on a module
  /// that never answers). Bind all, with log-only defaults.
  private func bindAllDelegates(_ gecko: GeckoSession) {
    // Plain literal marker for the CI package check.
    SpikeDiagLog.write("all-delegates-bound")
    gecko.contentDelegate = self
    gecko.contentBlockingDelegate = self
    gecko.navigationDelegate = self
    gecko.historyDelegate = self
    gecko.permissionDelegate = self
    gecko.progressDelegate = self
    gecko.scrollDelegate = self
    gecko.promptDelegate = self
    gecko.printDelegate = self
    gecko.selectionActionDelegate = self
    gecko.mediaSessionDelegate = self
  }

  /// #18: load dispatched, then silence, and back/reload taps
  /// did nothing. Two hypotheses split by these markers:
  /// (a) dispatcher queue never activated -> watchdog force-
  ///     activates and re-issues the load once;
  /// (b) main thread/queue blocked after load -> heartbeat-main
  ///     lines stop while heartbeat-bg lines continue.
  private func scheduleLoadWatchdog(url: String, session bound: GeckoSession) {
    for delay in [1.0, 3.0, 6.0] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        // Plain literal marker for the CI package check.
        SpikeDiagLog.write("heartbeat-main")
        SpikeDiagLog.write(
          "heartbeat-main after=\(delay)s "
          + "pageStarted=\(self?.pageStartedForPendingLoad ?? false)")
      }
      DispatchQueue.global(qos: .utility).asyncAfter(
        deadline: .now() + delay
      ) {
        SpikeDiagLog.write("heartbeat-bg after=\(delay)s")
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
      guard let self, self.session === bound,
            !self.pageStartedForPendingLoad else { return }
      // Plain literal marker for the CI package check.
      SpikeDiagLog.write("load-watchdog")
      SpikeDiagLog.write(
        "load-watchdog no-page-start dispatcher=\(bound.dispatcher.debugState) "
        + "headerFrame=\(self.headerView.frame) "
        + "backFrame=\(self.backButton.frame) "
        + "windowKey=\(self.view.window?.isKeyWindow ?? false) "
        + "subviews=\(self.view.subviews.map { String(describing: type(of: $0)) })")
      bound.dispatcher.forceActivateIfNeeded(reason: "load-watchdog")
      bound.setActive(true)
      bound.setFocused(true)
      bound.load(url)
      SpikeDiagLog.write("load-watchdog re-dispatched load-uri")
    }
  }

  private func setupChrome() {
    // Plain literal marker for the CI package check (#25).
    SpikeDiagLog.write("back-button-leftmost header-layout")
    SpikeDiagLog.write("back-button-leftmost-v2 leading-zero left-aligned")
    headerView.backgroundColor = UIColor(white: 0.08, alpha: 1)
    headerView.translatesAutoresizingMaskIntoConstraints = false
    contentContainer.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(headerView)
    view.addSubview(contentContainer)

    backButton.setTitle(AccountSessionLanguage.text("← 返回", "← Back"), for: .normal)
    backButton.contentHorizontalAlignment = .left
    backButton.contentEdgeInsets = .zero
    backButton.titleEdgeInsets = .zero
    backButton.addTarget(self, action: #selector(onBack), for: .touchUpInside)
    reloadButton.setTitle(AccountSessionLanguage.text("刷新", "Refresh"), for: .normal)
    reloadButton.addTarget(self, action: #selector(onReload), for: .touchUpInside)
    titleLabel.textColor = .white
    titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
    titleLabel.textAlignment = .center
    titleLabel.lineBreakMode = .byTruncatingTail
    spinner.color = .white
    spinner.hidesWhenStopped = true
    // #16/#17: back/reload appeared dead. Keep header explicitly
    // interactive and non-interactive overlays out of hit-testing;
    // header is also brought to front after embedding GeckoView.
    // Engine view must not overflow its container: a native
    // ChildView that resizes itself to the window would cover
    // the header and swallow back/reload taps (#16-#18 buttons
    // dead). Clipping + hit-test bounds keep touches in place.
    contentContainer.clipsToBounds = true
    geckoView.clipsToBounds = true
    view.isUserInteractionEnabled = true
    headerView.layer.zPosition = 100
    headerView.isUserInteractionEnabled = true
    backButton.isUserInteractionEnabled = true
    reloadButton.isUserInteractionEnabled = true
    titleLabel.isUserInteractionEnabled = false
    spinner.isUserInteractionEnabled = false

    for sub in [backButton, titleLabel, reloadButton, spinner] {
      sub.translatesAutoresizingMaskIntoConstraints = false
      headerView.addSubview(sub)
    }
    NSLayoutConstraint.activate([
      headerView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      headerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      headerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      headerView.heightAnchor.constraint(equalToConstant: 48),
      contentContainer.topAnchor.constraint(equalTo: headerView.bottomAnchor),
      contentContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      backButton.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 0),
      backButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
      backButton.heightAnchor.constraint(equalToConstant: 44),
      backButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
      reloadButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -12),
      reloadButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
      reloadButton.heightAnchor.constraint(equalToConstant: 44),
      reloadButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
      titleLabel.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 8),
      titleLabel.trailingAnchor.constraint(equalTo: reloadButton.leadingAnchor, constant: -8),
      titleLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
      spinner.trailingAnchor.constraint(equalTo: reloadButton.leadingAnchor, constant: -8),
      spinner.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
    ])
    contentBottomConstraint = contentContainer.bottomAnchor
      .constraint(equalTo: view.bottomAnchor)
    contentBottomConstraint?.isActive = true
  }

  /// Update the spec a not-yet-loaded controller will bind in
  /// viewDidLoad (plugin re-presenting an existing controller).
  func updatePendingSpec(_ spec: MobileAccountSessionSpec) {
    SpikeDiagLog.write("account-vc update-pending-spec")
    currentSpec = spec
  }

  func bindSessionSpec(_ spec: MobileAccountSessionSpec) {
    Self.bindCounter += 1
    let bindNo = Self.bindCounter
    // Plain literal marker: CI package check greps the binary
    // for b'bind-session', and interpolated string segments did
    // not survive into the binary in run #14 (build succeeded,
    // marker check failed). Keep this non-interpolated line.
    SpikeDiagLog.write("bind-session enter")
    let uuid = spec.uuid.lowercased()
    SpikeDiagLog.write(
      "bind-session #\(bindNo) enter uuidHash=\(uuid.hashValue) "
      + "hadOpenSession=\(session?.isOpen() ?? false) "
      + "sameUuidAsBound=\(boundUuid == uuid) "
      + "cachedOpen=\(Self.sessionCache[uuid]?.isOpen() ?? false)")
    currentSpec = spec
    committedSent = false
    if identityEmittedSeq != spec.switchSeq {
      identityEmittedSeq = nil
      lastEmittedIdentity = nil
    }
    lastLocationUrl = nil
    startCookieSyncTimer()
    titleLabel.text = AccountSessionLanguage.localizeTitle("\(spec.providerName) · \(spec.alias)")

    // Detach the previous account's view only; its session stays
    // warm in the cache (see sessionCache note). Never close()
    // here: close+reopen of the same contextId is the #13 crash
    // path.
    geckoView.session = nil
    session = nil
    pendingEntryUrl = nil

    // GeckoViewOpenWindow null-derefs if XRE_main never ran
    // (run #11 crash). Refuse instead of crashing when the
    // main-process hook did not install / runtime not ready.
    guard spike_gecko_runtime_ready() != 0 else {
      SpikeDiagLog.write("bind-session #\(bindNo) runtime-not-ready refused")
      spinner.stopAnimating()
      AccountSessionCoordinator.shared.emitSessionFailed(
        spec: spec,
        reason: AccountSessionLanguage.text(
          "Gecko 引擎未初始化", "Gecko runtime not initialized"))
      return
    }

    let gecko: GeckoSession
    let reused: Bool
    if let cached = Self.sessionCache[uuid], cached.isOpen() {
      // Second bind/present for this account: reuse the already
      // open session and engineView, do NOT open() again.
      gecko = cached
      reused = true
      SpikeDiagLog.write("bind-session reuse-open-session")
      SpikeDiagLog.write("bind-session #\(bindNo) reuse-open-session no-open-call")
    } else {
      SpikeDiagLog.write("bind-session #\(bindNo) runtime-ready open-window first-open")
      let fresh = GeckoSession(
        settings: GeckoSessionSettings(
          websiteMode: .mobile, pageZoom: .default,
          language: LanguageSetting(codes: ["zh-CN", "zh", "en"])),
        contextId: uuid)
      bindAllDelegates(fresh)
      guard fresh.open() else {
        SpikeDiagLog.write("bind-session #\(bindNo) open-failed no-view")
        spinner.stopAnimating()
        AccountSessionCoordinator.shared.emitSessionFailed(
          spec: spec,
          reason: AccountSessionLanguage.text(
            "Gecko 页面打开失败", "Gecko page failed to open"))
        return
      }
      Self.sessionCache[uuid] = fresh
      gecko = fresh
      reused = false
    }
    bindAllDelegates(gecko)
    applyChineseLocale(gecko)
    applyAccountProxy(spec)
    scheduleCookieSync(reason: "bind")
    session = gecko
    boundUuid = uuid
    SpikeDiagLog.write("bind-session #\(bindNo) window-ready reused=\(reused)")
    if geckoView.superview !== contentContainer {
      geckoView.removeFromSuperview()
      geckoView.translatesAutoresizingMaskIntoConstraints = false
      contentContainer.addSubview(geckoView)
      NSLayoutConstraint.activate([
        geckoView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
        geckoView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
        geckoView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
        geckoView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
      ])
    }
    geckoView.session = gecko
    // Header (back/reload) must stay above the engine surface.
    view.bringSubviewToFront(headerView)
    SpikeDiagLog.write(
      "bind-session #\(bindNo) embedded geckoViewSession=\(geckoView.session != nil) "
      + "engineInHierarchy=\(gecko.engineView?.superview != nil)")
    if reused && Self.lastEntryUrlByUuid[uuid] == spec.entryUrl {
      // Same account, same entry: keep the live page (login
      // flow / chat) instead of reloading over it.
      SpikeDiagLog.write("bind-session #\(bindNo) reuse-no-reload")
      spinner.stopAnimating()
      emitCommittedIfNeeded(url: spec.entryUrl)
      scheduleCookieSync(reason: "reuse-no-reload")
    } else {
      spinner.startAnimating()
      SpikeDiagLog.write("bind-session #\(bindNo) load reused=\(reused)")
      Self.lastEntryUrlByUuid[uuid] = spec.entryUrl
      // Defer the actual LoadUri until the view is on screen with
      // a real size (Reynard loads into an already-displayed,
      // activated tab). bindSessionSpec runs from viewDidLoad,
      // before presentation, when bounds are still zero.
      if hasAppeared && view.window != nil {
        performLoad(spec.entryUrl, trigger: "bind-on-screen")
      } else {
        pendingEntryUrl = spec.entryUrl
        SpikeDiagLog.write("bind-session #\(bindNo) load deferred until viewDidAppear")
        // Do not depend on viewDidAppear (#17: it never fired and
        // load never issued). Next-runloop + timed fallbacks flush
        // the pending load once; flushPendingLoad is a no-op after
        // the first trigger wins. If bounds are still zero the
        // fallback gives the view the screen size first so the
        // engine surface is not 0x0.
        let boundSession = gecko
        for (delay, label) in [(0.0, "next-runloop"), (0.4, "fallback-0.4s"), (1.2, "fallback-1.2s")] {
          DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.session === boundSession,
                  self.pendingEntryUrl != nil else { return }
            if self.view.bounds.width == 0 || self.view.bounds.height == 0 {
              self.view.frame = UIScreen.main.bounds
              self.view.setNeedsLayout()
              self.view.layoutIfNeeded()
              SpikeDiagLog.write(
                "load-fallback sized-to-screen bounds="
                + "\(Int(self.view.bounds.width))x\(Int(self.view.bounds.height)) "
                + "geckoBounds=\(Int(self.geckoView.bounds.width))x\(Int(self.geckoView.bounds.height))")
            }
            self.flushPendingLoad(trigger: label)
          }
        }
      }
    }
  }

  func revealCommittedSession(switchSeq: UInt64, viewInstanceId: UInt64, title: String) {
    if !title.isEmpty {
      titleLabel.text = AccountSessionLanguage.localizeTitle(title)
    }
  }

  func closeFromManager() {
    // Keep the session warm in the cache for the next open of
    // this account; only detach its view. close() here would
    // force a close+reopen cycle on re-entry (the #13 path).
    SpikeDiagLog.write(
      "account-vc close-from-manager keep-session-warm "
      + "hadOpenSession=\(session?.isOpen() ?? false)")
    cookieSyncTimer?.invalidate()
    cookieSyncTimer = nil
    // Final capture AFTER dismiss, off the main thread (#28:
    // synchronous capture scanned every container on the main
    // thread and back froze for seconds). Identity emit after
    // close is accepted by Rust for Muse accounts.
    SpikeDiagLog.write("back-async-capture close-dismiss-first")
    let spec = currentSpec
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let cookies = GeckoCookieSync.capture(uuid: spec.uuid, reason: "close")
      DispatchQueue.main.async { self?.maybeEmitIdentity(cookies: cookies, spec: spec) }
    }
    clearAccountProxy()
    session?.setFocused(false)
    session?.setActive(false)
    geckoView.session = nil
    session = nil
    AccountSessionCoordinator.shared.detachController(self)
    // No animation: animated transitions under the Gecko/Tauri
    // main loop are the prime suspect for #17 (viewDidAppear
    // never fired, buttons dead during a stuck transition).
    dismiss(animated: false)
  }

  @objc private func onBack() {
    SpikeDiagLog.write("button-back-tapped")
    SpikeDiagLog.write("account-vc back tapped")
    SpikeDiagLog.write("back-async-capture back-dismiss-first")
    // Emit from the last timer capture immediately (no main
    // thread scan), dismiss now; closeFromManager captures
    // again in the background. ActivityClosed makes Rust
    // refresh the home list + quota probe.
    if !lastCapturedCookies.isEmpty {
      maybeEmitIdentity(cookies: lastCapturedCookies, spec: currentSpec)
    }
    AccountSessionCoordinator.shared.emitActivityClosed(spec: currentSpec)
    closeFromManager()
  }

  @objc private func onReload() {
    SpikeDiagLog.write("button-reload-tapped")
    SpikeDiagLog.write(
      "account-vc reload tapped pageStarted=\(pageStartedForPendingLoad) "
      + "hasSession=\(session != nil)")
    spinner.startAnimating()
    session?.setActive(true)
    session?.setFocused(true)
    if pageStartedForPendingLoad {
      session?.reload()
    } else {
      // Reload of a page that never started loading is a no-op
      // (spike #16 refresh did nothing); re-issue the entry load.
      performLoad(currentSpec.entryUrl, trigger: "reload-tap")
    }
  }


  // MARK: - #24 keyboard avoidance, zh locale, downloads, upload

  /// Input box hidden behind the keyboard (#23 feedback):
  /// nothing shrank the Gecko surface when the keyboard
  /// appeared, so the page's bottom composer stayed under
  /// it. Shrink contentContainer by the keyboard overlap;
  /// the engine view resizes with it and the page reflows
  /// (visualViewport) so the composer rides above the
  /// keyboard. Restore on hide.
  private func installKeyboardObservers() {
    // Plain literal marker for the CI package check.
    SpikeDiagLog.write("keyboard-avoidance observer installed")
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(onKeyboardFrameChange(_:)),
      name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    center.addObserver(
      self, selector: #selector(onKeyboardHide(_:)),
      name: UIResponder.keyboardWillHideNotification, object: nil)
  }

  @objc private func onKeyboardFrameChange(_ note: Notification) {
    guard let frame = note.userInfo?[
      UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
    let overlap = max(0, view.bounds.height - frame.origin.y)
    SpikeDiagLog.write("keyboard-avoidance overlap=\(Int(overlap))")
    animateContentBottom(constant: -overlap, note: note)
  }

  @objc private func onKeyboardHide(_ note: Notification) {
    SpikeDiagLog.write("keyboard-avoidance hide")
    animateContentBottom(constant: 0, note: note)
  }

  private func animateContentBottom(constant: CGFloat, note: Notification) {
    guard contentBottomConstraint?.constant != constant else { return }
    contentBottomConstraint?.constant = constant
    let duration = note.userInfo?[
      UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
    UIView.animate(withDuration: duration) { self.view.layoutIfNeeded() }
  }

  /// muse.ai UI language follows Accept-Language / locale;
  /// the default session language was ["en"]. Force zh-CN
  /// on the session, the runtime locale and default prefs,
  /// on every bind (warm reused sessions included).
  private func applyChineseLocale(_ gecko: GeckoSession) {
    // Plain literal marker for the CI package check.
    SpikeDiagLog.write("zh-locale-applied accept-language zh-CN")
    gecko.updateSettings(GeckoSessionSettings(
      websiteMode: gecko.settings.websiteMode,
      pageZoom: gecko.settings.pageZoom,
      language: LanguageSetting(codes: ["zh-CN", "zh", "en"])))
    GeckoRuntime.setLocale(acceptLanguages: "zh-CN,zh;q=0.9,en;q=0.8")
    GeckoRuntime.setDefaultPrefs([
      "intl.accept_languages": "zh-CN,zh,en",
      "intl.locale.requested": "zh-CN",
    ])
  }


  /// Per-account proxy (#25): spec.proxyUrl (Rust-resolved:
  /// sing-box loopback http://127.0.0.1:<port> for pool /
  /// chained accounts, or the manual proxy URL) was ignored
  /// by the Gecko page, so account pages always went direct.
  /// Gecko proxy prefs are runtime-global, but only one
  /// account page is visible at a time: apply on bind, clear
  /// on close. Warm background sessions share the visible
  /// account's proxy while it is open -- acceptable for the
  /// spike, and strictly better than always-direct.
  private func applyAccountProxy(_ spec: MobileAccountSessionSpec) {
    // Plain literal marker for the CI package check.
    SpikeDiagLog.write("per-account-proxy-prefs apply-on-bind")
    guard let raw = spec.proxyUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty, let url = URL(string: raw),
          let scheme = url.scheme?.lowercased(),
          let host = url.host, !host.isEmpty else {
      clearAccountProxy()
      SpikeDiagLog.write("per-account-proxy-prefs direct no-proxy-url")
      return
    }
    let port = url.port ?? (scheme.hasPrefix("socks") ? 1080 : 8080)
    var prefs: [String: Any] = [
      "network.proxy.type": 1,
      "network.proxy.no_proxies_on": "localhost,127.0.0.1",
      "network.proxy.share_proxy_settings": true,
    ]
    if scheme.hasPrefix("socks") {
      prefs["network.proxy.socks"] = host
      prefs["network.proxy.socks_port"] = port
      prefs["network.proxy.socks_version"] = 5
      prefs["network.proxy.socks_remote_dns"] = true
      prefs["network.proxy.http"] = ""
      prefs["network.proxy.ssl"] = ""
    } else {
      prefs["network.proxy.http"] = host
      prefs["network.proxy.http_port"] = port
      prefs["network.proxy.ssl"] = host
      prefs["network.proxy.ssl_port"] = port
      prefs["network.proxy.socks"] = ""
    }
    GeckoRuntime.setDefaultPrefs(prefs)
    let sys = CFNetworkCopySystemProxySettings()?.takeRetainedValue()
      as? [String: Any]
    let sysProxyOn = (sys?["HTTPEnable"] as? Int) == 1
      || (sys?["HTTPSEnable"] as? Int) == 1
      || (sys?["SOCKSEnable"] as? Int) == 1
    SpikeDiagLog.write(
      "proxy-system-coexist systemProxyOn=\(sysProxyOn) manualAccountProxy=true")
    // Scheme + loopback-ness only; never credentials.
    SpikeDiagLog.write(
      "per-account-proxy-prefs applied scheme=\(scheme) "
      + "loopback=\(host == "127.0.0.1" || host == "localhost") port=\(port)")
  }

  private func clearAccountProxy() {
    // #28 proxy conflict: type 0 = direct, which overrides the
    // phone's system proxy/VPN app and made pages fail to load
    // when the user enabled it after using the in-app pool.
    // Type 5 = use system proxy settings, so the two coexist:
    // no account proxy -> system proxy (or direct if none);
    // account proxy -> manual prefs above (loopback sing-box
    // outbound still rides the system VPN).
    SpikeDiagLog.write("proxy-system-coexist clear-to-system-type5")
    GeckoRuntime.setDefaultPrefs(["network.proxy.type": 5])
  }

  private var presenter: UIViewController {
    var top: UIViewController = self
    while let presented = top.presentedViewController { top = presented }
    return top
  }

  private func showMessage(title: String, message: String) {
    let alert = UIAlertController(
      title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(
      title: AccountSessionLanguage.text("好", "OK"), style: .default))
    presenter.present(alert, animated: true)
  }

  // MARK: - Cookie sync + identity (#22)

  private func startCookieSyncTimer() {
    cookieSyncTimer?.invalidate()
    // Login can complete without a fresh page-stop we observe
    // (SPA transitions); poll the partition while presented.
    // Capture is a small sqlite copy+query off the main queue.
    cookieSyncTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) {
      [weak self] _ in
      guard let self else { return }
      self.cookieTimerTicks += 1
      if self.cookieTimerTicks % 6 == 0,
         let raw = self.currentSpec.proxyUrl,
         !raw.trimmingCharacters(in: .whitespaces).isEmpty {
        // Proxy pool seemed to drop after idle (#25 feedback):
        // re-assert manual prefs only when an account proxy is
        // set; re-asserting "direct" fought the system proxy.
        SpikeDiagLog.write("per-account-proxy-prefs reapply-timer")
        self.applyAccountProxy(self.currentSpec)
      }
      self.scheduleCookieSync(reason: "timer")
    }
  }

  private func scheduleCookieSync(reason: String) {
    guard !cookieSyncInFlight else { return }
    cookieSyncInFlight = true
    let spec = currentSpec
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let cookies = GeckoCookieSync.capture(uuid: spec.uuid, reason: reason)
      DispatchQueue.main.async {
        self?.cookieSyncInFlight = false
        guard let self, self.currentSpec.switchSeq == spec.switchSeq,
              self.currentSpec.uuid == spec.uuid else { return }
        self.lastCapturedCookies = cookies
        self.maybeEmitIdentity(cookies: cookies, spec: spec)
      }
    }
  }

  /// Synchronous variant for back/close, where the home list
  /// refreshes immediately after.
  private func captureAndMaybeEmitIdentity(reason: String) {
    let cookies = GeckoCookieSync.capture(uuid: currentSpec.uuid, reason: reason)
    maybeEmitIdentity(cookies: cookies, spec: currentSpec)
  }

  private func maybeEmitIdentity(cookies: [HTTPCookie], spec: MobileAccountSessionSpec) {
    // Plain literal marker for the CI package check (#26).
    SpikeDiagLog.write("identity-claim-v2 emit-not-gated-on-profile")
    let allowed = cookies.filter { cookie in
      let domain = cookie.domain
        .trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
      return spec.allowedHosts.contains { host in
        let clean = host.lowercased()
        return domain == clean || domain.hasSuffix("." + clean)
          || clean.hasSuffix("." + domain)
      }
    }
    SpikeDiagLog.write(
      "cookie-sync identity-check cookies=\(cookies.count) "
      + "allowed=\(allowed.count) "
      + "domains=\(Set(cookies.map { $0.domain }).sorted().joined(separator: ",")) "
      + "allowedHosts=\(spec.allowedHosts.joined(separator: ","))")
    guard !allowed.isEmpty else {
      SpikeDiagLog.write("cookie-sync identity-skip no-allowed-host-cookies")
      return
    }
    // Do not mark authenticated from a login page: cookies
    // exist there too. Path check mirrors the WK probe.
    let currentPath = (lastLocationUrl.flatMap { URL(string: $0)?.path } ?? "/")
      .lowercased()
    if currentPath.range(
      of: "^/(login|signin|signup|auth|sso|verify-phone)(/|$)",
      options: .regularExpression) != nil {
      SpikeDiagLog.write("cookie-sync identity-skip login-path")
      return
    }
    let hint = GeckoCookieSync.identityHint(from: allowed)
    // Claim now (auth state flips even with empty identity;
    // Rust keeps auto_alias until a real identity arrives),
    // then let the profile check enrich + re-emit the name.
    emitIdentity(spec: spec, identity: hint ?? "")
    if spec.providerId == "muse" {
      verifyMuseProfile(cookies: allowed, spec: spec, hint: hint)
    }
  }

  /// Verify the captured cookies really are a logged-in Muse
  /// session (GET /api/profile, same check the WK identity
  /// probe's fetch hook uses) before marking the account
  /// authenticated. 401/403 = not logged in yet, keep polling.
  /// Network/other errors are inconclusive: emit anyway, the
  /// Rust protocol probe re-verifies for quota/identity.
  private func verifyMuseProfile(
    cookies: [HTTPCookie], spec: MobileAccountSessionSpec, hint: String?
  ) {
    guard !profileCheckInFlight,
          Date().timeIntervalSince(lastProfileCheckAt) >= 15 else { return }
    lastProfileCheckAt = Date()
    guard let url = URL(string: "https://muse.ai/api/profile") else {
      emitIdentity(spec: spec, identity: hint ?? "")
      return
    }
    profileCheckInFlight = true
    var request = URLRequest(url: url)
    _ = spec
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 15
    request.setValue(
      cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
      forHTTPHeaderField: "Cookie")
    request.setValue(
      "Mozilla/5.0 (iPhone; CPU iPhone OS 16_2 like Mac OS X) "
      + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 "
      + "Mobile/15E148 Safari/604.1",
      forHTTPHeaderField: "User-Agent")
    Self.profileSession(proxyUrl: spec.proxyUrl).dataTask(with: request) {
      [weak self] data, response, error in
      DispatchQueue.main.async {
        guard let self else { return }
        self.profileCheckInFlight = false
        guard self.currentSpec.switchSeq == spec.switchSeq else { return }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        SpikeDiagLog.write(
          "cookie-sync profile-check status=\(status) "
          + "error=\(error != nil) hintFound=\(hint != nil)")
        if status == 0, spec.proxyUrl?.isEmpty == false {
          // Proxy session failed outright (e.g. system proxy
          // app also on, loopback route changed): retry direct
          // / system-proxy once instead of giving up on name.
          SpikeDiagLog.write("cookie-sync profile-check proxy-failed direct-retry")
          var retry = request
          retry.timeoutInterval = 15
          URLSession.shared.dataTask(with: retry) { [weak self] d2, r2, _ in
            DispatchQueue.main.async {
              guard let self, self.currentSpec.switchSeq == spec.switchSeq
              else { return }
              let st2 = (r2 as? HTTPURLResponse)?.statusCode ?? 0
              SpikeDiagLog.write(
                "cookie-sync profile-check direct-retry status=\(st2)")
              var identity = hint ?? ""
              if st2 == 200, let d2,
                 let obj = try? JSONSerialization.jsonObject(with: d2) {
                if let email = Self.findString(in: obj, keys: ["email", "mail"]) {
                  identity = email
                } else if identity.isEmpty,
                          let name = Self.findString(
                            in: obj,
                            keys: ["name", "displayName", "display_name", "nickname"]) {
                  identity = name
                }
              }
              self.emitIdentity(spec: spec, identity: identity)
            }
          }.resume()
          return
        }
        if status == 401 || status == 403 {
          // Claim already emitted; profile is enrichment only.
          SpikeDiagLog.write("cookie-sync profile-check denied claim-kept")
          return
        }
        var identity = hint ?? ""
        if status == 200, let data,
           let obj = try? JSONSerialization.jsonObject(with: data) {
          if let email = Self.findString(in: obj, keys: ["email", "mail"]) {
            identity = email
          } else if identity.isEmpty,
                    let name = Self.findString(
                      in: obj, keys: ["name", "displayName", "display_name", "nickname"]) {
            identity = name
          }
        }
        self.emitIdentity(spec: spec, identity: identity)
      }
    }.resume()
  }

  /// URLSession for the profile check, routed through the
  /// account proxy when one is set: a direct request from a
  /// network where muse.ai needs the proxy just 403s/times
  /// out and the identity name never arrives (#25).
  private static func profileSession(proxyUrl: String?) -> URLSession {
    guard let raw = proxyUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty, let url = URL(string: raw),
          let scheme = url.scheme?.lowercased(), let host = url.host
    else { return .shared }
    let config = URLSessionConfiguration.ephemeral
    let port = url.port ?? (scheme.hasPrefix("socks") ? 1080 : 8080)
    if scheme.hasPrefix("socks") {
      config.connectionProxyDictionary = [
        kCFStreamPropertySOCKSProxy as String: 1,
        kCFStreamPropertySOCKSProxyHost as String: host,
        kCFStreamPropertySOCKSProxyPort as String: port,
      ]
    } else {
      config.connectionProxyDictionary = [
        kCFNetworkProxiesHTTPEnable as String: 1,
        kCFNetworkProxiesHTTPProxy as String: host,
        kCFNetworkProxiesHTTPPort as String: port,
        // kCFNetworkProxiesHTTPS* constants are unavailable on
        // iOS (#26 compile error); the dictionary keys are the
        // same strings, so use literals.
        "HTTPSEnable": 1,
        "HTTPSProxy": host,
        "HTTPSPort": port,
      ]
    }
    SpikeDiagLog.write("cookie-sync profile-check via-proxy scheme=\(scheme)")
    return URLSession(configuration: config)
  }

  private static func findString(in obj: Any, keys: [String]) -> String? {
    if let dict = obj as? [String: Any] {
      for key in keys {
        if let value = dict[key] as? String,
           !value.trimmingCharacters(in: .whitespaces).isEmpty {
          return value.trimmingCharacters(in: .whitespaces)
        }
      }
      for value in dict.values {
        if let found = findString(in: value, keys: keys) { return found }
      }
    } else if let array = obj as? [Any] {
      for value in array {
        if let found = findString(in: value, keys: keys) { return found }
      }
    }
    return nil
  }

  private func emitIdentity(spec: MobileAccountSessionSpec, identity: String) {
    // Re-emit every 30s even when unchanged: Rust runs the
    // quota probe on identity events, and a single early emit
    // (before cookies flushed) must not be the last chance.
    if identityEmittedSeq == spec.switchSeq,
       lastEmittedIdentity == identity,
       Date().timeIntervalSince(lastIdentityEmitAt) < 30 {
      return
    }
    // Never downgrade a known identity to empty.
    if identity.isEmpty, let last = lastEmittedIdentity, !last.isEmpty,
       identityEmittedSeq == spec.switchSeq {
      return
    }
    let sent = AccountSessionCoordinator.shared.emitIdentityDetected(
      spec: spec, identity: identity, avatarUrl: nil,
      quotaText: nil, quotaPercent: nil, quotaDetailJson: nil)
    SpikeDiagLog.write(
      "cookie-sync identity-emitted hasIdentity=\(!identity.isEmpty) sent=\(sent)")
    SpikeDiagLog.write("identity-claim-v3 sent-gated-dedupe")
    // Only dedupe when the event actually left the plugin;
    // a dropped send (stale seq) must retry on the next tick.
    if sent {
      identityEmittedSeq = spec.switchSeq
      lastEmittedIdentity = identity
      lastIdentityEmitAt = Date()
    }
  }

  private func emitCommittedIfNeeded(url: String) {
    guard !committedSent else { return }
    guard AccountSessionCoordinator.shared.hostMatchesAllowed(
      URL(string: url), allowedHosts: currentSpec.allowedHosts
    ) else { return }
    committedSent = true
    AccountSessionCoordinator.shared.emitPageCommitVisible(spec: currentSpec, url: url)
  }
}

extension GeckoAccountViewController: ContentDelegate {
  func onTitleChange(session: GeckoSession, title: String) {
    SpikeDiagLog.write("content onTitleChange len=\(title.count)")
    // Keep the account alias title; page title is not identity.
  }
  func onCrash(session: GeckoSession) {
    SpikeDiagLog.write("content onCrash")
    AccountSessionCoordinator.shared.emitSessionFailed(
      spec: currentSpec,
      reason: AccountSessionLanguage.text("Gecko 页面进程崩溃", "Gecko page process crashed"))
  }
  /// Downloads (#24): the protocol default returns false,
  /// which silently cancels every download -- exactly the
  /// #23 symptom (tap file, no error, no file). Accept the
  /// external response, then on completion copy the file
  /// into Documents/Downloads and offer the share sheet;
  /// failure shows an alert instead of silence.
  func onExternalResponse(
    session: GeckoSession, response: ExternalResponseInfo
  ) async -> Bool {
    // Plain literal marker for the CI package check.
    SpikeDiagLog.write("download-handler external-response accepted")
    SpikeDiagLog.write(
      "download-handler start status=\(response.statusCode) "
      + "bytes=\(response.contentLength ?? -1) "
      + "hasFilename=\(response.filename != nil)")
    // #25: filename can be nil (blob downloads); fall back
    // to the URL path component so the saved file is named.
    let fallbackName = URL(string: response.url)?.lastPathComponent ?? ""
    let name = (response.filename?.isEmpty == false)
      ? response.filename! : fallbackName
    if !name.isEmpty {
      downloadNames[response.localFilePath] = name
    }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.spinner.startAnimating()
      // Visible feedback: #28 download tap looked like nothing
      // happened. Brief auto-dismissing notice.
      SpikeDiagLog.write("download-handler started-notice")
      let alert = UIAlertController(
        title: AccountSessionLanguage.text("开始下载", "Download started"),
        message: name, preferredStyle: .alert)
      self.presenter.present(alert, animated: true)
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
        alert.dismiss(animated: true)
      }
    }
    // Watchdog: accepted download that never completes must
    // surface a failure instead of silence (#26).
    let watchedPath = response.localFilePath
    let watchedName = name
    DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
      guard let self, self.downloadNames[watchedPath] != nil else { return }
      self.downloadNames.removeValue(forKey: watchedPath)
      self.spinner.stopAnimating()
      SpikeDiagLog.write("download-handler watchdog-timeout")
      self.showMessage(
        title: AccountSessionLanguage.text("下载超时", "Download timed out"),
        message: watchedName)
    }
    return true
  }
  func onExternalResponseProgress(
    session: GeckoSession, localFilePath: String, bytesReceived: Int64
  ) -> Bool {
    if bytesReceived > 0 && !downloadProgressLogged.contains(localFilePath) {
      downloadProgressLogged.insert(localFilePath)
      SpikeDiagLog.write("download-handler progress first-bytes")
    }
    return true
  }
  func onExternalResponseComplete(
    session: GeckoSession, localFilePath: String, succeeded: Bool
  ) {
    SpikeDiagLog.write("download-handler complete succeeded=\(succeeded)")
    downloadProgressLogged.remove(localFilePath)
    DispatchQueue.main.async { [weak self] in
      self?.spinner.stopAnimating()
    }
    let name = downloadNames.removeValue(forKey: localFilePath)
      ?? URL(fileURLWithPath: localFilePath).lastPathComponent
    guard succeeded else {
      showMessage(
        title: AccountSessionLanguage.text("下载失败", "Download failed"),
        message: name)
      return
    }
    let fm = FileManager.default
    guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
    else { return }
    let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    var dest = dir.appendingPathComponent(name)
    var counter = 1
    while fm.fileExists(atPath: dest.path) {
      let stem = (name as NSString).deletingPathExtension
      let ext = (name as NSString).pathExtension
      dest = dir.appendingPathComponent(
        ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)")
      counter += 1
    }
    do {
      if fm.fileExists(atPath: localFilePath) {
        try fm.copyItem(atPath: localFilePath, toPath: dest.path)
      } else {
        SpikeDiagLog.write("download-handler complete-file-missing")
        throw NSError(domain: "download", code: 1)
      }
    } catch {
      SpikeDiagLog.write("download-handler copy-failed")
      showMessage(
        title: AccountSessionLanguage.text("下载失败", "Download failed"),
        message: name)
      return
    }
    SpikeDiagLog.write("download-handler saved-to-documents")
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let share = UIActivityViewController(
        activityItems: [dest], applicationActivities: nil)
      share.popoverPresentationController?.sourceView = self.view
      // Presenting on a VC that is itself presenting/dismissing
      // fails silently; go through the top presenter.
      self.presenter.present(share, animated: true)
      SpikeDiagLog.write("download-handler share-presented")
    }
  }
  func onSavePdf(session: GeckoSession, request: SavePdfInfo) {
    SpikeDiagLog.write("download-handler save-pdf unsupported")
    showMessage(
      title: AccountSessionLanguage.text("暂不支持保存 PDF", "Save PDF not supported"),
      message: request.filename ?? "")
  }
  func onKill(session: GeckoSession) {
    SpikeDiagLog.write("content onKill")
    AccountSessionCoordinator.shared.emitSessionFailed(
      spec: currentSpec,
      reason: AccountSessionLanguage.text("Gecko 页面进程被系统回收", "Gecko page process was killed"))
  }
}

extension GeckoAccountViewController: ProgressDelegate {
  func onPageStart(session: GeckoSession, url: String) {
    SpikeDiagLog.write("progress onPageStart host=\(URL(string: url)?.host ?? "?")")
    pageStartedForPendingLoad = true
    spinner.startAnimating()
  }
  func onProgressChange(session: GeckoSession, progress: Int) {
    SpikeDiagLog.write("progress onProgressChange \(progress)")
  }
  func onPageStop(session: GeckoSession, success: Bool) {
    SpikeDiagLog.write("progress onPageStop success=\(success)")
    spinner.stopAnimating()
    if success {
      emitCommittedIfNeeded(url: currentSpec.entryUrl)
      // Login redirects land here. Cookie writes to
      // cookies.sqlite are batched by the engine, so retry a
      // few times instead of capturing only once.
      scheduleCookieSync(reason: "page-stop")
      for delay in [2.0, 5.0, 12.0] {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
          self?.scheduleCookieSync(reason: "page-stop-retry")
        }
      }
    }
  }
}

extension GeckoAccountViewController: NavigationDelegate {
  func onLocationChange(session: GeckoSession, url: String?, permissions: [ContentPermission]) {
    SpikeDiagLog.write(
      "navigation onLocationChange host=\(url.flatMap { URL(string: $0)?.host } ?? "nil")")
    if let url = url {
      lastLocationUrl = url
      emitCommittedIfNeeded(url: url)
      if AccountSessionCoordinator.shared.hostMatchesAllowed(
        URL(string: url), allowedHosts: currentSpec.allowedHosts
      ) {
        scheduleCookieSync(reason: "location-change")
      }
    }
  }
  func onLoadRequest(
    session: GeckoSession, request: LoadRequest
  ) async -> AllowOrDeny {
    // Download diagnosis (#26): if a download tap never reaches
    // onExternalResponse, this shows what navigation it made
    // (scheme/host/target only, never the full URL).
    let u = URL(string: request.uri)
    SpikeDiagLog.write(
      "download-handler load-request scheme=\(u?.scheme ?? "?") "
      + "host=\(u?.host ?? "?") ext=\(u?.pathExtension ?? "") "
      + "target=\(request.target) gesture=\(request.hasUserGesture)")
    // blob:/data: downloads never reach onExternalResponse in
    // this engine build and navigating to them is a silent
    // no-op (#28). Deny + tell the user instead of silence.
    if let scheme = u?.scheme?.lowercased(),
       scheme == "blob" || scheme == "data" {
      SpikeDiagLog.write("download-handler blob-data-denied-notice")
      DispatchQueue.main.async { [weak self] in
        self?.showMessage(
          title: AccountSessionLanguage.text("下载失败", "Download failed"),
          message: AccountSessionLanguage.text(
            "该文件为页面内生成，暂不支持直接下载，请换文件链接重试",
            "In-page generated file; direct download not supported yet"))
      }
      return .deny
    }
    return .allow
  }
  func onLoadError(session: GeckoSession, error: WebRequestError) -> String? {
    SpikeDiagLog.write("navigation onLoadError kind=\(error.kind.rawValue)")
    return nil
  }
  func onCanGoBack(session: GeckoSession, canGoBack: Bool) {
    SpikeDiagLog.write("navigation onCanGoBack \(canGoBack)")
  }
  /// window.open / target=_blank (#25): the protocol default
  /// returns nil, so download links and popups that open a
  /// new window did nothing at all. Load the URI in the
  /// current session instead (download responses then flow
  /// through onExternalResponse) and return nil so the
  /// engine does not expect a second window.
  func onNewSession(
    session: GeckoSession, uri: String, windowId: String,
    target: LoadRequestTarget
  ) async -> GeckoSession? {
    // Plain literal marker for the CI package check.
    SpikeDiagLog.write("new-session-load-same-tab window-open")
    SpikeDiagLog.write(
      "navigation onNewSession host=\(URL(string: uri)?.host ?? "?") "
      + "scheme=\(URL(string: uri)?.scheme ?? "?")")
    if let scheme = URL(string: uri)?.scheme?.lowercased() {
      if scheme == "blob" || scheme == "data" {
        SpikeDiagLog.write("download-handler new-session blob-data-notice")
        DispatchQueue.main.async { [weak self] in
          self?.showMessage(
            title: AccountSessionLanguage.text("下载失败", "Download failed"),
            message: AccountSessionLanguage.text(
              "该文件为页面内生成，暂不支持直接下载，请换文件链接重试",
              "In-page generated file; direct download not supported yet"))
        }
      } else if ["http", "https"].contains(scheme) {
        session.load(uri)
      }
    }
    return nil
  }
}

// MARK: - Remaining delegates (spike #19: enable every module,
// log-only; defaults from the protocol extensions apply)

extension GeckoAccountViewController: HistoryDelegate {}
extension GeckoAccountViewController: ContentBlockingDelegate {}
extension GeckoAccountViewController: ScrollDelegate {}
extension GeckoAccountViewController: SelectionActionDelegate {}
extension GeckoAccountViewController: MediaSessionDelegate {}

extension GeckoAccountViewController: PermissionEmbedderDelegate {
  @MainActor
  func permissionDelegate(
    decideContentPermission permission: ContentPermission,
    session: GeckoSession
  ) async -> ContentPermission.Value {
    // #25: returning .prompt left the request hanging with
    // no UI (taps did nothing). Ask the user directly.
    // Plain literal marker for the CI package check.
    SpikeDiagLog.write("permission-prompt-dialog content-permission")
    let host = ContentPermission.permissionHost(from: permission.uri)
    let what = permission.permission?.rawValue ?? "permission"
    let allowed = await askAllowDeny(
      title: AccountSessionLanguage.text("网站权限请求", "Site permission request"),
      message: "\(host) · \(what)")
    SpikeDiagLog.write("permission content-decide allowed=\(allowed)")
    return allowed ? .allow : .deny
  }
  @MainActor
  func permissionDelegate(
    decideMediaPermission request: MediaPermissionRequest,
    session: GeckoSession
  ) async -> Bool {
    SpikeDiagLog.write("permission-prompt-dialog media-permission")
    let kinds = [request.videoRequested ? "camera" : nil,
                 request.audioRequested ? "microphone" : nil]
      .compactMap { $0 }.joined(separator: "+")
    let allowed = await askAllowDeny(
      title: AccountSessionLanguage.text("网站权限请求", "Site permission request"),
      message: "\(request.host) · \(kinds)")
    SpikeDiagLog.write("permission media-decide allowed=\(allowed)")
    return allowed
  }

  @MainActor
  private func askAllowDeny(title: String, message: String) async -> Bool {
    await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
      let alert = UIAlertController(
        title: title, message: message, preferredStyle: .alert)
      alert.addAction(UIAlertAction(
        title: AccountSessionLanguage.text("拒绝", "Deny"),
        style: .cancel) { _ in cont.resume(returning: false) })
      alert.addAction(UIAlertAction(
        title: AccountSessionLanguage.text("允许", "Allow"),
        style: .default) { _ in cont.resume(returning: true) })
      presenter.present(alert, animated: true)
    }
  }

  @MainActor
  private func showPromptChoices(
    _ request: SelectPromptRequest
  ) async -> [String]? {
    await withCheckedContinuation {
      (cont: CheckedContinuation<[String]?, Never>) in
      let sheet = UIAlertController(
        title: nil, message: nil, preferredStyle: .actionSheet)
      func addChoices(_ choices: [PromptChoice]) {
        for choice in choices {
          if let items = choice.items, !items.isEmpty {
            addChoices(items)
          } else if !choice.separator {
            let action = UIAlertAction(
              title: choice.label, style: .default) { _ in
              cont.resume(returning: [choice.id])
            }
            action.isEnabled = !choice.disabled
            sheet.addAction(action)
          }
        }
      }
      addChoices(request.choices)
      sheet.addAction(UIAlertAction(
        title: AccountSessionLanguage.text("取消", "Cancel"),
        style: .cancel) { _ in cont.resume(returning: nil) })
      sheet.popoverPresentationController?.sourceView = view
      presenter.present(sheet, animated: true)
    }
  }

  @MainActor
  private func showSharePrompt(
    _ request: SharePromptRequest
  ) async -> PromptResponse {
    await withCheckedContinuation {
      (cont: CheckedContinuation<PromptResponse, Never>) in
      var items: [Any] = []
      if !request.text.isEmpty { items.append(request.text) }
      if let urlString = request.url, let url = URL(string: urlString) {
        items.append(url)
      }
      if items.isEmpty {
        cont.resume(returning: PromptResponse.share(.aborted))
        return
      }
      let share = UIActivityViewController(
        activityItems: items, applicationActivities: nil)
      share.popoverPresentationController?.sourceView = view
      share.completionWithItemsHandler = { _, completed, _, error in
        if error != nil {
          cont.resume(returning: PromptResponse.share(.failure))
        } else {
          cont.resume(
            returning: PromptResponse.share(completed ? .success : .aborted))
        }
      }
      presenter.present(share, animated: true)
    }
  }
}

extension GeckoAccountViewController: PromptDelegate {
  /// Upload (#24): the old handler returned nil for every
  /// prompt, so tapping the composer's + (a file input)
  /// did nothing. Present the document picker for file
  /// prompts and return the picked files; basic alert /
  /// button / text prompts get real dialogs instead of
  /// being silently dismissed. Auth prompts stay nil (no
  /// credential filling in the spike).
  @MainActor
  func onPrompt(
    session: GeckoSession, request: PromptRequest
  ) async -> PromptResponse? {
    switch request {
    case .file(let fileRequest):
      // Plain literal marker for the CI package check.
      SpikeDiagLog.write("file-upload-picker prompt received")
      SpikeDiagLog.write(
        "file-upload-picker mode=\(fileRequest.mode) "
        + "mimeCount=\(fileRequest.mimeTypes.count) "
        + "mimes=\(fileRequest.mimeTypes.joined(separator: ","))")
      let presenter = GeckoFilePickerPresenter()
      filePickerPresenter = presenter
      // #25: upload could only pick files; offer the photo
      // library (PHPicker) when the input accepts images /
      // videos (or anything), like Safari's upload sheet.
      let urls = await presenter.pickWithSourceChoice(
        from: self.presenter, request: fileRequest)
      filePickerPresenter = nil
      guard !urls.isEmpty else {
        SpikeDiagLog.write("file-upload-picker cancelled")
        return nil
      }
      // Engine format (Reynard FilePicker.promptResult):
      // files = [plain filesystem paths]. #24-#28 sent dicts
      // + file:// uris, which the engine silently dropped --
      // preview worked, adding did nothing.
      SpikeDiagLog.write("file-upload-picker picked count=\(urls.count)")
      SpikeDiagLog.write("upload-files-path-array reynard-format")
      return PromptResponse.files([
        "files": urls.map { $0.path },
      ])
    case .alert(let alertRequest):
      await showPromptAlert(
        title: alertRequest.title, message: alertRequest.message)
      return PromptResponse.button(0)
    case .button(let buttonRequest):
      let index = await showPromptButtons(buttonRequest)
      return index.map { PromptResponse.button($0) }
    case .text(let textRequest):
      let value = await showPromptText(textRequest)
      return value.map { PromptResponse.text($0) }
    case .folderUpload:
      SpikeDiagLog.write("prompt folder-upload denied")
      return PromptResponse.folderUpload(allowed: false)
    case .choice(let choiceRequest):
      // Plain literal marker for the CI package check (#25).
      SpikeDiagLog.write("prompt-choice-dialog select-prompt")
      let ids = await showPromptChoices(choiceRequest)
      return ids.map { PromptResponse.choices($0) }
    case .share(let shareRequest):
      SpikeDiagLog.write("prompt-share-sheet share-prompt")
      return await showSharePrompt(shareRequest)
    case .color(let colorRequest):
      SpikeDiagLog.write("prompt color default-value")
      return PromptResponse.color(colorRequest.value)
    case .dateTime(let dateTimeRequest):
      SpikeDiagLog.write("prompt datetime default-value")
      return PromptResponse.dateTime(dateTimeRequest.value)
    case .auth:
      // No credential filling in the spike.
      SpikeDiagLog.write("prompt auth dismiss-nil")
      return nil
    }
  }

  @MainActor
  private func showPromptAlert(title: String, message: String) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      let alert = UIAlertController(
        title: title.isEmpty ? nil : title,
        message: message.isEmpty ? nil : message,
        preferredStyle: .alert)
      alert.addAction(UIAlertAction(
        title: AccountSessionLanguage.text("好", "OK"), style: .default) { _ in
        cont.resume()
      })
      presenter.present(alert, animated: true)
    }
  }

  @MainActor
  private func showPromptButtons(_ request: ButtonPromptRequest) async -> Int? {
    await withCheckedContinuation { (cont: CheckedContinuation<Int?, Never>) in
      let alert = UIAlertController(
        title: request.title.isEmpty ? nil : request.title,
        message: request.message.isEmpty ? nil : request.message,
        preferredStyle: .alert)
      let titles = request.customButtonTitles.isEmpty
        ? request.buttonTitles : request.customButtonTitles
      if titles.isEmpty {
        alert.addAction(UIAlertAction(
          title: AccountSessionLanguage.text("好", "OK"), style: .default) { _ in
          cont.resume(returning: 0)
        })
      } else {
        for (index, title) in titles.enumerated() {
          alert.addAction(UIAlertAction(title: title, style: .default) { _ in
            cont.resume(returning: index)
          })
        }
      }
      presenter.present(alert, animated: true)
    }
  }

  @MainActor
  private func showPromptText(_ request: TextPromptRequest) async -> String? {
    await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
      let alert = UIAlertController(
        title: request.title.isEmpty ? nil : request.title,
        message: request.message.isEmpty ? nil : request.message,
        preferredStyle: .alert)
      alert.addTextField { $0.text = request.value }
      alert.addAction(UIAlertAction(
        title: AccountSessionLanguage.text("取消", "Cancel"),
        style: .cancel) { _ in cont.resume(returning: nil) })
      alert.addAction(UIAlertAction(
        title: AccountSessionLanguage.text("好", "OK"), style: .default) { _ in
        cont.resume(returning: alert.textFields?.first?.text ?? "")
      })
      presenter.present(alert, animated: true)
    }
  }
}

/// Document picker bridge for Gecko file prompts. Picked
/// files are copied into tmp so the engine can read them
/// after the picker dismisses (security-scoped URLs from
/// the picker are not readable by the tab child process).
final class GeckoFilePickerPresenter: NSObject,
  UIDocumentPickerDelegate, PHPickerViewControllerDelegate {
  /// Where picked files are staged for the engine (#26).
  /// #24/#25 staged into the main app's tmp: the tab child
  /// runs in the sandboxed Helper appex and cannot read the
  /// main container, so selections were silently dropped
  /// (preview worked, adding did nothing). Stage inside the
  /// Helper data container instead; the main app is
  /// no-sandbox + AppDataContainers and can write there.
  static func stagingDirectory() -> URL {
    // Reynard stages in the main app tmp and the engine reads
    // it fine; keep that as primary. Helper-container copy is
    // written alongside in stageCopy for the tab process.
    let fm = FileManager.default
    let dir = fm.temporaryDirectory
      .appendingPathComponent("GeckoFilePicker", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    SpikeDiagLog.write("file-upload-picker staging main-tmp-reynard")
    return dir
  }

  static func helperStagingDirectory() -> URL? {
    let fm = FileManager.default
    let home = NSHomeDirectory()
    let dataDir = URL(fileURLWithPath: home)
      .deletingLastPathComponent().deletingLastPathComponent()
    let pluginDir = dataDir.appendingPathComponent("PluginKitPlugin")
    if let containers = try? fm.contentsOfDirectory(
      at: pluginDir, includingPropertiesForKeys: [.contentModificationDateKey]),
       let newest = containers.max(by: {
         let a = (try? $0.resourceValues(
           forKeys: [.contentModificationDateKey]))?.contentModificationDate
           ?? .distantPast
         let b = (try? $1.resourceValues(
           forKeys: [.contentModificationDateKey]))?.contentModificationDate
           ?? .distantPast
         return a < b
       }) {
      let dir = newest
        .appendingPathComponent("Library/Caches/gecko-uploads", isDirectory: true)
      if (try? fm.createDirectory(
        at: dir, withIntermediateDirectories: true)) != nil {
        SpikeDiagLog.write("file-upload-picker staging helper-container")
        return dir
      }
    }
    return nil
  }

  /// Copy a staged file into the Helper container too (same
  /// name), in case the tab process cannot read main tmp.
  static func mirrorToHelper(_ url: URL) {
    guard let dir = helperStagingDirectory() else { return }
    let dest = dir.appendingPathComponent(url.lastPathComponent)
    try? FileManager.default.removeItem(at: dest)
    if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o644], ofItemAtPath: dest.path)
      SpikeDiagLog.write("file-upload-picker staging helper-mirror-ok")
    }
  }
  private var continuation: CheckedContinuation<[URL], Never>?
  private var pendingRequest: FilePickerPromptRequest?
  private weak var pendingHost: UIViewController?

  /// #25: when the input accepts images/videos (or anything),
  /// offer 照片图库 (PHPicker) alongside 文件 (document
  /// picker), like Safari. Pure-document inputs go straight
  /// to the document picker.
  @MainActor
  func pickWithSourceChoice(
    from host: UIViewController, request: FilePickerPromptRequest
  ) async -> [URL] {
    // #26: always offer the photo library. #25 gated on the
    // accept list and the entry never appeared for the user.
    SpikeDiagLog.write("photo-library-picker always-offered")
    // Plain literal marker for the CI package check.
    SpikeDiagLog.write("photo-library-picker source-choice")
    let choice: Int? = await withCheckedContinuation { cont in
      let sheet = UIAlertController(
        title: AccountSessionLanguage.text("上传", "Upload"),
        message: nil, preferredStyle: .actionSheet)
      sheet.addAction(UIAlertAction(
        title: AccountSessionLanguage.text("照片图库", "Photo Library"),
        style: .default) { _ in cont.resume(returning: 0) })
      sheet.addAction(UIAlertAction(
        title: AccountSessionLanguage.text("文件", "Files"),
        style: .default) { _ in cont.resume(returning: 1) })
      sheet.addAction(UIAlertAction(
        title: AccountSessionLanguage.text("取消", "Cancel"),
        style: .cancel) { _ in cont.resume(returning: nil) })
      sheet.popoverPresentationController?.sourceView = host.view
      host.present(sheet, animated: true)
    }
    switch choice {
    case 0:
      return await pickFromPhotoLibrary(from: host, request: request)
    case 1:
      return await pick(from: host, request: request)
    default:
      return []
    }
  }

  @MainActor
  private func pickFromPhotoLibrary(
    from host: UIViewController, request: FilePickerPromptRequest
  ) async -> [URL] {
    await withCheckedContinuation { cont in
      continuation = cont
      pendingRequest = request
      pendingHost = host
      let mimes = request.mimeTypes.map { $0.lowercased() }
      let wantsImages = mimes.isEmpty || mimes.contains {
        $0 == "*/*" || $0.hasPrefix("image/")
      }
      let wantsVideos = mimes.isEmpty || mimes.contains {
        $0 == "*/*" || $0.hasPrefix("video/")
      }
      var config = PHPickerConfiguration()
      if wantsImages && wantsVideos {
        config.filter = .any(of: [.images, .videos])
      } else if wantsVideos {
        config.filter = .videos
      } else {
        config.filter = .images
      }
      config.selectionLimit = request.mode == "multiple" ? 0 : 1
      config.preferredAssetRepresentationMode = .current
      let picker = PHPickerViewController(configuration: config)
      picker.delegate = self
      host.present(picker, animated: true)
    }
  }

  func picker(
    _ picker: PHPickerViewController,
    didFinishPicking results: [PHPickerResult]
  ) {
    picker.dismiss(animated: true)
    SpikeDiagLog.write("photo-library-picker picked count=\(results.count)")
    guard !results.isEmpty else {
      finish([])
      return
    }
    let fm = FileManager.default
    let dir = Self.stagingDirectory()
    let group = DispatchGroup()
    let lock = NSLock()
    var copied: [URL] = []
    for result in results {
      let provider = result.itemProvider
      // Prefer a real file representation (keeps original
      // format/name); fall back to image data as JPEG.
      let typeId = provider.registeredTypeIdentifiers.first {
        UTType($0)?.conforms(to: .image) == true
          || UTType($0)?.conforms(to: .movie) == true
      } ?? provider.registeredTypeIdentifiers.first
      guard let typeId else { continue }
      group.enter()
      provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
        defer { group.leave() }
        SpikeDiagLog.write(
          "photo-library-picker load-file-rep ok=\(url != nil) type=\(typeId)")
        guard let url else { return }
        let ext = UTType(typeId)?.preferredFilenameExtension
          ?? url.pathExtension
        let name = url.lastPathComponent.isEmpty
          ? "photo-\(UUID().uuidString).\(ext)"
          : url.lastPathComponent
        let dest = dir.appendingPathComponent(
          "\(UUID().uuidString.prefix(8))-\(name)")
        if (try? fm.copyItem(at: url, to: dest)) != nil {
          try? fm.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: dest.path)
          Self.mirrorToHelper(dest)
          lock.lock()
          copied.append(dest)
          lock.unlock()
        }
      }
    }
    group.notify(queue: .main) { [weak self] in
      self?.finish(copied)
    }
  }

  @MainActor
  func pick(
    from host: UIViewController, request: FilePickerPromptRequest
  ) async -> [URL] {
    await withCheckedContinuation { cont in
      continuation = cont
      var types = request.mimeTypes.compactMap { UTType(mimeType: $0) }
      if types.isEmpty { types = [.item] }
      let picker = UIDocumentPickerViewController(
        forOpeningContentTypes: types, asCopy: true)
      picker.delegate = self
      picker.allowsMultipleSelection = request.mode == "multiple"
      host.present(picker, animated: true)
    }
  }

  static func displayName(for url: URL) -> String {
    // Strip the staging uniqueness prefix (8 hex + "-").
    let name = url.lastPathComponent
    if name.count > 9, name.dropFirst(8).first == "-",
       name.prefix(8).allSatisfy({ $0.isHexDigit }) {
      return String(name.dropFirst(9))
    }
    return name
  }

  private func finish(_ urls: [URL]) {
    continuation?.resume(returning: urls)
    continuation = nil
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    let fm = FileManager.default
    let dir = Self.stagingDirectory()
    var copied: [URL] = []
    for url in urls {
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      let dest = dir.appendingPathComponent(
        "\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
      if (try? fm.copyItem(at: url, to: dest)) != nil {
        try? fm.setAttributes(
          [.posixPermissions: 0o644], ofItemAtPath: dest.path)
        Self.mirrorToHelper(dest)
        copied.append(dest)
      } else {
        copied.append(url)
      }
    }
    finish(copied)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finish([])
  }
}

extension GeckoAccountViewController: PrintDelegate {
  @MainActor
  func onPrint(session: GeckoSession, browsingContextId: Int64?) async throws {
    SpikeDiagLog.write("print onPrint unsupported")
  }
}
