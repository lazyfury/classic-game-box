//! Native Linux desktop host for Classic Game Box (winit + wgpu).
//!
//! The product hosts are the Swift/macOS and C++/Win32 shells over the same
//! `cgb-app` library. This binary assembles the same app logic with
//! `igui_winit`'s window / wgpu / input plugins so the app can be built and
//! installed on Linux.
//!
//! Build with:
//!   cargo build --release --features winit-host

use std::cell::RefCell;
use std::rc::Rc;

use cgb_app::app::App as CgbApp;
use cgb_app::cli::{Args, USAGE};
use cgb_app::host::{HostWindow, SharedHostWindow};
use igui::igui_app::{App, AppConfig, PlatformEvent, PlatformObserver};
use igui::igui_core::InputEvent;
use igui_winit::{
    ClipboardPlugin, ImePlugin, KeyboardPlugin, PointerPlugin, SharedWindow, TextMeasurePlugin,
    TitlebarMode, WgpuPlugin, WindowConfig, WinitPlugin,
};
use winit::event::WindowEvent;
use winit::window::Fullscreen;

/// Bridges the app's fullscreen request to the winit window.
struct WinitHostWindow {
    window: SharedWindow,
}

impl HostWindow for WinitHostWindow {
    fn set_fullscreen(&self, on: bool) {
        if let Some(window) = self.window.borrow().as_ref() {
            window.set_fullscreen(if on {
                Some(Fullscreen::Borderless(None))
            } else {
                None
            });
        }
    }
}

/// Forwards files dropped on the window into the app's import queue.
struct DropObserver {
    drops: Rc<RefCell<Vec<std::path::PathBuf>>>,
}

impl PlatformObserver for DropObserver {
    fn on_platform(&mut self, event: PlatformEvent<'_>, _out: &mut Vec<InputEvent>) {
        if let Some(WindowEvent::DroppedFile(path)) = event.downcast_ref::<WindowEvent>() {
            self.drops.borrow_mut().push(path.clone());
        }
    }
}

fn main() {
    // winit 0.30's Wayland backend has no drag-and-drop implementation; its
    // X11 backend handles Xdnd, which Hyprland bridges to Wayland drag sources.
    // winit 0.30 dropped WINIT_UNIX_BACKEND, so hide the Wayland display to
    // make its event loop pick XWayland whenever DISPLAY is available (set
    // CGB_WAYLAND=1 to opt back into native Wayland, without DnD).
    if std::env::var_os("CGB_WAYLAND").is_none()
        && std::env::var("DISPLAY")
            .map(|d| !d.is_empty())
            .unwrap_or(false)
    {
        std::env::remove_var("WAYLAND_DISPLAY");
        std::env::remove_var("WAYLAND_SOCKET");
    }

    let argv: Vec<String> = std::env::args().skip(1).collect();
    if argv.iter().any(|arg| arg == "-h" || arg == "--help") {
        print!("{USAGE}");
        return;
    }
    let args = match Args::parse(argv) {
        Ok(args) => args,
        Err(error) => {
            eprintln!("error: {error}\n\n{USAGE}");
            std::process::exit(2);
        }
    };

    if args.selfcheck {
        std::process::exit(cgb_app::selfcheck::run());
    }
    if args.is_core_command() {
        std::process::exit(cgb_app::cores_cli::run(&args));
    }

    let logic = CgbApp::new(args);
    let drops = logic.drop_sink();

    let mut builder = App::new(AppConfig {
        title: "Classic Game Box".to_string(),
        size: (1100.0, 760.0),
        ..Default::default()
    })
    .plugin(WinitPlugin::new(WindowConfig {
        title: "Classic Game Box".to_string(),
        size: (1100.0, 760.0),
        titlebar: TitlebarMode::Native,
        ime: true,
    }))
    .plugin(WgpuPlugin::default())
    .plugin(PointerPlugin)
    .plugin(KeyboardPlugin)
    .plugin(ImePlugin)
    .plugin(TextMeasurePlugin)
    .plugin(ClipboardPlugin);

    let shared_window = builder
        .service::<SharedWindow>()
        .cloned()
        .unwrap_or_default();
    let host_window: SharedHostWindow = Rc::new(WinitHostWindow {
        window: shared_window,
    });
    builder.insert_service(host_window);
    builder.add_platform_observer(DropObserver { drops });

    builder.logic(logic).build().run();
}
