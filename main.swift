// UIDiffCapture — a tiny menu bar app for before/after UI screenshots.
// It lets you drag-select a screen region (like DevTools), remembers the exact
// rectangle, then captures that same rectangle for BEFORE and AFTER and composes
// them side-by-side onto the clipboard for pasting into a PR.

import Cocoa
import Carbon.HIToolbox
import ServiceManagement

// MARK: - Global hotkeys (Carbon)

/// Registers system-wide hotkeys that fire regardless of which app is focused.
/// Uses the Carbon HotKey API, which needs no special entitlement or permission.
final class HotKeyCenter {
	private var handlers: [UInt32: () -> Void] = [:]
	private var refs: [EventHotKeyRef?] = []
	private var next: UInt32 = 1

	init() {
		var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
		InstallEventHandler(GetApplicationEventTarget(), { _, event, userData -> OSStatus in
			guard let userData, let event else { return noErr }
			let center = Unmanaged<HotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
			var hkID = EventHotKeyID()
			GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
				nil, MemoryLayout<EventHotKeyID>.size, nil, &hkID)
			center.handlers[hkID.id]?()
			return noErr
		}, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
	}

	/// - Parameters:
	///   - keyCode: a `kVK_*` virtual key code.
	///   - modifiers: Carbon modifier mask (e.g. `cmdKey | optionKey | shiftKey`).
	func register(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
		let id = next
		next += 1
		handlers[id] = handler
		var ref: EventHotKeyRef?
		let hkID = EventHotKeyID(signature: OSType(0x55444331) /* 'UDC1' */, id: id)
		RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
		refs.append(ref)
	}
}

// MARK: - Geometry helpers

/// The primary display (the one whose frame origin is (0, 0) — it owns the menu bar).
func primaryScreen() -> NSScreen {
	return NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens[0]
}

/// Convert a rectangle in Cocoa global coordinates (origin bottom-left of the
/// primary display) into the top-left-origin global space used by
/// `screencapture -R` / CoreGraphics.
func cocoaRectToTopLeft(_ r: NSRect) -> CGRect {
	let h = primaryScreen().frame.height
	return CGRect(x: r.origin.x, y: h - (r.origin.y + r.height), width: r.width, height: r.height)
}

// MARK: - Selection overlay

/// Borderless windows can't become key by default; this subclass allows it so
/// the overlay can receive the Esc key to cancel.
final class OverlayWindow: NSWindow {
	override var canBecomeKey: Bool { true }
	override var canBecomeMain: Bool { true }
}

/// Full-arrangement transparent view that lets the user rubber-band a region.
final class SelectionView: NSView {
	var onFinish: ((NSRect?) -> Void)?
	private var start: NSPoint?
	private var current: NSPoint?

	override var acceptsFirstResponder: Bool { true }

	override func draw(_ dirtyRect: NSRect) {
		NSColor.black.withAlphaComponent(0.28).setFill()
		bounds.fill()
		guard let s = start, let c = current else { return }
		let rect = NSRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(c.x - s.x), height: abs(c.y - s.y))
		// Punch a clear hole so the user sees exactly what will be captured.
		NSColor.clear.set()
		rect.fill(using: .copy)
		NSColor.controlAccentColor.setStroke()
		let path = NSBezierPath(rect: rect)
		path.lineWidth = 2
		path.stroke()
		// Size label.
		let label = "\(Int(rect.width)) × \(Int(rect.height))" as NSString
		let attrs: [NSAttributedString.Key: Any] = [
			.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
			.foregroundColor: NSColor.white,
		]
		label.draw(at: NSPoint(x: rect.minX + 4, y: rect.maxY + 4), withAttributes: attrs)
	}

	override func mouseDown(with event: NSEvent) {
		start = convert(event.locationInWindow, from: nil)
		current = start
		needsDisplay = true
	}

	override func mouseDragged(with event: NSEvent) {
		current = convert(event.locationInWindow, from: nil)
		needsDisplay = true
	}

	override func mouseUp(with event: NSEvent) {
		defer { finish() }
		guard let s = start, let c = current else { onFinish?(nil); return }
		let localRect = NSRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(c.x - s.x), height: abs(c.y - s.y))
		if localRect.width < 4 || localRect.height < 4 {
			onFinish?(nil)
			return
		}
		// Local (window) → Cocoa global.
		let globalRect = window?.convertToScreen(localRect) ?? localRect
		onFinish?(globalRect)
	}

	override func keyDown(with event: NSEvent) {
		if event.keyCode == 53 { // Esc
			onFinish?(nil)
			finish()
		}
	}

	private func finish() {
		onFinish = nil
		window?.orderOut(nil)
	}
}

/// Presents a selection overlay on every display and reports the chosen
/// rectangle (in Cocoa global coordinates) or nil if cancelled.
final class RegionSelector {
	private var windows: [NSWindow] = []
	private var finished = false

	func begin(_ completion: @escaping (NSRect?) -> Void) {
		finished = false
		let finish: (NSRect?) -> Void = { [weak self] rect in
			guard let self, !self.finished else { return }
			self.finished = true
			self.windows.forEach { $0.orderOut(nil) }
			self.windows.removeAll()
			completion(rect)
		}

		// One borderless overlay per screen guarantees full coverage regardless
		// of the display arrangement (multi-monitor, non-zero origins, etc.).
		for screen in NSScreen.screens {
			let win = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
			win.level = .screenSaver
			win.backgroundColor = .clear
			win.isOpaque = false
			win.ignoresMouseEvents = false
			win.hasShadow = false
			win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
			win.setFrame(screen.frame, display: true)

			let view = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
			view.onFinish = finish
			win.contentView = view
			win.makeFirstResponder(view)
			windows.append(win)
		}

		NSCursor.crosshair.push()
		NSApp.activate(ignoringOtherApps: true)
		windows.forEach { $0.orderFrontRegardless() }
		windows.first?.makeKey()
	}
}

// MARK: - Capture + compose

enum Capture {
	/// Capture an exact top-left-origin rectangle to a PNG file via /usr/sbin/screencapture.
	static func region(_ rect: CGRect, to url: URL) -> Bool {
		let p = Process()
		p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
		p.arguments = ["-x", "-R", "\(Int(rect.origin.x)),\(Int(rect.origin.y)),\(Int(rect.width)),\(Int(rect.height))", url.path]
		do {
			try p.run()
			p.waitUntilExit()
			return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path)
		} catch {
			return false
		}
	}

	/// Compose before/after into a single PNG, automatically choosing a
	/// side-by-side or stacked layout based on the shape of the captured content.
	/// Returns nil on success, or a human-readable error string on failure.
	static func compose(before: URL, after: URL, to url: URL, gap: Int = 24, background: NSColor = NSColor(white: 0.16, alpha: 1)) -> String? {
		guard let bData = try? Data(contentsOf: before), let b = NSBitmapImageRep(data: bData),
			let aData = try? Data(contentsOf: after), let a = NSBitmapImageRep(data: aData) else { return "Could not read the before/after images." }
		let bw = b.pixelsWide, bh = b.pixelsHigh, aw = a.pixelsWide, ah = a.pixelsHigh
		let labelH = 38
		let attrs: [NSAttributedString.Key: Any] = [
			.font: NSFont.systemFont(ofSize: 20, weight: .semibold),
			.foregroundColor: NSColor.white,
		]

		// Pick the orientation that keeps the composite closest to a balanced
		// shape: wide/landscape content stacks vertically, tall/portrait content
		// sits side-by-side. Averaging the two aspect ratios keeps mismatched
		// captures sensible.
		let avgAspect = (Double(bw) / Double(bh) + Double(aw) / Double(ah)) / 2
		let stackVertically = avgAspect >= 1

		let w: Int
		let h: Int
		if stackVertically {
			w = max(bw, aw) + gap * 2
			h = bh + ah + gap * 3 + labelH * 2
		} else {
			w = bw + aw + gap * 3
			h = max(bh, ah) + gap * 2 + labelH
		}

		guard let out = NSBitmapImageRep(
			bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
			bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
			colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return "Could not allocate the output image." }
		NSGraphicsContext.saveGraphicsState()
		NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
		background.setFill()
		NSRect(x: 0, y: 0, width: w, height: h).fill()

		// The bitmap context is bottom-left origin, so lay out from the bottom up.
		if stackVertically {
			let maxW = max(bw, aw)
			let bx = gap + (maxW - bw) / 2
			let ax = gap + (maxW - aw) / 2
			let afterY = gap
			let beforeY = gap * 2 + ah + labelH
			a.draw(in: NSRect(x: ax, y: afterY, width: aw, height: ah))
			b.draw(in: NSRect(x: bx, y: beforeY, width: bw, height: bh))
			drawLabel("Before", x: bx, bandBottom: beforeY + bh, bandHeight: labelH, attrs: attrs)
			drawLabel("After", x: ax, bandBottom: afterY + ah, bandHeight: labelH, attrs: attrs)
		} else {
			let maxH = max(bh, ah)
			let bx = gap
			let ax = gap * 2 + bw
			b.draw(in: NSRect(x: bx, y: gap + (maxH - bh) / 2, width: bw, height: bh))
			a.draw(in: NSRect(x: ax, y: gap + (maxH - ah) / 2, width: aw, height: ah))
			drawLabel("Before", x: bx, bandBottom: gap + maxH, bandHeight: labelH, attrs: attrs)
			drawLabel("After", x: ax, bandBottom: gap + maxH, bandHeight: labelH, attrs: attrs)
		}

		NSGraphicsContext.restoreGraphicsState()
		guard let data = out.representation(using: NSBitmapImageRep.FileType.png, properties: [:]) else { return "Could not encode the PNG." }
		do {
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			try data.write(to: url)
			return nil
		} catch {
			return error.localizedDescription
		}
	}

	/// Draw a label left-aligned to an image column, vertically centered in the band above it.
	private static func drawLabel(_ text: String, x: Int, bandBottom: Int, bandHeight: Int, attrs: [NSAttributedString.Key: Any]) {
		let s = text as NSString
		let size = s.size(withAttributes: attrs)
		let py = CGFloat(bandBottom) + (CGFloat(bandHeight) - size.height) / 2
		s.draw(at: NSPoint(x: CGFloat(x), y: py), withAttributes: attrs)
	}

	/// Put a PNG file on the general pasteboard.
	static func copyToClipboard(_ url: URL) {
		guard let data = try? Data(contentsOf: url) else { return }
		let pb = NSPasteboard.general
		pb.clearContents()
		pb.setData(data, forType: .png)
	}
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
	private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
	private let selector = RegionSelector()
	private let defaults = UserDefaults.standard
	private let hotKeys = HotKeyCenter()

	private var storeDir: URL {
		let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
		let dir = base.appendingPathComponent("UIDiffCapture", isDirectory: true)
		try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		return dir
	}
	private var beforeURL: URL { storeDir.appendingPathComponent("before.png") }
	private var afterURL: URL { storeDir.appendingPathComponent("after.png") }

	/// Folder where composed diffs are written. User-selectable; defaults to the
	/// app's storage folder if unset or missing.
	private var outputDir: URL {
		if let path = defaults.string(forKey: "outputDir") {
			let url = URL(fileURLWithPath: path, isDirectory: true)
			if FileManager.default.fileExists(atPath: url.path) { return url }
		}
		return storeDir
	}

	/// Path of the most recently written diff, for "Reveal in Finder".
	private var lastDiffURL: URL? {
		get { defaults.string(forKey: "lastDiff").map { URL(fileURLWithPath: $0) } }
		set { defaults.set(newValue?.path, forKey: "lastDiff") }
	}

	/// Whether to auto-open the composed diff in Preview. Defaults to true.
	private var openInPreview: Bool {
		defaults.object(forKey: "openInPreview") as? Bool ?? true
	}

	private func timestamp() -> String {
		let f = DateFormatter()
		f.dateFormat = "yyyyMMdd-HHmmss"
		return f.string(from: Date())
	}

	/// Stored region in Cocoa global coordinates.
	private var region: NSRect? {
		get {
			guard let s = defaults.string(forKey: "region") else { return nil }
			let n = s.split(separator: ",").compactMap { Double($0) }
			guard n.count == 4 else { return nil }
			return NSRect(x: n[0], y: n[1], width: n[2], height: n[3])
		}
		set {
			if let r = newValue {
				defaults.set("\(r.origin.x),\(r.origin.y),\(r.width),\(r.height)", forKey: "region")
			} else {
				defaults.removeObject(forKey: "region")
			}
		}
	}

	func applicationDidFinishLaunching(_ notification: Notification) {
		if let button = statusItem.button {
			button.image = NSImage(systemSymbolName: "rectangle.dashed.badge.record", accessibilityDescription: "UI Diff Capture")
		}
		let mods = UInt32(cmdKey | optionKey | shiftKey)
		hotKeys.register(keyCode: UInt32(kVK_ANSI_1), modifiers: mods) { [weak self] in self?.selectRegionAndCaptureBefore() }
		hotKeys.register(keyCode: UInt32(kVK_ANSI_2), modifiers: mods) { [weak self] in self?.captureAfter() }
		hotKeys.register(keyCode: UInt32(kVK_ANSI_3), modifiers: mods) { [weak self] in self?.captureBefore() }
		rebuildMenu()
	}

	private func rebuildMenu() {
		let menu = NSMenu()
		menu.autoenablesItems = false
		let regionLabel: String
		if let r = region {
			regionLabel = "Region: \(Int(r.width)) × \(Int(r.height))"
		} else {
			regionLabel = "Region: (none selected)"
		}
		let status = NSMenuItem(title: regionLabel, action: nil, keyEquivalent: "")
		status.isEnabled = false
		menu.addItem(status)
		menu.addItem(.separator())
		let selectItem = item("Select Region + Capture BEFORE…", #selector(selectRegionAndCaptureBefore), "1")
		selectItem.keyEquivalentModifierMask = [.command, .option, .shift]
		menu.addItem(selectItem)
		let afterItem = item("Capture AFTER + Diff", #selector(captureAfter), "2")
		afterItem.keyEquivalentModifierMask = [.command, .option, .shift]
		afterItem.isEnabled = FileManager.default.fileExists(atPath: beforeURL.path)
		menu.addItem(afterItem)
		if region != nil {
			let recaptureItem = item("Re-capture BEFORE (same region)", #selector(captureBefore), "3")
			recaptureItem.keyEquivalentModifierMask = [.command, .option, .shift]
			menu.addItem(recaptureItem)
		}
		menu.addItem(.separator())
		let folderLabel = outputDir.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
		let folderItem = NSMenuItem(title: "Save to: \(folderLabel)", action: nil, keyEquivalent: "")
		folderItem.isEnabled = false
		menu.addItem(folderItem)
		menu.addItem(item("Set Save Folder…", #selector(setSaveFolder), ""))
		if defaults.string(forKey: "outputDir") != nil {
			menu.addItem(item("Use Default Folder", #selector(useDefaultFolder), ""))
		}
		menu.addItem(item("Reveal Last Diff in Finder", #selector(revealDiff), ""))
		menu.addItem(item("Open Screen Recording Settings", #selector(openPrivacy), ""))
		menu.addItem(.separator())
		let previewItem = item("Open Diff in Preview", #selector(toggleOpenInPreview), "")
		previewItem.state = openInPreview ? .on : .off
		menu.addItem(previewItem)
		if #available(macOS 13.0, *) {
			let login = item("Open at Login", #selector(toggleOpenAtLogin), "")
			login.state = SMAppService.mainApp.status == .enabled ? .on : .off
			menu.addItem(login)
		}
		let quit = NSMenuItem(title: "Quit UI Diff Capture", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
		quit.target = NSApp
		menu.addItem(quit)
		statusItem.menu = menu
	}

	private func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
		let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
		it.target = self
		return it
	}

	private func flash(_ message: String) {
		let saved = statusItem.button?.title
		statusItem.button?.title = " \(message)"
		DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
			self?.statusItem.button?.title = saved ?? ""
		}
	}

	@objc private func selectRegionAndCaptureBefore() {
		selector.begin { [weak self] rect in
			NSCursor.pop()
			guard let self else { return }
			guard let rect else { self.rebuildMenu(); return }
			self.region = rect
			self.rebuildMenu()
			self.capture(to: self.beforeURL, label: "BEFORE") { [weak self] ok in
				if ok { self?.flash("Region + BEFORE ✓ — reload, then AFTER") }
				self?.rebuildMenu()
			}
		}
	}

	@objc private func captureBefore() {
		capture(to: beforeURL, label: "BEFORE") { [weak self] ok in
			if ok { self?.flash("BEFORE ✓ — switch branch, reload, then AFTER") }
			self?.rebuildMenu()
		}
	}

	@objc private func captureAfter() {
		guard FileManager.default.fileExists(atPath: beforeURL.path) else {
			warn("Capture BEFORE first (⌘⌥⇧1).")
			return
		}
		capture(to: afterURL, label: "AFTER") { [weak self] ok in
			guard let self, ok else { return }
			let diff = self.outputDir.appendingPathComponent("ui-diff-\(self.timestamp()).png")
			var saved = diff
			var error = Capture.compose(before: self.beforeURL, after: self.afterURL, to: diff)
			// If the chosen folder is blocked (e.g. TCC-protected), fall back to
			// the app's own storage folder so a file always exists.
			if error != nil && self.outputDir != self.storeDir {
				let fallback = self.storeDir.appendingPathComponent(diff.lastPathComponent)
				if Capture.compose(before: self.beforeURL, after: self.afterURL, to: fallback) == nil {
					self.warn("Couldn't save to \(diff.deletingLastPathComponent().path):\n\(error!)\n\nSaved to \(fallback.path) instead. Pick a non-protected folder (e.g. inside your project), or grant access in System Settings → Privacy & Security → Files and Folders.")
					saved = fallback
					error = nil
				}
			}
			if error == nil {
				Capture.copyToClipboard(saved)
				self.lastDiffURL = saved
				if self.openInPreview { NSWorkspace.shared.open(saved) }
				self.flash("Diff copied — paste into your PR")
			} else {
				Capture.copyToClipboard(self.afterURL)
				self.warn("Could not compose the diff (\(error!)). Copied AFTER instead.")
			}
			// Reset so the next before/after starts clean and AFTER greys out again.
			try? FileManager.default.removeItem(at: self.beforeURL)
			try? FileManager.default.removeItem(at: self.afterURL)
			self.rebuildMenu()
		}
	}

	/// Hide our own windows, capture the stored region, then invoke completion.
	private func capture(to url: URL, label: String, completion: @escaping (Bool) -> Void) {
		guard let cocoa = region else {
			warn("Select a region first (Select Region…).")
			completion(false)
			return
		}
		let cg = cocoaRectToTopLeft(cocoa)
		// Small delay so any menu we dismissed is fully gone before the shot.
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
			let ok = Capture.region(cg, to: url)
			if !ok { self.warn("screencapture failed. Grant Screen Recording permission and retry.") }
			completion(ok)
		}
	}

	@objc private func revealDiff() {
		if let diff = lastDiffURL, FileManager.default.fileExists(atPath: diff.path) {
			NSWorkspace.shared.activateFileViewerSelecting([diff])
		} else {
			warn("No diff yet — capture BEFORE and AFTER first.")
		}
	}

	@objc private func setSaveFolder() {
		let panel = NSOpenPanel()
		panel.canChooseDirectories = true
		panel.canChooseFiles = false
		panel.allowsMultipleSelection = false
		panel.prompt = "Choose"
		panel.title = "Choose where to save diffs"
		panel.directoryURL = outputDir
		NSApp.activate(ignoringOtherApps: true)
		if panel.runModal() == .OK, let url = panel.url {
			defaults.set(url.path, forKey: "outputDir")
			rebuildMenu()
		}
	}

	@objc private func useDefaultFolder() {
		defaults.removeObject(forKey: "outputDir")
		rebuildMenu()
	}

	@objc private func openPrivacy() {
		if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
			NSWorkspace.shared.open(url)
		}
	}

	@objc private func toggleOpenInPreview() {
		defaults.set(!openInPreview, forKey: "openInPreview")
		rebuildMenu()
	}

	@available(macOS 13.0, *)
	@objc private func toggleOpenAtLogin() {
		do {
			if SMAppService.mainApp.status == .enabled {
				try SMAppService.mainApp.unregister()
			} else {
				try SMAppService.mainApp.register()
			}
		} catch {
			warn("Couldn't change the login item: \(error.localizedDescription)")
		}
		rebuildMenu()
	}

	private func warn(_ message: String) {
		let alert = NSAlert()
		alert.messageText = "UI Diff Capture"
		alert.informativeText = message
		alert.alertStyle = .warning
		alert.runModal()
	}
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
