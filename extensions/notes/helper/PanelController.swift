import AppKit
import Foundation

// MARK: - Controller

final class PanelController: NSObject, NSApplicationDelegate, NSTextViewDelegate, NSWindowDelegate {
  private var panel: NSPanel!
  private var textView: NoteTextView!
  private var notes: [Note] = []
  private var currentPath: String?
  /// The collapsed toggles (NoteTextView.collapsedToggleKeys) of each
  /// note shown since the helper started, so a note opens again as it was
  /// left. Never saved.
  private var collapsedToggles: [String: Set<String>] = [:]
  /// One undo stack per note path, kept for the helper's life, so a
  /// note's edit history survives switching away and back. Trashed notes
  /// keep theirs too: undoing the trash restores the note with its
  /// history. Renames follow in `renameToMatchTitleIfNeeded`.
  private var undoManagers: [String: UndoManager] = [:]
  /// The path the editor buffer currently shows; unlike `currentPath`,
  /// it stays set after the file is trashed or swept so the next `load`
  /// can stash the buffer under the right note.
  private var bufferPath: String?
  /// Per path, the buffer text its undo stack last described. A note
  /// whose file changed while it was closed no longer matches, so the
  /// stack is dropped rather than let undo splice stale text in.
  private var lastShownText: [String: String] = [:]
  private var loadedText = ""
  private var saveTimer: Timer?
  private var watcher: DispatchSourceFileSystemObject?
  private var pendingCommand: String
  private var palette: ActionPalette!
  private var settings: SettingsController!
  private var settingsPopover: SettingsPopover!
  private var zoomHUD: ZoomHUD!
  private var codeBlocks: CodeBlockOverlay!
  private var links: LinkController!
  private var titlebarChrome: TitlebarChrome!
  private var statusBar: StatusBar!
  /// The view hosting the editor (scroll, fades, status bar, zoom HUD):
  /// moves between the floating panel and the attached window untouched.
  private var editorRoot: NSView!
  private var topFade: FadeOverlay?
  private(set) var attachment: NoteAttachment = .floating
  private var attached: AttachedPanel?
  private var menuBarItem: MenuBarItem?
  private var bridge: FocusBridgeClient!
  private var bridgeTimer: Timer?
  private var scratchTimer: Timer?
  /// True while the bridge says the daemon cannot share the notch (or it
  /// was lost mid-claim): the editor floats until a probe proves it safe.
  private var bridgeDegraded = false
  private var fallbackHUDShown = false
  private var wasSharing = false
  private var probeCountdown = 0
  private static let baseTextInset = NSSize(width: 18, height: 16)
  private static let zoomDefaultsKey = "notesPanelZoom"

  init(initialCommand: String) {
    pendingCommand = initialCommand
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    loadZoom()
    loadTheme()
    installMainMenu()
    buildPanel()
    _ = applyAttachment(settings.attachment, announce: false)
    sweepScratch()
    NotificationCenter.default.addObserver(
      self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification,
      object: nil)
    handle(pendingCommand)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // The lease is released so Focus's own island returns before a stale
    // claim would time out on its own.
    bridge?.release()
    guard saveNow() else {
      panel.title = "Could not save; quit cancelled"
      return .terminateCancel
    }
    return .terminateNow
  }

  /// Accessory apps start without a menu bar, and without one the Edit
  /// key equivalents (⌘Z, ⌘C, ⌘V, ⌘A...) have nothing to route to.
  private func installMainMenu() {
    let main = NSMenu()
    let appItem = NSMenuItem()
    appItem.submenu = NSMenu()
    let preferences = appItem.submenu?.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",")
    preferences?.target = self
    appItem.submenu?.addItem(.separator())
    appItem.submenu?.addItem(withTitle: "Quit Notes Window", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    main.addItem(appItem)

    let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    edit.addItem(.separator())
    let find = edit.addItem(withTitle: "Find…", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "f")
    find.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
    let next = edit.addItem(withTitle: "Find Next", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "g")
    next.tag = Int(NSFindPanelAction.next.rawValue)
    let previous = edit.addItem(withTitle: "Find Previous", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "g")
    previous.tag = Int(NSFindPanelAction.previous.rawValue)
    previous.keyEquivalentModifierMask = [.command, .shift]
    editItem.submenu = edit
    main.addItem(editItem)

    let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
    let view = NSMenu(title: "View")
    let zoomIn = view.addItem(withTitle: "Zoom In", action: #selector(zoomIn(_:)), keyEquivalent: "=")
    zoomIn.target = self
    let zoomInAlt = view.addItem(withTitle: "Zoom In", action: #selector(zoomIn(_:)), keyEquivalent: "+")
    zoomInAlt.target = self
    zoomInAlt.isHidden = true
    let zoomOut = view.addItem(withTitle: "Zoom Out", action: #selector(zoomOut(_:)), keyEquivalent: "-")
    zoomOut.target = self
    let zoomReset = view.addItem(withTitle: "Actual Size", action: #selector(zoomReset(_:)), keyEquivalent: "0")
    zoomReset.target = self
    viewItem.submenu = view
    main.addItem(viewItem)

    let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
    let windowMenu = NSMenu(title: "Window")
    let minimize = windowMenu.addItem(
      withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    minimize.target = nil
    windowItem.submenu = windowMenu
    main.addItem(windowItem)

    NSApp.mainMenu = main
  }

  // MARK: Zoom

  /// Reads the persisted zoom, applied before the first note loads.
  private func loadZoom() {
    let stored = CGFloat(userDefaults.double(forKey: Self.zoomDefaultsKey))
    Markdown.zoom = ZoomLevels.steps.contains(where: { abs($0 - stored) < 0.001 }) ? stored : ZoomLevels.default
  }

  @objc private func zoomIn(_ sender: Any?) {
    setZoom(ZoomLevels.next(after: Markdown.zoom))
  }

  @objc private func zoomOut(_ sender: Any?) {
    setZoom(ZoomLevels.previous(before: Markdown.zoom))
  }

  @objc private func zoomReset(_ sender: Any?) {
    setZoom(ZoomLevels.default)
  }

  private func setZoom(_ value: CGFloat) {
    Markdown.zoom = value
    userDefaults.set(Double(value), forKey: Self.zoomDefaultsKey)
    relayout()
    palette.updateZoom()
    settingsPopover.refresh()
    zoomHUD.showZoom(value)
  }

  /// Restyles the note and re-measures everything sized from its fonts
  /// (insets, code block controls), after a zoom or typeface change.
  private func relayout() {
    // The view's font first: setting it re-fonts the whole text, so the
    // restyle has to come after it or code loses its monospaced font.
    textView.font = Markdown.baseFont
    restyle()
    applyTextContainerInset()
    codeBlocks.update()
  }

  // MARK: Appearance and font

  /// Loads and applies both settings at launch, before the panel is
  /// built, so the first show already has them.
  private func loadTheme() {
    settings = SettingsController(defaults: userDefaults)
    settings.onAppearance = { [weak self] value in
      guard let self else { return }
      self.restyle()
      self.textView.needsDisplay = true
      self.zoomHUD.show(text: value.announcement)
    }
    settings.onFont = { [weak self] value in
      self?.relayout()
      self?.zoomHUD.show(text: value.announcement)
    }
    settings.onAttachment = { [weak self] value in
      self?.applyAttachment(value) ?? false
    }
  }

  private func applyTextContainerInset() {
    zoomHUD?.setTopInset(attachment == .floating || bridgeDegraded ? headerHeight + 8 : 8)
    topFade?.opaqueHeight = headerHeight
    topFade?.setHeight(headerHeight + 28)
    textView.textContainerInset = NSSize(
      width: Self.baseTextInset.width * Markdown.zoom, height: Self.baseTextInset.height * Markdown.zoom)
    // Text scrolls under the translucent header and footer; the insets
    // only decide where the first and last lines rest when not scrolled.
    if let scroll = textView.enclosingScrollView {
      let topInset: CGFloat = attachment == .floating || bridgeDegraded ? headerHeight : 8
      scroll.contentInsets = NSEdgeInsets(top: topInset, left: 0, bottom: StatusBar.reservedHeight, right: 0)
      scroll.scrollerInsets = NSEdgeInsets(top: topInset, left: 0, bottom: 0, right: 0)
    }
  }

  /// Height of the title bar plus unified toolbar, which the content
  /// extends under. contentLayoutRect is not laid out yet while the panel
  /// is being built, so the known height is used until it is.
  private var headerHeight: CGFloat {
    let contentHeight = panel.contentRect(forFrameRect: panel.frame).height
    guard panel.contentLayoutRect.height > 0,
      panel.contentLayoutRect.height < contentHeight
    else { return 52 }
    return contentHeight - panel.contentLayoutRect.height
  }

  private func buildPanel() {
    panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
      styleMask: [.titled, .closable, .resizable, .miniaturizable, .nonactivatingPanel, .fullSizeContentView],
      backing: .buffered, defer: false)
    panel.contentMinSize = NSSize(width: 420, height: 240)
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    panel.becomesKeyOnlyIfNeeded = false
    panel.titlebarAppearsTransparent = true
    panel.isMovableByWindowBackground = true
    panel.setFrameAutosaveName("notes-panel")
    panel.delegate = self
    if panel.frame.origin == .zero { panel.center() }

    let scroll = NSScrollView(frame: panel.contentView!.bounds)
    scroll.autoresizingMask = [.width, .height]
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    scroll.automaticallyAdjustsContentInsets = false

    textView = NoteTextView(frame: scroll.bounds)
    textView.textContainer?.replaceLayoutManager(TaskBoxLayoutManager())
    textView.autoresizingMask = [.width]
    textView.isRichText = false
    textView.font = Markdown.baseFont
    textView.linkTextAttributes = [:]
    // Only a background for selections: the default also recolours the
    // text, which would reveal the characters hidden under boxes.
    textView.selectedTextAttributes = [.backgroundColor: Markdown.selection]
    textView.backgroundColor = Markdown.canvas
    panel.backgroundColor = Markdown.canvas
    textView.isAutomaticLinkDetectionEnabled = false
    textView.isAutomaticQuoteSubstitutionEnabled = false
    textView.isAutomaticDashSubstitutionEnabled = false
    textView.isAutomaticTextReplacementEnabled = false
    textView.isAutomaticSpellingCorrectionEnabled = false
    textView.insertionPointColor = Markdown.accent
    textView.allowsUndo = true
    textView.usesFindBar = true
    textView.delegate = self
    textView.onRestyle = { [weak self] in self?.restyle() }
    textView.onCommand = { [weak self] command in
      self?.handle(command)
      return true
    }
    textView.noteLinkTargets = { [weak self] in self?.noteLinkTargets() ?? [] }
    textView.minSize = NSSize(width: 0, height: scroll.bounds.height)
    textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    textView.isVerticallyResizable = true
    textView.textContainer?.widthTracksTextView = true

    scroll.documentView = textView
    applyTextContainerInset()
    panel.contentView?.addSubview(scroll)
    codeBlocks = CodeBlockOverlay(textView: textView)
    links = LinkController(textView: textView)

    zoomHUD = ZoomHUD()
    zoomHUD.install(in: panel.contentView!)
    zoomHUD.setTopInset(headerHeight + 8)

    titlebarChrome = TitlebarChrome { [weak self] command in self?.handle(command) }
    titlebarChrome.onSettings = { [weak self] anchor in self?.toggleSettings(relativeTo: anchor) }
    titlebarChrome.install(in: panel)
    // Fades under the header and footer so text scrolling beneath them
    // dissolves instead of being clipped.
    let fadeColor = textView.backgroundColor
    let topFade = FadeOverlay(edge: .top)
    topFade.color = fadeColor
    topFade.install(in: panel.contentView!, height: headerHeight + 28)
    self.topFade = topFade
    let bottomFade = FadeOverlay(edge: .bottom)
    bottomFade.color = fadeColor
    bottomFade.install(in: panel.contentView!, height: StatusBar.reservedHeight + 34)
    applyTextContainerInset()
    statusBar = StatusBar { [weak self] in self?.handle("format") }
    statusBar.install(in: panel.contentView!)

    palette = ActionPalette(actions: Self.commandActions) { [weak self] command in
      self?.handle(command)
    }
    settingsPopover = SettingsPopover(settings: settings)
    settingsPopover.run = { [weak self] command in self?.handle(command) }
    settings.onChange = { [weak self] in self?.settingsPopover.refresh() }

    editorRoot = panel.contentView

    bridge = FocusBridgeClient()
    bridge.onStatus = { [weak self] status in self?.bridgeStatus(status) }
    bridge.onActionProblem = { [weak self] message in
      self?.zoomHUD.show(text: message)
    }
    // .common keeps the notch lease alive while a native menu tracks the
    // pointer: eventTracking would starve a default-mode timer for as long
    // as the menu is open, which outlives the daemon's 3-second TTL.
    let bridgeTickTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
      self?.bridgeTick()
    }
    RunLoop.main.add(bridgeTickTimer, forMode: .common)
    bridgeTimer = bridgeTickTimer
    // The launch sweep clears pads a previous run left; this one
    // collects a pad once it has sat unedited for scratchTTL.
    let sweep = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
      self?.sweepScratch()
    }
    RunLoop.main.add(sweep, forMode: .common)
    scratchTimer = sweep
  }

  private static let commandActions: [PaletteAction] = [
    PaletteAction(title: "Open Settings", keys: "⌘,", symbol: "gearshape", command: "settings"),
    PaletteAction(title: "New Note", keys: "⌘N", symbol: "plus", command: "new"),
    PaletteAction(title: "New Scratch Note", keys: "⇧⌘N", symbol: "timer", command: "scratch"),
    PaletteAction(title: "Open Today's Note", keys: "", symbol: "calendar", command: "today"),
    PaletteAction(title: "Duplicate Note", keys: "⌘D", symbol: "doc.on.doc", command: "duplicate"),
    PaletteAction(title: "Browse Notes", keys: "⌘P", symbol: "square.grid.2x2", command: "browse"),
    PaletteAction(title: "Previous Note", keys: "⌘[", symbol: "arrow.left.circle", command: "prev"),
    PaletteAction(title: "Next Note", keys: "⌘]", symbol: "arrow.right.circle", command: "next"),
    PaletteAction(title: "Toggle Task", keys: "⌘↩", symbol: "checkmark.circle", command: "toggle-task"),
    PaletteAction(title: "Find in Note", keys: "⌘F", symbol: "magnifyingglass", command: "find"),
    PaletteAction(title: "Copy Note", keys: "⇧⌘C", symbol: "doc.on.clipboard", command: "copy"),
    PaletteAction(title: "Reveal in Finder", keys: "", symbol: "folder", command: "reveal"),
    PaletteAction(title: "Archive Note", keys: "⌃X", symbol: "archivebox", command: "archive"),
    PaletteAction(title: "Delete Note", keys: "", symbol: "trash", command: "delete"),
    PaletteAction(title: "Archived Notes", keys: "", symbol: "archivebox.circle", command: "archived"),
    PaletteAction(title: "Recently Deleted", keys: "", symbol: "trash.circle", command: "deleted"),
    PaletteAction(title: "Hide Window", keys: "⎋", symbol: "eye.slash", command: "hide"),
    PaletteAction(title: "Zoom In", keys: "⌘+", symbol: "plus.magnifyingglass", command: "zoom-in"),
    PaletteAction(title: "Zoom Out", keys: "⌘-", symbol: "minus.magnifyingglass", command: "zoom-out"),
    PaletteAction(title: "Actual Size", keys: "⌘0", symbol: "1.magnifyingglass", command: "zoom-reset"),
    PaletteAction(title: "Minimize Window", keys: "⌘M", symbol: "minus.square", command: "minimize"),
    PaletteAction(title: "Formatting…", keys: "", symbol: "textformat", command: "format"),
  ]

  // MARK: Commands

  func handle(_ command: String) {
    switch command {
    case "toggle":
      if attachment != .floating, !bridgeDegraded {
        // Attached: expand and put Notes on top, even over the Focus tab;
        // only a toggle while Notes itself is expanded collapses.
        if attached?.expanded == true && attached?.tab == .notes { hide() } else { show() }
        return
      }
      // A miniaturized panel is not considered visible in the usual sense
      // (it's parked in the Dock), so treat it like "hidden": restore it
      // rather than trying to hide it again.
      panel.isVisible && !panel.isMiniaturized ? hide() : show()
    case "show":
      show()
    case "hide":
      hide()
    case "new":
      newNote()
      show()
    case "scratch":
      newScratchNote()
      show()
    case "today":
      openToday()
      show()
    case "prev":
      move(by: 1)
    case "next":
      move(by: -1)
    case "browse":
      hide()
      NSWorkspace.shared.open(URL(string: "raycast://extensions/c-wenlong/notes/browseNotes")!)
    case "toggle-task":
      toggleTaskOnCurrentLine()
    case "settings":
      openSettings(nil)
    case "palette":
      settingsPopover.close()
      if palette.isVisible {
        palette.hide()
      } else {
        palette.show(over: activePanel)
      }
    case "format":
      settingsPopover.close()
      palette.hide()
      if statusBar.isFormatBarVisible {
        statusBar.hideFormatBar()
      } else {
        statusBar.showFormatBar { [weak self] format in self?.applyFormat(format) }
      }
    case "duplicate":
      duplicateNote()
    case "find":
      let item = NSMenuItem()
      item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
      textView.performFindPanelAction(item)
    case "copy":
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(textView.string, forType: .string)
    case "reveal":
      if let path = currentPath {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
      }
    case "delete":
      removeNote(archive: false)
    case "archive":
      removeNote(archive: true)
    case "archived":
      hide()
      NSWorkspace.shared.open(URL(string: "raycast://extensions/c-wenlong/notes/archivedNotes")!)
    case "deleted":
      hide()
      NSWorkspace.shared.open(URL(string: "raycast://extensions/c-wenlong/notes/recentlyDeleted")!)
    case "zoom-in":
      zoomIn(nil)
    case "zoom-out":
      zoomOut(nil)
    case "zoom-reset":
      zoomReset(nil)
    case "minimize":
      // Attached windows are borderless: collapse, never park in the Dock.
      attachment == .floating ? panel.performMiniaturize(nil) : hide()
    case "quit":
      NSApp.terminate(nil)
    default:
      if let format = FormatOptions.format(forCommand: command) {
        applyFormat(format)
      } else if settings.handle(command) {
        return
      } else if command.hasPrefix("open ") {
        let path = String(command.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        open(path)
        show()
      }
    }
  }

  /// The window commands address now: the floating panel, or the
  /// attached one while the editor lives in it.
  private var activePanel: NSWindow {
    if attachment != .floating, !bridgeDegraded, let attached { return attached.window }
    return panel
  }

  private func show() {
    refreshList()
    if currentPath == nil {
      if let first = notes.first { load(first.path) } else { newNote() }
    }
    if attachment != .floating, !bridgeDegraded {
      attached?.expand(tab: .notes, pinned: true)
      activePanel.makeFirstResponder(textView)
      return
    }
    if panel.isMiniaturized { panel.deminiaturize(nil) }
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(textView)
  }

  @objc private func openSettings(_ sender: Any?) {
    let anchor: NSView
    if let attached, !bridgeDegraded, attachment != .floating {
      if !attached.expanded { show() }
      anchor = attached.header.settingsAnchor
    } else {
      if !panel.isVisible { show() }
      anchor = titlebarChrome.settingsAnchor
    }
    toggleSettings(relativeTo: anchor)
  }

  private func toggleSettings(relativeTo anchor: NSView) {
    if let attached, anchor.window === attached.window {
      attached.select(tab: attached.tab, pinned: true)
    }
    palette.hide()
    codeBlocks.closePicker()
    links.close()
    statusBar.hideFormatBar()
    settingsPopover.toggle(relativeTo: anchor)
  }

  private func hide() {
    settingsPopover.close()
    palette.hide()
    codeBlocks.closePicker()
    links.close()
    saveNow()
    if attachment != .floating, !bridgeDegraded {
      // Attached: "hidden" is just collapsed; the strip or the status
      // item stays visible.
      attached?.collapse()
      return
    }
    panel.orderOut(nil)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    hide()
    return false
  }

  // MARK: Attachment and the Focus bridge

  /// Moves the editor between the floating panel and the attached window
  /// for `value` (menu bar or notch). Returns false only when the move
  /// cannot happen, so the setting keeps the old value.
  @discardableResult
  private func applyAttachment(_ value: NoteAttachment, announce: Bool = true) -> Bool {
    let previous = attachment
    let editorWasOpen = (panel.isVisible && !panel.isMiniaturized) || attached?.expanded == true
    guard value != previous || attached == nil else { return true }
    settingsPopover?.close()
    // Child panels out of the way before their parent changes hands.
    palette.hide()
    codeBlocks.closePicker()
    links.close()
    saveNow()
    if previous != .floating {
      bridge.release()
      attached?.detachEditor()
      attached?.collapse()
      attached?.window.orderOut(nil)
      attached = nil
      wasSharing = false
      bridgeDegraded = false
      fallbackHUDShown = false
    }
    attachment = value
    switch value {
    case .floating:
      menuBarItem?.remove()
      menuBarItem = nil
      restoreFloatingEditor()
      if editorWasOpen {
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textView)
      } else {
        panel.orderOut(nil)
      }
    case .menuBar, .notch:
      let host = AttachedPanel(mode: value)
      host.onSettings = { [weak self] anchor in self?.toggleSettings(relativeTo: anchor) }
      host.run = { [weak self] command in self?.handle(command) }
      host.onFocusAction = { [weak self] action, seconds in self?.focusAction(action, seconds: seconds) }
      host.onResign = { [weak self] in self?.hide() }
      attached = host
      host.windowTitle = panel.title
      host.update(session: bridge.last.display == "notch" ? bridge.last.session : nil, actions: bridge.last.actions)
      if value == .menuBar {
        if menuBarItem == nil {
          menuBarItem = MenuBarItem()
          menuBarItem?.onToggle = { [weak self] in self?.handle("toggle") }
        }
        host.anchor = { [weak self] in self?.menuBarItem?.anchor }
      } else {
        menuBarItem?.remove()
        menuBarItem = nil
      }
      panel.orderOut(nil)
      host.attach(root: editorRoot)
      topFade?.isHidden = true
      applyTextContainerInset()
      host.begin()
      if editorWasOpen {
        host.expand(tab: .notes, pinned: true)
        host.window.makeFirstResponder(textView)
      }
      if value == .notch {
        // An unchanged probe does not emit onStatus, so a new host must
        // apply the cached compatibility before asking for fresh status.
        bridgeStatus(bridge.last)
        probeCountdown = 0
        bridge.probe()
      }
    }
    if announce && !bridgeDegraded { zoomHUD.show(text: value.announcement) }
    return true
  }

  /// AppKit can keep the attached host's size when a content view returns.
  /// Restore the floating size before measuring the toolbar or laying out fades.
  private func restoreFloatingEditor() {
    attached?.detachEditor()
    editorRoot.removeFromSuperview()
    // Moving the view into an attached host does not clear NSWindow's
    // contentView reference. Clear it so assigning the same view reparents it.
    panel.contentView = nil
    panel.contentView = editorRoot
    editorRoot.frame = NSRect(origin: .zero, size: panel.contentRect(forFrameRect: panel.frame).size)
    editorRoot.isHidden = false
    editorRoot.layoutSubtreeIfNeeded()
    topFade?.isHidden = false
    applyTextContainerInset()
  }

  /// The editor comes back from the attached window when the bridge is
  /// degraded: floating keeps the session's controls and the native Focus
  /// island from overlapping ours.
  private func enterFallback(_ message: String) {
    guard !bridgeDegraded else { return }
    settingsPopover.close()
    let wasVisible = (panel.isVisible && !panel.isMiniaturized) || attached?.expanded == true
    let wasForeground = panel.isKeyWindow || attached?.window.isKeyWindow == true
      || (attached?.expanded == true && attached?.pinned == true)
    bridgeDegraded = true
    attached?.collapse()
    attached?.window.orderOut(nil)
    restoreFloatingEditor()
    if wasVisible {
      if wasForeground {
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textView)
      } else {
        panel.orderFront(nil)
      }
    }
    if !fallbackHUDShown {
      fallbackHUDShown = true
      zoomHUD.show(text: message)
    }
  }

  /// The daemon speaks the bridge again: sharing or a Notes-only notch is safe.
  private func exitFallback() {
    guard bridgeDegraded, let attached, attachment == .notch else { return }
    settingsPopover.close()
    let editorWasOpen = panel.isVisible && !panel.isMiniaturized
    bridgeDegraded = false
    fallbackHUDShown = false
    panel.orderOut(nil)
    topFade?.isHidden = true
    attached.attach(root: editorRoot)
    applyTextContainerInset()
    attached.begin()
    if editorWasOpen {
      attached.expand(tab: .notes, pinned: true)
      attached.window.makeFirstResponder(textView)
    }
  }

  /// The bridge's view of the daemon: drives the shared session's UI and
  /// the degraded fallback.
  private func bridgeStatus(_ status: FocusBridgeStatus) {
    guard attachment == .notch else { return }
    let sharing = wasSharing
    wasSharing = status.claimed
    if status.present, !status.compatible {
      attached?.update(session: nil)
      enterFallback("Focus needs an update before it can share the notch")
      return
    }
    if !status.present, sharing {
      attached?.update(session: nil)
      enterFallback("Focus went away; floating until it is back")
      return
    }
    if status.present, status.compatible { exitFallback() }
    attached?.update(session: status.display == "notch" ? status.session : nil, actions: status.actions)
  }

  /// Once a second: renew the lease while the notch is ours and healthy,
  /// or probe while we are waiting on the daemon to become compatible.
  private func bridgeTick() {
    guard attachment == .notch else { return }
    attached?.updateChrome()
    let status = bridge.last
    if bridgeDegraded || !status.present || !status.compatible || status.display != "notch" {
      probeCountdown -= 1
      if probeCountdown <= 0 {
        probeCountdown = 3
        bridge.probe()
      }
      return
    }
    bridge.tick(active: true)
  }

  /// A Focus control on the Focus tab dispatches through the bridge.
  private func focusAction(_ action: String, seconds: Int?) {
    guard let session = attached?.session else { return }
    bridge.action(action, session: session, seconds: seconds)
  }

  /// Displays moved or changed: the attached anchors are recomputed.
  @objc private func screensChanged() {
    attached?.screensChanged()
  }

  /// NOTES_PANEL_DEBUG only: one JSON line of where the window is, so
  /// isolated live checks can assert on it without reading the UI.
  func debugStatus() -> String {
    let fields: [String] = [
      "\"attachment\": \"\(attachment.rawValue)\"",
      "\"expanded\": \(attached?.expanded == true)",
      "\"tab\": \"\(attached?.tab == .focus ? "focus" : "notes")\"",
      "\"degraded\": \(bridgeDegraded)",
      "\"claimed\": \(bridge?.last.claimed == true)",
      "\"focusDisplay\": \"\(bridge?.last.display ?? "")\"",
      "\"session\": \(attached?.session != nil)",
      "\"scratch\": \(currentPath.map { isScratchNote($0) } ?? false)",
      "\"panelVisible\": \(panel.isVisible && !panel.isMiniaturized)",
    ]
    return "{" + fields.joined(separator: ", ") + "}"
  }

  // MARK: Note list and navigation

  /// Re-reads the folder so the order reflects the latest edits, keeping
  /// the open note selected even if it moved.
  private func refreshList() {
    migrateNamesIfNeeded()
    purgeTrashIfDue()
    notes = listNotes()
    // A scratch pad is never in the list; it stays the open note until
    // its file is actually gone.
    if let current = currentPath, !notes.contains(where: { $0.path == current }),
      !(isScratchNote(current) && diskFiles.fileExists(atPath: current))
    {
      currentPath = nil
      loadedText = ""
    }
    updateTitle()
  }

  private var lastTrashPurge: Date?

  /// At most hourly: trashed notes past 30 days move to the macOS Trash.
  private func purgeTrashIfDue() {
    if let last = lastTrashPurge, Date().timeIntervalSince(last) < 3600 { return }
    lastTrashPurge = Date()
    TrashArchive.purgeExpired(in: notesDir, fm: diskFiles)
  }

  private var currentIndex: Int? {
    guard let current = currentPath else { return nil }
    return notes.firstIndex(where: { $0.path == current })
  }

  private func move(by delta: Int) {
    saveNow()
    guard !notes.isEmpty else { return }
    let index = ((currentIndex ?? 0) + delta + notes.count) % notes.count
    load(notes[index].path)
  }

  private func open(_ requested: String) {
    saveNow()
    refreshList()
    // A path from before the names were migrated (Browse Notes on the
    // first launch) opens the note under its new name.
    let path = existingNote(at: requested) ?? requested
    if !notes.contains(where: { $0.path == path }), !isScratchNote(path) {
      notes.insert(Note(path: path, modified: Date()), at: 0)
    }
    load(path)
  }

  /// Copies the open note. The heading gets " copy" appended and a
  /// generated filename follows that heading's slug (with an id of its
  /// own), so the title-driven rename on the next save leaves the copy's
  /// name alone.
  private func duplicateNote() {
    saveNow()
    guard let path = currentPath, textView.isEditable else {
      NSSound.beep()
      return
    }
    let filename = (path as NSString).lastPathComponent
    let directory = (path as NSString).deletingLastPathComponent
    var text = loadedText
    var copyName = "\((filename as NSString).deletingPathExtension) copy.md"

    // The copy's title line (heading or not) gets " copy", so the two
    // notes read apart in the title bar and in Browse Notes.
    if let titleRange = Titles.titleLineRange(of: text) {
      let line = (text as NSString).substring(with: titleRange)
      let trimmed = line.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
      text = (text as NSString).replacingCharacters(in: titleRange, with: trimmed + " copy")
    }
    if let generated = NoteNames.parse(filename) {
      let slug = Titles.firstLine(of: text).map(slugify) ?? generated.slug
      copyName = NoteNames.filename(stamp: generated.stamp, id: freshID(in: directory), slug: slug)
    }

    let copyPath = uniquePath(for: copyName, in: directory)
    do {
      try text.write(toFile: copyPath, atomically: false, encoding: .utf8)
    } catch {
      NSSound.beep()
      return
    }
    refreshList()
    load(copyPath)
    let id = NoteNames.parse((copyPath as NSString).lastPathComponent)?.id
    registerFileUndo("Duplicate Note") { me in me.discardCreatedNote(at: copyPath, id: id, action: "Duplicate Note", returningTo: path) }
  }

  /// Moves the open note to the notes folder's `.trash` (kept 30 days,
  /// restored from Recently Deleted) or to its `archive`, with no
  /// confirmation, then shows the newest remaining note. ⌘Z puts it back.
  private func removeNote(archive: Bool) {
    guard let path = currentPath else { return }
    saveNow()
    watcher?.cancel()
    watcher = nil
    let moved: String
    do {
      moved = archive ? try TrashArchive.archive(path, fm: diskFiles) : try TrashArchive.trash(path, fm: diskFiles)
    } catch {
      NSSound.beep()
      watch(path)
      return
    }
    currentPath = nil
    loadedText = ""
    refreshList()
    if let first = notes.first { load(first.path) } else { newNote() }
    let action = archive ? "Archive Note" : "Delete Note"
    registerFileUndo(action) { me in me.restoreNote(from: URL(fileURLWithPath: moved), to: path, archive: archive) }
  }

  /// Undo of an archive or delete: moves the note back to its old path — when the
  /// name was taken since, what sits there is left alone and just opens —
  /// and shows it again, its own undo stack intact. Its id stays retired:
  /// the log is append-only and the worst case is the id is never reused.
  private func restoreNote(from trashed: URL, to path: String, archive: Bool) {
    saveNow()
    guard !diskFiles.fileExists(atPath: path) else {
      refreshList()
      open(path)
      show()
      return
    }
    do {
      try diskFiles.moveItem(at: trashed, to: URL(fileURLWithPath: path))
    } catch {
      NSSound.beep()
      return
    }
    refreshList()
    open(path)
    show()
    // ⌘Z on the restored note archives or deletes it again, which leaves
    // a restore step on the next note's stack in turn: the action undoes
    // both ways.
    registerFileUndo(archive ? "Archive Note" : "Delete Note") { me in me.removeNote(archive: archive) }
  }

  /// A fresh pad for text transfers and markdown previews: a hidden
  /// `.scratch-<id>.md` in the notes folder (see `isScratchNote`). The
  /// sweep deletes it once it has sat unedited for scratchTTL.
  private func newScratchNote() {
    saveNow()
    let previous = currentPath
    let path = uniquePath(for: ".scratch-\(freshID(in: notesDir)).md")
    do {
      try diskFiles.createDirectory(atPath: notesDir, withIntermediateDirectories: true)
      try "# Scratch\n".write(toFile: path, atomically: false, encoding: .utf8)
    } catch {
      NSSound.beep()
      panel.title = "Cannot write to \(notesDir)"
      return
    }
    load(path)
    registerFileUndo("New Scratch Note") { me in me.discardCreatedNote(at: path, id: nil, action: "New Scratch Note", returningTo: previous) }
  }

  /// Deletes every pad idle for longer than scratchTTL, except the open
  /// one (an open pad is still in use). Permanently: a pad is disposable
  /// by definition and the Trash should not fill with hidden files.
  /// Runs at launch and once a minute.
  func sweepScratch() {
    for path in expiredScratchNotes(in: notesDir, olderThan: scratchTTL) where path != currentPath {
      try? diskFiles.removeItem(atPath: path)
    }
  }

  private func newNote() {
    saveNow()
    let previous = currentPath
    let path = uniquePath(for: NoteNames.filename(stamp: NoteNames.timestamp(), id: freshID(in: notesDir), slug: "untitled"))
    do {
      try diskFiles.createDirectory(atPath: notesDir, withIntermediateDirectories: true)
      try "# \n".write(toFile: path, atomically: false, encoding: .utf8)
    } catch {
      NSSound.beep()
      panel.title = "Cannot write to \(notesDir)"
      return
    }
    refreshList()
    load(path)
    textView.setSelectedRange(NSRange(location: 2, length: 0))
    let id = NoteNames.parse((path as NSString).lastPathComponent)?.id
    registerFileUndo("New Note") { me in me.discardCreatedNote(at: path, id: id, action: "New Note", returningTo: previous) }
  }

  /// Undo of a create (new, scratch, duplicate): removes the file the
  /// action made — permanently for a scratch pad, like the sweep, to the
  /// Trash otherwise — and returns to the note that was open, where ⌘Z
  /// brings the note back. A title rename since the create is followed
  /// by id so the right file goes; a removal that fails keeps the note,
  /// its undo stack and everything else, with just a beep.
  private func discardCreatedNote(at createdPath: String, id: String?, action: String, returningTo previous: String?) {
    saveNow()
    watcher?.cancel()
    watcher = nil
    refreshList()
    var path = createdPath
    if !diskFiles.fileExists(atPath: path), let id,
      let renamed = notes.first(where: {
        NoteNames.parse(($0.path as NSString).lastPathComponent)?.id == id
      })
    {
      path = renamed.path
    }
    if diskFiles.fileExists(atPath: path) {
      // Keep enough to bring the note back: the Trash url, or for a pad
      // (removed permanently) its text.
      let text = isScratchNote(path) ? textView.string : nil
      var trashedURL: NSURL?
      do {
        if isScratchNote(path) {
          try diskFiles.removeItem(atPath: path)
        } else {
          try diskFiles.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &trashedURL)
        }
      } catch {
        NSSound.beep()
        watch(path)
        return
      }
      NoteNames.retireID(of: (path as NSString).lastPathComponent, in: (path as NSString).deletingLastPathComponent)
      undoManagers.removeValue(forKey: createdPath)
      undoManagers.removeValue(forKey: path)
      currentPath = nil
      refreshList()
      landBack(previous: previous)
      // ⌘Z on the note we land on puts the created file back, and that
      // registers this discard again: the action undoes both ways.
      registerFileUndo(action) { me in
        me.recreateNote(at: path, trashed: trashedURL as URL?, text: text, id: id, action: action)
      }
      return
    }
    // The file is already gone; just go back.
    undoManagers.removeValue(forKey: createdPath)
    undoManagers.removeValue(forKey: path)
    currentPath = nil
    refreshList()
    landBack(previous: previous)
  }

  /// Undo of a discard: brings the created file back — moved out of the
  /// Trash, or written again for a permanently removed pad — and opens
  /// it with the same discard step on its stack. A name taken since is
  /// left alone and just opens.
  private func recreateNote(at path: String, trashed: URL?, text: String?, id: String?, action: String) {
    saveNow()
    let previous = currentPath
    guard !diskFiles.fileExists(atPath: path) else {
      refreshList()
      open(path)
      show()
      return
    }
    do {
      if let trashed {
        try diskFiles.moveItem(at: trashed, to: URL(fileURLWithPath: path))
      } else {
        try (text ?? "").write(toFile: path, atomically: false, encoding: .utf8)
      }
    } catch {
      NSSound.beep()
      return
    }
    refreshList()
    open(path)
    show()
    registerFileUndo(action) { me in me.discardCreatedNote(at: path, id: id, action: action, returningTo: previous) }
  }

  /// Where an undo stands when the note it stood on is gone: the note
  /// open before it, the newest remaining one, or an empty editor —
  /// made read-only, since a text with no path could never save.
  private func landBack(previous: String?) {
    if let previous, diskFiles.fileExists(atPath: previous) {
      open(previous)
    } else if let first = notes.first {
      load(first.path)
    } else {
      bufferPath = nil
      loadedText = ""
      textView.isEditable = false
      // The removed note's stack may still be attached; clearing the
      // buffer is nobody's edit.
      let stale = textView.undoManager
      stale?.disableUndoRegistration()
      textView.string = ""
      if stale?.isUndoRegistrationEnabled == false { stale?.enableUndoRegistration() }
      updateTitle()
    }
  }

  /// Adds one undo step to the open note's stack that reverses a
  /// file-level action (a trash, a create), so the next ⌘Z replays it.
  /// The event's open group is closed first so the step always stands
  /// alone — ⌘Z undoes exactly it even when several steps land in one
  /// run of the run loop.
  private func registerFileUndo(_ action: String, _ handler: @escaping (PanelController) -> Void) {
    guard let manager = textView.undoManager else { return }
    if manager.groupingLevel == 1 {
      // Close the event's open group so the step undoes alone even when
      // several file steps land in one run of the run loop.
      manager.endUndoGrouping()
      manager.beginUndoGrouping()
    }
    manager.beginUndoGrouping()
    manager.setActionName(action)
    manager.registerUndo(withTarget: self, handler: handler)
    manager.endUndoGrouping()
  }

  /// The undo stack for `path`, made on first use; the text view's
  /// `undoManager` returns it while the note is open.
  private func undoManager(for path: String) -> UndoManager {
    if let manager = undoManagers[path] { return manager }
    let manager = UndoManager()
    undoManagers[path] = manager
    return manager
  }

  /// Today's daily note, `YYYY-MM-DD.md`, created on first use with the
  /// same date heading Browse Notes and Tasks write (createDailyIfMissing
  /// in src/lib/notes.ts). The create is exclusive, so a note the
  /// extension makes at the same moment is never overwritten.
  private func openToday() {
    saveNow()
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    let day = formatter.string(from: Date())
    let path = (notesDir as NSString).appendingPathComponent(day + ".md")
    if !diskFiles.fileExists(atPath: path) {
      guard createDailyNote(at: path, heading: "# \(day)\n\n") else {
        NSSound.beep()
        panel.title = "Cannot write to \(notesDir)"
        return
      }
      refreshList()
    }
    load(path)
  }

  /// Creates the daily note with `heading` so that it appears complete in
  /// one step and an existing note is never touched: the heading goes to
  /// a hidden temporary file (not `.md`, so Browse Notes ignores it) that
  /// is linked into place, or, where the filesystem has no hard links,
  /// into an exclusively created file. Returns false when nothing could
  /// be written; true when the note now exists, whoever made it.
  private func createDailyNote(at path: String, heading: String) -> Bool {
    try? diskFiles.createDirectory(atPath: notesDir, withIntermediateDirectories: true)
    let temp = (notesDir as NSString).appendingPathComponent(".today-\(UUID().uuidString).tmp")
    defer { unlink(temp) }
    guard (try? heading.write(toFile: temp, atomically: false, encoding: .utf8)) != nil else { return false }
    if link(temp, path) == 0 { return true }
    if errno == EEXIST { return true }
    // No hard links here: create exclusively and write the heading whole.
    let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    if fd < 0 { return errno == EEXIST }
    defer { close(fd) }
    let bytes = Array(heading.utf8)
    let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    if written != bytes.count {
      unlink(path)
      return false
    }
    return true
  }

  // MARK: Loading and saving

  private func load(_ path: String) {
    rememberCollapsedToggles()
    if let shown = bufferPath, textView.isEditable {
      lastShownText[shown] = textView.string
    }
    currentPath = path
    bufferPath = path
    // The note gets its own undo stack; filling the view with its text
    // is not an edit of ours, so the stack sees nothing of the load.
    let noteUndo = undoManager(for: path)
    noteUndo.disableUndoRegistration()
    // A restyle path can flip registration back on itself; only put the
    // flag back if it is still off.
    defer {
      if !noteUndo.isUndoRegistrationEnabled { noteUndo.enableUndoRegistration() }
    }
    textView.noteUndoManager = noteUndo
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
      // Not UTF-8 (or unreadable): show it read-only so nothing here can
      // overwrite or copy a file we cannot represent.
      loadedText = ""
      textView.string = ""
      textView.isEditable = false
      codeBlocks.update()
      watch(path)
      panel.title = "Cannot read \((path as NSString).lastPathComponent) as UTF-8"
      return
    }
    textView.isEditable = true
    loadedText = text
    // The stack only describes the buffer we last showed; a file changed
    // while the note was closed makes its steps splice the wrong text.
    if let shown = lastShownText[path], shown != text {
      noteUndo.removeAllActions()
    }
    lastShownText[path] = text
    // Setting the string resets the caret; keep relocation off for that,
    // then place the caret with relocation on (so it never rests on a
    // fence) but with fence edits off (so opening a note never changes it).
    textView.suppressFenceRelocation = true
    textView.string = text
    textView.suppressFenceRelocation = false
    textView.restoreCollapsedToggles(collapsedToggles[path] ?? [])
    restyle()
    textView.suppressFenceEdits = true
    textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
    textView.suppressFenceEdits = false
    textView.scrollToEndOfDocument(nil)
    codeBlocks.update()
    watch(path)
    updateTitle()
  }

  func textDidChange(_ notification: Notification) {
    restyle()
    saveTimer?.invalidate()
    saveTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
      self?.saveNow()
    }
    updateTitle()
  }

  /// Writes unsaved text. Returns false when the write failed, in which
  /// case the text stays dirty and the next save retries.
  @discardableResult
  private func saveNow() -> Bool {
    saveTimer?.invalidate()
    guard let path = currentPath, textView.isEditable else { return true }
    let text = textView.string
    guard text != loadedText else { return true }
    do {
      try text.write(toFile: path, atomically: false, encoding: .utf8)
      loadedText = text
      renameToMatchTitleIfNeeded()
      updateTitle()
      return true
    } catch {
      NSSound.beep()
      return false
    }
  }

  /// Generated filenames follow the note's first line (its title), as
  /// the Raycast extension does. Only the slug changes; the id stays, and
  /// links to the old name in the notes folder follow.
  private func renameToMatchTitleIfNeeded() {
    guard let path = currentPath, let titleText = Titles.firstLine(of: loadedText) else { return }
    let filename = (path as NSString).lastPathComponent
    let directory = (path as NSString).deletingLastPathComponent
    guard
      let next = NoteNames.renamed(
        filename, title: titleText, newID: { self.freshID(in: directory) },
        exists: { diskFiles.fileExists(atPath: (directory as NSString).appendingPathComponent($0)) })
    else { return }
    let nextPath = uniqueNotePath(for: next, in: directory, renaming: true)
    guard nextPath != path, (try? diskFiles.moveItem(atPath: path, toPath: nextPath)) != nil else { return }
    currentPath = nextPath
    bufferPath = nextPath
    if let manager = undoManagers.removeValue(forKey: path) {
      undoManagers[nextPath] = manager
    }
    if let shown = lastShownText.removeValue(forKey: path) {
      lastShownText[nextPath] = shown
    }
    if let index = notes.firstIndex(where: { $0.path == path }) {
      notes[index] = Note(path: nextPath, modified: Date())
    }
    watch(nextPath)
    rewriteLinks(after: [path: nextPath])
    updateTitle()
  }

  /// An id no note in `directory` carries, and none the log names or retired.
  private func freshID(in directory: String) -> String {
    NoteNames.newID(avoiding: NoteNames.usedIDs(in: directory))
  }

  /// After the window renamed notes (`moves`, old path to new): every link
  /// to them in a note under the notes folder points at the new name
  /// (NoteNames.rewriteLinks: atomic writes, modification dates move on).
  /// The open note is rewritten in the window instead (one undo step) and
  /// saved the usual way.
  private func rewriteLinks(after moves: [String: String]) {
    guard !moves.isEmpty else { return }
    NoteNames.rewriteLinks(underRoot: notesDir, moves: moves, skipping: currentPath)
    rewriteOpenNoteLinks(moves)
  }

  private func rewriteOpenNoteLinks(_ moves: [String: String]) {
    guard !moves.isEmpty, let current = currentPath, textView.isEditable else { return }
    let text = textView.string
    if let updated = NoteNames.rewriteLinks(in: text, directory: (current as NSString).deletingLastPathComponent, moves: moves),
      let edit = NoteNames.edit(from: text, to: updated, caret: textView.selectedRange().location)
    {
      textView.apply(edit)
    }
  }

  /// The folder whose names are fully brought up to date (`migrateNames`).
  private var migratedFolder: String?

  /// Generated names from before ids get one (NoteNames.migrateFolder),
  /// with the renames logged in `.note-renames.jsonl` and links to them
  /// rewritten. Only the notes folder itself is renamed in; daily and
  /// hand-named notes stay as they are. Until a run completes, every
  /// listing tries again; after that, once per folder per launch.
  private func migrateNamesIfNeeded() {
    guard migratedFolder != notesDir else { return }
    saveNow()
    let outcome = NoteNames.migrateFolder(notesDir, root: notesDir, openPath: currentPath)
    if let current = currentPath, let moved = outcome.renamed[current] {
      currentPath = moved
      watch(moved)
    }
    rewriteOpenNoteLinks(outcome.rewritten)
    if outcome.complete { migratedFolder = notesDir }
  }

  /// Reloads when another program edits the open note and we have no
  /// unsaved changes of our own.
  private func watch(_ path: String) {
    watcher?.cancel()
    watcher = nil
    let fd = Darwin.open(path, O_EVTONLY)
    guard fd >= 0 else { return }
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
    source.setEventHandler { [weak self] in
      guard let self, self.currentPath == path else { return }
      if source.data.contains(.delete) || source.data.contains(.rename) {
        let unsaved = self.textView.string != self.loadedText
        if diskFiles.fileExists(atPath: path) {
          // Replaced in place (editors that save via rename): our fd points
          // at the old inode, so watch the new file and pick up its text.
          self.watch(path)
          if !unsaved { self.reloadFromDisk(path) }
          return
        }
        if unsaved {
          // Gone while we still hold edits: write them back rather than
          // dropping them, then keep editing the recreated file.
          do {
            try self.textView.string.write(toFile: path, atomically: false, encoding: .utf8)
            self.loadedText = self.textView.string
            self.watch(path)
          } catch {
            NSSound.beep()  // still dirty; the next save retries
          }
          self.updateTitle()
          return
        }
        self.currentPath = nil
        self.refreshList()
        if let first = self.notes.first { self.load(first.path) } else { self.newNote() }
        return
      }
      self.reloadFromDisk(path)
    }
    source.setCancelHandler { close(fd) }
    source.resume()
    watcher = source
  }

  /// Takes the on-disk text when it changed and we have nothing unsaved.
  private func reloadFromDisk(_ path: String) {
    if !textView.isEditable {
      // Was undecodable; if it reads as UTF-8 now, open it for real.
      if (try? String(contentsOfFile: path, encoding: .utf8)) != nil { load(path) }
      return
    }
    let onDisk = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    guard onDisk != loadedText, textView.string == loadedText else { return }
    let selection = textView.selectedRange()
    let collapsed = textView.collapsedToggleKeys()
    loadedText = onDisk
    textView.string = onDisk
    textView.restoreCollapsedToggles(collapsed)
    restyle()
    let length = (onDisk as NSString).length
    textView.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
    updateTitle()
  }

  /// Notes the open note's collapsed toggles before another replaces it.
  private func rememberCollapsedToggles() {
    guard let path = currentPath, textView.isEditable else { return }
    collapsedToggles[path] = textView.collapsedToggleKeys()
  }

  // MARK: Editing helpers

  func restyle() {
    guard let storage = textView.textStorage else { return }
    let selection = textView.selectedRange()
    Markdown.apply(to: storage)
    textView.setSelectedRange(selection)
    textView.typingAttributes = [.font: Markdown.baseFont, .foregroundColor: NSColor.labelColor]
    codeBlocks?.update()
    updateStatus()
  }

  /// Formatting picked from the "T" button or ⌘K: focus the note again,
  /// then make the same edit its key would.
  private func applyFormat(_ format: NoteTextView.Format) {
    guard textView.isEditable else {
      NSSound.beep()
      return
    }
    activePanel.makeKeyAndOrderFront(nil)
    activePanel.makeFirstResponder(textView)
    textView.applyFormat(format)
  }

  func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
    guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return false }
    if url.scheme == Markdown.taskScheme {
      if let location = Int(url.lastPathComponent) { toggleTask(atBox: location) }
      return true
    }
    // A link to another note (`[Title](file.md)`) opens it here when the
    // note is in the notes folder, in its default app when it is not; one
    // to a note that is gone beeps rather than going to the browser.
    guard let target = NoteLinks.notePath(for: url, in: currentDirectory) else { return false }
    guard let path = existingNote(at: target) else {
      NSSound.beep()
      return true
    }
    if NoteLinks.opensInWindow(path, root: notesDir) {
      // After the click finishes, so the text is not swapped mid-tracking.
      DispatchQueue.main.async { [weak self] in
        self?.open(path)
        self?.show()
      }
    } else {
      NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
    return true
  }

  /// The folder links in the open note are relative to.
  private var currentDirectory: String {
    currentPath.map { ($0 as NSString).deletingLastPathComponent } ?? notesDir
  }

  /// `path` when the file is there; otherwise the note the migration's
  /// rename log sends its name to, or the one note beside it carrying the
  /// same id (renamed since the link was written).
  private func existingNote(at path: String) -> String? {
    if diskFiles.fileExists(atPath: path) { return path }
    let directory = (path as NSString).deletingLastPathComponent
    let filename = (path as NSString).lastPathComponent
    let names = (try? diskFiles.contentsOfDirectory(atPath: directory)) ?? []
    // A name from before ids: where the migration's log says it went.
    if let log = NoteNames.renameLog(in: directory),
      let logged = NoteLinks.renamedByLog(filename, renames: log.renames, among: names)
    {
      return (directory as NSString).appendingPathComponent(logged)
    }
    return NoteNames.parse(filename)?.id == nil ? nil
      : NoteLinks.noteWithSameID(as: filename, among: names).map { (directory as NSString).appendingPathComponent($0) }
  }

  private static func noteTitle(_ text: String, _ filename: String) -> String { title(of: text, filename: filename) }

  /// Titles the "[[" picker read, by path, with the modification date they
  /// were read at: an unchanged note is not read again.
  private var linkTitles: [String: (modified: Date, title: String)] = [:]

  /// The notes "[[" offers: every other note in the folder, most
  /// recently modified first, titled as the title bar titles them (from
  /// the first few KB of each file).
  private func noteLinkTargets() -> [NoteLinks.Target] {
    let directory = currentDirectory
    let notes = listNotes().filter { $0.path != currentPath }
    var titles: [String: (modified: Date, title: String)] = [:]
    let targets = notes.map { note -> NoteLinks.Target in
      let title: String
      if let cached = linkTitles[note.path], cached.modified == note.modified {
        title = cached.title
      } else {
        var head = NoteLinks.headText(atPath: note.path) ?? ""
        // A note whose first lines are all blank or fences past the limit.
        if Titles.firstLine(of: head) == nil, (head as NSString).length >= NoteLinks.headLimit - 4 {
          head = (try? String(contentsOfFile: note.path, encoding: .utf8)) ?? head
        }
        title = PanelController.noteTitle(head, note.filename)
      }
      titles[note.path] = (note.modified, title)
      return NoteLinks.Target(
        title: title, target: NoteLinks.linkTarget(for: note.path, from: directory), modified: note.modified)
    }
    linkTitles = titles
    return targets
  }

  private func toggleTask(atBox location: Int) {
    textView.toggleTaskMark(at: location)
  }

  private func toggleTaskOnCurrentLine() {
    let text = textView.string as NSString
    let lineRange = text.lineRange(for: NSRange(location: textView.selectedRange().location, length: 0))
    let line = text.substring(with: lineRange)
    if let match = taskPattern.firstMatch(in: line, range: fullRange(line)) {
      let markRange = NSRange(location: lineRange.location + match.range(at: 2).location, length: 1)
      textView.toggleTaskMark(at: markRange.location - 1)
    } else {
      let indent = line.prefix(while: { $0 == " " || $0 == "\t" })
      let insertAt = NSRange(location: lineRange.location + indent.count, length: 0)
      textView.insertText("- [ ] ", replacementRange: insertAt)
    }
  }

  /// The title bar shows just the note's title (with • while unsaved);
  /// its position in the list goes to the bottom bar.
  private func updateTitle() {
    updateStatus()
    guard let path = currentPath else {
      panel.title = "Notes"
      attached?.windowTitle = "Notes"
      titlebarChrome?.setScratch(false)
      return
    }
    titlebarChrome?.setScratch(isScratchNote(path))
    guard textView.isEditable else { return }
    let noteTitle =
      isScratchNote(path) && Titles.firstLine(of: textView.string) == nil
      ? "Scratch"
      : title(of: textView.string, filename: (path as NSString).lastPathComponent)
    let unsaved = textView.string != loadedText ? " •" : ""
    panel.title = noteTitle + unsaved
    attached?.windowTitle = panel.title
  }

  private func updateStatus() {
    let position = currentIndex.map { "\($0 + 1)/\(notes.count)" }
    statusBar?.update(characters: textView.string.count, position: position)
  }
}
