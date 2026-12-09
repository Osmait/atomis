// Prevents additional console window on Windows in release, DO NOT REMOVE!!
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

fn main() {
  // SAFETY: `set_var` is only sound while no other thread can read the
  // environment (it is `unsafe` from edition 2024). This is the first thing
  // the process does: no runtime, logger or webview thread exists yet.
  #[cfg(target_os = "linux")]
  {
    // WebKitGTK crashes with the proprietary NVIDIA driver on Wayland
    // (Error 71, explicit sync); the variable must exist before the webview.
    if std::env::var_os("__NV_DISABLE_EXPLICIT_SYNC").is_none() {
      std::env::set_var("__NV_DISABLE_EXPLICIT_SYNC", "1");
    }
    // Same story one layer down: where WebKitGTK cannot allocate its GBM
    // buffers ("Failed to create GBM buffer of size WxH") the window paints
    // nothing at all. Falling back to the plain renderer costs some
    // compositing performance and is the difference between a working app
    // and a white rectangle. Set it yourself to opt back in.
    if std::env::var_os("WEBKIT_DISABLE_DMABUF_RENDERER").is_none() {
      std::env::set_var("WEBKIT_DISABLE_DMABUF_RENDERER", "1");
    }
  }
  atomis_lib::run();
}
