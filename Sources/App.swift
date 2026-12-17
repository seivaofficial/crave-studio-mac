import AppKit

private final class Panel: NSView {
  override var isFlipped: Bool { true }
}

final class StudioApp: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSWindowDelegate {
  private let worker = Worker()
  private var statusItem: NSStatusItem!
  private let panel = Panel(frame: NSRect(x: 0, y: 0, width: 524, height: 420))
  private var window: NSWindow!
  private let current = NSTextField(labelWithString: "Подключаюсь к очереди")
  private let detail = NSTextField(
    wrappingLabelWithString: "Проверяю связь с очередью")
  private let key = NSSecureTextField()
  private let saveButton = NSButton(
    title: "Проверить и сохранить", target: nil, action: #selector(save))
  private let deleteButton = NSButton(
    title: "Удалить ключ…", target: nil, action: #selector(remove))
  private let checkButton = NSButton(
    title: "Проверить связь", target: nil, action: #selector(refresh))
  private var busy = false
  private var wantsSettings = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    installMenus()
    buildWindow()
    worker.display = { [weak self] title, message, stored, busy in
      guard let self else { return }
      self.current.stringValue = title
      self.detail.stringValue = message
      self.detail.toolTip = message
      self.statusItem.button?.toolTip = "Crave Studio Mac · " + title
      self.key.placeholderString = stored ? "Введи новый ключ для замены" : "sk-proj-…"
      self.deleteButton.isHidden = !stored
      self.key.isEnabled = !busy
      self.deleteButton.isEnabled = !busy
      self.checkButton.isEnabled = !busy
      self.busy = busy
      self.updateButton()
    }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(wake),
      name: NSWorkspace.didWakeNotification, object: nil)
    worker.start()
    if wantsSettings || !CommandLine.arguments.contains("--agent") { openWindow() }
  }

  private func installMenus() {
    let main = NSMenu()
    let edit = NSMenu(title: "Правка")
    for (name, action, shortcut) in [
      ("Вырезать", #selector(NSText.cut(_:)), "x"),
      ("Копировать", #selector(NSText.copy(_:)), "c"),
      ("Вставить", #selector(NSText.paste(_:)), "v"),
      ("Выбрать всё", #selector(NSText.selectAll(_:)), "a"),
    ] {
      edit.addItem(withTitle: name, action: action, keyEquivalent: shortcut)
    }
    let appMenu = NSMenu(title: "Crave Studio Mac")
    appMenu.addItem(
      withTitle: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    appMenu.addItem(
      withTitle: "Завершить Crave Studio Mac", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
    main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu
    main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = edit
    NSApp.mainMenu = main
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let icon = NSImage(
      systemSymbolName: "sparkles", accessibilityDescription: "Crave Studio Mac")
    {
      icon.isTemplate = true
      statusItem.button?.image = icon
    } else {
      statusItem.button?.title = "CS"
    }
    let menu = NSMenu()
    menu.addItem(withTitle: "Crave Studio Mac", action: nil, keyEquivalent: "")
    menu.addItem(withTitle: "Настройки на Mac…", action: #selector(openWindow), keyEquivalent: ",")
      .target = self
    menu.addItem(withTitle: "Открыть папку данных", action: #selector(dashboard), keyEquivalent: "")
      .target = self
    let keep = menu.addItem(
      withTitle: "Оставаться на связи при питании от сети", action: #selector(togglePower(_:)),
      keyEquivalent: "")
    keep.state = BackgroundPower.enabled ? .on : .off
    keep.target = self
    menu.addItem(.separator())
    menu.addItem(
      withTitle: "Завершить обработку на Mac", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
    statusItem.menu = menu
  }

  @objc private func togglePower(_ item: NSMenuItem) {
    let enabled = !BackgroundPower.enabled
    UserDefaults.standard.set(enabled, forKey: BackgroundPower.preference)
    item.state = enabled ? .on : .off
    worker.start()
  }
  @objc private func wake(_ notification: Notification) { worker.start() }

  private func buildWindow() {
    window = NSWindow(
      contentRect: panel.frame, styleMask: [.titled, .closable, .miniaturizable],
      backing: .buffered, defer: false)
    window.contentView = panel
    window.title = "Crave Studio Mac"
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.center()
    func place(_ view: NSView, _ x: Int, _ y: Int, _ width: Int, _ height: Int) {
      view.frame = NSRect(x: x, y: y, width: width, height: height)
      panel.addSubview(view)
    }
    func label(
      _ text: String, _ y: Int, _ height: Int, _ size: CGFloat, _ weight: NSFont.Weight,
      _ color: NSColor = .labelColor
    ) {
      let field = NSTextField(wrappingLabelWithString: text)
      field.font = NSFont.systemFont(ofSize: size, weight: weight)
      field.textColor = color
      place(field, 26, y, 472, height)
    }
    let icon = NSImageView()
    icon.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 25, weight: .medium))
    icon.contentTintColor = .systemTeal
    place(icon, 22, 18, 40, 40)
    let header = NSTextField(labelWithString: "Crave Studio Mac")
    header.font = NSFont.systemFont(ofSize: 23, weight: .bold)
    place(header, 69, 22, 420, 32)
    let box = NSBox()
    box.titlePosition = .noTitle
    box.boxType = .custom
    box.cornerRadius = 11
    box.borderWidth = 1
    box.borderColor = .separatorColor
    box.fillColor = .controlBackgroundColor
    place(box, 24, 71, 476, 97)
    current.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
    current.lineBreakMode = .byTruncatingTail
    place(current, 39, 84, 284, 23)
    detail.font = NSFont.systemFont(ofSize: 13)
    detail.textColor = .secondaryLabelColor
    place(detail, 39, 113, 443, 48)
    checkButton.target = self
    checkButton.bezelStyle = .rounded
    place(checkButton, 331, 79, 158, 31)
    label("Ключ проекта OpenAI", 189, 23, 14, .semibold)
    deleteButton.target = self
    deleteButton.isHidden = true
    deleteButton.bezelStyle = .rounded
    place(deleteButton, 362, 182, 143, 32)
    key.placeholderString = "sk-proj-…"
    key.bezelStyle = .roundedBezel
    key.font = .systemFont(ofSize: 15)
    key.controlSize = .large
    key.delegate = self
    key.target = self
    key.action = #selector(save)
    key.setAccessibilityLabel("Ключ OpenAI")
    place(key, 24, 217, 476, 34)
    label(
      "Ключ хранится в «Связке ключей» Mac. Задания очереди расходуют средства проекта OpenAI.\n\(Settings.origin)",
      262, 53, 13, .regular, .secondaryLabelColor)
    let open = NSButton(title: "Папка данных ↗", target: self, action: #selector(dashboard))
    open.bezelStyle = .rounded
    open.controlSize = .large
    place(open, 17, 313, 189, 42)
    saveButton.target = self
    saveButton.bezelStyle = .rounded
    saveButton.controlSize = .large
    saveButton.keyEquivalent = "\r"
    saveButton.isEnabled = false
    place(saveButton, 263, 313, 244, 42)
    label(
      "Окно можно закрыть. Обработка продолжится в фоне, пока Mac бодрствует и есть доступ к сети.",
      368, 42, 12, .regular, .secondaryLabelColor)
  }
  func windowWillClose(_ notification: Notification) {
    key.stringValue = ""
    updateButton()
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    openWindow()
    return true
  }
  func application(_ application: NSApplication, open urls: [URL]) {
    if urls.contains(where: { $0.absoluteString == "cravestudiomac://settings" }) { openWindow() }
  }
  @objc private func openWindow() {
    guard let window else {
      wantsSettings = true
      return
    }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(key)
  }
  @objc private func dashboard() {
    NSWorkspace.shared.open(Storage.directory)
  }
  private func updateButton() { saveButton.isEnabled = !busy && !key.stringValue.isEmpty }
  func controlTextDidChange(_ notification: Notification) { updateButton() }
  @objc private func save() {
    let input = key.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !busy, !input.isEmpty else { return }
    key.stringValue = ""
    busy = true
    updateButton()
    worker.save(input)
  }
  @objc private func refresh() {
    checkButton.isEnabled = false
    worker.recheck()
  }
  @objc private func remove() {
    let alert = NSAlert()
    alert.messageText = "Удалить ключ с этого Mac?"
    alert.informativeText =
      "Приложение перестанет получать новые задания. Уже сохранённые результаты могут быть доставлены."
    alert.addButton(withTitle: "Отмена")
    alert.addButton(withTitle: "Удалить ключ")
    alert.beginSheetModal(for: window) { answer in
      if answer == .alertSecondButtonReturn { self.worker.remove() }
    }
  }
}
