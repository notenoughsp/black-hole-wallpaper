// Compiles the HLSL shaders (CPU only) and embeds the application manifest.
use std::{env, fs, path::PathBuf};
use windows::Win32::Graphics::Direct3D::Fxc::{D3DCOMPILE_OPTIMIZATION_LEVEL3, D3DCompile};
use windows::core::PCSTR;

fn main() {
    println!("cargo:rerun-if-changed=src/shader.hlsl");
    println!("cargo:rerun-if-changed=app.manifest");
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());
    let root = env::var("CARGO_MANIFEST_DIR").unwrap();
    let src = fs::read("src/shader.hlsl").unwrap();
    for (entry, target) in [
        ("vs_full", "vs_5_0"),
        ("ps_bake", "ps_5_0"),
        ("ps_noise", "ps_5_0"),
        ("ps_sky", "ps_5_0"),
        ("ps_scene", "ps_5_0"),
        ("ps_down", "ps_5_0"),
        ("ps_up", "ps_5_0"),
        ("ps_final", "ps_5_0"),
    ] {
        let e = format!("{entry}\0");
        let t = format!("{target}\0");
        let mut code = None;
        let mut errs = None;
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
            let msg = errs
                .map(|b| unsafe {
                    String::from_utf8_lossy(std::slice::from_raw_parts(
                        b.GetBufferPointer() as *const u8,
                        b.GetBufferSize(),
                    ))
                    .to_string()
                })
                .unwrap_or_default();
            panic!("{entry}: {err}\n{msg}");
        }
        let b = code.unwrap();
        let bytes = unsafe {
            std::slice::from_raw_parts(b.GetBufferPointer() as *const u8, b.GetBufferSize())
        };
        fs::write(out.join(format!("{entry}.cso")), bytes).unwrap();
    }
    println!("cargo:rustc-link-arg-bins=/MANIFEST:EMBED");
    println!("cargo:rustc-link-arg-bins=/MANIFESTINPUT:{root}\\app.manifest");
}
