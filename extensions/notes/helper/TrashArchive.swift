import Foundation

/// Deleted notes wait in `<notes>/.trash` for `retentionDays`, then move
/// on to the macOS Trash; archived notes live in `<notes>/archive`. Both
/// are subfolders, so the window's top-level listing never shows them.
/// Restoring is done from Raycast (Recently Deleted, Archived Notes).
/// Mirrors src/lib/trashArchive.ts; names are checked against the shared
/// fixture test/trash-names.json.
enum TrashArchive {
  static let trashDir = ".trash"
  static let archiveDir = "archive"
  static let retentionDays = 30
  private static let dayMs: Int64 = 24 * 60 * 60 * 1000

  /// "<deleted-at ms> <original filename>". Mirrors trashFilename.
  static func trashFilename(_ original: String, deletedAtMs: Int64) -> String {
    "\(deletedAtMs) \(original)"
  }

  /// Mirrors parseTrashFilename.
  static func parseTrashFilename(_ name: String) -> (deletedAtMs: Int64, original: String)? {
    guard let match = name.range(of: #"^\d{10,16} .+\.md$"#, options: [.regularExpression, .caseInsensitive]),
      match == name.startIndex..<name.endIndex,
      let space = name.firstIndex(of: " "),
      let ms = Int64(name[..<space])
    else { return nil }
    return (ms, String(name[name.index(after: space)...]))
  }

  static func expiresAt(deletedAtMs: Int64) -> Int64 {
    deletedAtMs + Int64(retentionDays) * dayMs
  }

  static func nowMs(_ date: Date = Date()) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
  }

  /// `name` in `directory`, or the first rename clash candidate not taken.
  private static func freePath(in directory: String, name: String, fm: FileManager) -> String? {
    for attempt in 1..<1000 {
      let candidate = (directory as NSString).appendingPathComponent(
        NoteNames.renameClashCandidate(name, attempt: attempt))
      if !fm.fileExists(atPath: candidate) { return candidate }
    }
    return nil
  }

  private static func move(_ path: String, into folder: String, name: (String) -> String, fm: FileManager) throws -> String {
    let directory = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(folder)
    try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let filename = (path as NSString).lastPathComponent
    guard let target = freePath(in: directory, name: name(filename), fm: fm) else {
      throw CocoaError(.fileWriteFileExists)
    }
    try fm.moveItem(atPath: path, toPath: target)
    // Its id is never handed to another note (old links and pins).
    _ = NoteNames.retireID(of: filename, in: (path as NSString).deletingLastPathComponent)
    return target
  }

  /// Moves a note into its folder's `.trash`; returns its path there.
  @discardableResult
  static func trash(_ path: String, now: Date = Date(), fm: FileManager = .default) throws -> String {
    try move(path, into: trashDir, name: { trashFilename($0, deletedAtMs: nowMs(now)) }, fm: fm)
  }

  /// Moves a note into its folder's `archive`; returns its path there.
  @discardableResult
  static func archive(_ path: String, fm: FileManager = .default) throws -> String {
    try move(path, into: archiveDir, name: { $0 }, fm: fm)
  }

  /// Moves trashed notes past their 30 days to the macOS Trash. Only
  /// stamped names count, so a file dropped in by hand is never purged.
  /// Mirrors purgeExpiredTrash. `discard` is the macOS Trash except in
  /// tests.
  @discardableResult
  static func purgeExpired(in notesDir: String, now: Date = Date(), fm: FileManager = .default,
                           discard: ((URL) throws -> Void)? = nil) -> Int {
    let discard = discard ?? { try fm.trashItem(at: $0, resultingItemURL: nil) }
    let directory = (notesDir as NSString).appendingPathComponent(trashDir)
    let names = (try? fm.contentsOfDirectory(atPath: directory)) ?? []
    var purged = 0
    for name in names {
      guard let parsed = parseTrashFilename(name), expiresAt(deletedAtMs: parsed.deletedAtMs) <= nowMs(now) else {
        continue
      }
      let url = URL(fileURLWithPath: (directory as NSString).appendingPathComponent(name))
      if (try? discard(url)) != nil { purged += 1 }
    }
    return purged
  }
}
