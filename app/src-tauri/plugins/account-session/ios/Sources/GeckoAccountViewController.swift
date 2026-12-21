import Foundation
import UIKit
import WebKit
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
  private var lastLocationUrl: String?
  private var profileCheckInFlight = false
  private var lastProfileCheckAt = Date.distantPast
  private var cookieSyncInFlight = false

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
    headerView.backgroundColor = UIColor(white: 0.08, alpha: 1)
    headerView.translatesAutoresizingMaskIntoConstraints = false
    contentContainer.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(headerView)
    view.addSubview(contentContainer)

    backButton.setTitle(AccountSessionLanguage.text("← 返回", "← Back"), for: .normal)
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
      contentContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      backButton.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 12),
      backButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
      backButton.heightAnchor.constraint(equalToConstant: 44),
      backButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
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
    }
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
      let fresh = GeckoSession(contextId: uuid)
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
    // Final capture before returning to the home list, so the
    // account name/status there reflects this login session.
    GeckoCookieSync.capture(uuid: currentSpec.uuid, reason: "close")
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
    // Capture + identity first (closeFromManager also captures);
    // ActivityClosed makes Rust refresh the home list.
    captureAndMaybeEmitIdentity(reason: "back")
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


  // MARK: - Cookie sync + identity (#22)

  private func startCookieSyncTimer() {
    cookieSyncTimer?.invalidate()
    // Login can complete without a fresh page-stop we observe
    // (SPA transitions); poll the partition while presented.
    // Capture is a small sqlite copy+query off the main queue.
    cookieSyncTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) {
      [weak self] _ in
      self?.scheduleCookieSync(reason: "timer")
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
    guard identityEmittedSeq != spec.switchSeq else { return }
    let allowed = cookies.filter { cookie in
      let domain = cookie.domain
        .trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
      return spec.allowedHosts.contains { host in
        let clean = host.lowercased()
        return domain == clean || domain.hasSuffix("." + clean)
          || clean.hasSuffix("." + domain)
      }
    }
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
    if spec.providerId == "muse" {
      verifyMuseProfile(cookies: allowed, spec: spec, hint: hint)
    } else {
      emitIdentity(spec: spec, identity: hint ?? "")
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
    URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
      DispatchQueue.main.async {
        guard let self else { return }
        self.profileCheckInFlight = false
        guard self.currentSpec.switchSeq == spec.switchSeq,
              self.identityEmittedSeq != spec.switchSeq else { return }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        SpikeDiagLog.write(
          "cookie-sync profile-check status=\(status) "
          + "error=\(error != nil) hintFound=\(hint != nil)")
        if status == 401 || status == 403 {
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
    identityEmittedSeq = spec.switchSeq
    SpikeDiagLog.write(
      "cookie-sync identity-emitted hasIdentity=\(!identity.isEmpty)")
    AccountSessionCoordinator.shared.emitIdentityDetected(
      spec: spec, identity: identity, avatarUrl: nil,
      quotaText: nil, quotaPercent: nil, quotaDetailJson: nil)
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
  func onLoadError(session: GeckoSession, error: WebRequestError) -> String? {
    SpikeDiagLog.write("navigation onLoadError kind=\(error.kind.rawValue)")
    return nil
  }
  func onCanGoBack(session: GeckoSession, canGoBack: Bool) {
    SpikeDiagLog.write("navigation onCanGoBack \(canGoBack)")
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
    SpikeDiagLog.write("permission content-decide prompt")
    return .prompt
  }
  @MainActor
  func permissionDelegate(
    decideMediaPermission request: MediaPermissionRequest,
    session: GeckoSession
  ) async -> Bool {
    SpikeDiagLog.write("permission media-decide deny")
    return false
  }
}

extension GeckoAccountViewController: PromptDelegate {
  @MainActor
  func onPrompt(
    session: GeckoSession, request: PromptRequest
  ) async -> PromptResponse? {
    SpikeDiagLog.write("prompt onPrompt dismiss-nil")
    return nil
  }
}

extension GeckoAccountViewController: PrintDelegate {
  @MainActor
  func onPrint(session: GeckoSession, browsingContextId: Int64?) async throws {
    SpikeDiagLog.write("print onPrint unsupported")
  }
}
