//! Everything that deals with the Windows desktop: the layer behind the icons, the list
//! of screens, and the check whether anybody can see the wallpaper at all.

use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Dwm::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Shell::*;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{BOOL, PCWSTR, Result, w};

pub const LAYER_CLASS: PCWSTR = w!("BlackHoleLayer");

#[derive(Clone, Copy, PartialEq)]
pub struct Screen {
    pub rect: RECT,
    pub work: RECT,
}

pub fn screens() -> Vec<Screen> {
    unsafe extern "system" fn cb(m: HMONITOR, _: HDC, _: *mut RECT, l: LPARAM) -> BOOL {
        unsafe {
            let mut i = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
            if GetMonitorInfoW(m, &mut i).as_bool() {
                let v = &mut *(l.0 as *mut Vec<(bool, Screen)>);
                v.push((i.dwFlags & 1 != 0, Screen { rect: i.rcMonitor, work: i.rcWork }));
            }
        }
        true.into()
    }
    let mut v: Vec<(bool, Screen)> = vec![];
    unsafe {
        let _ = EnumDisplayMonitors(None, None, Some(cb), LPARAM(&mut v as *mut _ as isize));
    }
    v.sort_by_key(|(primary, s)| (!primary, s.rect.left, s.rect.top));
    v.into_iter().map(|(_, s)| s).collect()
}

/// Where the wallpaper windows live.
#[derive(Clone, Copy)]
pub struct Layer {
    pub parent: HWND,
    /// Icon window that has to stay in front of us (Windows 11 24H2 and later).
    icons: Option<HWND>,
}

fn child(parent: HWND, class: PCWSTR) -> Option<HWND> {
    unsafe { FindWindowExW(Some(parent), None, class, None).ok().filter(|h| !h.is_invalid()) }
}

pub fn find_layer() -> Option<Layer> {
    unsafe {
        let progman = FindWindowW(w!("Progman"), None).ok()?;
        // Asks Explorer to put the icons and the wallpaper into separate layers.
        SendMessageTimeoutW(progman, 0x052C, WPARAM(0xD), LPARAM(1), SMTO_NORMAL, 1000, None);

        let ex = GetWindowLongPtrW(progman, GWL_EXSTYLE) as u32;
        if ex & WS_EX_NOREDIRECTIONBITMAP.0 != 0 {
            // Since 24H2: Progman > [SHELLDLL_DefView (icons), us, WorkerW (wallpaper)]
            let icons = child(progman, w!("SHELLDLL_DefView"))?;
            return Some(Layer { parent: progman, icons: Some(icons) });
        }
        // Before 24H2: the WorkerW right behind the one that holds the icons.
        unsafe extern "system" fn cb(h: HWND, l: LPARAM) -> BOOL {
            unsafe {
                if child(h, w!("SHELLDLL_DefView")).is_some() {
                    if let Ok(x) = FindWindowExW(None, Some(h), w!("WorkerW"), None) {
                        *(l.0 as *mut HWND) = x;
                    }
                }
            }
            true.into()
        }
        let mut found = HWND::default();
        let _ = EnumWindows(Some(cb), LPARAM(&mut found as *mut _ as isize));
        let parent = if found.is_invalid() { progman } else { found };
        Some(Layer { parent, icons: None })
    }
}

impl Layer {
    pub fn alive(&self) -> bool {
        unsafe { IsWindow(Some(self.parent)).as_bool() && self.icons.is_none_or(|i| IsWindow(Some(i)).as_bool()) }
    }

    pub fn create_window(&self, s: &Screen) -> Result<HWND> {
        unsafe {
            let mut p = [POINT { x: s.rect.left, y: s.rect.top }];
            MapWindowPoints(None, Some(self.parent), &mut p);
            let (cw, ch) = (s.rect.right - s.rect.left, s.rect.bottom - s.rect.top);
            let h = CreateWindowExW(
                WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
                LAYER_CLASS,
                None,
                WS_CHILD | WS_CLIPSIBLINGS,
                p[0].x,
                p[0].y,
                cw,
                ch,
                Some(self.parent),
                None,
                Some(GetModuleHandleW(None)?.into()),
                None,
            )?;
            SetLayeredWindowAttributes(h, COLORREF(0), 255, LWA_ALPHA)?;
            self.place(h, SWP_SHOWWINDOW);
            Ok(h)
        }
    }

    fn place(&self, h: HWND, extra: SET_WINDOW_POS_FLAGS) {
        unsafe {
            let flags = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | extra;
            let _ = SetWindowPos(h, Some(self.icons.unwrap_or(HWND_TOP)), 0, 0, 0, 0, flags);
        }
    }

    /// Explorer sometimes reorders its layers: go back between icons and wallpaper.
    pub fn keep_order(&self, windows: &[HWND]) {
        if self.icons.is_none() {
            return;
        }
        for &h in windows {
            unsafe {
                let mut above_icons = false;
                let mut behind_wallpaper = false;
                let mut x = GetWindow(h, GW_HWNDNEXT);
                while let Ok(n) = x {
                    above_icons |= Some(n) == self.icons;
                    x = GetWindow(n, GW_HWNDNEXT);
                }
                let mut x = GetWindow(h, GW_HWNDPREV);
                while let Ok(n) = x {
                    let mut b = [0u16; 16];
                    let l = GetClassNameW(n, &mut b) as usize;
                    behind_wallpaper |= String::from_utf16_lossy(&b[..l]) == "WorkerW";
                    x = GetWindow(n, GW_HWNDPREV);
                }
                if above_icons || behind_wallpaper {
                    self.place(h, SET_WINDOW_POS_FLAGS(0));
                }
            }
        }
    }

    /// Lets Explorer paint its own wallpaper again.
    pub fn repaint(&self) {
        unsafe {
            let f = RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN;
            let _ = RedrawWindow(Some(self.parent), None, None, f);
        }
    }
}

struct Scan<'a> {
    screens: &'a [Screen],
    covered: u32,
    fullscreen: bool,
}

fn covers(a: &RECT, b: &RECT) -> bool {
    a.left <= b.left && a.top <= b.top && a.right >= b.right && a.bottom >= b.bottom
}

unsafe extern "system" fn scan_window(h: HWND, l: LPARAM) -> BOOL {
    unsafe {
        let s = &mut *(l.0 as *mut Scan);
        if !IsWindowVisible(h).as_bool() || IsIconic(h).as_bool() {
            return true.into();
        }
        let ex = WINDOW_EX_STYLE(GetWindowLongPtrW(h, GWL_EXSTYLE) as u32);
        if ex.contains(WS_EX_TRANSPARENT) || ex.contains(WS_EX_TOOLWINDOW) {
            return true.into(); // overlays, desktop pets, shell helpers
        }
        if ex.contains(WS_EX_LAYERED) {
            let mut alpha = 0u8;
            let mut fl = LAYERED_WINDOW_ATTRIBUTES_FLAGS(0);
            let ok = GetLayeredWindowAttributes(h, None, Some(&mut alpha), Some(&mut fl)).is_ok();
            if !ok || fl.contains(LWA_COLORKEY) || (fl.contains(LWA_ALPHA) && alpha < 255) {
                return true.into(); // see-through
            }
        }
        let mut cloaked = 0u32;
        let _ = DwmGetWindowAttribute(h, DWMWA_CLOAKED, &mut cloaked as *mut _ as _, 4);
        if cloaked != 0 {
            return true.into();
        }
        let mut b = [0u16; 32];
        let n = GetClassNameW(h, &mut b) as usize;
        let class = String::from_utf16_lossy(&b[..n]);
        if matches!(class.as_str(), "Progman" | "WorkerW" | "Shell_TrayWnd" | "Shell_SecondaryTrayWnd") {
            return true.into();
        }
        let mut r = RECT::default();
        let size = size_of::<RECT>() as u32;
        if DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS, &mut r as *mut _ as _, size).is_err() {
            return true.into();
        }
        for (i, m) in s.screens.iter().enumerate() {
            if covers(&r, &m.rect) && !(IsZoomed(h).as_bool() && m.work == m.rect) {
                s.fullscreen = true;
            } else if covers(&r, &m.work) {
                s.covered |= 1 << i;
            }
        }
        true.into()
    }
}

/// Bit n = screen n is visible. Zero while a full-screen app or game runs anywhere.
pub fn visible_screens(screens: &[Screen]) -> u32 {
    let mut s = Scan { screens, covered: 0, fullscreen: false };
    unsafe {
        let _ = EnumWindows(Some(scan_window), LPARAM(&mut s as *mut _ as isize));
        if SHQueryUserNotificationState().is_ok_and(|q| q == QUNS_RUNNING_D3D_FULL_SCREEN) {
            s.fullscreen = true;
        }
    }
    if s.fullscreen { 0 } else { !s.covered & ((1u32 << screens.len().min(31)) - 1) }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Shows a borderless window on each screen for a moment, like a game would.
    #[test]
    fn fullscreen_window_stops_everything() {
        unsafe {
            let _ = windows::Win32::UI::HiDpi::SetProcessDpiAwarenessContext(
                windows::Win32::UI::HiDpi::DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
            );
            let all = screens();
            let before = visible_screens(&all);
            println!("screens {}, visible before {before:#b}", all.len());
            for s in &all {
                let r = s.rect;
                let (w, h) = (r.right - r.left, r.bottom - r.top);
                let win = CreateWindowExW(
                    WS_EX_NOACTIVATE, w!("STATIC"), None, WS_POPUP, r.left, r.top, w, h, None, None, None, None,
                )
                .unwrap();
                let _ = ShowWindow(win, SW_SHOWNOACTIVATE);
                assert_eq!(visible_screens(&all), 0);
                let _ = DestroyWindow(win);
            }
            assert_eq!(visible_screens(&all), before);
        }
    }
}
