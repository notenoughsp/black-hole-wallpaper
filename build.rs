// Compiles the HLSL shaders (CPU only) and embeds the application manifest.
use std::{
    env, fs,
    path::{Path, PathBuf},
};
use windows::Win32::Graphics::Direct3D::{
    Fxc::{D3DCOMPILE_OPTIMIZATION_LEVEL3, D3DCompile},
    ID3DBlob,
};
use windows::core::PCSTR;

fn main() {
    println!("cargo:rerun-if-changed=src/shader.hlsl");
    println!("cargo:rerun-if-changed=app.manifest");
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let root = env::var("CARGO_MANIFEST_DIR").unwrap();
    let src = fs::read("src/shader.hlsl").unwrap();
    let entries = [
        "vs_full", "ps_bake", "ps_flow", "ps_lumps", "ps_stir", "ps_noise", "ps_gas", "ps_light", "ps_sky", "ps_half", "ps_pack", "ps_scene",
        "ps_down", "ps_up", "ps_final",
    ];
    std::thread::scope(|s| {
        for entry in entries {
            let (src, out) = (&src, &out);
            s.spawn(move || compile(src, entry, out));
        }
    });
    println!("cargo:rustc-link-arg-bins=/MANIFEST:EMBED");
    println!("cargo:rustc-link-arg-bins=/MANIFESTINPUT:{root}\\app.manifest");
}

fn compile(src: &[u8], entry: &str, out: &Path) {
    let e = format!("{entry}\0");
    let t = format!("{}_5_0\0", &entry[..2]);
    let mut code = None;
    let mut errs = None;
    let text = |b: &ID3DBlob| unsafe { std::slice::from_raw_parts(b.GetBufferPointer() as *const u8, b.GetBufferSize()).to_vec() };
    let r = unsafe {
        D3DCompile(
            src.as_ptr() as _,
            src.len(),
            PCSTR(c"shader.hlsl".as_ptr() as _),
            None,
            None,
            PCSTR(e.as_ptr()),
            PCSTR(t.as_ptr()),
            D3DCOMPILE_OPTIMIZATION_LEVEL3,
            0,
            &mut code,
            Some(&mut errs),
        )
    };
    if let Err(err) = r {
        let msg = errs.map(|b| String::from_utf8_lossy(&text(&b)).to_string()).unwrap_or_default();
        panic!("{entry}: {err}\n{msg}");
    }
    fs::write(out.join(format!("{entry}.cso")), text(&code.unwrap())).unwrap();
}
