use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::Duration;

use tauri::{Manager, RunEvent};
use tauri_plugin_shell::process::{CommandChild, CommandEvent};
use tauri_plugin_shell::ShellExt;

struct Sidecar(Mutex<Option<CommandChild>>);

/// Set once the sidecar has exited, by the loop reading its events, for
/// the exit handler to wait on.
#[derive(Default)]
struct SidecarExited {
  exited: Mutex<bool>,
  changed: Condvar,
}

impl SidecarExited {
  fn mark(&self) {
    *self.exited.lock().unwrap_or_else(PoisonError::into_inner) = true;
    self.changed.notify_all();
  }

  /// Whether it has exited, waiting up to `timeout` for it to.
  fn wait(&self, timeout: Duration) -> bool {
    let exited = self.exited.lock().unwrap_or_else(PoisonError::into_inner);
    let (exited, _) = self
      .changed
      .wait_timeout_while(exited, timeout, |exited| !*exited)
      .unwrap_or_else(PoisonError::into_inner);
    *exited
  }
}

/// How long quitting waits for the server to stop. Its own shutdown leaves
/// after 3 s whatever is still draining; this is that and some slack.
const SHUTDOWN_WAIT: Duration = Duration::from_secs(5);

/// Drops `child` — closing its stdin, which tells the server to shut down
/// (ATOMIS_EXIT_ON_STDIN_EOF) — and waits up to `timeout` for it to exit.
/// Quitting without the wait let a relaunch find the port still held,
/// pick another one and save it: a new origin, and with it none of the
/// preferences WebKit keeps per origin. Whether it exited in time.
fn shut_down<C>(child: Option<C>, exited: &SidecarExited, timeout: Duration) -> bool {
  let Some(child) = child else {
    return true;
  };
  drop(child);
  exited.wait(timeout)
}

/// How long the splash waits for the server before saying something.
const READY_TIMEOUT: Duration = Duration::from_secs(60);

/// Replaces the splash's "iniciando…" line with `message`, so a server that
/// never came up is not a splash that spins forever.
fn show_on_splash(handle: &tauri::AppHandle, message: &str) {
  let Some(window) = handle.get_webview_window("main") else {
    return;
  };
  let Ok(text) = serde_json::to_string(message) else {
    return;
  };
  let script = format!(
    "(() => {{ const line = document.querySelector('main span:last-child'); if (line) line.textContent = {text}; document.querySelector('.dot')?.remove(); }})()"
  );
  if let Err(error) = window.eval(script) {
    log::warn!("splash message not shown: {error}");
  }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
  let app = tauri::Builder::default()
    .plugin(tauri_plugin_shell::init())
    .manage(Sidecar(Mutex::new(None)))
    .manage(Arc::new(SidecarExited::default()))
    .setup(|app| {
      // A release build keeps warnings and errors in the OS log directory:
      // a server that failed to start must leave a trace somewhere.
      app.handle().plugin(
        tauri_plugin_log::Builder::default()
          .level(if cfg!(debug_assertions) {
            log::LevelFilter::Info
          } else {
            log::LevelFilter::Warn
          })
          .build(),
      )?;

      // Sidecar: the bundled server. It announces its port on stdout and
      // the window navigates there once it is ready.
      let resources = app
        .path()
        .resolve("resources", tauri::path::BaseDirectory::Resource)?;
      let web_dist = resources.join("web-dist");
      // The page's origin includes the port, and WebKit keys localStorage
      // by origin — so an ephemeral port would hand the user an empty set
      // of preferences on every launch. Reuse the last port whenever it is
      // still free.
      let data_dir = app.path().app_data_dir()?;
      if let Err(error) = std::fs::create_dir_all(&data_dir) {
        log::warn!("{}: {error}", data_dir.display());
      }
      let port_file = data_dir.join("port");
      let port = std::fs::read_to_string(&port_file)
        .ok()
        .and_then(|saved| saved.trim().parse::<u16>().ok())
        .filter(|port| std::net::TcpListener::bind(("127.0.0.1", *port)).is_ok())
        .unwrap_or(0);
      let sidecar = app
        .shell()
        .sidecar("atomis-server")?
        .env("ATOMIS_ROOT", resources.as_os_str())
        .env("ATOMIS_WEB_DIST", web_dist.as_os_str())
        .env("ATOMIS_PORT", port.to_string())
        // Closing this pipe is how the server is told to stop, by our exit
        // handler and, when we are killed ourselves, by the kernel: the one
        // signal that always reaches it, so it can stop holding the port.
        .env("ATOMIS_EXIT_ON_STDIN_EOF", "1")
        .env("NODE_ENV", "production");
      let (mut events, child) = sidecar.spawn()?;
      *app
        .state::<Sidecar>()
        .0
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = Some(child);

      let listening = Arc::new(AtomicBool::new(false));
      {
        let handle = app.handle().clone();
        let listening = Arc::clone(&listening);
        std::thread::spawn(move || {
          std::thread::sleep(READY_TIMEOUT);
          if !listening.load(Ordering::SeqCst) {
            log::error!(target: "sidecar", "no ATOMIS_LISTENING after {} s", READY_TIMEOUT.as_secs());
            show_on_splash(&handle, "atomis-server no responde. Los registros están en la carpeta de logs de la app.");
          }
        });
      }

      let handle = app.handle().clone();
      let exited = Arc::clone(app.state::<Arc<SidecarExited>>().inner());
      tauri::async_runtime::spawn(async move {
        while let Some(event) = events.recv().await {
          match event {
            CommandEvent::Stdout(line) => {
              let line = String::from_utf8_lossy(&line);
              if let Some(port) = line.trim().strip_prefix("ATOMIS_LISTENING=") {
                listening.store(true, Ordering::SeqCst);
                // Remember it so the next launch keeps the same origin, and
                // with it every stored preference.
                if let Err(error) = std::fs::write(&port_file, port) {
                  log::warn!("{}: {error}", port_file.display());
                }
                let url = format!("http://127.0.0.1:{port}");
                if let Some(window) = handle.get_webview_window("main") {
                  if let Ok(parsed) = url.parse() {
                    let _ = window.navigate(parsed);
                  }
                }
              } else {
                log::info!(target: "sidecar", "{}", line.trim_end());
              }
            }
            CommandEvent::Stderr(line) => {
              log::warn!(target: "sidecar", "{}", String::from_utf8_lossy(&line).trim_end());
            }
            CommandEvent::Error(message) => {
              log::error!(target: "sidecar", "sidecar error: {message}");
            }
            CommandEvent::Terminated(status) => {
              exited.mark();
              log::error!(target: "sidecar", "sidecar exited: {status:?}");
              if !listening.load(Ordering::SeqCst) {
                show_on_splash(&handle, "atomis-server se detuvo al arrancar. Los registros están en la carpeta de logs de la app.");
              }
            }
            _ => {}
          }
        }
        // No more events: nothing is left to say it exited.
        exited.mark();
      });
      Ok(())
    })
    .build(tauri::generate_context!())
    .expect("error while building tauri application");

  app.run(|handle, event| {
    if let RunEvent::Exit = event {
      // Dropped, not killed: closing its stdin is what tells the server to
      // shut down (ATOMIS_EXIT_ON_STDIN_EOF), which stops the programs it
      // started in their own process groups. A SIGKILL skipped that and
      // left them running, holding their ports.
      let child = handle
        .state::<Sidecar>()
        .0
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .take();
      if !shut_down(child, &handle.state::<Arc<SidecarExited>>(), SHUTDOWN_WAIT) {
        log::warn!(target: "sidecar", "still running {} s after it was told to stop", SHUTDOWN_WAIT.as_secs());
      }
    }
  });
}

#[cfg(test)]
mod tests {
  use super::*;

  /// Stands in for the sidecar: dropping it starts a shutdown that takes
  /// `takes` to finish.
  struct Child {
    exited: Arc<SidecarExited>,
    takes: Option<Duration>,
  }

  impl Drop for Child {
    fn drop(&mut self) {
      if let Some(takes) = self.takes {
        let exited = Arc::clone(&self.exited);
        std::thread::spawn(move || {
          std::thread::sleep(takes);
          exited.mark();
        });
      }
    }
  }

  /// Quitting used to return as soon as the sidecar's stdin was closed,
  /// with the server still holding its port.
  #[test]
  fn quitting_waits_for_the_server_to_stop() {
    let exited = Arc::new(SidecarExited::default());
    let takes = Duration::from_millis(300);
    let child = Child { exited: Arc::clone(&exited), takes: Some(takes) };
    let started = std::time::Instant::now();
    assert!(shut_down(Some(child), &exited, SHUTDOWN_WAIT));
    assert!(started.elapsed() >= takes, "returned before the server had stopped");
  }

  #[test]
  fn a_server_that_never_stops_is_waited_for_only_so_long() {
    let exited = Arc::new(SidecarExited::default());
    let child = Child { exited: Arc::clone(&exited), takes: None };
    let started = std::time::Instant::now();
    assert!(!shut_down(Some(child), &exited, Duration::from_millis(200)));
    assert!(started.elapsed() < Duration::from_secs(2));
    // With no sidecar at all, nothing to wait for.
    assert!(shut_down(None::<Child>, &exited, SHUTDOWN_WAIT));
  }
}
