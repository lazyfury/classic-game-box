// AppKit lifecycle: one window whose content view provides the CAMetalLayer
// the Rust app renders into.
//
// Frames are event-driven: any input schedules one, and while the app wants
// more (a running game, an animation) a `CADisplayLink` drives them at the
// display's refresh. Resizes are coalesced to one surface reconfigure per
// frame.
//
// Swift's only jobs are the window, the layer and native event forwarding —
// the UI and the emulator are Rust's.

import AppKit
import CGBNative
import Metal
import QuartzCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let options: LaunchOptions
    private let gamepads = Gamepads()
    private var window: NSWindow?
    private var view: HostView?
    private var app: OpaquePointer?
    /// A pending one-shot frame (idle input), or nil.
    private var timer: Timer?
    /// The gamepad's own loop, independent of the frame driver.
    private var inputTimer: Timer?
    /// Drives frames while the app wants them (macOS 14+).
    private var displayLink: CADisplayLink?
    /// The local event monitor that schedules a frame for any input.
    private var eventMonitor: Any?
    /// The geometry the surface was last configured for, so a live resize
    /// coalesces to one reconfigure per frame.
    private var lastPixelSize: (UInt32, UInt32)?
    private var lastScale: Double?

    init(options: LaunchOptions) {
        self.options = options
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()

        let contentRect = NSRect(x: 0, y: 0, width: 1100, height: 760)
        let view = HostView(frame: contentRect)
        self.view = view

        // A transparent, full-size title bar: the UI runs under it and leaves
        // room for the traffic lights (`safe_area` in `cgb-app`).
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Classic Game Box"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // The UI needs room to lay out; below this it would clip.
        window.contentMinSize = NSSize(width: 960, height: 600)
        window.contentView = view
        window.acceptsMouseMovedEvents = true
        // Programmatic NSWindows default to `isReleasedWhenClosed = true`, which
        // leaves our strong `window` property dangling after the user clicks the
        // close button; a pending frame timer then crashes in `syncFullscreen`.
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        self.window = window

        guard let handle = startRustApp(in: view) else {
            let alert = NSAlert()
            alert.messageText = "启动失败"
            alert.informativeText = "无法创建 Metal / wgpu 渲染后端。"
            alert.alertStyle = .critical
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        self.app = handle
        view.app = handle
        view.onGeometryChange = { [weak self] in self?.requestFrame() }
        gamepads.app = handle
        gamepads.start()

        if #available(macOS 14.0, *) {
            let link = view.displayLink(target: self, selector: #selector(displayTick))
            link.add(to: .main, forMode: .common)
            link.isPaused = true
            displayLink = link
        }
        // Every input event passes through this monitor; it schedules a frame,
        // and `runFrame` keeps the display link running while the app wants
        // more frames (a running game, an animation, a download).
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
            self?.requestFrame()
            return event
        }
        // The gamepad's own loop: it reconciles the controller table and
        // samples input even while the renderer is idle, so a pad still responds
        // (and a missed disconnect is caught) when nothing else draws frames.
        let inputTimer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.pollInput()
        }
        RunLoop.main.add(inputTimer, forMode: .common)
        self.inputTimer = inputTimer
        requestFrame()

        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Stop all frame drivers and tear down the Rust host as soon as the window
    /// closes, before AppKit finishes terminating the process. This prevents a
    /// pending frame callback from touching a closed window, and lets the host
    /// drop its Metal surface while the view/layer are still alive.
    func windowWillClose(_ notification: Notification) {
        stopDrivers()
        if let app {
            cgb_host_destroy(app)
            self.app = nil
        }
        view?.app = nil
        gamepads.app = nil
        window = nil
    }

    private func stopDrivers() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        displayLink?.invalidate()
        displayLink = nil
        timer?.invalidate()
        timer = nil
        inputTimer?.invalidate()
        inputTimer = nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopDrivers()
        // The wgpu surface borrows the CAMetalLayer, so the Rust app must be
        // torn down while `view` (and its layer) is still alive. `view` is
        // released only after this method returns.
        if let app {
            cgb_host_destroy(app)
            self.app = nil
        }
    }

    private func startRustApp(in view: HostView) -> OpaquePointer? {
        let layer = Unmanaged.passUnretained(view.metalLayer).toOpaque()
        let (width, height) = view.pixelSize
        let scale = view.scaleFactor
        switch (options.libraryDir, options.rom) {
        case let (library?, rom?):
            return library.withCString { lib in
                rom.withCString { rom in
                    cgb_host_start(layer, width, height, scale, lib, rom)
                }
            }
        case let (library?, nil):
            return library.withCString { lib in
                cgb_host_start(layer, width, height, scale, lib, nil)
            }
        case let (nil, rom?):
            return rom.withCString { rom in
                cgb_host_start(layer, width, height, scale, nil, rom)
            }
        case (nil, nil):
            return cgb_host_start(layer, width, height, scale, nil, nil)
        }
    }

    @objc private func displayTick() {
        runFrame()
    }

    /// One tick of the gamepad loop: keep the controller table honest, and when
    /// the renderer is idle sample input so a pad press can wake a frame.
    private func pollInput() {
        gamepads.reconcile()
        guard let app else { return }
        // While the display link drives frames, the frame loop already samples
        // input; only the idle case needs this tick.
        if let displayLink, !displayLink.isPaused { return }
        if cgb_host_poll(app) {
            requestFrame()
        }
    }

    private func timerTick() {
        timer = nil
        runFrame()
    }

    private func runFrame() {
        guard let app else { return }
        applyResizeIfNeeded()
        cgb_host_frame(app)
        view?.syncFrameState()
        syncFullscreen()
        setContinuous(cgb_host_needs_frame(app))
    }

    /// Ask for a frame as soon as the run loop is free (after the event that
    /// prompted it is dispatched). While the display link is running it will
    /// present at the next refresh anyway.
    private func requestFrame() {
        if let displayLink, !displayLink.isPaused {
            return
        }
        schedule(after: 0)
    }

    private func schedule(after delay: TimeInterval) {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            self?.timerTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Start or stop the continuous driver (the display link).
    private func setContinuous(_ on: Bool) {
        displayLink?.isPaused = !on
    }

    /// Reconfigure the surface for the current geometry, at most once a frame.
    private func applyResizeIfNeeded() {
        guard let app, let view else { return }
        let size = view.pixelSize
        let scale = view.scaleFactor
        if lastPixelSize?.0 != size.0 || lastPixelSize?.1 != size.1 || lastScale != scale {
            lastPixelSize = size
            lastScale = scale
            cgb_host_resize(app, size.0, size.1, scale)
        }
    }

    /// Apply a fullscreen request the Rust app parked for the window.
    private func syncFullscreen() {
        guard let app, let window else { return }
        switch cgb_host_take_fullscreen(app) {
        case 1 where !window.styleMask.contains(.fullScreen):
            window.toggleFullScreen(nil)
        case 0 where window.styleMask.contains(.fullScreen):
            window.toggleFullScreen(nil)
        default:
            break
        }
    }

    private func installMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Quit Classic Game Box",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }
}
