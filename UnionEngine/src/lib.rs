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
        app_ids::AppIdsApi, certificates::CertificatesApi, devices::DevicesApi,
        device_type::DeveloperDeviceType, teams::DeveloperTeam,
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
        let _ = tracing::subscriber::set_global_default(LogSubscriber);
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

// MARK: - Debug log

/// The last lines the engine (and isideload, through tracing) wrote. Shown in
/// Union's Settings → Debugging.
static LOG: Mutex<Vec<String>> = Mutex::new(Vec::new());

fn log_line(line: impl Into<String>) {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or_default();
    let mut log = LOG.lock().unwrap();
    log.push(format!("{secs} {}", line.into()));
    let extra = log.len().saturating_sub(2000);
    if extra > 0 {
        log.drain(..extra);
    }
}

/// Logs the full error (every cause), then returns the short form for the UI.
fn failure(what: &str, report: &Report) -> *mut c_char {
    log_line(format!("ERROR {what}: {report}"));
    fail(describe(report))
}

struct LogSubscriber;

struct FieldText(String);

impl tracing::field::Visit for FieldText {
    fn record_debug(&mut self, field: &tracing::field::Field, value: &dyn std::fmt::Debug) {
        if !self.0.is_empty() {
            self.0.push(' ');
        }
        if field.name() == "message" {
            self.0.push_str(&format!("{value:?}"));
        } else {
            self.0.push_str(&format!("{}={value:?}", field.name()));
        }
    }
}

impl tracing::Subscriber for LogSubscriber {
    fn enabled(&self, metadata: &tracing::Metadata<'_>) -> bool {
        *metadata.level() <= tracing::Level::DEBUG
    }
    fn new_span(&self, _: &tracing::span::Attributes<'_>) -> tracing::span::Id {
        tracing::span::Id::from_u64(1)
    }
    fn record(&self, _: &tracing::span::Id, _: &tracing::span::Record<'_>) {}
    fn record_follows_from(&self, _: &tracing::span::Id, _: &tracing::span::Id) {}
    fn event(&self, event: &tracing::Event<'_>) {
        let mut text = FieldText(String::new());
        event.record(&mut text);
        log_line(format!("{} {}: {}", event.metadata().level(), event.metadata().target(), text.0));
    }
    fn enter(&self, _: &tracing::span::Id) {}
    fn exit(&self, _: &tracing::span::Id) {}
}

fn unix(date: Option<plist::Date>) -> Value {
    date.and_then(|d| std::time::SystemTime::from(d).duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| json!(d.as_secs()))
        .unwrap_or(Value::Null)
}

/// Apple only accepts anisette from these servers (and on-device) with
/// an older Mac identity; newer client strings give -29004 / -20970 / -22410.
/// Tested against gsa.apple.com on 2026-12-24.
static CLIENT_OVERRIDE: Mutex<Option<(String, String)>> = Mutex::new(None);
static MAX_ATTEMPTS: Mutex<u32> = Mutex::new(6);

/// Settings → Anisette → Client Config: replaces the Mac identity sent to Apple.
/// Empty strings restore the default.
#[unsafe(no_mangle)]
pub extern "C" fn ue_set_client_info(client_info: *const c_char, user_agent: *const c_char) {
    let ci = string(client_info).unwrap_or_default();
    let ua = string(user_agent).unwrap_or_default();
    *CLIENT_OVERRIDE.lock().unwrap() = if ci.trim().is_empty() || ua.trim().is_empty() {
        None
    } else {
        Some((ci.trim().to_string(), ua.trim().to_string()))
    };
}

/// How many anisette identities to try when Apple answers -29004 (1...20).
#[unsafe(no_mangle)]
pub extern "C" fn ue_set_max_attempts(attempts: u32) {
    *MAX_ATTEMPTS.lock().unwrap() = attempts.clamp(1, 20);
}

fn legacy_client_info() -> AnisetteClientInfo {
    if let Some((client_info, user_agent)) = CLIENT_OVERRIDE.lock().unwrap().clone() {
        return AnisetteClientInfo { client_info, user_agent };
    }
    AnisetteClientInfo {
        client_info: "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>".to_string(),
        user_agent: "akd/1.0 CFNetwork/978.0.7 Darwin/18.7.0".to_string(),
    }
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
    // Keep the outermost line and the innermost details (where the cause is).
    if lines.len() > 5 {
        let tail = lines.split_off(lines.len() - 4);
        lines.truncate(1);
        lines.extend(tail);
    }
    lines.join(" — ")
}

// MARK: - On-device anisette (UnionAnisette.framework, reached through the question callback)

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
        let legacy = legacy_client_info();
        Ok(AnisetteClientInfo {
            client_info: reply
                .get("client_info")
                .and_then(Value::as_str)
                .map(str::to_string)
                .unwrap_or(legacy.client_info),
            user_agent: reply
                .get("user_agent")
                .and_then(Value::as_str)
                .map(str::to_string)
                .unwrap_or(legacy.user_agent),
        })
    }

    async fn provision(&mut self, _gs: &Arc<GrandSlam>, force: bool) -> Result<(), Report> {
        // UnionAnisette provisions itself on the first headers request.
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
    log_line(format!(
        "sign-in started, anisette: {}",
        anisette_url.as_deref().unwrap_or("on-device")
    ));

    let result: Result<Value, Report> = runtime().block_on(async move {
        // Apple accepts or rejects each new anisette identity (-29004, "possible
        // environment mismatch") about half the time, and keeps that verdict for
        // the identity. So on -29004, throw the identity away and make a new one.
        // Tested against gsa.apple.com on 2026-12-24.
        let identity_dir = anisette_url.as_ref().map(|url| {
            storage_dir.join("anisette-v2").join(
                url.trim_start_matches("https://").trim_start_matches("http://")
                    .chars()
                    .map(|c| if c.is_ascii_alphanumeric() || c == '.' { c } else { '_' })
                    .collect::<String>(),
            )
        });
        let max_attempts = *MAX_ATTEMPTS.lock().unwrap();
        let mut attempt = 0;
        let mut account = loop {
            attempt += 1;
            let builder = AppleAccount::builder(&email);
            let builder = match (&anisette_url, &identity_dir) {
                (Some(url), Some(dir)) => builder.anisette_provider(
                    RemoteV3AnisetteProvider::default_provider()?
                        .set_url(url.trim_end_matches('/'))
                        .set_client_info_override(Some(legacy_client_info()))
                        .set_storage(Box::new(FsStorage::new(dir.clone()))),
                ),
                _ => builder.anisette_provider(OnDeviceAnisette),
            };
            match builder.login(&password, two_factor).await {
                Ok(account) => break account,
                Err(report) if attempt < max_attempts && {
                    // -29004: Apple rejected the identity. On-device only: -45063
                    // (an earlier set-up is still pending) and HTTP 401 at Apple's
                    // provisioning also need a fresh identity.
                    let text = format!("{report}");
                    text.contains("-29004")
                        || (identity_dir.is_none() && (text.contains("-45063") || text.contains("HTTP error (401)")))
                } => {
                    log_line(format!("attempt {attempt}: this anisette identity failed; making a new one"));
                    match &identity_dir {
                        Some(dir) => { let _ = std::fs::remove_dir_all(dir); }
                        None => {
                            let _ = tokio::task::spawn_blocking(|| {
                                question().and_then(|q| q.ask(json!({ "kind": "anisette.newIdentity" })))
                            })
                            .await;
                        }
                    }
                    tokio::time::sleep(std::time::Duration::from_millis(800)).await;
                }
                Err(report) => return Err(report.context("Apple Account sign-in failed").into()),
            }
        };
        if attempt > 1 {
            log_line(format!("Apple accepted anisette identity number {attempt}"));
        }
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
        Err(report) => failure("sign-in", &report),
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
        Err(report) => failure("register device", &report),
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
        Err(report) => failure("signing", &report),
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
        Err(report) => failure("export certificate", &report),
    }
}

// MARK: - Account tools (Settings → Certificates, App IDs, Devices)

/// Runs `body` with the signed-in session and returns its JSON (or the error).
fn with_session<F>(what: &'static str, body: F) -> *mut c_char
where
    F: for<'a> FnOnce(&'a mut Session) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Value, Report>> + Send + 'a>>,
{
    let Some(session) = SESSION.lock().unwrap().clone() else {
        return fail("Sign in to your Apple Account first");
    };
    let result: Result<Value, Report> = runtime().block_on(async move {
        let mut session = session.lock().await;
        body(&mut session).await
    });
    match result {
        Ok(value) => out(value),
        Err(report) => failure(what, &report),
    }
}

/// {"ok":true,"teamID","teamName","certificates":[{"name","serial","machine","machineID","status","expires","platform"}]}
#[unsafe(no_mangle)]
pub extern "C" fn ue_list_certificates() -> *mut c_char {
    with_session("list certificates", |session| {
        Box::pin(async move {
            let team = session.team.clone();
            let certs = session
                .sideloader
                .get_dev_session()
                .list_all_development_certs(&team, DeveloperDeviceType::Ios)
                .await?;
            let list: Vec<Value> = certs
                .into_iter()
                .map(|c| {
                    json!({
                        "name": c.name,
                        "serial": c.serial_number,
                        "machine": c.machine_name,
                        "machineID": c.machine_id,
                        "status": c.status,
                        "platform": c.certificate_platform,
                        "expires": unix(c.expiration_date),
                    })
                })
                .collect();
            Ok(json!({ "ok": true, "teamID": team.team_id, "teamName": team.name, "certificates": list }))
        })
    })
}

/// Revokes a development certificate by serial number. {"ok":true}
#[unsafe(no_mangle)]
pub extern "C" fn ue_revoke_certificate(serial: *const c_char) -> *mut c_char {
    let Some(serial) = string(serial) else {
        return fail("Missing certificate");
    };
    log_line(format!("revoking certificate {serial}"));
    with_session("revoke certificate", move |session| {
        Box::pin(async move {
            let team = session.team.clone();
            session
                .sideloader
                .get_dev_session()
                .revoke_development_cert(&team, &serial, DeveloperDeviceType::Ios)
                .await?;
            Ok(json!({ "ok": true }))
        })
    })
}

/// {"ok":true,"max","available","appIDs":[{"id","identifier","name","expires"}]}
#[unsafe(no_mangle)]
pub extern "C" fn ue_list_app_ids() -> *mut c_char {
    with_session("list App IDs", |session| {
        Box::pin(async move {
            let team = session.team.clone();
            let response = session
                .sideloader
                .get_dev_session()
                .list_app_ids(&team, DeveloperDeviceType::Ios)
                .await?;
            let list: Vec<Value> = response
                .app_ids
                .into_iter()
                .map(|a| {
                    json!({
                        "id": a.app_id_id,
                        "identifier": a.identifier,
                        "name": a.name,
                        "expires": unix(a.expiration_date),
                    })
                })
                .collect();
            Ok(json!({
                "ok": true,
                "max": response.max_quantity,
                "available": response.available_quantity,
                "appIDs": list,
            }))
        })
    })
}

/// Deletes an App ID by its Apple id (the "id" from ue_list_app_ids). {"ok":true}
#[unsafe(no_mangle)]
pub extern "C" fn ue_delete_app_id(app_id_id: *const c_char) -> *mut c_char {
    let Some(app_id_id) = string(app_id_id) else {
        return fail("Missing App ID");
    };
    log_line(format!("deleting App ID {app_id_id}"));
    with_session("delete App ID", move |session| {
        Box::pin(async move {
            let team = session.team.clone();
            session
                .sideloader
                .get_dev_session()
                .delete_app_id(&team, &app_id_id, DeveloperDeviceType::Ios)
                .await?;
            Ok(json!({ "ok": true }))
        })
    })
}

/// {"ok":true,"devices":[{"name","udid","id","status"}]}
#[unsafe(no_mangle)]
pub extern "C" fn ue_list_devices() -> *mut c_char {
    with_session("list devices", |session| {
        Box::pin(async move {
            let team = session.team.clone();
            let devices = session
                .sideloader
                .get_dev_session()
                .list_devices(&team, DeveloperDeviceType::Ios)
                .await?;
            let list: Vec<Value> = devices
                .into_iter()
                .map(|d| {
                    json!({
                        "name": d.name,
                        "udid": d.device_number,
                        "id": d.device_id,
                        "status": d.status,
                    })
                })
                .collect();
            Ok(json!({ "ok": true, "devices": list }))
        })
    })
}

/// The engine's debug log as plain text (one line per entry, unix time first).
#[unsafe(no_mangle)]
pub extern "C" fn ue_log() -> *mut c_char {
    let text = LOG.lock().unwrap().join("\n");
    CString::new(text.replace('\0', "")).unwrap_or_default().into_raw()
}

#[unsafe(no_mangle)]
pub extern "C" fn ue_clear_log() {
    LOG.lock().unwrap().clear();
}

#[unsafe(no_mangle)]
pub extern "C" fn ue_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe { drop(CString::from_raw(ptr)) };
    }
}

// ---------------------------------------------------------------------------
// Decompression for .deb data.tar members.
//
// iOS's Compression framework handles gzip and the .xz container but NOT the
// raw "LZMA alone" (.lzma) format, nor zstd (which Procursus/chariz use). These
// pure-Rust decoders cover both, verified against xz(1)/zstd(1) output.
// ---------------------------------------------------------------------------

/// Decompress `input` using `format` ("lzma", "xz", "zstd" or "bzip2"). On success writes
/// the length to `out_len` and returns a heap buffer the caller must release with
/// `ue_free_buffer`. Returns null on any failure.
#[unsafe(no_mangle)]
pub extern "C" fn ue_decompress(
    format: *const c_char,
    input: *const u8,
    input_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if format.is_null() || input.is_null() || out_len.is_null() {
        return std::ptr::null_mut();
    }
    let fmt = match unsafe { CStr::from_ptr(format) }.to_str() {
        Ok(s) => s,
        Err(_) => return std::ptr::null_mut(),
    };
    let data = unsafe { std::slice::from_raw_parts(input, input_len) };

    let decoded: Result<Vec<u8>, ()> = match fmt {
        "lzma" => {
            let mut out = Vec::new();
            lzma_rs::lzma_decompress(&mut std::io::Cursor::new(data), &mut out)
                .map(|_| out)
                .map_err(|_| ())
        }
        "xz" => {
            let mut out = Vec::new();
            lzma_rs::xz_decompress(&mut std::io::Cursor::new(data), &mut out)
                .map(|_| out)
                .map_err(|_| ())
        }
        "zstd" => decode_zstd(data),
        "bzip2" => decode_bzip2(data),
        _ => Err(()),
    };

    match decoded {
        Ok(mut v) => {
            v.shrink_to_fit();
            let len = v.len();
            let ptr = v.as_mut_ptr();
            std::mem::forget(v);
            unsafe { *out_len = len };
            ptr
        }
        Err(_) => std::ptr::null_mut(),
    }
}

fn decode_bzip2(data: &[u8]) -> Result<Vec<u8>, ()> {
    use std::io::Read;
    let mut out = Vec::new();
    bzip2_rs::DecoderReader::new(data)
        .read_to_end(&mut out)
        .map(|_| out)
        .map_err(|_| ())
}

fn decode_zstd(data: &[u8]) -> Result<Vec<u8>, ()> {
    use std::io::Read;
    let mut decoder = ruzstd::StreamingDecoder::new(std::io::Cursor::new(data)).map_err(|_| ())?;
    let mut out = Vec::new();
    decoder.read_to_end(&mut out).map_err(|_| ())?;
    Ok(out)
}

/// Release a buffer returned by `ue_decompress`.
#[unsafe(no_mangle)]
pub extern "C" fn ue_free_buffer(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len != 0 {
        unsafe { drop(Vec::from_raw_parts(ptr, len, len)) };
    }
}
