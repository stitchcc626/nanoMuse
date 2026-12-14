//! nanoMuse Hands native launcher: trimmed from JosssphZhou/poki's native/launcher (AGPL-3.0).
//! Provides on-device pairing (iOS 27) and mounting the developer disk image over the loopback
//! (10.7.0.1), which is what PKInProcess in the app's own process needs before its XCTest session
//! can open. The runner launch and signing parts are left out.

pub mod ddi;
pub mod device;
pub mod pair;
pub mod remote;

use serde_json::{Value, json};
use std::{
    ffi::{CStr, CString, c_char, c_void},
    net::IpAddr,
    path::PathBuf,
    sync::OnceLock,
    time::Duration,
};

pub type EventCallback = extern "C" fn(context: *mut c_void, event_json: *const c_char);

#[derive(Clone, Copy)]
struct Callback {
    function: EventCallback,
    context: *mut c_void,
}
unsafe impl Send for Callback {}
unsafe impl Sync for Callback {}

impl Callback {
    fn call(&self, value: &Value) {
        if let Ok(text) = CString::new(value.to_string()) {
            (self.function)(self.context, text.as_ptr());
        }
    }
}

unsafe fn read_str(text: *const c_char) -> Option<String> {
    if text.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(text) }.to_str().ok().map(String::from)
}

/// aws-lc as the process's rustls provider, before anything makes a TLS connection.
pub(crate) fn pin_crypto_provider() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    });
}

pub(crate) fn runtime() -> &'static tokio::runtime::Runtime {
    pin_crypto_provider();
    static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("nanomuse-hands")
            .enable_all()
            .build()
            .expect("the launcher's runtime")
    })
}

fn pair_runtime() -> &'static tokio::runtime::Runtime {
    pin_crypto_provider();
    static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .thread_name("nanomuse-pairing")
            .enable_all()
            .build()
            .expect("the pairing runtime")
    })
}

/// The phone's remote pairing port, as the app found it in Bonjour. 0 means 49152.
#[unsafe(no_mangle)]
pub extern "C" fn poki_set_remote_pairing_port(port: u16) {
    remote::set_port(port);
}

#[unsafe(no_mangle)]
pub extern "C" fn poki_set_pairing_port_search(searching: bool) {
    remote::set_searching(searching);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn poki_string_free(text: *mut c_char) {
    if !text.is_null() {
        drop(unsafe { CString::from_raw(text) });
    }
}

pub struct PokiPairing {
    task: tokio::task::JoinHandle<()>,
}

/// Starts one on-device pairing. config_json: {"host_name": "nanoMuse", "out_path": "...",
/// "identity_path": "..."}. Events: advertise, connected, pin, paired, failed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn poki_pair_start(config_json: *const c_char, cb: EventCallback, context: *mut c_void) -> *mut PokiPairing {
    pin_crypto_provider();
    let Some(text) = (unsafe { read_str(config_json) }) else { return std::ptr::null_mut() };
    let Ok(value) = serde_json::from_str::<Value>(&text) else { return std::ptr::null_mut() };
    let Some(out_path) = value["out_path"].as_str() else { return std::ptr::null_mut() };
    let config = pair::PairConfig {
        host_name: value["host_name"].as_str().unwrap_or("nanoMuse").to_string(),
        out_path: out_path.into(),
        identity_path: value["identity_path"].as_str().map(Into::into),
    };
    let callback = Callback { function: cb, context };
    let task = pair_runtime().spawn(pair::run(config, move |event| callback.call(&event)));
    Box::into_raw(Box::new(PokiPairing { task }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn poki_pair_cancel(pairing: *mut PokiPairing) {
    if !pairing.is_null() {
        let pairing = unsafe { Box::from_raw(pairing) };
        pairing.task.abort();
    }
}

struct PrepareConfig {
    device_address: IpAddr,
    pairing_file: PathBuf,
    host_name: Option<String>,
    ddi_dir: String,
}

/// Mounts the developer disk image over the loopback, blocking. See poki_launcher.h.
///
/// Runs on a thread of its own with a large stack: the async state machines of the idevice stack
/// need far more than the ~544 KB stack a Swift concurrency worker thread has (running them
/// there overflowed the stack and faulted on the stack guard page). A panic in the helper is
/// reported as a failure instead of ending the app.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn poki_ddi_prepare(config_json: *const c_char) -> *mut c_char {
    let Some(text) = (unsafe { read_str(config_json) }) else { return std::ptr::null_mut() };
    let joined = std::thread::Builder::new()
        .name("nanomuse-ddi".into())
        .stack_size(16 * 1024 * 1024)
        .spawn(move || prepare_blocking(&text))
        .and_then(|handle| {
            handle
                .join()
                .map_err(|_| std::io::Error::new(std::io::ErrorKind::Other, "the helper panicked"))
        });
    let result = match joined {
        Ok(value) => value,
        Err(error) => json!({
            "ok": false,
            "code": "launcher",
            "detail": format!("the developer disk image helper failed: {error}"),
            "fix": "Try again; if it keeps failing, restart nanoMuse.",
        }),
    };
    CString::new(result.to_string()).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
}

fn prepare_blocking(text: &str) -> Value {
    pin_crypto_provider();
    let Ok(value) = serde_json::from_str::<Value>(text) else {
        return json!({"ok": false, "code": "config", "detail": "the launcher configuration is not valid JSON"});
    };
    let Some(pairing_file) = value["pairing_file"].as_str() else {
        return json!({"ok": false, "code": "config", "detail": "the launcher configuration has no pairing file"});
    };
    let config = PrepareConfig {
        device_address: value["device_address"].as_str().and_then(|s| s.parse().ok()).unwrap_or(IpAddr::from([10, 7, 0, 1])),
        pairing_file: pairing_file.into(),
        host_name: value["host_name"].as_str().map(String::from),
        ddi_dir: value["ddi_dir"].as_str().unwrap_or_default().to_string(),
    };
    runtime().block_on(prepare(&config))
}

fn failure(f: &device::Failure) -> Value {
    json!({"ok": false, "code": f.code, "detail": f.detail, "fix": f.fix})
}

async fn prepare(config: &PrepareConfig) -> Value {
    use device::{Device, Pairing};

    let mut pairing = match Pairing::read(&config.pairing_file, config.host_name.as_deref()) {
        Ok(pairing) => pairing,
        Err(f) => return failure(&f),
    };
    let kind = pairing.kind().name();

    let mut device = match Device::open(config.device_address, &mut pairing, Duration::from_secs(20)).await {
        Ok(device) => device,
        Err(f) => return failure(&f),
    };

    let mut mounted_now = false;
    if !ddi::mounted(&device) {
        match tokio::time::timeout(Duration::from_secs(120), ddi::mount(&mut device, &config.ddi_dir)).await {
            Ok(Ok(())) => {}
            Ok(Err(f)) => return failure(&f),
            Err(_) => {
                return json!({
                    "ok": false,
                    "code": "ddi_timeout",
                    "detail": "mounting the developer disk image took over 120 s",
                    "fix": device::DDI_TIMEOUT_FIX,
                });
            }
        }
        mounted_now = true;
        drop(device);
        // The services list is fixed when the tunnel opened: open new tunnels until the mounted
        // image's services show up, up to three more times, a second apart.
        let mut tries = 0;
        loop {
            match Device::open(config.device_address, &mut pairing, Duration::from_secs(20)).await {
                Ok(reopened) => {
                    device = reopened;
                    if ddi::mounted(&device) {
                        break;
                    }
                }
                Err(f) => return failure(&f),
            }
            tries += 1;
            if tries > 3 {
                return json!({
                    "ok": false,
                    "code": "ddi_mount",
                    "detail": "the developer disk image was installed but its services did not appear",
                    "fix": "Restart the phone, then open nanoMuse again.",
                });
            }
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
    }

    let ios = device.ios_version().await.unwrap_or_default();
    json!({"ok": true, "pairing": kind, "ios": ios, "mounted": mounted_now})
}
