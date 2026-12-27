//! changemylocation's engine, talks to iphones directly with no xcode and no python, hands them a location to hold
//!
//! set location calls the phone's coredevice location service over apple's developer tunnel, the phone's own
//! `dtlocationd` then runs the simulation with nothing connected, until reset or a restart, the tunnel runs on a
//! userspace tcp stack so nothing needs admin rights, the iphone is reached through apple's device service,
//! `usbmuxd`, which macos has built in and windows gets from the apple devices app

use std::{borrow::Cow, fmt, future::Future, path::PathBuf, time::Duration};

use idevice::{
    IdeviceError, IdeviceService, ReadWrite, RsdService,
    core_device::CoreDeviceServiceClient,
    core_device_proxy::CoreDeviceProxy,
    amfi::AmfiClient,
    lockdown::LockdownClient,
    mobile_image_mounter::ImageMounter,
    provider::{IdeviceProvider, RsdProvider},
    rsd::RsdHandshake,
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection, UsbmuxdDevice},
};

pub mod remote;

const LABEL: &str = "changemylocation";

/// idevice's small http client, for apps built on the engine, place search and update checks
pub use idevice::http;
const FEATURE: &str = "com.apple.coredevice.feature.simulatelocation";
const SET: &str = "com.apple.coredevice.action.setsimulatedlocation";
const CLEAR: &str = "com.apple.coredevice.action.clearsimulatedlocation";
const ROUTE: &str = "com.apple.coredevice.action.startlocationsimulation";

/// apple's personalized developer disk image, the same files xcode ships, mirrored on github
const DDI_URL: &str =
    "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Personalized";
const DDI_FILES: [&str; 3] = ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"];

#[derive(Debug)]
pub enum Error {
    /// no iphone with that udid is connected by cable or visible on wi-fi right now
    NotFound(String),
    /// something the iphone or apple's servers answered with
    Device(IdeviceError),
    /// the same with no clearer explanation, and what we were doing at the time, on its own it only says a socket failed
    During(&'static str, IdeviceError),
    /// the iphone no longer accepts this computer's pairing for use away from home
    Refused,
    Other(String),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::NotFound(udid) => write!(f, "Can't reach the iPhone {udid}. Unlock it, or plug it in."),
            Error::Device(IdeviceError::DeviceLocked) => f.write_str(
                "Unlock the iPhone. After a restart, it has to be unlocked once to load its developer tools.",
            ),
            Error::Device(IdeviceError::DeveloperModeNotEnabled) => {
                f.write_str("Turn on Developer Mode on the iPhone: Settings › Privacy & Security › Developer Mode.")
            }
            Error::Device(IdeviceError::InvalidHostID) => f.write_str("This iPhone doesn't trust this computer yet. Plug it in, unlock it, and tap Trust."),
            Error::Device(IdeviceError::Timeout) => f.write_str("The iPhone stopped answering. Unlock it, or plug it in."),
            Error::Device(e) => write!(f, "{e}"),
            Error::During(step, e) => {
                write!(f, "Something went wrong while {step}: {e}")?;
                // the cause is the useful half, like a closed connection or a timeout
                std::error::Error::source(e).map_or(Ok(()), |cause| write!(f, " ({cause})"))
            }
            Error::Refused => f.write_str("The iPhone doesn't recognize this computer anymore. Plug it in and set up Tailscale again."),
            Error::Other(s) => f.write_str(s),
        }
    }
}

impl std::error::Error for Error {}

impl From<IdeviceError> for Error {
    fn from(e: IdeviceError) -> Self {
        Error::Device(e)
    }
}

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error::Other(e.to_string())
    }
}

pub type Result<T> = std::result::Result<T, Error>;

/// names the step a device error happened in, unless the error already has its own explanation
pub(crate) trait During<T> {
    fn during(self, step: &'static str) -> Result<T>;
}

impl<T, E: Into<Error>> During<T> for std::result::Result<T, E> {
    fn during(self, step: &'static str) -> Result<T> {
        self.map_err(|e| match e.into() {
            Error::Device(
                e @ (IdeviceError::DeviceLocked
                | IdeviceError::DeveloperModeNotEnabled
                | IdeviceError::InvalidHostID
                | IdeviceError::Timeout),
            ) => Error::Device(e),
            Error::Device(e) => Error::During(step, e),
            e => e,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Link {
    Usb,
    WiFi,
    /// at its saved address, over tailscale or another private network
    Away,
}

#[derive(Debug, Clone)]
pub struct Phone {
    pub udid: String,
    pub name: String,
    pub link: Link,
    /// whether developer mode is on, when the phone says
    pub developer_mode: Option<bool>,
}

/// the iphones apple's device service sees, one entry each, by cable when both are available
pub async fn phones() -> Result<Vec<Phone>> {
    let mut found: Vec<Phone> = Vec::new();
    for device in devices().await? {
        let link = match device.connection_type {
            Connection::Usb => Link::Usb,
            Connection::Network(_) => Link::WiFi,
            Connection::Unknown(_) => continue,
        };
        if let Some(phone) = found.iter_mut().find(|p| p.udid == device.udid) {
            if link == Link::Usb {
                phone.link = Link::Usb;
            }
            continue;
        }
        let provider = device.to_provider(UsbmuxdAddr::default(), LABEL);
        let name = device_name(&provider)
            .await
            .unwrap_or_else(|| format!("iPhone {}", short_udid(&device.udid)));
        let developer_mode = developer_mode(&provider).await;
        found.push(Phone { udid: device.udid, name, link, developer_mode });
    }
    found.sort_by_key(|p| p.name.to_lowercase());
    Ok(found)
}

/// hands the spot to the phone, which then holds it on its own until reset or a restart
pub async fn set_location(udid: &str, latitude: f64, longitude: f64) -> Result<()> {
    let mut input = plist::Dictionary::new();
    input.insert("latitude".into(), plist::Value::Real(latitude));
    input.insert("longitude".into(), plist::Value::Real(longitude));
    invoke(udid, SET, input).await
}

/// hands the phone a route to travel at `speed` metres a second, the phone moves along it on its own and stays at
/// the last point when it gets there, until reset or a restart
pub async fn play_route(udid: &str, waypoints: &[(f64, f64)], speed: f64) -> Result<()> {
    if waypoints.len() < 2 || !speed.is_finite() || speed <= 0.0 {
        return Err(Error::Other("A route needs a start, an end and a speed.".into()));
    }
    if !waypoints.iter().all(|&(lat, lon)| lat.abs() <= 90.0 && lon.abs() <= 180.0) {
        return Err(Error::Other("A route point is off the map.".into()));
    }
    let points = thin(waypoints)
        .iter()
        .map(|&(latitude, longitude)| {
            let mut point = plist::Dictionary::new();
            point.insert("latitude".into(), plist::Value::Real(latitude));
            point.insert("longitude".into(), plist::Value::Real(longitude));
            plist::Value::Dictionary(point)
        })
        .collect();
    let mut distance = plist::Dictionary::new();
    distance.insert("_0".into(), plist::Value::Real(ROUTE_STEP_METRES));
    let mut pacing = plist::Dictionary::new();
    pacing.insert("distance".into(), plist::Value::Dictionary(distance));
    let mut input = plist::Dictionary::new();
    input.insert("waypoints".into(), plist::Value::Array(points));
    input.insert("speed".into(), plist::Value::Real(speed));
    input.insert("pacing".into(), plist::Value::Dictionary(pacing));
    invoke(udid, ROUTE, input).await
}

const ROUTE_STEP_METRES: f64 = 5.0;
const MAX_ROUTE_POINTS: usize = 1500;

/// drops points closer together than a few metres, and evenly thins very long routes, the phone only needs the turns
fn thin(points: &[(f64, f64)]) -> Vec<(f64, f64)> {
    let mut kept = vec![points[0]];
    for &p in &points[1..points.len() - 1] {
        if metres(*kept.last().unwrap(), p) >= 3.0 {
            kept.push(p);
        }
    }
    kept.push(points[points.len() - 1]);
    if kept.len() > MAX_ROUTE_POINTS {
        // the last point goes back on after, so leave room for it
        let step = (kept.len() - 1).div_ceil(MAX_ROUTE_POINTS - 1);
        let last = kept[kept.len() - 1];
        kept = kept.into_iter().step_by(step).collect();
        if kept.last() != Some(&last) {
            kept.push(last);
        }
    }
    kept
}

/// walking pace while wandering, metres a second
pub const WANDER_SPEED: f64 = 0.7;
const WANDER_RADIUS_METRES: f64 = 40.0;
const WANDER_POINTS: usize = 1500;

/// a slow random walk that stays within a small circle around the spot, to hand to `play_route`, it lasts hours
/// since the phone can't loop a route, short steps now and then read as pausing to look around
pub fn wander_route(latitude: f64, longitude: f64) -> Vec<(f64, f64)> {
    let mut random = Random::new();
    // metres east and north of the spot
    let (mut x, mut y) = (0.0_f64, 0.0_f64);
    let mut heading = random.between(0.0, std::f64::consts::TAU);
    let mut points = vec![(latitude, longitude)];
    let metres_per_degree_lat = 111_320.0;
    let metres_per_degree_lon = 111_320.0 * latitude.to_radians().cos().max(0.01);
    while points.len() < WANDER_POINTS {
        let lingering = random.between(0.0, 1.0) < 0.2;
        let step = if lingering { random.between(3.5, 6.0) } else { random.between(8.0, 22.0) };
        heading += random.between(-1.0, 1.0);
        let (mut nx, mut ny) = (x + step * heading.cos(), y + step * heading.sin());
        if nx.hypot(ny) > WANDER_RADIUS_METRES {
            // turn back towards the middle, off to one side so it doesn't pace a straight line
            heading = (-y).atan2(-x) + random.between(-0.8, 0.8);
            (nx, ny) = (x + step * heading.cos(), y + step * heading.sin());
        }
        (x, y) = (nx, ny);
        // wrap round the date line and stop at the poles so every point stays on the map
        let lon = (longitude + x / metres_per_degree_lon + 540.0).rem_euclid(360.0) - 180.0;
        points.push(((latitude + y / metres_per_degree_lat).clamp(-90.0, 90.0), lon));
    }
    points
}

/// xorshift seeded from the clock, plenty for picking wander steps
struct Random(u64);

impl Random {
    fn new() -> Self {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(1);
        Random((nanos as u64) | 1)
    }

    fn between(&mut self, low: f64, high: f64) -> f64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        low + (self.0 >> 11) as f64 / (1u64 << 53) as f64 * (high - low)
    }
}

fn metres(a: (f64, f64), b: (f64, f64)) -> f64 {
    let (lat1, lat2) = (a.0.to_radians(), b.0.to_radians());
    let dlat = lat2 - lat1;
    let dlon = (b.1 - a.1).to_radians();
    let h = (dlat / 2.0).sin().powi(2) + lat1.cos() * lat2.cos() * (dlon / 2.0).sin().powi(2);
    2.0 * 6_371_000.0 * h.sqrt().asin()
}

/// makes the developer mode switch appear in the phone's settings › privacy & security, ios hides it until a
/// developer tool has connected, which on a mac is normally xcode
pub async fn reveal_developer_mode(udid: &str) -> Result<()> {
    let provider = local_provider(udid).await?;
    let mut amfi = AmfiClient::connect(&provider).await?;
    Ok(amfi.reveal_developer_mode_option_in_ui().await?)
}

/// back to the real location
pub async fn clear_location(udid: &str) -> Result<()> {
    invoke(udid, CLEAR, plist::Dictionary::new()).await
}

/// a sleeping phone can leave a connection hanging, give up after a minute so the app never waits forever
pub async fn within_a_minute<T>(action: impl Future<Output = Result<T>>) -> Result<T> {
    tokio::time::timeout(Duration::from_secs(60), action).await.unwrap_or(Err(Error::Device(IdeviceError::Timeout)))
}

/// the last four characters of a udid, enough to tell phones apart in names and logs
pub fn short_udid(udid: &str) -> &str {
    &udid[udid.len().saturating_sub(4)..]
}

async fn devices() -> Result<Vec<UsbmuxdDevice>> {
    let mut usbmuxd = UsbmuxdConnection::default().await?;
    Ok(usbmuxd.get_devices().await?)
}

/// a connection to the phone through apple's device service, preferring the cable over wi-fi
async fn local_provider(udid: &str) -> Result<impl IdeviceProvider> {
    let mut matching: Vec<UsbmuxdDevice> = devices().await?.into_iter().filter(|d| d.udid == udid).collect();
    matching.sort_by_key(|d| !matches!(d.connection_type, Connection::Usb));
    let device = matching.into_iter().next().ok_or_else(|| Error::NotFound(udid.to_string()))?;
    Ok(device.to_provider(UsbmuxdAddr::default(), LABEL))
}

/// reads a lockdown value, starting a paired session if the phone won't answer without one
async fn lockdown_value(provider: &dyn IdeviceProvider, key: &str) -> Result<plist::Value> {
    lockdown_value_in(provider, key, None).await
}

async fn lockdown_value_in(provider: &dyn IdeviceProvider, key: &str, domain: Option<&str>) -> Result<plist::Value> {
    let mut lockdown = LockdownClient::connect(provider).await?;
    match lockdown.get_value(Some(key), domain).await {
        Ok(v) => Ok(v),
        Err(_) => {
            lockdown.start_session(&provider.get_pairing_file().await?).await?;
            Ok(lockdown.get_value(Some(key), domain).await?)
        }
    }
}

async fn developer_mode(provider: &dyn IdeviceProvider) -> Option<bool> {
    lockdown_value_in(provider, "DeveloperModeStatus", Some("com.apple.security.mac.amfi")).await.ok()?.as_boolean()
}

async fn device_name(provider: &dyn IdeviceProvider) -> Option<String> {
    lockdown_value(provider, "DeviceName").await.ok()?.as_string().map(str::to_string)
}

fn has_developer_tools(mounted: &[plist::Value]) -> bool {
    // lookup_image("Personalized") answers NotFound even while the image is mounted, so read the mount list
    mounted.iter().any(|image| {
        image.as_dictionary().and_then(|d| d.get("DiskImageType")).and_then(plist::Value::as_string)
            == Some("Personalized")
    })
}

async fn chip_id(provider: &dyn IdeviceProvider) -> Result<u64> {
    lockdown_value(provider, "UniqueChipID")
        .await?
        .as_unsigned_integer()
        .ok_or_else(|| Error::Other("The iPhone didn't report its chip ID.".into()))
}

/// loads the developer tools on the phone if a restart unloaded them, devicectl does this silently on a mac,
/// over the plain lockdown connection, uploading the 15 mb image works there over usb, the tunnel's userspace
/// tcp stack times out on it, and over wi-fi the phone closes lockdown mid-upload, so that case falls back to
/// `load_developer_tools_tunneled`, returns whether the tools are loaded
async fn load_developer_tools(provider: &dyn IdeviceProvider) -> Result<bool> {
    let mut mounter = ImageMounter::connect(provider).await.during("opening the developer tools service")?;
    if has_developer_tools(&mounter.copy_devices().await.during("checking for developer tools")?) {
        return Ok(true);
    }
    let [image, trust_cache, manifest] = developer_disk_image().await?;
    let chip_id = chip_id(provider).await.during("reading the chip ID")?;
    match mounter.mount_personalized(provider, image, trust_cache, &manifest, None, chip_id).await {
        Ok(()) => {
            eprintln!("Loaded the developer tools on the iPhone.");
            Ok(true)
        }
        Err(IdeviceError::DeviceLocked) => Err(IdeviceError::DeviceLocked.into()),
        Err(e) => {
            let e = Error::During("loading the developer tools", e);
            eprintln!("{e}. Trying another way.");
            Ok(false)
        }
    }
}

/// the same through the developer tunnel, for when lockdown couldn't, like over wi-fi
async fn load_developer_tools_tunneled(
    adapter: &mut impl RsdProvider,
    handshake: &mut RsdHandshake,
) -> Result<()> {
    let mut mounter = ImageMounter::connect_rsd(adapter, handshake).await.during("opening the developer tools service in the tunnel")?;
    if has_developer_tools(&mounter.copy_devices().await.during("checking for developer tools")?) {
        return Ok(());
    }
    let [image, trust_cache, manifest] = developer_disk_image().await?;
    let chip_id = handshake
        .properties
        .get("UniqueChipID")
        .and_then(plist::Value::as_unsigned_integer)
        .ok_or_else(|| Error::Other("The iPhone didn't report its chip ID.".into()))?;
    mounter.mount_personalized_rsd(adapter, handshake, image, trust_cache, &manifest, None, chip_id).await.during("loading the developer tools through the tunnel")?;
    eprintln!("Loaded the developer tools on the iPhone.");
    Ok(())
}

/// apple's developer disk image files, downloaded once and cached
async fn developer_disk_image() -> Result<[Vec<u8>; 3]> {
    let dir = app_dir().join("DeveloperDiskImage");
    tokio::fs::create_dir_all(&dir).await?;
    let mut files: Vec<Vec<u8>> = Vec::new();
    for name in DDI_FILES {
        let path = dir.join(name);
        let bytes = match tokio::fs::read(&path).await {
            Ok(bytes) if !bytes.is_empty() => bytes,
            _ => {
                let response = idevice::http::get(format!("{DDI_URL}/{name}")).await.during("downloading Apple's developer files")?;
                if response.status != 200 {
                    return Err(Error::Other(format!(
                        "Couldn't download Apple's developer files ({name}: HTTP {}). Check the internet connection.",
                        response.status
                    )));
                }
                tokio::fs::write(&path, &response.body).await?;
                response.body
            }
        };
        files.push(bytes);
    }
    Ok(files.try_into().expect("three files"))
}

/// where changemylocation keeps its files, %APPDATA%\changemylocation on windows,
/// ~/Library/Application Support/changemylocation on a mac
pub fn app_dir() -> PathBuf {
    let base = dirs::data_dir().unwrap_or_else(std::env::temp_dir);
    let dir = base.join("changemylocation");
    // downloaded before the rename from imsomeeked, reuse it instead of fetching it again
    let old = base.join("imsomeeked");
    if !dir.exists() && old.is_dir() {
        let _ = std::fs::rename(&old, &dir);
    }
    dir
}

/// opens apple's developer tunnel to the phone, makes sure the developer tools are loaded, and calls one location
/// action on its coredevice location service, a phone that isn't here is tried at its saved address
async fn invoke(udid: &str, action: &str, input: plist::Dictionary) -> Result<()> {
    let (mut adapter, mut handshake) = match local_provider(udid).await {
        Ok(provider) => {
            let loaded = load_developer_tools(&provider).await?;
            let proxy = CoreDeviceProxy::connect(&provider).await.during("opening the developer tunnel")?;
            let rsd_port = proxy.tunnel_info().server_rsd_port;
            let mut adapter = proxy.create_software_tunnel().during("starting the developer tunnel")?.to_async_handle();
            let stream = adapter.connect(rsd_port).await.during("connecting through the developer tunnel")?;
            let mut handshake = RsdHandshake::new(stream).await.during("listing the iPhone's developer services")?;
            if !loaded {
                load_developer_tools_tunneled(&mut adapter, &mut handshake).await?;
            }
            (adapter, handshake)
        }
        Err(not_here) => {
            let Some((mut adapter, mut handshake)) = remote::connect(udid).await? else { return Err(not_here) };
            load_developer_tools_tunneled(&mut adapter, &mut handshake).await?;
            (adapter, handshake)
        }
    };
    let mut service = SimulateLocation::connect_rsd(&mut adapter, &mut handshake).await.during("opening the location service")?;
    service.0.invoke_with_plist_action(FEATURE, input, action).await.during("talking to the location service")?;
    Ok(())
}

/// the phone's coredevice location service, idevice's own client only lists scenarios so this one sets and clears
struct SimulateLocation(CoreDeviceServiceClient<Box<dyn ReadWrite>>);

impl RsdService for SimulateLocation {
    fn rsd_service_name() -> Cow<'static, str> {
        Cow::Borrowed("com.apple.coredevice.locationservice")
    }

    async fn from_stream(stream: Box<dyn ReadWrite>) -> std::result::Result<Self, IdeviceError> {
        Ok(Self(CoreDeviceServiceClient::new(stream).await?))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn errors_name_their_step() {
        let closed = || IdeviceError::Socket(std::io::Error::other("closed"));
        let e = Err::<(), _>(closed()).during("opening the developer tunnel").unwrap_err();
        assert_eq!(e.to_string(), "Something went wrong while opening the developer tunnel: device socket io failed (closed)");
        // the first step to name it wins, and clear errors keep their own words
        assert!(Err::<(), _>(e).during("another step").unwrap_err().to_string().contains("opening the developer tunnel"));
        let locked = Err::<(), _>(IdeviceError::DeviceLocked).during("opening the developer tunnel").unwrap_err();
        assert!(locked.to_string().starts_with("Unlock the iPhone"));
    }
}
