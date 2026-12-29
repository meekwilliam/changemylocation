// no console window behind the app in release builds
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

//! changemylocation for windows, the map page in web/ plus these commands, which call the same engine as the mac
//! app in core/, each phone's last spot is remembered in %APPDATA%\changemylocation\state.json, the same file the
//! older python version used, and every set and reset is logged next to it

use std::{fs, io::Write, path::PathBuf};

use base64::{Engine, engine::general_purpose::STANDARD as BASE64};
use changemylocation_core::{self as engine, Link, Phone, http::HttpRequest, short_udid as short, within_a_minute};
use serde::Serialize;
use serde_json::{Map, Value, json};

const USER_AGENT: &str =
    concat!("changemylocation/", env!("CARGO_PKG_VERSION"), " (+https://github.com/meekwilliam/changemylocation)");
const LATEST_RELEASE: &str = "https://api.github.com/repos/meekwilliam/changemylocation/releases/latest";
const LATEST_DOWNLOAD: &str = "https://github.com/meekwilliam/changemylocation/releases/latest/download/";
/// the project's update signing key, the same one the mac app's updater trusts, releases sign
/// changemylocation.exe with its private half into changemylocation.exe.sig
const UPDATE_KEY: &str = "Hps3V99anq2uSo3nTXfp7jnGl9MjrfoIMb7nK9LyILc=";

#[derive(Serialize)]
struct Reply {
    ok: bool,
    message: String,
}

#[derive(Serialize)]
struct Route {
    /// lat, lon pairs along the road or path
    points: Vec<[f64; 2]>,
    /// metres
    distance: f64,
    /// seconds
    duration: f64,
}

#[derive(Serialize)]
struct Update {
    version: String,
    url: String,
}

// tauri builds every command's future on the main thread, and windows gives that 1 mb, so the engine's big ones are
// boxed here and below, 2.5.0 first overflowed it and closed as it opened
#[tauri::command]
async fn phones() -> Value {
    match Box::pin(engine::phones()).await {
        Ok(found) => listed(&found),
        Err(e) => {
            log(&format!("listing phones failed: {e}"));
            json!({ "error": "Can't see any iPhones. Install Apple Devices from the Microsoft Store, then plug in your iPhone." })
        }
    }
}

/// the set-up phones answering over tailscale, apart from the ones here since one that's off takes seconds to give up on
#[tauri::command]
async fn away_phones() -> Value {
    listed(&Box::pin(engine::remote::phones()).await)
}

fn listed(phones: &[Phone]) -> Value {
    let last = load_state();
    phones
        .iter()
        .map(|p| {
            json!({
                "udid": p.udid,
                "name": p.name,
                "connection": match p.link {
                    Link::Usb => "USB",
                    Link::WiFi => "Network",
                    Link::Away => "Away",
                },
                "developerMode": p.developer_mode,
                "last": last.get(&p.udid),
                "awayAddress": engine::remote::address(&p.udid),
            })
        })
        .collect()
}

/// the spot each phone holds
#[tauri::command]
fn spots() -> Value {
    Value::Object(load_state())
}

/// pairs for reaching the phone at its tailscale address
#[tauri::command]
async fn set_up_away(udid: String, address: String) -> Reply {
    match within_a_minute(Box::pin(engine::remote::set_up(&udid, &address))).await {
        Ok(()) => {
            log(&format!("[{}] set up over tailscale", short(&udid)));
            Reply { ok: true, message: "Ready to use away from home".into() }
        }
        Err(e) => {
            log(&format!("[{}] couldn't set up tailscale: {e}", short(&udid)));
            Reply { ok: false, message: e.to_string() }
        }
    }
}

#[tauri::command]
async fn forget_away(udid: String) -> Reply {
    match engine::remote::forget(&udid) {
        Ok(()) => Reply { ok: true, message: "Removed".into() },
        Err(e) => Reply { ok: false, message: format!("Couldn't remove it: {e}") },
    }
}

#[tauri::command]
async fn set(udid: String, lat: f64, lon: f64, name: Option<String>) -> Reply {
    log(&format!("[{}] Set Location pressed ({lat:.5}, {lon:.5})", short(&udid)));
    match within_a_minute(Box::pin(engine::set_location(&udid, lat, lon))).await {
        Ok(()) => {
            edit_state(|state| {
                state.insert(udid, json!({ "lat": lat, "lon": lon, "name": name.unwrap_or_default() }));
            });
            Reply { ok: true, message: format!("Location set to {lat:.5}, {lon:.5}") }
        }
        Err(e) => {
            log(&format!("[{}] set failed: {e}", short(&udid)));
            Reply { ok: false, message: e.to_string() }
        }
    }
}

#[tauri::command]
async fn clear(udid: String) -> Reply {
    log(&format!("[{}] Reset pressed", short(&udid)));
    match within_a_minute(Box::pin(engine::clear_location(&udid))).await {
        Ok(()) => {
            edit_state(|state| {
                state.remove(&udid);
            });
            Reply { ok: true, message: "Back to the real location".into() }
        }
        Err(e) => {
            log(&format!("[{}] reset failed: {e}", short(&udid)));
            Reply { ok: false, message: format!("Couldn't reach the iPhone to reset it: {e}") }
        }
    }
}

/// a walking or driving route through each stop in turn from openstreetmap's routing servers, the mac app gets its
/// routes from apple instead
#[tauri::command]
async fn plan_route(stops: Vec<[f64; 2]>, travel: String) -> Result<Route, String> {
    let (profile, verb) = if travel == "drive" { ("routed-car", "driving") } else { ("routed-foot", "walking") };
    let none = || format!("Couldn't find a {verb} route between those places.");
    if stops.len() < 2 {
        return Err(none());
    }
    let through = stops.iter().map(|s| format!("{},{}", s[1], s[0])).collect::<Vec<_>>().join(";");
    let url = format!("https://routing.openstreetmap.de/{profile}/route/v1/driving/{through}?overview=full&geometries=geojson");
    let found = get_json(&url).await.ok_or_else(none)?;
    let route = &found["routes"][0];
    let points: Vec<[f64; 2]> = route["geometry"]["coordinates"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|p| Some([p[1].as_f64()?, p[0].as_f64()?]))
        .collect();
    if points.len() < 2 {
        return Err(none());
    }
    Ok(Route {
        points,
        distance: route["distance"].as_f64().unwrap_or(0.0),
        duration: route["duration"].as_f64().unwrap_or(0.0),
    })
}

#[tauri::command]
async fn start_route(udid: String, points: Vec<[f64; 2]>, speed: f64, name: Option<String>) -> Reply {
    log(&format!("[{}] Start Route pressed ({} points, {speed:.1} m/s)", short(&udid), points.len()));
    let waypoints: Vec<(f64, f64)> = points.iter().map(|p| (p[0], p[1])).collect();
    match within_a_minute(Box::pin(engine::play_route(&udid, &waypoints, speed))).await {
        Ok(()) => {
            let [lat, lon] = points[points.len() - 1];
            let trip = json!({ "points": points, "speed": speed, "start": now_ms() });
            edit_state(|state| {
                state.insert(udid, json!({ "lat": lat, "lon": lon, "name": name.unwrap_or_default(), "trip": trip }));
            });
            Reply { ok: true, message: "On the way".into() }
        }
        Err(e) => {
            log(&format!("[{}] route failed: {e}", short(&udid)));
            Reply { ok: false, message: e.to_string() }
        }
    }
}

/// the phone walks slowly around the spot on its own for hours, the engine makes up the path
#[tauri::command]
async fn wander(udid: String, lat: f64, lon: f64, radius: f64, name: Option<String>) -> Reply {
    log(&format!("[{}] Wander pressed ({lat:.5}, {lon:.5}), {radius:.0} m", short(&udid)));
    let points = engine::wander_route(lat, lon, radius.clamp(5.0, 5000.0));
    match within_a_minute(Box::pin(engine::play_route(&udid, &points, engine::WANDER_SPEED))).await {
        Ok(()) => {
            let points: Vec<[f64; 2]> = points.iter().map(|&(a, b)| [a, b]).collect();
            let trip = json!({ "points": points, "speed": engine::WANDER_SPEED, "start": now_ms() });
            edit_state(|state| {
                state.insert(udid, json!({ "lat": lat, "lon": lon, "name": name.unwrap_or_default(), "trip": trip }));
            });
            Reply { ok: true, message: format!("Wandering around {lat:.5}, {lon:.5}") }
        }
        Err(e) => {
            log(&format!("[{}] wander failed: {e}", short(&udid)));
            Reply { ok: false, message: e.to_string() }
        }
    }
}

/// apple's route has no pause, so hold the phone where it should be by now and keep the rest for later, the page
/// works out the rest since it already moves the phone's dot along the trip
#[tauri::command]
async fn pause(udid: String, points: Vec<[f64; 2]>) -> Reply {
    let last = load_state().get(&udid).cloned().unwrap_or(Value::Null);
    let Some(speed) = last["trip"]["speed"].as_f64() else {
        return Reply { ok: false, message: "The iPhone isn't moving".into() };
    };
    let Some(&[lat, lon]) = points.first() else {
        return Reply { ok: false, message: "The iPhone isn't moving".into() };
    };
    log(&format!("[{}] Pause pressed ({lat:.5}, {lon:.5})", short(&udid)));
    match within_a_minute(Box::pin(engine::set_location(&udid, lat, lon))).await {
        Ok(()) => {
            // the spot it rests on once it's done, the destination or the middle of the wander
            let paused = json!({ "points": points, "speed": speed, "lat": last["lat"], "lon": last["lon"] });
            edit_state(|state| {
                state.insert(udid, json!({ "lat": lat, "lon": lon, "name": last["name"], "paused": paused }));
            });
            Reply { ok: true, message: "Paused".into() }
        }
        Err(e) => {
            log(&format!("[{}] pause failed: {e}", short(&udid)));
            Reply { ok: false, message: e.to_string() }
        }
    }
}

#[tauri::command]
async fn resume(udid: String) -> Reply {
    let last = load_state().get(&udid).cloned().unwrap_or(Value::Null);
    let paused = &last["paused"];
    let points: Vec<[f64; 2]> = paused["points"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|p| Some([p[0].as_f64()?, p[1].as_f64()?]))
        .collect();
    let (Some(speed), true) = (paused["speed"].as_f64(), points.len() > 1) else {
        return Reply { ok: false, message: "Nothing to resume".into() };
    };
    log(&format!("[{}] Resume pressed ({} points left)", short(&udid), points.len()));
    let waypoints: Vec<(f64, f64)> = points.iter().map(|p| (p[0], p[1])).collect();
    match within_a_minute(Box::pin(engine::play_route(&udid, &waypoints, speed))).await {
        Ok(()) => {
            let trip = json!({ "points": points, "speed": speed, "start": now_ms() });
            let rest = json!({ "lat": paused["lat"], "lon": paused["lon"], "name": last["name"], "trip": trip });
            edit_state(|state| {
                state.insert(udid, rest);
            });
            Reply { ok: true, message: "On the move again".into() }
        }
        Err(e) => {
            log(&format!("[{}] resume failed: {e}", short(&udid)));
            Reply { ok: false, message: e.to_string() }
        }
    }
}

fn now_ms() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0)
}

#[tauri::command]
async fn reveal_developer_mode(udid: String) -> bool {
    let shown = within_a_minute(Box::pin(engine::reveal_developer_mode(&udid))).await.is_ok();
    if shown {
        log(&format!("[{}] revealed the Developer Mode switch", short(&udid)));
    }
    shown
}

/// place search through openstreetmap's nominatim
#[tauri::command]
async fn search(query: String) -> Value {
    let url = format!("https://nominatim.openstreetmap.org/search?q={}&format=jsonv2&limit=6", encode(&query));
    let results = get_json(&url).await.unwrap_or_default();
    let places: Vec<Value> = results
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|r| {
            let display = r["display_name"].as_str()?;
            let name = r["name"].as_str().filter(|n| !n.is_empty()).unwrap_or(display.split(',').next()?);
            Some(json!({
                "name": name,
                "subtitle": display,
                "lat": r["lat"].as_str()?.parse::<f64>().ok()?,
                "lon": r["lon"].as_str()?.parse::<f64>().ok()?,
            }))
        })
        .collect();
    json!(places)
}

/// the name of the place at a spot clicked on the map
#[tauri::command]
async fn describe(lat: f64, lon: f64) -> Value {
    let url = format!("https://nominatim.openstreetmap.org/reverse?lat={lat}&lon={lon}&format=jsonv2&zoom=18");
    let r = get_json(&url).await.unwrap_or_default();
    json!({
        "name": r["name"].as_str().filter(|n| !n.is_empty()).unwrap_or("Dropped pin"),
        "subtitle": r["display_name"].as_str().unwrap_or(""),
    })
}

/// a newer release on github, if there is one
#[tauri::command]
async fn update() -> Option<Update> {
    let release = get_json(LATEST_RELEASE).await?;
    let latest = release["tag_name"].as_str()?.trim_start_matches('v').to_string();
    let url = release["html_url"].as_str()?.to_string();
    newer(&latest, env!("CARGO_PKG_VERSION")).then_some(Update { version: latest, url })
}

/// downloads the latest changemylocation.exe, checks it's signed with the project's key, swaps it in for this
/// one and restarts, windows lets a running exe be renamed so the old one moves aside and is deleted next launch
#[tauri::command]
async fn install_update(app: tauri::AppHandle) -> Result<(), String> {
    if !cfg!(windows) {
        return Err("Updates install themselves only in the Windows app.".into());
    }
    let exe = download(&format!("{LATEST_DOWNLOAD}changemylocation.exe")).await?;
    let signature = download(&format!("{LATEST_DOWNLOAD}changemylocation.exe.sig")).await?;
    verify(&exe, &signature)?;
    let current = std::env::current_exe().map_err(|e| e.to_string())?;
    let fresh = current.with_extension("new");
    fs::write(&fresh, &exe).map_err(|e| format!("Couldn't save the update: {e}"))?;
    let old = current.with_extension("old");
    let _ = fs::remove_file(&old);
    fs::rename(&current, &old).map_err(|e| format!("Couldn't replace the app: {e}"))?;
    fs::rename(&fresh, &current).map_err(|e| format!("Couldn't replace the app: {e}"))?;
    log("installed an update; restarting");
    std::process::Command::new(&current).spawn().map_err(|e| e.to_string())?;
    app.exit(0);
    Ok(())
}

/// opens a changemylocation page on github, or tailscale's download page, in the browser
#[tauri::command]
fn open_page(url: String) {
    if !url.starts_with("https://github.com/meekwilliam/changemylocation/") && url != "https://tailscale.com/download" {
        return;
    }
    let opener = if cfg!(windows) { "explorer" } else { "open" };
    let _ = std::process::Command::new(opener).arg(&url).spawn();
}

fn verify(data: &[u8], signature: &[u8]) -> Result<(), String> {
    let refuse = || "The update isn't signed by changemylocation, so it wasn't installed.".to_string();
    let key: [u8; 32] = BASE64.decode(UPDATE_KEY).ok().and_then(|k| k.try_into().ok()).ok_or_else(refuse)?;
    let key = ed25519_dalek::VerifyingKey::from_bytes(&key).map_err(|_| refuse())?;
    let signature = BASE64.decode(String::from_utf8_lossy(signature).trim()).map_err(|_| refuse())?;
    let signature = ed25519_dalek::Signature::from_slice(&signature).map_err(|_| refuse())?;
    key.verify_strict(data, &signature).map_err(|_| refuse())
}

fn request(url: &str) -> HttpRequest {
    HttpRequest::get(url).header("User-Agent", USER_AGENT)
}

async fn get_json(url: &str) -> Option<Value> {
    let response = Box::pin(request(url).send()).await.ok()?;
    if response.status != 200 {
        return None;
    }
    response.json().ok()
}

async fn download(url: &str) -> Result<Vec<u8>, String> {
    let response = Box::pin(request(url).send()).await.map_err(|e| format!("Couldn't download the update: {e}"))?;
    if response.status != 200 {
        return Err(format!("Couldn't download the update (HTTP {}).", response.status));
    }
    Ok(response.body)
}

/// compares version numbers like 1.10 and 1.9 by their parts
fn newer(a: &str, b: &str) -> bool {
    let parts = |v: &str| v.split('.').map(|p| p.parse::<u32>().unwrap_or(0)).collect::<Vec<_>>();
    let (mut x, mut y) = (parts(a), parts(b));
    let n = x.len().max(y.len());
    x.resize(n, 0);
    y.resize(n, 0);
    x > y
}

/// percent-encodes a search query for a url
fn encode(text: &str) -> String {
    text.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

fn state_path() -> PathBuf {
    engine::app_dir().join("state.json")
}

fn load_state() -> Map<String, Value> {
    fs::read(state_path()).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

fn edit_state(change: impl FnOnce(&mut Map<String, Value>)) {
    let mut state = load_state();
    change(&mut state);
    let _ = fs::create_dir_all(engine::app_dir());
    let _ = fs::write(state_path(), serde_json::to_vec_pretty(&state).unwrap_or_default());
}

fn log(line: &str) {
    let seconds = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let _ = fs::create_dir_all(engine::app_dir());
    if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(engine::app_dir().join("changemylocation.log")) {
        let _ = writeln!(f, "{seconds} {line}");
    }
}

fn main() {
    // an update leaves the previous exe beside this one, it isn't running any more
    if let Ok(exe) = std::env::current_exe() {
        let _ = fs::remove_file(exe.with_extension("old"));
    }
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![
            phones,
            away_phones,
            spots,
            set_up_away,
            forget_away,
            set,
            clear,
            plan_route,
            start_route,
            wander,
            pause,
            resume,
            reveal_developer_mode,
            search,
            describe,
            update,
            install_update,
            open_page
        ])
        .run(tauri::generate_context!())
        .expect("couldn't start changemylocation");
}
