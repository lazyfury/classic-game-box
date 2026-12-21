//! File choosers for the library and cheats actions.
//!
//! On Linux `rfd`'s blocking `FileDialog` drives the xdg-desktop-portal from
//! the UI thread with `pollster::block_on`. While the desktop's chooser is up
//! that parks the winit loop, so the compositor's ping goes unanswered and the
//! window is reported as "not responding". There we run the async dialog on a
//! worker thread instead and apply its result from `App::update`;
//! `App::needs_frame` keeps frames (and ping replies) flowing until it lands.

#[cfg(target_os = "linux")]
use std::path::PathBuf;
#[cfg(target_os = "linux")]
use std::sync::mpsc::{channel, Receiver};

/// The result of a chooser that ran on a worker thread.
#[cfg(target_os = "linux")]
pub(super) enum DialogOutcome {
    LibraryFolder(Option<PathBuf>),
    AddGames(Option<Vec<PathBuf>>),
    ImportCheats {
        cheat_path: PathBuf,
        file: Option<PathBuf>,
    },
}

#[cfg(target_os = "linux")]
enum DialogRequest {
    LibraryFolder,
    AddGames,
    ImportCheats { cheat_path: PathBuf },
}

#[cfg(target_os = "linux")]
pub(super) fn library_folder_dialog() -> Receiver<DialogOutcome> {
    spawn(DialogRequest::LibraryFolder)
}

#[cfg(target_os = "linux")]
pub(super) fn add_games_dialog() -> Receiver<DialogOutcome> {
    spawn(DialogRequest::AddGames)
}

#[cfg(target_os = "linux")]
pub(super) fn import_cheats_dialog(cheat_path: PathBuf) -> Receiver<DialogOutcome> {
    spawn(DialogRequest::ImportCheats { cheat_path })
}

#[cfg(target_os = "linux")]
fn spawn(request: DialogRequest) -> Receiver<DialogOutcome> {
    let (tx, rx) = channel();
    std::thread::spawn(move || {
        let outcome = match request {
            DialogRequest::LibraryFolder => {
                let handle = pollster::block_on(
                    rfd::AsyncFileDialog::new()
                        .set_title("选择游戏库")
                        .pick_folder(),
                );
                DialogOutcome::LibraryFolder(handle.map(|file| file.path().to_path_buf()))
            }
            DialogRequest::AddGames => {
                let extensions: Vec<&str> = cgb_libretro::SYSTEMS
                    .iter()
                    .flat_map(|system| system.extensions().iter().copied())
                    .collect();
                let handles = pollster::block_on(
                    rfd::AsyncFileDialog::new()
                        .set_title("选择游戏")
                        .add_filter("ROM", &extensions)
                        .pick_files(),
                );
                DialogOutcome::AddGames(handles.map(|files| {
                    files
                        .into_iter()
                        .map(|file| file.path().to_path_buf())
                        .collect()
                }))
            }
            DialogRequest::ImportCheats { cheat_path } => {
                let handle = pollster::block_on(
                    rfd::AsyncFileDialog::new()
                        .set_title("导入金手指 (.cht)")
                        .add_filter("Cheat", &["cht"])
                        .pick_file(),
                );
                DialogOutcome::ImportCheats {
                    cheat_path,
                    file: handle.map(|file| file.path().to_path_buf()),
                }
            }
        };
        let _ = tx.send(outcome);
    });
    rx
}

#[cfg(target_os = "linux")]
impl super::App {
    /// Apply a chooser result that arrived from its worker thread.
    pub(super) fn poll_dialog(&mut self) {
        use std::sync::mpsc::TryRecvError;

        let Some(rx) = self.pending_dialog.as_ref() else {
            return;
        };
        match rx.try_recv() {
            Ok(outcome) => {
                self.pending_dialog = None;
                match outcome {
                    DialogOutcome::LibraryFolder(Some(dir)) => self.set_library_root(dir),
                    DialogOutcome::AddGames(Some(paths)) => self.add_game_paths(paths),
                    DialogOutcome::ImportCheats {
                        cheat_path,
                        file: Some(file),
                    } => self.apply_cheat_file(&cheat_path, file),
                    _ => {}
                }
            }
            Err(TryRecvError::Empty) => {}
            Err(TryRecvError::Disconnected) => self.pending_dialog = None,
        }
    }
}
