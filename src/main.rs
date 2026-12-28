//! Black hole as an animated desktop wallpaper.
//!
//! BlackHole.exe             start (a second start does nothing)
//! BlackHole.exe --quit      close the running wallpaper (also --pause, --resume)
//! BlackHole.exe --log       write frame rate and graphics time to black-hole.log
//! BlackHole.exe --test      like --log, but draws even if nobody can see it
//! BlackHole.exe --shot FILE.bmp WIDTH HEIGHT [SCREEN] [QUALITY] [SECONDS,...] [stars]
//! BlackHole.exe --bench WIDTH HEIGHT [SCREEN] [QUALITY] [stars]   log the graphics time
#![windows_subsystem = "windows"]

mod desktop;
mod render;

use std::cell::RefCell;
use std::io::Write;
use std::path::PathBuf;
use std::sync::mpsc::{Sender, channel, sync_channel};
use std::thread::JoinHandle;
use std::time::Duration;

use desktop::{Layer, Screen};
use render::{Cmd, Settings, Target};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::HBRUSH;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Power::*;
use windows::Win32::System::Registry::*;
use windows::Win32::System::RemoteDesktop::*;
use windows::Win32::System::SystemServices::*;
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook};
use windows::Win32::UI::Shell::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{HSTRING, PCWSTR, Result, w};

const MAIN_CLASS: PCWSTR = w!("BlackHoleWallpaper");
const RUN_KEY: PCWSTR = w!("Software\\Microsoft\\Windows\\CurrentVersion\\Run");
const RUN_NAME: PCWSTR = w!("BlackHoleWallpaper");

const MSG_TRAY: u32 = WM_APP + 1;
const MSG_REMOTE: u32 = WM_APP + 2; // wparam: 0 quit, 1 pause, 2 resume

const ID_PAUSE: usize = 1;
const ID_DIM: usize = 2;
const ID_METEORS: usize = 40;
const ID_AUTOSTART: usize = 3;
const ID_QUIT: usize = 4;
const ID_QUALITY: usize = 10;
const ID_FPS: usize = 20;
const ID_SCREEN: usize = 30;
const FPS: [u32; 4] = [15, 24, 30, 60];

/// What each screen shows, counted from the left.
type Modes = [usize; 8];
const OFF: usize = 0;
const HOLE: usize = 1;
const STARS: usize = 2;
const MODE_KEYS: [&str; 3] = ["off", "hole", "stars"];

struct App {
    main: HWND,
    tx: Sender<Cmd>,
    thread: Option<JoinHandle<()>>,
    set: Settings,
    layer: Option<Layer>,
    all: Vec<Screen>,
    picked: Vec<usize>, // which of them we draw on
    modes: Modes,
    windows: Vec<HWND>,
    paused: bool,
    locked: bool,
    display_off: bool,
    active: u32,
    taskbar_msg: u32,
    measure: bool,
    force: bool,
}

thread_local!(static APP: RefCell<Option<App>> = const { RefCell::new(None) });

fn exe_dir() -> PathBuf {
    std::env::current_exe().ok().and_then(|p| p.parent().map(|p| p.to_path_buf())).unwrap_or_default()
}

pub fn log(s: &str) {
    let path = exe_dir().join("black-hole.log");
    if std::fs::metadata(&path).is_ok_and(|m| m.len() > 1_000_000) {
        let _ = std::fs::remove_file(&path);
    }
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let t = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
        let _ = writeln!(f, "{:02}:{:02}:{:02} {s}", t.wHour, t.wMinute, t.wSecond);
    }
}

// ---------------------------------------------------------------- settings

fn load_settings() -> (Settings, Modes) {
    let mut modes: Modes = [HOLE; 8];
    let mut s = Settings { quality: 1, fps: 30, dim: false, meteors: false };
    for l in std::fs::read_to_string(exe_dir().join("settings.ini")).unwrap_or_default().lines() {
        let Some((k, v)) = l.split_once('=') else { continue };
        if k.trim() == "screens" {
            for (m, name) in modes.iter_mut().zip(v.split(',')) {
                *m = MODE_KEYS.iter().position(|x| *x == name.trim()).unwrap_or(HOLE);
            }
            continue;
        }
        let v: u32 = v.trim().parse().unwrap_or(0);
        match k.trim() {
            "quality" => s.quality = (v as usize).min(2),
            "fps" if v > 0 => s.fps = v.clamp(5, 144),
            "dim" => s.dim = v != 0,
            "meteors" => s.meteors = v != 0,
            _ => {}
        }
    }
    (s, modes)
}

fn save_settings(s: &Settings, modes: &Modes) {
    let screens = modes.map(|m| MODE_KEYS[m]).join(",");
    let t = format!("quality={}\nfps={}\ndim={}\nmeteors={}\nscreens={screens}\n", s.quality, s.fps, s.dim as u32, s.meteors as u32);
    let _ = std::fs::write(exe_dir().join("settings.ini"), t);
}

fn autostart() -> bool {
    unsafe { RegGetValueW(HKEY_CURRENT_USER, RUN_KEY, RUN_NAME, RRF_RT_REG_SZ, None, None, None).is_ok() }
}

fn set_autostart(on: bool) {
    unsafe {
        if on {
            let Ok(exe) = std::env::current_exe() else { return };
            let v: Vec<u16> = format!("\"{}\"\0", exe.display()).encode_utf16().collect();
            let bytes = v.len() as u32 * 2;
            let _ = RegSetKeyValueW(HKEY_CURRENT_USER, RUN_KEY, RUN_NAME, REG_SZ.0, Some(v.as_ptr() as _), bytes);
        } else {
            let _ = RegDeleteKeyValueW(HKEY_CURRENT_USER, RUN_KEY, RUN_NAME);
        }
    }
}

// ---------------------------------------------------------------- app

fn left_to_right(all: &[Screen]) -> Vec<usize> {
    let mut o: Vec<usize> = (0..all.len()).collect();
    o.sort_by_key(|&i| (all[i].rect.left, all[i].rect.top));
    o
}

impl App {
    /// Creates one window per screen behind the icons.
    fn attach(&mut self) {
        self.detach();
        self.layer = desktop::find_layer();
        self.all = desktop::screens();
        self.all.truncate(8);
        self.picked = self.pick();
        let Some(layer) = self.layer else { return };
        let mut targets = vec![];
        let order = left_to_right(&self.all);
        for &index in &self.picked {
            let s = &self.all[index];
            let rank = order.iter().position(|&i| i == index).unwrap_or(0);
            let stars = self.modes[rank] == STARS;
            // A plain sky continues the view of the nearest screen with a hole.
            let hole = (0..order.len()).filter(|&n| self.modes[n] == HOLE).min_by_key(|n| n.abs_diff(rank));
            let next_to = if stars { hole.unwrap_or(0) } else { rank };
            let (look, side) = (order[next_to], rank as i32 - next_to as i32);
            match layer.create_window(s) {
                Ok(h) => {
                    self.windows.push(h);
                    let (w, hgt) = (s.rect.right - s.rect.left, s.rect.bottom - s.rect.top);
                    targets.push(Target { hwnd: h.0 as isize, w: w as u32, h: hgt as u32, stars, look, side });
                }
                Err(e) => log(&format!("window for screen {index}: {e}")),
            }
        }
        if targets.len() != self.picked.len() {
            return;
        }
        let (a, _b) = sync_channel(1);
        let _ = self.tx.send(Cmd::Targets(targets, a));
        self.active = 0;
        self.update();
    }

    fn detach(&mut self) {
        if !self.windows.is_empty() {
            let (a, b) = sync_channel(1);
            let _ = self.tx.send(Cmd::Targets(vec![], a));
            let _ = b.recv_timeout(Duration::from_secs(2));
        }
        for h in self.windows.drain(..) {
            unsafe {
                let _ = DestroyWindow(h);
            }
        }
        if let Some(l) = self.layer.take() {
            l.repaint();
        }
        let _ = self.tx.send(Cmd::Active(0));
        self.active = 0;
    }

    /// Chosen screens as indices into `all`. If only switched-off ones are connected,
    /// nothing is drawn.
    fn pick(&self) -> Vec<usize> {
        let order = left_to_right(&self.all);
        let mut v: Vec<usize> = (0..order.len()).filter(|&n| self.modes[n] != OFF).map(|n| order[n]).collect();
        v.sort();
        v
    }

    fn set_mode(&mut self, screen: usize, mode: usize) {
        self.modes[screen] = mode;
        self.attach();
    }

    /// Decides which screens need drawing right now.
    fn update(&mut self) {
        let off = self.paused || self.locked || self.display_off || self.windows.is_empty();
        let a = if self.force && !self.paused {
            (1 << self.windows.len()) - 1
        } else if off {
            0
        } else { 
            let visible = desktop::visible_screens(&self.all);
            self.picked.iter().enumerate().map(|(n, &i)| (visible >> i & 1) << n).sum()
        };
        if a != self.active {
            self.active = a;
            if self.measure {
                log(&format!(
                    "draw on screens {a:#b} (paused {}, locked {}, display off {})",
                    self.paused, self.locked, self.display_off
                ));
            }
            let _ = self.tx.send(Cmd::Active(a));
        }
    }

    fn tick(&mut self) {
        let alive = self.layer.is_some_and(|l| l.alive())
            && self.windows.iter().all(|h| unsafe { IsWindow(Some(*h)).as_bool() });
        if !alive || self.windows.len() != self.picked.len() || desktop::screens() != self.all {
            // Explorer restarted or the screens changed.
            if unsafe { FindWindowW(w!("Progman"), None).is_ok() } {
                self.attach();
            }
            return;
        }
        if let Some(l) = self.layer {
            l.keep_order(&self.windows);
        }
        self.update();
    }

    fn tray(&self, action: NOTIFY_ICON_MESSAGE) {
        let mut d = NOTIFYICONDATAW {
            cbSize: size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: self.main,
            uID: 1,
            uFlags: NIF_ICON | NIF_MESSAGE | NIF_TIP,
            uCallbackMessage: MSG_TRAY,
            hIcon: unsafe {
                let size = GetSystemMetrics(SM_CXSMICON).max(16);
                let png = include_bytes!("../tray.png");
                CreateIconFromResourceEx(png, true, 0x0003_0000, size, size, LR_DEFAULTCOLOR).unwrap_or_default()
            },
            ..Default::default()
        };
        let tip = if self.paused { "Black Hole (paused)" } else { "Black Hole" };
        for (a, b) in d.szTip.iter_mut().zip(tip.encode_utf16()) {
            *a = b;
        }
        unsafe {
            let _ = Shell_NotifyIconW(action, &d);
            let _ = DestroyIcon(d.hIcon);
        }
    }

    fn set_paused(&mut self, p: bool) {
        self.paused = p;
        self.tray(NIM_MODIFY);
        self.update();
    }

    fn command(&mut self, id: usize) {
        match id {
            ID_PAUSE => self.set_paused(!self.paused),
            ID_DIM => self.set.dim = !self.set.dim,
            ID_METEORS => self.set.meteors = !self.set.meteors,
            ID_AUTOSTART => set_autostart(!autostart()),
            _ if (ID_QUALITY..ID_QUALITY + 3).contains(&id) => self.set.quality = id - ID_QUALITY,
            _ if (ID_SCREEN..ID_SCREEN + 24).contains(&id) => {
                self.set_mode((id - ID_SCREEN) / 3, (id - ID_SCREEN) % 3)
            }
            _ if (ID_FPS..ID_FPS + FPS.len()).contains(&id) => self.set.fps = FPS[id - ID_FPS],
            _ => return,
        }
        save_settings(&self.set, &self.modes);
        let _ = self.tx.send(Cmd::Settings(self.set));
    }
}

/// Runs without the app borrowed, because the menu has its own message loop.
fn show_menu(main: HWND) -> usize {
    let Some((set, paused, screens)) = APP.with_borrow(|a| {
        a.as_ref().map(|a| {
            let list: Vec<(RECT, usize)> =
                left_to_right(&a.all).iter().zip(a.modes).map(|(i, m)| (a.all[*i].rect, m)).collect();
            (a.set, a.paused, list)
        })
    }) else {
        return 0;
    };
    unsafe {
        let item = |m: HMENU, id: usize, text: &str, on: bool| {
            let f = if on { MF_STRING | MF_CHECKED } else { MF_STRING };
            let _ = AppendMenuW(m, f, id, &HSTRING::from(text));
        };
        let (Ok(m), Ok(q), Ok(f), Ok(sc)) =
            (CreatePopupMenu(), CreatePopupMenu(), CreatePopupMenu(), CreatePopupMenu())
        else {
            return 0;
        };
        for (i, (r, mode)) in screens.iter().enumerate() {
            let name = match (screens.len(), i) {
                (2, 0) => "Left".to_string(),
                (2, 1) => "Right".to_string(),
                _ => format!("{} from the left", i + 1),
            };
            let Ok(one) = CreatePopupMenu() else { continue };
            for (k, t) in [(HOLE, "Black hole"), (STARS, "Only stars"), (OFF, "Off (normal wallpaper)")] {
                item(one, ID_SCREEN + i * 3 + k, t, *mode == k);
            }
            let text = HSTRING::from(format!("{name} ({} x {})", r.right - r.left, r.bottom - r.top));
            let _ = AppendMenuW(sc, MF_POPUP, one.0 as usize, &text);
        }
        for (i, t) in ["Low (half resolution)", "Medium", "High (full resolution)"].iter().enumerate() {
            item(q, ID_QUALITY + i, t, set.quality == i);
        }
        for (i, n) in FPS.iter().enumerate() {
            item(f, ID_FPS + i, &format!("{n} FPS"), set.fps == *n);
        }
        item(m, ID_PAUSE, "Pause", paused);
        let _ = AppendMenuW(m, MF_POPUP, q.0 as usize, w!("Quality"));
        let _ = AppendMenuW(m, MF_POPUP, f.0 as usize, w!("Frame rate"));
        let _ = AppendMenuW(m, MF_POPUP, sc.0 as usize, w!("Screens"));
        item(m, ID_DIM, "Dim", set.dim);
        item(m, ID_METEORS, "Shooting stars", set.meteors);
        let _ = AppendMenuW(m, MF_SEPARATOR, 0, None);
        item(m, ID_AUTOSTART, "Start with Windows", autostart());
        item(m, ID_QUIT, "Quit", false);
        let mut p = POINT::default();
        let _ = GetCursorPos(&mut p);
        let _ = SetForegroundWindow(main); // otherwise the menu does not close on a click elsewhere
        let id = TrackPopupMenu(m, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY, p.x, p.y, None, main, None);
        let _ = PostMessageW(Some(main), WM_NULL, WPARAM(0), LPARAM(0));
        let _ = DestroyMenu(m);
        id.0 as usize
    }
}

fn with_app(f: impl FnOnce(&mut App)) {
    // Sent messages can arrive while the app is already busy: skip, the timer catches up.
    APP.with(|a| {
        if let Ok(mut a) = a.try_borrow_mut() {
            if let Some(a) = a.as_mut() {
                f(a);
            }
        }
    });
}

unsafe extern "system" fn main_proc(h: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    unsafe {
        match msg {
            WM_TIMER => with_app(|a| a.tick()),
            MSG_TRAY => match lp.0 as u32 {
                WM_RBUTTONUP | WM_LBUTTONUP => match show_menu(h) {
                    0 => {}
                    ID_QUIT => {
                        let _ = DestroyWindow(h);
                    }
                    id => with_app(|a| a.command(id)),
                },
                _ => {}
            },
            MSG_REMOTE => match wp.0 {
                0 => {
                    let _ = DestroyWindow(h);
                }
                x => with_app(|a| a.set_paused(x == 1)),
            },
            WM_WTSSESSION_CHANGE => match wp.0 as u32 {
                WTS_SESSION_LOCK | WTS_CONSOLE_DISCONNECT => with_app(|a| {
                    a.locked = true;
                    a.update();
                }),
                WTS_SESSION_UNLOCK | WTS_CONSOLE_CONNECT => with_app(|a| {
                    a.locked = false;
                    a.update();
                }),
                _ => {}
            },
            WM_POWERBROADCAST => {
                if wp.0 as u32 == PBT_POWERSETTINGCHANGE && lp.0 != 0 {
                    let s = &*(lp.0 as *const POWERBROADCAST_SETTING);
                    if s.PowerSetting == GUID_CONSOLE_DISPLAY_STATE {
                        let off = s.Data[0] == 0;
                        with_app(|a| {
                            a.display_off = off;
                            a.update();
                        });
                    }
                }
                return LRESULT(1);
            }
            WM_ENDSESSION if wp.0 != 0 => {
                let _ = DestroyWindow(h);
            }
            WM_CLOSE => {
                let _ = DestroyWindow(h);
            }
            WM_DESTROY => {
                with_app(|a| {
                    a.tray(NIM_DELETE);
                    a.detach();
                    let _ = a.tx.send(Cmd::Quit);
                    if let Some(t) = a.thread.take() {
                        // A hanging driver must not keep us alive.
                        for _ in 0..40 {
                            if t.is_finished() {
                                break;
                            }
                            std::thread::sleep(Duration::from_millis(50));
                        }
                    }
                });
                PostQuitMessage(0);
            }
            _ => {
                let mut hit = false;
                with_app(|a| {
                    if msg == a.taskbar_msg && msg != 0 {
                        a.tray(NIM_ADD);
                        hit = true;
                    }
                });
                if !hit {
                    return DefWindowProcW(h, msg, wp, lp);
                }
            }
        }
        LRESULT(0)
    }
}

unsafe extern "system" fn layer_proc(h: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_ERASEBKGND => LRESULT(1),
        WM_NCHITTEST => LRESULT(HTTRANSPARENT as isize),
        _ => unsafe { DefWindowProcW(h, msg, wp, lp) },
    }
}

unsafe extern "system" fn window_event(_: HWINEVENTHOOK, _: u32, _: HWND, _: i32, _: i32, _: u32, _: u32) {
    with_app(|a| a.update());
}

fn start(measure: bool, force: bool) -> Result<()> {
    unsafe {
        let _mutex = CreateMutexW(None, true, w!("Local\\BlackHoleWallpaper"))?;
        if GetLastError() == ERROR_ALREADY_EXISTS {
            return Ok(());
        }
        let inst: HINSTANCE = GetModuleHandleW(None)?.into();
        for (class, wndproc) in [(MAIN_CLASS, main_proc as _), (desktop::LAYER_CLASS, layer_proc as _)] {
            let wndproc: unsafe extern "system" fn(HWND, u32, WPARAM, LPARAM) -> LRESULT = wndproc;
            RegisterClassW(&WNDCLASSW {
                lpfnWndProc: Some(wndproc),
                hInstance: inst,
                lpszClassName: class,
                hbrBackground: HBRUSH::default(),
                ..Default::default()
            });
        }
        // A normal hidden window, since message-only windows miss the broadcasts.
        let main = CreateWindowExW(
            WS_EX_TOOLWINDOW,
            MAIN_CLASS,
            w!("Black Hole"),
            WS_POPUP,
            0,
            0,
            0,
            0,
            None,
            None,
            Some(inst),
            None,
        )?;
        let (set, modes) = load_settings();
        let (tx, rx) = channel();
        let thread = std::thread::spawn(move || render::run(rx, set, measure));
        let mut app = App {
            main,
            tx,
            thread: Some(thread),
            set,
            layer: None,
            all: vec![],
            picked: vec![],
            modes,
            windows: vec![],
            paused: false,
            locked: false,
            display_off: false,
            active: 0,
            taskbar_msg: RegisterWindowMessageW(w!("TaskbarCreated")),
            measure,
            force,
        };
        app.tray(NIM_ADD);
        app.attach();
        APP.set(Some(app));

        let _ = WTSRegisterSessionNotification(main, NOTIFY_FOR_THIS_SESSION);
        let _power = RegisterPowerSettingNotification(
            HANDLE(main.0),
            &GUID_CONSOLE_DISPLAY_STATE,
            DEVICE_NOTIFY_WINDOW_HANDLE,
        );
        SetTimer(Some(main), 1, 500, None);
        // Tells us at once when a window goes away and the wallpaper shows up again.
        for (from, to) in [
            (EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND),
            (EVENT_SYSTEM_MINIMIZESTART, EVENT_SYSTEM_MINIMIZEEND),
        ] {
            let flags = WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS;
            let _ = SetWinEventHook(from, to, None, Some(window_event), 0, 0, flags);
        }

        let mut m = MSG::default();
        while GetMessageW(&mut m, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&m);
            DispatchMessageW(&m);
        }
        Ok(())
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let num = |i: usize, d: f64| args.get(i).and_then(|s| s.parse::<f64>().ok()).unwrap_or(d);
    let first = args.first().map(String::as_str).unwrap_or("");
    let r = match first {
        "--shot" if args.len() > 1 => render::shot(
            &args[1],
            num(2, 1920.0) as u32,
            num(3, 1080.0) as u32,
            num(4, 0.0) as usize,
            (num(5, 2.0) as usize).min(2),
            &args.get(6).map_or("100", |s| s).split(',').filter_map(|s| s.parse().ok()).collect::<Vec<f64>>(),
            args.get(7).is_some_and(|a| a == "stars"),
        ),
        "--bench" => render::bench(
            num(1, 1920.0) as u32,
            num(2, 1080.0) as u32,
            num(3, 0.0) as usize,
            (num(4, 2.0) as usize).min(2),
            args.get(5).is_some_and(|a| a == "stars"),
        ),
        "--quit" | "--pause" | "--resume" => unsafe {
            let code = match first {
                "--quit" => 0,
                "--pause" => 1,
                _ => 2,
            };
            FindWindowW(MAIN_CLASS, None)
                .and_then(|h| PostMessageW(Some(h), MSG_REMOTE, WPARAM(code), LPARAM(0)))
        },
        _ => start(first == "--log" || first == "--test", first == "--test"),
    };
    if let Err(e) = r {
        log(&format!("error: {e}"));
        std::process::exit(1);
    }
}
