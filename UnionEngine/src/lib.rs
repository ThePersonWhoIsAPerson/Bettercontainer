//! Union Engine: Union's own sideloading engine.
//!
//! Signs in to an Apple Account (with two-factor), manages the free developer
//! certificate, App IDs and provisioning profiles, registers this iPhone and
//! re-signs apps. Installing the signed app on the iPhone is done by Union
//! itself over the RemotePairing tunnel (see UnionPairingBridge).
//!
//! Built on isideload (MIT, vendored in vendor/isideload).
//!
//! Every function is blocking and must be called off the main thread. Strings
//! returned by the engine are JSON and must be released with `ue_free`.
//! Strings returned *to* the engine by callbacks must be malloc'd (strdup).

use std::ffi::{CStr, CString, c_char, c_void};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

use async_trait::async_trait;
use isideload::{
    anisette::{
        AnisetteClientInfo, AnisetteData, AnisetteDataResponse, AnisetteProvider,
        remote_v3::RemoteV3AnisetteProvider,
    },
    auth::{
        apple_account::{AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse},
        grandslam::GrandSlam,
    },
    dev::{
        certificates::DevelopmentCertificate, developer_session::DeveloperSession,
        devices::DevicesApi, teams::DeveloperTeam,
    },
    sideload::{
        SideloaderBuilder, TeamSelection, sideloader::Sideloader,
        builder::{ExtensionsBehavior, ExtensionsBehaviorSelection, MaxCertsBehavior},
    },
    util::{
        callbacks::{ExtensionsBehaviorCallbackBox, MaxCertsCallbackBox},
        fs_storage::FsStorage,
    },
};
use rootcause::prelude::*;
use serde_json::{Value, json};

// MARK: - Callbacks

/// (ctx, json) -> malloc'd JSON reply (or NULL).
pub type UEQuestionCallback = extern "C" fn(*mut c_void, *const c_char) -> *mut c_char;
/// (ctx, fraction 0...1)
pub type UEProgressCallback = extern "C" fn(*mut c_void, f64);

#[derive(Clone, Copy)]
struct Question {
    cb: UEQuestionCallback,
    ctx: usize,
}

impl Question {
    /// Asks Union (Swift) something and waits for the answer.
    fn ask(&self, request: Value) -> Option<Value> {
        let text = CString::new(request.to_string()).ok()?;
        let reply = (self.cb)(self.ctx as *mut c_void, text.as_ptr());
        if reply.is_null() {
            return None;
        }
        let answer = unsafe { CStr::from_ptr(reply) }.to_string_lossy().into_owned();
        unsafe { libc::free(reply as *mut c_void) };
        serde_json::from_str(&answer).ok()
    }
}

// MARK: - State

type UnionSideloader = Sideloader<MaxCertsCallbackBox, ExtensionsBehaviorCallbackBox>;

struct Session {
    email: String,
    sideloader: UnionSideloader,
    team: DeveloperTeam,
}

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static SESSION: Mutex<Option<Arc<tokio::sync::Mutex<Session>>>> = Mutex::new(None);
static QUESTIONS: Mutex<Option<Question>> = Mutex::new(None);

fn runtime() -> &'static tokio::runtime::Runtime {
    RUNTIME.get_or_init(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let _ = isideload::init();
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

fn out(value: Value) -> *mut c_char {
    CString::new(value.to_string())
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"bad string\"}").unwrap())
        .into_raw()
}

fn fail(message: impl std::fmt::Display) -> *mut c_char {
    out(json!({ "ok": false, "error": message.to_string() }))
}

fn string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    Some(unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned())
}

fn question() -> Option<Question> {
    *QUESTIONS.lock().unwrap()
}

/// Shortest readable form of an error report (first line of each cause).
fn describe(report: &Report) -> String {
    let full = format!("{report}");
    let mut lines: Vec<&str> = full
        .lines()
        .map(|l| l.trim().trim_start_matches(['●', '├', '╰', '│', '─', ' ']))
        .filter(|l| !l.is_empty() && !l.starts_with("at ") && !l.contains(".rs:"))
        .collect();
    lines.dedup();
    lines.truncate(4);
    lines.join(" — ")
}

// MARK: - On-device anisette (AnisetteKit in Union, reached through the question callback)

struct OnDeviceAnisette;

#[async_trait]
impl AnisetteProvider for OnDeviceAnisette {
    async fn get_anisette_data(&self) -> Result<AnisetteDataResponse, Report> {
        let reply = tokio::task::spawn_blocking(|| {
            question().and_then(|q| q.ask(json!({ "kind": "anisette.headers" })))
        })
        .await
        .map_err(|e| report!("{e}"))?
        .ok_or_else(|| report!("On-device anisette did not answer"))?;
        if let Some(error) = reply.get("error").and_then(Value::as_str) {
            bail!("On-device anisette: {error}");
        }
        let get = |key: &str| reply.get(key).and_then(Value::as_str).unwrap_or_default().to_string();
        let otp = get("X-Apple-I-MD");
        let machine = get("X-Apple-I-MD-M");
        if otp.is_empty() || machine.is_empty() {
            return Ok(AnisetteDataResponse::NeedsProvisioning);
        }
        Ok(AnisetteDataResponse::Data(AnisetteData::from_headers(
            machine,
            otp,
            get("X-Mme-Device-Id"),
            get("X-Apple-I-MD-RINFO"),
            get("X-Apple-I-MD-LU"),
        )))
    }

    async fn get_client_info(&self) -> Result<AnisetteClientInfo, Report> {
        let reply = tokio::task::spawn_blocking(|| {
            question().and_then(|q| q.ask(json!({ "kind": "anisette.clientInfo" })))
        })
        .await
        .map_err(|e| report!("{e}"))?
        .ok_or_else(|| report!("On-device anisette did not answer"))?;
        Ok(AnisetteClientInfo {
            client_info: reply
                .get("client_info")
                .and_then(Value::as_str)
                .unwrap_or("<MacBookPro16,2> <Mac OS X;15.6;24G84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>")
                .to_string(),
            user_agent: reply
                .get("user_agent")
                .and_then(Value::as_str)
                .unwrap_or("akd/1.0 CFNetwork/1568.300.101 Darwin/24.6.0")
                .to_string(),
        })
    }

    async fn provision(&mut self, _gs: &Arc<GrandSlam>, force: bool) -> Result<(), Report> {
        // AnisetteKit provisions itself on the first headers request.
        if force {
            tokio::task::spawn_blocking(|| {
                question().and_then(|q| q.ask(json!({ "kind": "anisette.reset" })))
            })
            .await
            .map_err(|e| report!("{e}"))?;
        }
        Ok(())
    }

    fn reset_anisette_state(&self) -> Result<bool, Report> {
        Ok(question()
            .and_then(|q| q.ask(json!({ "kind": "anisette.reset" })))
            .is_some())
    }
}

// MARK: - Two-factor

async fn two_factor(params: TwoFactorCallbackParams) -> Result<TwoFactorCallbackResponse, Report> {
    let numbers: Vec<Value> = params
        .numbers
        .iter()
        .map(|n| json!({ "id": n.id, "number": n.number_with_dial_code }))
        .collect();
    let request = json!({
        "kind": "twoFactor",
        "sms": params.sms,
        "unknown": params.unknown,
        "lastError": params.last_error,
        "selectedNumber": params.selected_number_id,
        "numbers": numbers,
    });
    let reply = tokio::task::spawn_blocking(move || question().and_then(|q| q.ask(request)))
        .await
        .map_err(|e| report!("{e}"))?;
    let Some(reply) = reply else {
        return Ok(TwoFactorCallbackResponse::Abort);
    };
    let action = reply.get("action").and_then(Value::as_str).unwrap_or("abort");
    Ok(match action {
        "code" => TwoFactorCallbackResponse::SubmitCode(
            reply.get("code").and_then(Value::as_str).unwrap_or_default().trim().to_string(),
        ),
        "sms" => TwoFactorCallbackResponse::SendSms(
            reply.get("id").and_then(Value::as_u64).unwrap_or_default() as u32,
        ),
        "devices" => TwoFactorCallbackResponse::SendToDevices,
        "resend" => TwoFactorCallbackResponse::ResendCode,
        _ => TwoFactorCallbackResponse::Abort,
    })
}

// MARK: - Certificates limit

fn max_certs_prompt() -> MaxCertsCallbackBox {
    Box::new(|certs: Vec<DevelopmentCertificate>| {
        Box::pin(async move {
            let list: Vec<Value> = certs
                .iter()
                .map(|c| {
                    json!({
                        "serial": c.serial_number,
                        "name": c.name,
                        "machine": c.machine_name,
                    })
                })
                .collect();
            let reply = tokio::task::spawn_blocking(move || {
                question().and_then(|q| q.ask(json!({ "kind": "revokeCertificates", "certificates": list })))
            })
            .await
            .map_err(|e| report!("{e}"))?;
            let serials = reply
                .and_then(|r| r.get("revoke").cloned())
                .and_then(|r| serde_json::from_value::<Vec<String>>(r).ok())
                .filter(|s| !s.is_empty());
            Ok(serials)
        })
    })
}

fn extensions_reuse_main() -> ExtensionsBehaviorSelection<ExtensionsBehaviorCallbackBox> {
    // One App ID per app keeps free accounts inside Apple's 10 App IDs a week.
    ExtensionsBehaviorSelection::Fixed(ExtensionsBehavior::ReuseMain)
}

// MARK: - C API

/// Sets the callback the engine uses to ask Union things (two-factor codes,
/// which certificates to revoke, on-device anisette headers).
#[unsafe(no_mangle)]
pub extern "C" fn ue_set_question_callback(cb: UEQuestionCallback, ctx: *mut c_void) {
    *QUESTIONS.lock().unwrap() = Some(Question { cb, ctx: ctx as usize });
}

/// Signs in. `anisette_url` NULL means on-device anisette.
/// Returns {"ok":true,"email","name","teamID","teamName"} or {"ok":false,"error"}.
#[unsafe(no_mangle)]
pub extern "C" fn ue_login(
    storage_dir: *const c_char,
    email: *const c_char,
    password: *const c_char,
    anisette_url: *const c_char,
    machine_name: *const c_char,
) -> *mut c_char {
    let (Some(storage_dir), Some(email), Some(password)) = (string(storage_dir), string(email), string(password)) else {
        return fail("Missing sign-in details");
    };
    let anisette_url = string(anisette_url);
    let machine_name = string(machine_name).unwrap_or_else(|| "Union".to_string());
    let storage_dir = PathBuf::from(storage_dir);

    let result: Result<Value, Report> = runtime().block_on(async move {
        let builder = AppleAccount::builder(&email);
        let builder = match &anisette_url {
            Some(url) => builder.anisette_provider(
                RemoteV3AnisetteProvider::default_provider()?
                    .set_url(url)
                    .set_storage(Box::new(FsStorage::new(storage_dir.join("anisette")))),
            ),
            None => builder.anisette_provider(OnDeviceAnisette),
        };
        let mut account = builder
            .login(&password, two_factor)
            .await
            .context("Apple Account sign-in failed")?;
        let name = account
            .get_name()
            .map(|(first, last)| format!("{first} {last}").trim().to_string())
            .unwrap_or_default();
        let dev_session = DeveloperSession::from_account(&mut account)
            .await
            .context("Could not open the developer session")?;

        let mut sideloader: UnionSideloader = SideloaderBuilder::new(dev_session, email.clone())
            .team_selection(TeamSelection::First)
            .max_certs_behavior(MaxCertsBehavior::Prompt(max_certs_prompt()))
            .extensions_behavior(extensions_reuse_main())
            .storage(Box::new(FsStorage::new(storage_dir.join("signing"))))
            .machine_name(machine_name)
            .delete_app_after_install(false)
            .build();
        let team = sideloader.get_team().await.context("Could not find your developer team")?;
        let value = json!({
            "ok": true,
            "email": email,
            "name": name,
            "teamID": team.team_id,
            "teamName": team.name,
        });
        *SESSION.lock().unwrap() = Some(Arc::new(tokio::sync::Mutex::new(Session {
            email,
            sideloader,
            team,
        })));
        Ok(value)
    });
    match result {
        Ok(value) => out(value),
        Err(report) => fail(describe(&report)),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ue_is_signed_in() -> bool {
    SESSION.lock().unwrap().is_some()
}

#[unsafe(no_mangle)]
pub extern "C" fn ue_logout() {
    *SESSION.lock().unwrap() = None;
}

/// Makes sure this iPhone is registered to the team (needed in every profile).
#[unsafe(no_mangle)]
pub extern "C" fn ue_register_device(udid: *const c_char, name: *const c_char) -> *mut c_char {
    let (Some(udid), Some(name)) = (string(udid), string(name)) else {
        return fail("Missing device details");
    };
    let Some(session) = SESSION.lock().unwrap().clone() else {
        return fail("Sign in to your Apple Account first");
    };
    let result: Result<(), Report> = runtime().block_on(async move {
        let mut session = session.lock().await;
        let team = session.team.clone();
        session
            .sideloader
            .get_dev_session()
            .ensure_device_registered(&team, &name, &udid, None)
            .await
            .context("Could not register this iPhone with your Apple Account")?;
        Ok(())
    });
    match result {
        Ok(()) => out(json!({ "ok": true })),
        Err(report) => fail(describe(&report)),
    }
}

/// Signs the app (.ipa or .app) for this iPhone. Returns
/// {"ok":true,"path":<signed .app>,"bundleID":<signed id>,"originalBundleID","teamID","special"}.
#[unsafe(no_mangle)]
pub extern "C" fn ue_sign(
    app_path: *const c_char,
    udid: *const c_char,
    increased_memory_limit: bool,
    progress: Option<UEProgressCallback>,
    progress_ctx: *mut c_void,
) -> *mut c_char {
    let Some(app_path) = string(app_path) else {
        return fail("Missing app");
    };
    let udid = string(udid);
    let Some(session) = SESSION.lock().unwrap().clone() else {
        return fail("Sign in to your Apple Account first");
    };
    let progress_ctx = progress_ctx as usize;
    let result: Result<Value, Report> = runtime().block_on(async move {
        let mut session = session.lock().await;
        let team = session.team.clone();
        let report_progress = move |fraction: f32| {
            if let Some(cb) = progress {
                cb(progress_ctx as *mut c_void, fraction as f64);
            }
            std::future::ready(())
        };
        let (signed, special) = session
            .sideloader
            .sign_app(
                PathBuf::from(&app_path),
                Some(team.clone()),
                increased_memory_limit,
                Some(report_progress),
                None,
                udid.as_deref(),
            )
            .await
            .context("Signing failed")?;
        Ok(json!({
            "ok": true,
            "path": signed.to_string_lossy(),
            "teamID": team.team_id,
            "email": session.email,
            "special": special.map(|s| format!("{s:?}")),
        }))
    });
    match result {
        Ok(value) => out(value),
        Err(report) => fail(describe(&report)),
    }
}

/// The signing certificate as base64 PKCS#12 with the given password:
/// {"ok":true,"p12":<base64>,"serial"}.
#[unsafe(no_mangle)]
pub extern "C" fn ue_export_certificate(password: *const c_char) -> *mut c_char {
    let password = string(password).unwrap_or_default();
    let Some(session) = SESSION.lock().unwrap().clone() else {
        return fail("Sign in to your Apple Account first");
    };
    let result: Result<Value, Report> = runtime().block_on(async move {
        let mut session = session.lock().await;
        let (p12, serial) = session.sideloader.certificate_p12(&password).await?;
        use base64::Engine;
        Ok(json!({
            "ok": true,
            "p12": base64::engine::general_purpose::STANDARD.encode(p12),
            "serial": serial,
        }))
    });
    match result {
        Ok(value) => out(value),
        Err(report) => fail(describe(&report)),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ue_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe { drop(CString::from_raw(ptr)) };
    }
}
