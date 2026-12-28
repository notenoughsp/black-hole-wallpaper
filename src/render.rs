//! Direct3D 11 renderer. Runs on its own thread so a slow or lost graphics device can
//! never block the window thread (and with it the desktop).

use std::cell::{Cell, RefCell};
use std::sync::mpsc::{Receiver, SyncSender};
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{HMODULE, HWND, RECT};
use windows::Win32::Graphics::Direct3D::*;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::*;
use windows::Win32::Graphics::Dxgi::*;
use windows::core::{Interface, Result};

use crate::log;

macro_rules! cso {
    ($n:literal) => {
        include_bytes!(concat!(env!("OUT_DIR"), "/", $n, ".cso"))
    };
}

#[derive(Clone, Copy, PartialEq)]
pub struct Settings {
    pub quality: usize, // index into SCALES
    pub fps: u32,
    pub dim: bool,
    pub meteors: bool, // shooting stars on screens without a hole
}

pub const SCALES: [f32; 3] = [0.5, 0.75, 1.0];

#[derive(Clone, Copy)]
pub struct Target {
    pub hwnd: isize,
    pub w: u32,
    pub h: u32,
    pub stars: bool, // only the sky, no black hole
    /// Camera to use, and for a plain sky how many screens it is away from the hole:
    /// it then shows the sky next to it, as if both were windows of one room.
    pub look: usize,
    pub side: i32,
}

pub enum Cmd {
    /// New set of windows. The sender is answered once the old ones are released.
    Targets(Vec<Target>, SyncSender<()>),
    Settings(Settings),
    /// Bit n = draw on target n. Zero lets the thread sleep.
    Active(u32),
    Quit,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Consts {
    res: [f32; 2],
    src_texel: [f32; 2],
    shift: [f32; 2],
    tan_x: f32,
    aspect: f32,
    incl: f32,
    roll: f32,
    azimuth: f32,
    dim: f32,
    gas: f32,
    step: f32,
    pix_ang: f32,
    bloom: f32,
    frame: f32,
    cam_r: f32,
    lens: f32,
    sky_gain: f32,
    never: f32,
    yaw: f32,
    gas2: f32,
    mix: f32,
    meteor: [f32; 4],
    flares: [[f32; 4]; 3],
}

const KEY: f64 = 12.0; // seconds from one solved camera position to the next

/// The camera floats slowly up and down, tilts a little and changes its distance. Every screen
/// has its own view of the hole: angle from the axis, roll, distance.
fn camera(look: usize, time: f64) -> [f32; 3] {
    let k = (look % 3) as f64;
    let wave = |seconds: f64, start: f64| (time / seconds * std::f64::consts::TAU + start).sin() as f32;
    [
        (80.0 + 5.0 * wave(2820.0, 1.1 + 2.1 * k)).to_radians(),
        ([-9.0f32, 11.0, 5.0][look % 3] + 3.0 * wave(4060.0, 0.7 * k)).to_radians(),
        48.0 + 4.0 * wave(3500.0, 2.0 + k),
    ]
}

const WRAP: D3D11_TEXTURE_ADDRESS_MODE = D3D11_TEXTURE_ADDRESS_WRAP;
const CLAMP: D3D11_TEXTURE_ADDRESS_MODE = D3D11_TEXTURE_ADDRESS_CLAMP;

struct Tex {
    tex: ID3D11Texture2D,
    rtv: ID3D11RenderTargetView,
    srv: ID3D11ShaderResourceView,
    w: u32,
    h: u32,
}

const SKY: u32 = 8192;
const NOISE: (u32, u32) = (4096, 1024); // gas pattern: around the disk, outwards
const GAS: (u32, u32) = (4096, 1536); // the same for the gas of the moment
const STIR: u32 = 64; // passes, an even number

struct Gpu {
    dev: ID3D11Device,
    ctx: ID3D11DeviceContext,
    vs: ID3D11VertexShader,
    bake: ID3D11PixelShader,
    gas: ID3D11PixelShader,
    light: ID3D11PixelShader,
    scene: ID3D11PixelShader,
    down: ID3D11PixelShader,
    up: ID3D11PixelShader,
    fin: ID3D11PixelShader,
    cb: ID3D11Buffer,
    samplers: [Option<ID3D11SamplerState>; 4],
    add: ID3D11BlendState,
    noise: Tex,
    gas_map: Tex,
    light_map: Tex,
    gas_time: Cell<f64>, // moment that the two maps show
    sky: Option<ID3D11ShaderResourceView>,
    clip: ID3D11RasterizerState,
}

/// Solved light paths for the camera position of one moment, n * KEY seconds.
struct Key {
    n: i64,
    rows: u32, // so many are done
    maps: Vec<Tex>,
}

struct View {
    look: usize,
    stars: bool,
    w: u32,
    h: u32,
    base: Consts,
    swap: Option<IDXGISwapChain1>,
    out: ID3D11Texture2D,
    out_rtv: ID3D11RenderTargetView,
    keys: RefCell<Vec<Key>>, // the last, the next and the one after that, empty for a plain sky
    scene: Tex,
    bloom: Vec<Tex>,
}

fn make<T>(f: impl FnOnce(&mut Option<T>) -> Result<()>) -> Result<T> {
    let mut o = None;
    f(&mut o)?;
    Ok(o.unwrap())
}

impl Gpu {
    fn new() -> Result<Gpu> {
        unsafe {
            let mut dev = None;
            let mut ctx = None;
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_HARDWARE,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_FLAG(0),
                Some(&[D3D_FEATURE_LEVEL_11_0]),
                D3D11_SDK_VERSION,
                Some(&mut dev),
                None,
                Some(&mut ctx),
            )?;
            let (dev, ctx): (ID3D11Device, ID3D11DeviceContext) = (dev.unwrap(), ctx.unwrap());
            let ps = |b: &[u8]| make(|o| dev.CreatePixelShader(b, None, Some(o)));
            let sampler = |filter, mode, mode_v, aniso| {
                make(|o| {
                    dev.CreateSamplerState(
                        &D3D11_SAMPLER_DESC {
                            Filter: filter,
                            AddressU: mode,
                            AddressV: mode_v,
                            AddressW: mode,
                            MaxAnisotropy: aniso,
                            ComparisonFunc: D3D11_COMPARISON_NEVER,
                            MaxLOD: f32::MAX,
                            ..Default::default()
                        },
                        Some(o),
                    )
                })
            };
            let mut blend = D3D11_BLEND_DESC::default();
            blend.RenderTarget[0] = D3D11_RENDER_TARGET_BLEND_DESC {
                BlendEnable: true.into(),
                SrcBlend: D3D11_BLEND_ONE,
                DestBlend: D3D11_BLEND_ONE,
                BlendOp: D3D11_BLEND_OP_ADD,
                SrcBlendAlpha: D3D11_BLEND_ONE,
                DestBlendAlpha: D3D11_BLEND_ONE,
                BlendOpAlpha: D3D11_BLEND_OP_ADD,
                RenderTargetWriteMask: D3D11_COLOR_WRITE_ENABLE_ALL.0 as u8,
            };
            let mut g = Gpu {
                vs: make(|o| dev.CreateVertexShader(cso!("vs_full"), None, Some(o)))?,
                bake: ps(cso!("ps_bake"))?,
                gas: ps(cso!("ps_gas"))?,
                light: ps(cso!("ps_light"))?,
                scene: ps(cso!("ps_scene"))?,
                down: ps(cso!("ps_down"))?,
                up: ps(cso!("ps_up"))?,
                fin: ps(cso!("ps_final"))?,
                cb: make(|o| {
                    dev.CreateBuffer(
                        &D3D11_BUFFER_DESC {
                            ByteWidth: size_of::<Consts>() as u32,
                            Usage: D3D11_USAGE_DEFAULT,
                            BindFlags: D3D11_BIND_CONSTANT_BUFFER.0 as u32,
                            ..Default::default()
                        },
                        None,
                        Some(o),
                    )
                })?,
                samplers: [
                    Some(sampler(D3D11_FILTER_MIN_MAG_MIP_LINEAR, CLAMP, CLAMP, 1)?),
                    Some(sampler(D3D11_FILTER_ANISOTROPIC, WRAP, WRAP, 6)?),
                    Some(sampler(D3D11_FILTER_ANISOTROPIC, CLAMP, CLAMP, 16)?),
                    Some(sampler(D3D11_FILTER_ANISOTROPIC, WRAP, CLAMP, 5)?),
                ],
                add: make(|o| dev.CreateBlendState(&blend, Some(o)))?,
                noise: tex(&dev, NOISE.0, NOISE.1, DXGI_FORMAT_R8G8B8A8_UNORM, true)?,
                gas_map: tex(&dev, GAS.0, GAS.1, DXGI_FORMAT_R8G8B8A8_UNORM, true)?,
                light_map: tex(&dev, GAS.0 / 2, GAS.1 / 2, DXGI_FORMAT_R16G16_FLOAT, false)?,
                gas_time: Cell::new(f64::NAN),
                sky: None,
                clip: make(|o| {
                    dev.CreateRasterizerState(
                        &D3D11_RASTERIZER_DESC {
                            FillMode: D3D11_FILL_SOLID,
                            CullMode: D3D11_CULL_NONE,
                            DepthClipEnable: true.into(),
                            ScissorEnable: true.into(),
                            ..Default::default()
                        },
                        Some(o),
                    )
                })?,
                dev,
                ctx,
            };
            let maker = g.dev.clone();
            let once = |b: &[u8]| make(|o| maker.CreatePixelShader(b, None, Some(o)));
            let ps_noise = once(cso!("ps_noise"))?;
            let mut c = Consts::default();
            // Stir the gas, see ps_stir.
            let (ps_flow, ps_lumps) = (once(cso!("ps_flow"))?, once(cso!("ps_lumps"))?);
            let ps_stir = once(cso!("ps_stir"))?;
            let flow = tex(&g.dev, 1024, 256, DXGI_FORMAT_R16G16B16A16_FLOAT, false)?;
            let pot = |mips| tex(&g.dev, NOISE.0, NOISE.1, DXGI_FORMAT_R16G16B16A16_UNORM, mips);
            let (lumps, a, b) = (pot(false)?, pot(true)?, pot(true)?);
            g.pass(&ps_flow, &[&flow.rtv], (flow.w, flow.h), &[], &c, false);
            g.pass(&ps_lumps, &[&lumps.rtv], NOISE, &[], &c, false);
            for n in 0..STIR {
                let (from, to) = if n % 2 == 0 { (&a, &b) } else { (&b, &a) };
                let from = if n == 0 { &lumps } else { from };
                c.step = n as f32;
                g.pass(&ps_stir, &[&to.rtv], NOISE, &[Some(&from.srv), Some(&flow.srv), Some(&lumps.srv)], &c, false);
            }
            g.ctx.GenerateMips(&a.srv);
            g.pass(&ps_noise, &[&g.noise.rtv], NOISE, &[Some(&a.srv)], &c, false);
            g.ctx.GenerateMips(&g.noise.srv);
            g.sky = Some(g.bake_sky(&once(cso!("ps_sky"))?, &once(cso!("ps_half"))?, &once(cso!("ps_pack"))?)?);
            Ok(g)
        }
    }

    fn pass(
        &self,
        ps: &ID3D11PixelShader,
        rtvs: &[&ID3D11RenderTargetView],
        size: (u32, u32),
        srvs: &[Option<&ID3D11ShaderResourceView>],
        c: &Consts,
        add: bool,
    ) {
        self.pass_at(ps, rtvs, [0.0, 0.0, size.0 as f32, size.1 as f32], None, srvs, c, add);
    }

    /// The same for a part of the target: at = left, top, width and height of the whole picture,
    /// only what is inside of clip gets drawn.
    #[allow(clippy::too_many_arguments)]
    fn pass_at(
        &self,
        ps: &ID3D11PixelShader,
        rtvs: &[&ID3D11RenderTargetView],
        at: [f32; 4],
        clip: Option<RECT>,
        srvs: &[Option<&ID3D11ShaderResourceView>],
        c: &Consts,
        add: bool,
    ) {
        unsafe {
            let x = &self.ctx;
            x.RSSetState(clip.map(|_| &self.clip));
            x.RSSetScissorRects(clip.as_ref().map(std::slice::from_ref));
            x.PSSetShaderResources(0, Some(&[const { None }; 12]));
            let r: Vec<_> = rtvs.iter().map(|r| Some((*r).clone())).collect();
            x.OMSetRenderTargets(Some(&r), None);
            if add {
                x.OMSetBlendState(&self.add, None, u32::MAX);
            } else {
                x.OMSetBlendState(None, None, u32::MAX);
            }
            x.RSSetViewports(Some(&[D3D11_VIEWPORT {
                TopLeftX: at[0],
                TopLeftY: at[1],
                Width: at[2],
                Height: at[3],
                MinDepth: 0.0,
                MaxDepth: 1.0,
            }]));
            x.UpdateSubresource(&self.cb, 0, None, c as *const _ as _, 0, 0);
            x.IASetPrimitiveTopology(D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            x.VSSetShader(&self.vs, None);
            x.PSSetShader(ps, None);
            x.PSSetConstantBuffers(0, Some(&[Some(self.cb.clone())]));
            x.PSSetSamplers(0, Some(&self.samplers));
            let s: Vec<_> = srvs.iter().map(|s| s.cloned()).collect();
            if !s.is_empty() {
                x.PSSetShaderResources(0, Some(&s));
            }
            x.Draw(3, 0);
        }
    }

    /// Waits until the graphics card has done everything so far.
    fn wait(&self) -> Result<()> {
        unsafe {
            let q = make(|o| self.dev.CreateQuery(&D3D11_QUERY_DESC { Query: D3D11_QUERY_EVENT, MiscFlags: 0 }, Some(o)))?;
            self.ctx.End(&q);
            let mut done = 0u32;
            while done == 0 {
                self.ctx.GetData(&q, Some(&mut done as *mut _ as _), 4, 0)?;
                if done == 0 {
                    std::thread::sleep(Duration::from_millis(1));
                }
            }
        }
        Ok(())
    }

    /// Does a long job in pieces of some rows, each of them so short that the desktop never
    /// stutters, also on slow graphics cards.
    fn in_pieces(&self, rows: u32, first: u32, most: u32, draw: impl Fn(u32, u32)) -> Result<()> {
        let (mut y, mut n) = (0, first);
        while y < rows {
            let t = Instant::now();
            draw(y, n.min(rows - y));
            self.wait()?;
            y += n;
            match t.elapsed().as_millis() {
                0..=11 => n = (n * 2).min(most),
                40.. => n = (n / 2).max(first),
                _ => {}
            }
        }
        Ok(())
    }

    /// Draws the sky and packs it. That way 8192 x 8192 texels and all smaller levels only need
    /// 85 MB of graphics memory.
    fn bake_sky(&self, sky: &ID3D11PixelShader, half: &ID3D11PixelShader, pack: &ID3D11PixelShader) -> Result<ID3D11ShaderResourceView> {
        const ROWS: u32 = 256;
        let d = D3D11_TEXTURE2D_DESC {
            Width: SKY,
            Height: SKY,
            MipLevels: SKY.ilog2() - 2, // the last one has 8 x 8 texels
            ArraySize: 1,
            Format: DXGI_FORMAT_BC6H_UF16,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            Usage: D3D11_USAGE_DEFAULT,
            BindFlags: D3D11_BIND_SHADER_RESOURCE.0 as u32,
            ..Default::default()
        };
        let out: ID3D11Texture2D = make(|o| unsafe { self.dev.CreateTexture2D(&d, None, Some(o)) })?;
        let piece = tex(&self.dev, SKY, ROWS, DXGI_FORMAT_R16G16B16A16_FLOAT, false)?;
        let small = tex(&self.dev, SKY / 2, SKY / 2, DXGI_FORMAT_R11G11B10_FLOAT, true)?;
        let packed = tex(&self.dev, SKY / 4, SKY / 8, DXGI_FORMAT_R32G32B32A32_UINT, false)?;
        // Packs the top left part of a texture and puts it into a level at row y.
        let put = |from: &Tex, mip: u32, level: u32, y: u32, w: u32, h: u32| {
            let c = Consts { step: mip as f32, ..Default::default() };
            self.pass(pack, &[&packed.rtv], (w / 4, h / 4), &[Some(&from.srv)], &c, false);
            let part = D3D11_BOX { left: 0, top: 0, front: 0, right: w / 4, bottom: h / 4, back: 1 };
            unsafe { self.ctx.CopySubresourceRegion(&out, level, 0, y, 0, &packed.tex, 0, Some(&part)) };
        };
        let c = Consts::default();
        self.in_pieces(SKY, 8, ROWS, |y, n| {
            let clip = |top: u32, w: u32, h: u32| Some(RECT { left: 0, top: top as i32, right: w as i32, bottom: (top + h) as i32 });
            let (full, half_size) = (SKY as f32, SKY as f32 / 2.0);
            self.pass_at(sky, &[&piece.rtv], [0.0, -(y as f32), full, full], clip(0, SKY, n), &[], &c, false);
            let at = [0.0, y as f32 / 2.0, half_size, ROWS as f32 / 2.0];
            self.pass_at(half, &[&small.rtv], at, clip(y / 2, SKY / 2, n / 2), &[Some(&piece.srv)], &c, false);
            put(&piece, 0, 0, y, SKY, n);
        })?;
        unsafe { self.ctx.GenerateMips(&small.srv) };
        for level in 1..d.MipLevels {
            put(&small, level - 1, level, 0, SKY >> level, SKY >> level);
        }
        make(|o| unsafe { self.dev.CreateShaderResourceView(&out, None, Some(o)) })
    }

    fn view(&self, t: Target, scale: f32) -> Result<View> {
        unsafe {
            let desc = DXGI_SWAP_CHAIN_DESC1 {
                Width: t.w,
                Height: t.h,
                Format: DXGI_FORMAT_R8G8B8A8_UNORM,
                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                BufferUsage: DXGI_USAGE_RENDER_TARGET_OUTPUT,
                BufferCount: 2,
                SwapEffect: DXGI_SWAP_EFFECT_FLIP_DISCARD,
                AlphaMode: DXGI_ALPHA_MODE_IGNORE,
                ..Default::default()
            };
            let (swap, out) = if t.hwnd != 0 {
                let dx: IDXGIDevice = self.dev.cast()?;
                let fac: IDXGIFactory2 = dx.GetAdapter()?.GetParent()?;
                let hwnd = HWND(t.hwnd as _);
                let s = fac.CreateSwapChainForHwnd(&self.dev, hwnd, &desc, None, None)?;
                let _ = fac.MakeWindowAssociation(hwnd, DXGI_MWA_NO_ALT_ENTER);
                let b: ID3D11Texture2D = s.GetBuffer(0)?;
                (Some(s), b)
            } else {
                (None, tex(&self.dev, t.w, t.h, DXGI_FORMAT_R8G8B8A8_UNORM, false)?.tex)
            };
            let out_rtv = make(|o| self.dev.CreateRenderTargetView(&out, None, Some(o)))?;
            let sw = ((t.w as f32 * scale) as u32).max(64);
            let sh = ((t.h as f32 * scale) as u32).max(64);

            // Every screen gets its own view of the hole.
            let sx = [0.10, -0.12, 0.06][t.look % 3];
            let aspect = sh as f32 / sw as f32;
            // Portrait screens: keep the whole disk in the picture.
            let tan_x = 0.70 * (0.5625 / aspect).clamp(0.75, 1.6);
            let half = tan_x.atan();
            let yaw = match t.side {
                0 => 0.0,
                n if n < 0 => -((tan_x + sx).atan() + half) + 2.0 * half * (n + 1) as f32,
                n => (tan_x - sx).atan() + half + 2.0 * half * (n - 1) as f32,
            };
            let base = Consts {
                yaw: if t.stars { yaw } else { 0.0 },
                res: [sw as f32, sh as f32],
                shift: if t.stars { [0.0; 2] } else { [sx, 0.015] },
                lens: if t.stars { 0.0 } else { 1.0 },
                tan_x,
                aspect,
                // Stars keep their size on very fine screens.
                pix_ang: 2.0 * tan_x / (sw as f32).min(2560.0),
                bloom: 0.045,
                sky_gain: if t.stars { 1.0 } else { 0.60 }, // the hole is the main thing
                ..Default::default()
            };
            let key = |n| -> Result<Key> {
                let map = |format| tex(&self.dev, sw, sh, format, false);
                let maps = vec![
                    map(DXGI_FORMAT_R32G32_FLOAT)?,
                    map(DXGI_FORMAT_R16G16B16A16_UNORM)?,
                    map(DXGI_FORMAT_R16G16B16A16_UNORM)?,
                    map(DXGI_FORMAT_R11G11B10_FLOAT)?,
                ];
                Ok(Key { n, rows: 0, maps })
            };
            let mut bloom = vec![];
            let (mut bw, mut bh) = (sw / 2, sh / 2);
            while bloom.len() < 7 && bw.min(bh) >= 8 {
                bloom.push(tex(&self.dev, bw, bh, DXGI_FORMAT_R11G11B10_FLOAT, false)?);
                bw /= 2;
                bh /= 2;
            }
            Ok(View {
                look: t.look,
                stars: t.stars,
                w: t.w,
                h: t.h,
                base,
                swap,
                out,
                out_rtv,
                keys: RefCell::new(if t.stars { vec![] } else { vec![key(-9)?, key(-8)?, key(-7)?] }),
                scene: tex(&self.dev, sw, sh, DXGI_FORMAT_R11G11B10_FLOAT, false)?,
                bloom,
            })
        }
    }

    /// The settings of a view with the camera at n * KEY seconds.
    fn aim(v: &View, n: f64) -> Consts {
        let [incl, roll, cam_r] = camera(v.look, n * KEY);
        Consts { incl, roll, cam_r, ..v.base }
    }

    /// Solves the light paths for key n and n + 1 if they are not there yet, and as much of the
    /// one after that as fits to the moment x between them, 0 to 1.
    fn solve(&self, v: &View, n: i64, x: f64) -> Result<()> {
        for (n, part) in [(n, 1.0), (n + 1, 1.0), (n + 2, (1.2 * x).min(1.0))] {
            let key = &mut v.keys.borrow_mut()[n.rem_euclid(3) as usize];
            if key.n != n {
                (key.n, key.rows) = (n, 0);
            }
            let (from, to) = (key.rows, (v.scene.h as f64 * part) as u32);
            if to <= from {
                continue;
            }
            let c = Self::aim(v, n as f64);
            let r: Vec<_> = key.maps.iter().map(|m| &m.rtv).collect();
            let rows = |y: u32, n: u32| {
                let clip = RECT { left: 0, top: (from + y) as i32, right: v.scene.w as i32, bottom: (from + y + n) as i32 };
                self.pass_at(&self.bake, &r, [0.0, 0.0, v.scene.w as f32, v.scene.h as f32], Some(clip), &[], &c, false);
            };
            if to - from > v.scene.h / 8 {
                self.in_pieces(to - from, 16, to - from, rows)?; // at the start or after a break
            } else {
                rows(0, to - from);
            }
            key.rows = to;
        }
        Ok(())
    }

    fn draw(&self, v: &View, time: f64, frame: u32, bright: f32, meteors: bool) -> Result<()> {
        // One trip of the camera around the hole takes an hour. The gas pattern is
        // carried along by the orbits; two copies fade into each other so that the
        // shear never winds it up completely.
        const LIFE: f64 = 110.0;
        const LIFE2: f64 = 30.0; // for the fast inner part
        const SPEED: f64 = 2.5; // orbit time per second
        const FLARE: f64 = 44.0; // seconds
        let flare = |k: f64| {
            let x = time / FLARE + k / 3.0;
            let (n, p) = (x.floor(), x.fract());
            let rnd = |j: f64| ((n * 0.7548777 + k * 0.31 + j * 0.5698403).fract() * 57.3).fract() as f32;
            let glow = (p * std::f64::consts::PI).sin().powf(1.3) as f32;
            [3.2 + 6.0 * rnd(0.0), rnd(1.0), (p * FLARE * SPEED) as f32, glow * (0.3 + 0.7 * rnd(2.0))]
        };
        let n = (time / KEY).floor();
        let mix = time / KEY - n;
        if !v.stars {
            self.solve(v, n as i64, mix)?;
        }
        let (mut c, to) = (Self::aim(v, n), Self::aim(v, n + 1.0));
        c.mix = mix as f32;
        c.incl += c.mix * (to.incl - c.incl);
        c.roll += c.mix * (to.roll - c.roll);
        c.cam_r += c.mix * (to.cam_r - c.cam_r);
        c.azimuth = ((time / 3600.0 + 0.12).fract() * std::f64::consts::TAU) as f32;
        c.gas = (time * SPEED / LIFE).rem_euclid(64.0) as f32;
        c.gas2 = (time * SPEED / LIFE2).rem_euclid(64.0) as f32;
        c.flares = [flare(0.0), flare(1.0), flare(2.0)];
        c.frame = (frame % 64) as f32;
        c.dim = bright;
        c.meteor = if meteors { meteor(time) } else { [-1.0; 4] };

        let gas = &self.gas_map;
        if !v.stars && self.gas_time.replace(time) != time {
            c.src_texel = [1.0 / gas.w as f32, 1.0 / gas.h as f32];
            self.pass(&self.gas, &[&gas.rtv], GAS, &[None, None, None, Some(&self.noise.srv)], &c, false);
            unsafe { self.ctx.GenerateMips(&gas.srv) };
            let l = &self.light_map;
            let srvs = [None, None, None, None, None, None, Some(&gas.srv)];
            self.pass(&self.light, &[&l.rtv], (l.w, l.h), &srvs, &c, false);
        }

        let s = &v.scene;
        let keys = v.keys.borrow();
        let map = |key: i64, k: usize| keys.get((n as i64 + key).rem_euclid(3) as usize).map(|key| &key.maps[k].srv);
        self.pass(
            &self.scene,
            &[&s.rtv],
            (s.w, s.h),
            &[
                map(0, 0),
                map(0, 1),
                map(0, 2),
                Some(&self.noise.srv),
                self.sky.as_ref(),
                map(0, 3),
                Some(&gas.srv),
                Some(&self.light_map.srv),
                map(1, 0),
                map(1, 1),
                map(1, 2),
                map(1, 3),
            ],
            &c,
            false,
        );
        let mut src = s;
        for b in &v.bloom {
            c.src_texel = [1.0 / src.w as f32, 1.0 / src.h as f32];
            self.pass(&self.down, &[&b.rtv], (b.w, b.h), &[Some(&src.srv)], &c, false);
            src = b;
        }
        c.bloom = 0.85; // wide glow is weaker than narrow glow
        for i in (1..v.bloom.len()).rev() {
            let (src, dst) = (&v.bloom[i], &v.bloom[i - 1]);
            c.src_texel = [1.0 / src.w as f32, 1.0 / src.h as f32];
            self.pass(&self.up, &[&dst.rtv], (dst.w, dst.h), &[Some(&src.srv)], &c, true);
        }
        c.bloom = v.base.bloom;
        let srvs = [Some(&s.srv), Some(&v.bloom[0].srv)];
        self.pass(&self.fin, &[&v.out_rtv], (v.w, v.h), &srvs, &c, false);
        if let Some(sc) = &v.swap {
            unsafe { sc.Present(0, DXGI_PRESENT(0)).ok()? };
        }
        Ok(())
    }
}

/// Now and then a shooting star, at a different place each time.
fn meteor(time: f64) -> [f32; 4] {
    let (slot, at) = ((time / 19.0).floor(), time % 19.0);
    let rnd = |k: f64| ((slot * 0.754877 + k * 0.569840).fract() * 91.7).fract() as f32;
    let life = 0.7 + 0.6 * rnd(4.0) as f64;
    [
        rnd(1.0) * 1.5 - 0.6,
        rnd(2.0) * 0.45 + 0.05,
        if rnd(5.0) < 0.7 { -2.7 + 0.5 * rnd(3.0) } else { -0.8 + 0.5 * rnd(3.0) },
        if at < life { (at / life) as f32 } else { -1.0 },
    ]
}

fn tex(dev: &ID3D11Device, w: u32, h: u32, format: DXGI_FORMAT, mips: bool) -> Result<Tex> {
    unsafe {
        let d = D3D11_TEXTURE2D_DESC {
            Width: w,
            Height: h,
            MipLevels: if mips { 0 } else { 1 },
            ArraySize: 1,
            Format: format,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            Usage: D3D11_USAGE_DEFAULT,
            BindFlags: (D3D11_BIND_RENDER_TARGET.0 | D3D11_BIND_SHADER_RESOURCE.0) as u32,
            CPUAccessFlags: 0,
            MiscFlags: if mips { D3D11_RESOURCE_MISC_GENERATE_MIPS.0 as u32 } else { 0 },
        };
        let tex: ID3D11Texture2D = make(|o| dev.CreateTexture2D(&d, None, Some(o)))?;
        Ok(Tex {
            rtv: make(|o| dev.CreateRenderTargetView(&tex, None, Some(o)))?,
            srv: make(|o| dev.CreateShaderResourceView(&tex, None, Some(o)))?,
            tex,
            w,
            h,
        })
    }
}

/// Measures how long the graphics card works on a frame (only with --log).
struct GpuTimer {
    slots: Vec<(ID3D11Query, ID3D11Query, ID3D11Query, bool)>,
    at: usize,
    sum_ms: f64,
    count: u32,
}

impl GpuTimer {
    fn new(dev: &ID3D11Device) -> Result<GpuTimer> {
        let q = |k| {
            make(|o| unsafe { dev.CreateQuery(&D3D11_QUERY_DESC { Query: k, MiscFlags: 0 }, Some(o)) })
        };
        let mut slots = vec![];
        for _ in 0..6 {
            slots.push((
                q(D3D11_QUERY_TIMESTAMP_DISJOINT)?,
                q(D3D11_QUERY_TIMESTAMP)?,
                q(D3D11_QUERY_TIMESTAMP)?,
                false,
            ));
        }
        Ok(GpuTimer { slots, at: 0, sum_ms: 0.0, count: 0 })
    }

    fn begin(&mut self, x: &ID3D11DeviceContext) {
        let (d, a, b, used) = &self.slots[self.at];
        unsafe {
            if *used {
                let mut dj = D3D11_QUERY_DATA_TIMESTAMP_DISJOINT::default();
                let (mut ta, mut tb) = (0u64, 0u64);
                let ok = x.GetData(d, Some(&mut dj as *mut _ as _), size_of_val(&dj) as u32, 0).is_ok()
                    && x.GetData(a, Some(&mut ta as *mut _ as _), 8, 0).is_ok()
                    && x.GetData(b, Some(&mut tb as *mut _ as _), 8, 0).is_ok();
                if ok && !dj.Disjoint.as_bool() && dj.Frequency > 0 && tb > ta {
                    self.sum_ms += (tb - ta) as f64 * 1000.0 / dj.Frequency as f64;
                    self.count += 1;
                }
            }
            x.Begin(d);
            x.End(a);
        }
    }

    fn end(&mut self, x: &ID3D11DeviceContext) {
        let s = &mut self.slots[self.at];
        unsafe {
            x.End(&s.2);
            x.End(&s.0);
            x.Flush(); // otherwise the end mark waits for the next frame
        }
        s.3 = true;
        self.at = (self.at + 1) % self.slots.len();
    }
}

/// Body of the render thread.
pub fn run(rx: Receiver<Cmd>, mut set: Settings, measure: bool) {
    let mut gpu: Option<Gpu> = None;
    let mut timer: Option<GpuTimer> = None;
    let mut views: Vec<View> = vec![];
    let mut targets: Vec<Target> = vec![];
    let mut active = 0u32;
    let mut dirty = false;
    let mut failures = 0u32;
    let mut frame = 0u32;
    // Start at a varying moment, so it does not look the same after every start.
    let mut time = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| (d.as_secs() % 86400) as f64)
        .unwrap_or(0.0);
    let mut last = Instant::now();
    let mut fade = 0f32; // soft start
    let mut next = Instant::now();
    let (mut stat_t, mut stat_n, mut worst) = (Instant::now(), 0u32, 0f64);

    loop {
        // Nothing to draw: sleep until something changes.
        let idle = (active == 0 && !dirty) || targets.is_empty();
        let mut cmd = if idle { rx.recv().ok().or(Some(Cmd::Quit)) } else { rx.try_recv().ok() };
        while let Some(c) = cmd {
            match c {
                Cmd::Quit => return,
                Cmd::Active(a) => active = a,
                Cmd::Settings(s) => {
                    dirty |= s.quality != set.quality;
                    set = s;
                }
                Cmd::Targets(t, done) => {
                    views.clear();
                    if let Some(g) = &gpu {
                        unsafe {
                            g.ctx.ClearState();
                            g.ctx.Flush();
                        }
                    }
                    targets = t;
                    dirty = true;
                    failures = 0;
                    let _ = done.send(());
                }
            }
            cmd = rx.try_recv().ok();
        }
        if (active == 0 && !dirty) || targets.is_empty() {
            (stat_t, stat_n, worst) = (Instant::now(), 0, 0.0);
            continue;
        }

        let mut step = || -> Result<()> {
            if gpu.is_none() {
                let g = Gpu::new()?;
                timer = if measure { Some(GpuTimer::new(&g.dev)?) } else { None };
                gpu = Some(g);
                dirty = true;
            }
            let g = gpu.as_ref().unwrap();
            let first = dirty;
            if dirty {
                views.clear();
                unsafe {
                    g.ctx.ClearState();
                    g.ctx.Flush();
                }
                for t in &targets {
                    views.push(g.view(*t, SCALES[set.quality])?);
                }
                dirty = false;
                if active == 0 {
                    fade = 1.0;
                }
            }
            if let Some(t) = &mut timer {
                t.begin(&g.ctx);
            }
            for (i, v) in views.iter().enumerate() {
                // The plain sky drifts so slowly that every other frame is enough.
                let rest = v.stars && set.fps >= 30 && frame % 2 == 1 && !(set.meteors && meteor(time)[3] >= 0.0) && fade >= 1.0;
                let seen = active & (1 << i) != 0;
                if (seen && !rest) || first {
                    // Covered screens get one finished picture, so they are never black
                    // when the window in front of them goes away.
                    let k = if seen { fade * fade * (3.0 - 2.0 * fade) } else { 1.0 };
                    g.draw(v, time, frame, if set.dim { 0.5 * k } else { k }, set.meteors)?;
                }
            }
            if let Some(t) = &mut timer {
                t.end(&g.ctx);
            }
            Ok(())
        };
        if let Err(e) = step() {
            // Device lost (driver restart, sleep, ...): drop everything and try again,
            // more slowly each time, and give up instead of fighting a broken driver.
            log(&format!("render error: {e}"));
            views.clear();
            timer = None;
            gpu = None;
            failures += 1;
            if failures > 5 {
                log("giving up until the screens change");
                targets.clear();
                continue;
            }
            std::thread::sleep(Duration::from_secs(2 * failures as u64));
            continue;
        }

        let now = Instant::now();
        let dt = (now - last).as_secs_f64();
        last = now;
        fade = (fade + dt.min(0.1) as f32 / 2.5).min(1.0);
        time += dt.min(0.1); // a pause does not make the picture jump
        frame = frame.wrapping_add(1);
        stat_n += 1;
        if stat_n > 1 {
            worst = worst.max(dt);
        }
        if stat_t.elapsed().as_secs() >= if measure { 4 } else { 10 } {
            failures = 0;
            if let Some(t) = &mut timer {
                log(&format!(
                    "fps {:.1}, longest frame {:.1} ms, gpu {:.2} ms per frame, quality {}",
                    stat_n as f64 / stat_t.elapsed().as_secs_f64(),
                    worst * 1000.0,
                    t.sum_ms / t.count.max(1) as f64,
                    set.quality
                ));
                (t.sum_ms, t.count) = (0.0, 0);
            }
            (stat_t, stat_n, worst) = (now, 0, 0.0);
        }

        next += Duration::from_secs_f64(1.0 / set.fps as f64);
        let now = Instant::now();
        if next > now {
            std::thread::sleep(next - now);
        } else {
            next = now;
        }
    }
}

/// Draws pictures into BMP files, without touching the desktop. With more than one
/// time the files get a number.
pub fn shot(path: &str, w: u32, h: u32, index: usize, quality: usize, times: &[f64], stars: bool) -> Result<()> {
    let g = Gpu::new()?;
    let v = g.view(Target { hwnd: 0, w, h, stars, look: index, side: -(stars as i32) }, SCALES[quality])?;
    for (n, time) in times.iter().enumerate() {
        g.draw(&v, *time, 0, 1.0, false)?;
        let name = if times.len() > 1 { path.replace(".bmp", &format!("{n}.bmp")) } else { path.to_string() };
        save(&g, &v.out, w, h, &name)?;
    }
    Ok(())
}

/// Draws for two seconds at normal speed and logs the time on the graphics card.
pub fn bench(w: u32, h: u32, index: usize, quality: usize, stars: bool) -> Result<()> {
    let g = Gpu::new()?;
    let v = g.view(Target { hwnd: 0, w, h, stars, look: index, side: -(stars as i32) }, SCALES[quality])?;
    let mut t = GpuTimer::new(&g.dev)?;
    for n in 0..60 {
        t.begin(&g.ctx);
        g.draw(&v, 900.0 + n as f64 / 30.0, n, 1.0, false)?;
        t.end(&g.ctx);
        if n == 10 {
            (t.sum_ms, t.count) = (0.0, 0); // the first ones still set things up
        }
        std::thread::sleep(Duration::from_millis(33));
    }
    log(&format!("bench {w} x {h}, stars {stars}: gpu {:.2} ms per frame", t.sum_ms / t.count.max(1) as f64));
    Ok(())
}

fn save(g: &Gpu, out: &ID3D11Texture2D, w: u32, h: u32, path: &str) -> Result<()> {
    unsafe {
        let d = D3D11_TEXTURE2D_DESC {
            Width: w,
            Height: h,
            MipLevels: 1,
            ArraySize: 1,
            Format: DXGI_FORMAT_R8G8B8A8_UNORM,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            Usage: D3D11_USAGE_STAGING,
            CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
            ..Default::default()
        };
        let st: ID3D11Texture2D = make(|o| g.dev.CreateTexture2D(&d, None, Some(o)))?;
        g.ctx.CopyResource(&st, out);
        let mut m = D3D11_MAPPED_SUBRESOURCE::default();
        g.ctx.Map(&st, 0, D3D11_MAP_READ, 0, Some(&mut m))?;
        let size = 54 + w * h * 4;
        let mut o = Vec::with_capacity(size as usize);
        o.extend(b"BM");
        for x in [size, 0, 54, 40, w, (h as i32).wrapping_neg() as u32, 1 | 32 << 16, 0, w * h * 4, 0, 0, 0, 0] {
            o.extend(x.to_le_bytes());
        }
        for y in 0..h {
            let p = (m.pData as *const u8).add((y * m.RowPitch) as usize);
            for c in std::slice::from_raw_parts(p, w as usize * 4).chunks_exact(4) {
                o.extend([c[2], c[1], c[0], 255]);
            }
        }
        g.ctx.Unmap(&st, 0);
        let _ = std::fs::write(path, o);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f64::consts::{PI, TAU};

    const A: f64 = 0.9;

    /// Everything that drives a light path near a spinning hole, for energy e and angular
    /// momentum l. The path follows from its slopes alone, so this shares no formula with
    /// the shader.
    fn pot(r: f64, th: f64, e: f64, l: f64) -> f64 {
        let k = (r * r + A * A) * e - A * l;
        -k * k / (r * r - 2.0 * r + A * A) + (l / th.sin() - A * e * th.sin()).powi(2)
    }

    /// y = r, theta, phi, t, p_r, p_theta
    fn slope(y: [f64; 6], l: f64) -> [f64; 6] {
        let [r, th, _, _, pr, pt] = y;
        let h = 1e-5;
        let d = |f: &dyn Fn(f64) -> f64| (f(h) - f(-h)) / (4.0 * h);
        [
            (r * r - 2.0 * r + A * A) * pr,
            pt,
            d(&|x| pot(r, th, 1.0, l + x)),
            -d(&|x| pot(r, th, 1.0 + x, l)),
            -(r - 1.0) * pr * pr - d(&|x| pot(r + x, th, 1.0, l)),
            -d(&|x| pot(r, th + x, 1.0, l)),
        ]
    }

    fn read(g: &Gpu, t: &Tex, format: DXGI_FORMAT, size: usize) -> Vec<u8> {
        unsafe {
            let d = D3D11_TEXTURE2D_DESC {
                Width: t.w,
                Height: t.h,
                MipLevels: 1,
                ArraySize: 1,
                Format: format,
                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                Usage: D3D11_USAGE_STAGING,
                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                ..Default::default()
            };
            let st: ID3D11Texture2D = make(|o| g.dev.CreateTexture2D(&d, None, Some(o))).unwrap();
            g.ctx.CopySubresourceRegion(&st, 0, 0, 0, 0, &t.tex, 0, None);
            let mut m = D3D11_MAPPED_SUBRESOURCE::default();
            g.ctx.Map(&st, 0, D3D11_MAP_READ, 0, Some(&mut m)).unwrap();
            let row = |y: u32| (m.pData as *const u8).add((y * m.RowPitch) as usize);
            (0..t.h).flat_map(|y| std::slice::from_raw_parts(row(y), t.w as usize * size).to_vec()).collect()
        }
    }

    /// Writes the maps as raw files to look at them.
    #[test]
    #[ignore]
    fn dump_maps() {
        let dir = std::env::var("BH_DUMP").unwrap();
        let g = Gpu::new().unwrap();
        let v = g.view(Target { hwnd: 0, w: 640, h: 360, stars: false, look: 0, side: 0 }, 1.0).unwrap();
        g.draw(&v, 960.0, 0, 1.0, false).unwrap();
        for (name, t, format, size) in [
            ("noise", &g.noise, DXGI_FORMAT_R8G8B8A8_UNORM, 4),
            ("gas", &g.gas_map, DXGI_FORMAT_R8G8B8A8_UNORM, 4),
            ("light", &g.light_map, DXGI_FORMAT_R16G16_FLOAT, 4),
        ] {
            std::fs::write(format!("{dir}/{name}.raw"), read(&g, t, format, size)).unwrap();
        }
    }

    #[test]
    fn no_pixel_misses_the_disk() {
        let (w, h) = (2560u32, 1440u32);
        let g = Gpu::new().unwrap();
        let v = g.view(Target { hwnd: 0, w, h, stars: false, look: 0, side: 0 }, 1.0).unwrap();
        g.solve(&v, 0, 0.0).unwrap();
        let hits = read(&g, &v.keys.borrow()[0].maps[1], DXGI_FORMAT_R16G16B16A16_UNORM, 8);
        let r = |x: u32, y: u32| {
            let i = (y * w + x) as usize * 8;
            u16::from_le_bytes([hits[i], hits[i + 1]]) as i32
        };
        // A single pixel that differs a lot from both sides, while these agree with each other
        let odd = (1..h - 1).flat_map(|y| (1..w - 1).map(move |x| (x, y))).filter(|&(x, y)| {
            let (a, b, c) = (r(x - 1, y), r(x, y), r(x + 1, y));
            a > 0 && c > 0 && (a - c).abs() < 2000 && (b - (a + c) / 2).abs() > 2000
        });
        assert_eq!(odd.count(), 0, "pixels with a wrong place on the disk");
    }

    /// Between two solved camera positions the light paths get mixed. Compares that with really
    /// solving them, at a moment when the camera moves fast.
    #[test]
    fn mixed_light_paths_are_right() {
        let (w, h, n) = (1280u32, 720u32, 193);
        let g = Gpu::new().unwrap();
        let v = g.view(Target { hwnd: 0, w, h, stars: false, look: 0, side: 0 }, 1.0).unwrap();
        g.solve(&v, n, 0.0).unwrap();
        let keys = v.keys.borrow();
        let maps = |k: i64| &keys[(n + k).rem_euclid(3) as usize].maps;
        let r: Vec<_> = maps(2).iter().map(|m| &m.rtv).collect();
        g.pass(&g.bake, &r, (w, h), &[], &Gpu::aim(&v, n as f64 + 0.5), false);
        let m: Vec<_> = (0..3).map(|k| read(&g, &maps(k)[1], DXGI_FORMAT_R16G16B16A16_UNORM, 8)).collect();
        let at = |k: usize, i: usize| u16::from_le_bytes([m[k][2 * i], m[k][2 * i + 1]]) as f64 / 65535.0;
        let mut off = vec![];
        for i in (0..(w * h) as usize * 4).step_by(4) {
            if (0..3).all(|k| at(k, i) > 0.0) {
                let turn = |k: usize| (at(k, i + 1) - at(2, i + 1) + 0.5).rem_euclid(1.0) - 0.5;
                let r = 25.5 * ((at(0, i) + at(1, i)) / 2.0 - at(2, i));
                off.push(r.abs().max((turn(0) + turn(1)).abs() / 2.0 * TAU));
            }
        }
        off.sort_by(f64::total_cmp);
        let part = |p: f64| off[(off.len() as f64 * p) as usize];
        println!("{} pixels, off by {:.5} (half), {:.5} (99 %), {:.5} (99.9 %)", off.len(), part(0.5), part(0.99), part(0.999));
        assert!(off.len() > 50000 && part(0.99) < 0.01 && part(0.999) < 0.03);
    }

    #[test]
    fn light_paths_match_an_independent_solution() {
        const RMIN: f64 = 1.5;
        const RMAP: f64 = 27.0;
        let (w, h) = (320u32, 180u32);
        let g = Gpu::new().unwrap();
        let v = g.view(Target { hwnd: 0, w, h, stars: false, look: 0, side: 0 }, 1.0).unwrap();
        g.solve(&v, 0, 0.0).unwrap();
        let maps = &v.keys.borrow()[0].maps;
        let exits = read(&g, &maps[0], DXGI_FORMAT_R32G32_FLOAT, 8);
        let hits: Vec<_> = (1..3).map(|i| read(&g, &maps[i], DXGI_FORMAT_R16G16B16A16_UNORM, 8)).collect();
        let c = Gpu::aim(&v, 0.0);
        let b = c.cam_r as f64;
        let (s, co) = (c.incl as f64).sin_cos();
        let (mut n, mut lost) = ([0; 3], 0);
        let mut worst = [0.0f64; 5]; // hit 1: r, phi. hit 2: r, phi. direction at the end
        for (x, y) in (3..h).step_by(6).flat_map(|y| (3..w).step_by(6).map(move |x| (x, y))) {
            // Same camera as in the shader
            let px = ((x as f64 + 0.5) / w as f64 * 2.0 - 1.0) * c.tan_x as f64 - c.shift[0] as f64;
            let py = -((y as f64 + 0.5) / h as f64 * 2.0 - 1.0) * (c.tan_x * c.aspect) as f64 - c.shift[1] as f64;
            let (sr, cr) = (c.roll as f64).sin_cos();
            let (vx, vy) = (cr * px - sr * py, sr * px + cr * py);
            let len = (1.0 + vx * vx + vy * vy).sqrt();
            // Direction of flight of the light that arrives: outwards, along theta, along phi
            let (nr, nt, np) = (1.0 / len, vy / len, -vx / len);
            let (sig, dl) = (b * b + (A * co).powi(2), b * b - 2.0 * b + A * A);
            let m = (b * b + A * A).powi(2) - A * A * dl * s * s;
            let gp = (m / sig).sqrt() * s;
            let e = (sig * dl / m).sqrt() + 2.0 * A * b / m * gp * np;
            let l = gp * np / e;
            let mut y6 = [b, c.incl as f64, 0.0, 0.0, (sig / dl).sqrt() * nr / e, sig.sqrt() * nt / e];
            let mut found = vec![];
            let mut end = None;
            for _ in 0..60000 {
                let k1 = slope(y6, l);
                let dt = -0.004 / ((k1[0] / y6[0]).abs() + k1[1].abs() + k1[2].abs() + 1.0);
                let go = |k: [f64; 6], f: f64| std::array::from_fn(|i| y6[i] + f * dt * k[i]);
                let k2 = slope(go(k1, 0.5), l);
                let k3 = slope(go(k2, 0.5), l);
                let k4 = slope(go(k3, 1.0), l);
                let z: [f64; 6] = std::array::from_fn(|i| y6[i] + dt / 6.0 * (k1[i] + 2.0 * k2[i] + 2.0 * k3[i] + k4[i]));
                let (p, q) = (y6[1] - PI / 2.0, z[1] - PI / 2.0);
                if p * q < 0.0 {
                    let f = p / (p - q);
                    let at = |i: usize| y6[i] + f * (z[i] - y6[i]);
                    let r = at(0);
                    found.push((r, at(2) + (-at(3) - b) / (r.powf(1.5) + A)));
                }
                y6 = z;
                if y6[0] < 1.47 {
                    break;
                }
                if y6[0] > 1e5 {
                    end = Some([y6[1].sin() * y6[2].cos(), y6[1].sin() * y6[2].sin(), y6[1].cos()]);
                    break;
                }
            }
            let at = (y * w + x) as usize * 8;
            let u16s = |k: usize| -> [f64; 4] {
                std::array::from_fn(|i| u16::from_le_bytes([hits[k][at + 2 * i], hits[k][at + 2 * i + 1]]) as f64 / 65535.0)
            };
            let f32s = |i: usize| f32::from_le_bytes(exits[at + i..at + i + 4].try_into().unwrap()) as f64;
            let averaged = u16s(1)[3] > 0.0; // next to the shadow
            for k in 0..2 {
                let got = u16s(k);
                let inside = found.get(k).filter(|f| f.0 > RMIN + 0.02 && f.0 < RMAP - 0.02);
                if let Some((r, phi)) = inside.filter(|_| k == 0 || !averaged) {
                    if got[0] <= 0.0 {
                        lost += 1;
                        continue;
                    }
                    let dphi = got[1] - 0.5 - phi / TAU;
                    worst[2 * k] = worst[2 * k].max((RMIN + (got[0] - 0.01) / 0.99 * (RMAP - RMIN) - r).abs());
                    worst[2 * k + 1] = worst[2 * k + 1].max((dphi - dphi.round()).abs() * TAU);
                    n[k] += 1;
                }
            }
            if !averaged {
                if end.is_some() != (f32s(0) >= 0.0) {
                    lost += 1;
                } else if let Some(d) = end {
                    let (ex, ey) = (f32s(0) * 2.0 - 1.0, f32s(4) * 2.0 - 1.0);
                    let ez = 1.0 - ex.abs() - ey.abs();
                    let t = (-ez).max(0.0);
                    let o = [ex - t * ex.signum(), ey - t * ey.signum(), ez];
                    let len = o.iter().map(|v| v * v).sum::<f64>().sqrt();
                    let off = (0..3).map(|i| (o[i] / len - d[i]).powi(2)).sum::<f64>().sqrt();
                    worst[4] = worst[4].max(off);
                    n[2] += 1;
                }
            }
        }
        println!("compared {n:?}, different fate {lost}, largest difference {worst:.5?}");
        assert!(lost == 0 && n.iter().all(|n| *n > 20));
        assert!(worst[0] < 0.01 && worst[1] < 0.01 && worst[2] < 0.03 && worst[3] < 0.03 && worst[4] < 0.002);
    }
}
