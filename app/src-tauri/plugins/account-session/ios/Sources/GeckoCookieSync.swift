import Foundation
import SQLite3
import UIKit

/// Gecko partition cookie export (spike #22).
///
/// The Gecko account page keeps its login state inside the
/// engine profile, partitioned per account by
/// sessionContextId = "gvctx" + account-UUID hex. 叠号本体
/// (Rust) only knows how to read cookies through the
/// account-session plugin's exportProfileCookies /
/// copyProfileCookie commands, which read WKWebsiteDataStore /
/// LegacyCookieVault -- neither sees the Gecko partition, so
/// the home list kept showing 待登录账号 / 登录态失效请重登
/// even though the Gecko page was logged in (#21 evidence).
///
/// Bridge: read the engine's cookies.sqlite directly. Firefox
/// stores persistent cookies in moz_cookies with the partition
/// in the originAttributes suffix
/// (^geckoViewSessionContextId=gvctx<uuid-hex>...), so filtering
/// rows whose originAttributes contain this account's UUID hex
/// exports exactly that account's partition -- the two accounts
/// cannot leak into each other, and the export also works after
/// a cold restart before the account page is opened, because
/// the profile (and its cookies) persist on disk.
///
/// Captured cookies are written back into LegacyCookieVault,
/// which is the store exportProfileCookies / copyProfileCookie
/// already merge from, so every existing Rust path (protocol
/// identity/quota probe, cookie copy, cloud sync) sees the
/// Gecko login state without protocol changes.
///
/// Cookie VALUES are never logged; only counts. Session-only
/// cookies are not in cookies.sqlite (Firefox keeps them in
/// memory), so this exports persistent cookies -- the login
/// cookies muse.ai sets are persistent.
enum GeckoCookieSync {
  struct CaptureResult {
    let cookies: [HTTPCookie]
    let totalRows: Int
    let distinctPartitions: Int
    let dbFound: Bool
  }

  private static let lock = NSLock()
  private static var cachedDbPath: String?
  private static var lastLoggedCountByUuid: [String: Int] = [:]

  /// Long literal marker for the CI package check (short Swift
  /// string literals are inline-encoded and do not survive as
  /// contiguous bytes in the binary; see run #14/#20).
  static func logMarker() {
    SpikeDiagLog.write("cookie-sync-captured gecko-partition-export")
  }

  /// Capture this account's Gecko cookies into LegacyCookieVault.
  /// Returns the captured cookies (possibly empty).
  @discardableResult
  static func capture(uuid: String, reason: String) -> [HTTPCookie] {
    logMarker()
    let result = readPartitionCookies(uuid: uuid)
    if !result.cookies.isEmpty {
      LegacyCookieVault.shared.saveCookies(uuid: uuid, cookies: result.cookies)
    }
    // Timer captures run every 5s while the page is open;
    // only log those when the count changes, to keep
    // spike-diag.log readable.
    lock.lock()
    let lastCount = lastLoggedCountByUuid[uuid.lowercased()]
    if reason != "timer" || lastCount != result.cookies.count {
      lastLoggedCountByUuid[uuid.lowercased()] = result.cookies.count
      lock.unlock()
      SpikeDiagLog.write(
        "cookie-sync capture reason=\(reason) count=\(result.cookies.count) "
        + "totalRows=\(result.totalRows) partitions=\(result.distinctPartitions) "
        + "dbFound=\(result.dbFound)")
    } else {
      lock.unlock()
    }
    return result.cookies
  }

  /// Read (without writing) the cookies of one account partition.
  static func readPartitionCookies(uuid: String) -> CaptureResult {
    let hex = uuid.lowercased().filter { $0.isHexDigit }
    guard hex.count >= 16, let dbPath = locateCookiesDb() else {
      return CaptureResult(cookies: [], totalRows: 0, distinctPartitions: 0, dbFound: false)
    }
    // Copy db + wal + shm to a temp dir and open the copy:
    // the live file is held by the engine (WAL mode), and a
    // read-only open of the original can miss uncheckpointed
    // rows or fail on the -shm. Copying is what Firefox's own
    // tooling recommends for inspecting cookies.sqlite.
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory
      .appendingPathComponent("gecko-cookie-sync-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tmpDir) }
    do {
      try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
      let tmpDb = tmpDir.appendingPathComponent("cookies.sqlite")
      try fm.copyItem(atPath: dbPath, toPath: tmpDb.path)
      for suffix in ["-wal", "-shm"] {
        let src = dbPath + suffix
        if fm.fileExists(atPath: src) {
          try? fm.copyItem(atPath: src, toPath: tmpDb.path + suffix)
        }
      }
      return queryCookies(dbPath: tmpDb.path, uuidHex: hex)
    } catch {
      SpikeDiagLog.write("cookie-sync copy-failed")
      return CaptureResult(cookies: [], totalRows: 0, distinctPartitions: 0, dbFound: true)
    }
  }

  private static func queryCookies(dbPath: String, uuidHex: String) -> CaptureResult {
    var db: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let db else {
      SpikeDiagLog.write("cookie-sync open-failed")
      return CaptureResult(cookies: [], totalRows: 0, distinctPartitions: 0, dbFound: true)
    }
    defer { sqlite3_close(db) }

    var totalRows = 0
    var partitions = Set<String>()
    var cookies: [HTTPCookie] = []
    let now = Date()
    // One pass over the table: count everything (diagnostics
    // for "db found but partition empty" vs "no cookies at
    // all"), keep only rows in this account's partition.
    let sql = """
      SELECT name, value, host, path, expiry, isSecure, isHttpOnly, \
      sameSite, originAttributes FROM moz_cookies
      """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      SpikeDiagLog.write("cookie-sync prepare-failed")
      return CaptureResult(cookies: [], totalRows: 0, distinctPartitions: 0, dbFound: true)
    }
    defer { sqlite3_finalize(stmt) }
    while sqlite3_step(stmt) == SQLITE_ROW {
      totalRows += 1
      let originAttrs = columnText(stmt, 8) ?? ""
      // Partition identity only (the gvctx id), never values.
      if let range = originAttrs.range(of: "geckoViewSessionContextId=") {
        let rest = originAttrs[range.upperBound...]
        let id = rest.split(separator: "^").first.map(String.init) ?? ""
        if !id.isEmpty { partitions.insert(id) }
      } else if originAttrs.isEmpty {
        partitions.insert("(default)")
      }
      guard originAttrs.lowercased().contains(uuidHex) else { continue }
      guard let name = columnText(stmt, 0), !name.isEmpty,
            let value = columnText(stmt, 1),
            let host = columnText(stmt, 2), !host.isEmpty else { continue }
      let path = columnText(stmt, 3) ?? "/"
      let expiry = sqlite3_column_int64(stmt, 4)
      if expiry > 0, TimeInterval(expiry) <= now.timeIntervalSince1970 { continue }
      var props: [HTTPCookiePropertyKey: Any] = [
        .name: name,
        .value: value,
        .domain: host.lowercased(),
        .path: path.isEmpty ? "/" : path,
      ]
      if expiry > 0 {
        props[.expires] = Date(timeIntervalSince1970: TimeInterval(expiry))
      }
      if sqlite3_column_int(stmt, 5) != 0 {
        props[.secure] = "TRUE"
      }
      if sqlite3_column_int(stmt, 6) != 0 {
        props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
      }
      // moz_cookies sameSite: 1 = Lax, 2 = Strict, 0 = unset/None.
      switch sqlite3_column_int(stmt, 7) {
      case 1: props[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax
      case 2: props[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict
      default: break
      }
      if let cookie = HTTPCookie(properties: props) {
        cookies.append(cookie)
      }
    }
    return CaptureResult(
      cookies: cookies, totalRows: totalRows,
      distinctPartitions: partitions.count, dbFound: true)
  }

  private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    guard let cstr = sqlite3_column_text(stmt, index) else { return nil }
    return String(cString: cstr)
  }

  /// Find the Gecko profile's cookies.sqlite inside the app
  /// sandbox. The exact profile directory is an engine detail
  /// (Application Support vs Documents), so scan the plausible
  /// roots once, cache the hit, and log the relative path.
  private static func locateCookiesDb() -> String? {
    lock.lock()
    let cached = cachedDbPath
    lock.unlock()
    if let cached, FileManager.default.fileExists(atPath: cached) {
      return cached
    }
    let fm = FileManager.default
    var roots: [URL] = []
    if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
      roots.append(appSupport)
    }
    if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
      roots.append(docs)
    }
    roots.append(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library"))
    let skipDirs: Set<String> = [
      "Caches", "WebKit", "Cookies", "Preferences", "Downloads",
      "maam_ios16_profiles", "Saved Application State",
    ]
    var candidates: [(path: String, mtime: Date)] = []
    for root in roots {
      guard let enumerator = fm.enumerator(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
        options: [.skipsHiddenFiles]
      ) else { continue }
      for case let url as URL in enumerator {
        let depth = url.pathComponents.count - root.pathComponents.count
        if depth > 7 {
          enumerator.skipDescendants()
          continue
        }
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if isDir {
          if skipDirs.contains(url.lastPathComponent) {
            enumerator.skipDescendants()
          }
          continue
        }
        if url.lastPathComponent == "cookies.sqlite" {
          let mtime = (try? url.resourceValues(
            forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
          candidates.append((url.path, mtime))
        }
      }
      if !candidates.isEmpty { break }
    }
    guard let best = candidates.max(by: { $0.mtime < $1.mtime }) else {
      SpikeDiagLog.write("cookie-sync db-not-found")
      return nil
    }
    lock.lock()
    cachedDbPath = best.path
    lock.unlock()
    let home = NSHomeDirectory()
    let rel = best.path.hasPrefix(home) ? String(best.path.dropFirst(home.count)) : best.path
    SpikeDiagLog.write("cookie-sync db-found rel=\(rel) candidates=\(candidates.count)")
    return best.path
  }

  /// Best-effort identity (email) hint from captured cookie
  /// values, mirroring the Rust extract_identity_hint_from_cookies
  /// used on cookie import: scan percent-decoded values and JWT
  /// payloads for an email, ignoring provider-owned domains.
  /// The hint is returned to the caller for identityDetected;
  /// it is never logged here.
  static func identityHint(from cookies: [HTTPCookie]) -> String? {
    let emailRegex = try? NSRegularExpression(
      pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}")
    let badPrefixes = [
      "support@", "privacy@", "help@", "legal@", "press@",
      "noreply@", "no-reply@", "info@", "security@", "contact@",
      "abuse@", "feedback@", "sales@", "terms@", "hello@",
      "team@", "admin@",
    ]
    let providerDomains = [
      "muse.ai", "meta.com", "facebook.com", "hark.com",
      "cue.im", "manus.im", "example.com",
    ]
    func emails(in text: String) -> [String] {
      guard let emailRegex else { return [] }
      let range = NSRange(text.startIndex..., in: text)
      return emailRegex.matches(in: text, range: range).compactMap {
        Range($0.range, in: text).map { String(text[$0]).lowercased() }
      }
    }
    var found: [String] = []
    for cookie in cookies {
      var texts = [cookie.value]
      if let decoded = cookie.value.removingPercentEncoding, decoded != cookie.value {
        texts.append(decoded)
      }
      // JWT payload segments (base64url JSON may carry email).
      for segment in cookie.value.split(separator: ".") where segment.count > 20 {
        var b64 = String(segment)
          .replacingOccurrences(of: "-", with: "+")
          .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        if let data = Data(base64Encoded: b64),
           let text = String(data: data, encoding: .utf8) {
          texts.append(text)
        }
      }
      for text in texts {
        found.append(contentsOf: emails(in: text))
      }
    }
    let clean = found.filter { email in
      !badPrefixes.contains(where: { email.hasPrefix($0) })
    }
    return clean.first(where: { email in
      !providerDomains.contains(where: { email.hasSuffix("@" + $0) || email.contains("." + $0) })
    }) ?? clean.first
  }
}
