//! reaching a phone away from this network, over a private network like tailscale
//!
//! apple's device service finds phones over bonjour, which doesn't cross tailscale, and the phone hangs up on the
//! trust that service uses there, so this pairs a second time, over the cable or the home wi-fi, for the developer
//! tunnel ios serves to other macs, then connects to the phone's address itself, ios only answers while the phone is
//! on some wi-fi, never on mobile data alone

use std::{
    net::{IpAddr, SocketAddr},
    path::PathBuf,
    time::Duration,
};

use idevice::{
    IdeviceError, IdeviceService,
    remote_pairing::{
        RemotePairingClient, RemotePairingLockdownService, RpPairingFile, RpPairingSocket,
        connect_tls_psk_tunnel_native, errors::RemotePairingError,
    },
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use serde::{Deserialize, Serialize};
use tokio::net::TcpStream;

use crate::{During, Error, LABEL, Link, Phone, Result, app_dir, device_name, local_provider};

/// where most phones listen, some use another port, which bonjour tells us while pairing
const USUAL_PORT: u16 = 49152;
/// listing doesn't stall longer than this on a phone that's off
const GLANCE: Duration = Duration::from_secs(5);
/// a dozing phone can take several seconds to answer the first time
const PATIENT: Duration = Duration::from_secs(15);

/// a phone paired for use away from home
#[derive(Serialize, Deserialize)]
struct Saved {
    name: String,
    /// an ip or a name like iphone.tail1234.ts.net
    address: String,
    port: u16,
    /// the private key that lets this computer in, anyone holding it can control the phone's developer services
    key: plist::Data,
}

fn dir() -> PathBuf {
    app_dir().join("remote")
}

fn path(udid: &str) -> PathBuf {
    dir().join(format!("{udid}.plist"))
}

fn load(udid: &str) -> Option<Saved> {
    plist::from_file(path(udid)).ok()
}

/// only this user can read the file, it's never readable by others even while being written
fn save(udid: &str, saved: &Saved) -> Result<()> {
    use std::io::Write;
    std::fs::create_dir_all(dir())?;
    let mut bytes = Vec::new();
    plist::to_writer_xml(&mut bytes, saved).map_err(|e| Error::Other(format!("Couldn't save the pairing: {e}")))?;
    let unfinished = dir().join(format!("{udid}.new"));
    let _ = std::fs::remove_file(&unfinished);
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(&unfinished)?.write_all(&bytes)?;
    Ok(std::fs::rename(unfinished, path(udid))?)
}

/// where the phone was set up to be reached away from home, none if it wasn't
pub fn address(udid: &str) -> Option<String> {
    load(udid).map(|saved| saved.address)
}

/// stops reaching the phone away from home and deletes its key, the phone still lists this computer until it's
/// removed there
pub fn forget(udid: &str) -> Result<()> {
    match std::fs::remove_file(path(udid)) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.into()),
        _ => Ok(()),
    }
}

/// pairs with a phone that's plugged in or on this wi-fi, then checks it answers at `address`, the pairing is kept
/// even if that fails so trying again doesn't ask on the phone twice
pub async fn set_up(udid: &str, address: &str) -> Result<()> {
    let address = address.trim();
    let addresses = resolve(address).await?;
    let mut saved = match load(udid) {
        Some(saved) => Saved { address: address.into(), ..saved },
        None => pair(udid, address).await?,
    };
    save(udid, &saved)?;
    let result = open(udid, &saved, &addresses).await;
    if let Err(Error::Refused) = result {
        // the phone forgot this computer, so start over
        saved = pair(udid, address).await?;
        save(udid, &saved)?;
        open(udid, &saved, &addresses).await?;
        return Ok(());
    }
    result.map(|_| ())
}

async fn pair(udid: &str, address: &str) -> Result<Saved> {
    let provider = local_provider(udid)
        .await
        .map_err(|_| Error::Other("Plug the iPhone in to set this up. It's only needed once.".into()))?;
    let name = device_name(&provider).await.unwrap_or_else(|| "iPhone".into());
    // the id comes from this text and has to differ between computers, or pairing a second one replaces the first
    let mut key = RpPairingFile::generate(&format!("{LABEL} {:?} {}", std::time::SystemTime::now(), std::process::id()));
    let mut client = RemotePairingLockdownService::connect(&provider).await.during("opening the pairing service")?.into_client(LABEL)?;
    // the phone ignores a pairing request until a verify has failed first, which is what connect does with a new key
    client.connect(&mut key, || async { "000000".to_string() }).await.during("pairing")?;
    let port = announced_port(key.alt_irk().unwrap_or_default()).await.unwrap_or(USUAL_PORT);
    Ok(Saved { name, address: address.into(), port, key: plist::Data::new(key.to_bytes()) })
}

/// the port the phone announces on this wi-fi, matched to it by the secret it shared while pairing
#[cfg(target_os = "macos")]
async fn announced_port(alt_irk: &[u8]) -> Option<u16> {
    // dns-sd never stops by itself
    let mut browse = tokio::process::Command::new("/usr/bin/dns-sd")
        .args(["-Z", "_remotepairing._tcp", "local"])
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .ok()?;
    let mut out = browse.stdout.take()?;
    let mut text = Vec::new();
    let _ = tokio::time::timeout(Duration::from_secs(3), tokio::io::AsyncReadExt::read_to_end(&mut out, &mut text)).await;
    port_in(&String::from_utf8_lossy(&text), |id, tag| idevice::remote_pairing::PeerDevice::validate_auth_tag(alt_irk, id, tag))
}

/// windows has no dns-sd, so ask the network directly, answers come straight back to the port we asked from, which
/// windows' firewall lets through
#[cfg(any(test, not(target_os = "macos")))]
async fn asked_port(ours: impl Fn(&str, &str) -> bool) -> Option<u16> {
    let socket = question_socket()?;
    let mut answer = [0; 9000];
    // a dozing phone can miss the first one
    for _ in 0..3 {
        // a standard question for who offers the service, PTR records in class IN
        let mut question = vec![0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0];
        question.extend_from_slice(b"\x0e_remotepairing\x04_tcp\x05local\0\0\x0c\0\x01");
        socket.send_to(&question, "224.0.0.251:5353").await.ok()?;
        let until = tokio::time::Instant::now() + Duration::from_secs(1);
        while let Ok(got) = tokio::time::timeout_at(until, socket.recv_from(&mut answer)).await {
            // windows reports unrelated network errors here, keep listening
            let Ok((length, _)) = got else { continue };
            if let Some(port) = port_in_answer(&answer[..length], &ours) {
                return Some(port);
            }
        }
    }
    None
}

/// asks on the network this computer reaches the internet through, windows may pick tailscale's otherwise
#[cfg(any(test, not(target_os = "macos")))]
fn question_socket() -> Option<tokio::net::UdpSocket> {
    use std::net::{Ipv4Addr, UdpSocket};
    let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).ok()?;
    // connecting a udp socket sends nothing, it only picks the network
    let way_out = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).and_then(|s| {
        s.connect("1.1.1.1:53")?;
        s.local_addr()
    });
    if let Ok(SocketAddr::V4(here)) = way_out {
        let _ = socket2::SockRef::from(&socket).set_multicast_if_v4(here.ip());
    }
    socket.set_nonblocking(true).ok()?;
    tokio::net::UdpSocket::from_std(socket).ok()
}

#[cfg(not(target_os = "macos"))]
async fn announced_port(alt_irk: &[u8]) -> Option<u16> {
    asked_port(|id, tag| idevice::remote_pairing::PeerDevice::validate_auth_tag(alt_irk, id, tag)).await
}

/// picks our phone's port out of a dns answer, anyone on the network can send one, so nothing in it is trusted to
/// be well formed
#[cfg(any(test, not(target_os = "macos")))]
fn port_in_answer(packet: &[u8], ours: impl Fn(&str, &str) -> bool) -> Option<u16> {
    let number = |at: usize| Some(u16::from_be_bytes(packet.get(at..at + 2)?.try_into().ok()?));
    let mut at = 12;
    for _ in 0..number(4)? {
        at = dns_name(packet, at)?.1 + 4;
    }
    let (mut ports, mut found) = (Vec::new(), None);
    for _ in 0..u32::from(number(6)?) + u32::from(number(8)?) + u32::from(number(10)?) {
        let (name, fields) = dns_name(packet, at)?;
        let start = fields + 10;
        at = start + usize::from(number(fields + 8)?);
        let mut data = packet.get(start..at)?;
        match number(fields)? {
            // SRV, priority and weight come before the port
            33 => ports.push((name, number(start + 4)?)),
            // TXT, strings with their length in front
            16 => {
                let (mut id, mut tag) = (None, None);
                while let Some((&length, rest)) = data.split_first() {
                    let Some((text, rest)) = rest.split_at_checked(length.into()) else { break };
                    let text = String::from_utf8_lossy(text).into_owned();
                    if let Some(v) = text.strip_prefix("identifier=") {
                        id = Some(v.to_string());
                    } else if let Some(v) = text.strip_prefix("authTag=") {
                        tag = Some(v.to_string());
                    }
                    data = rest;
                }
                if id.zip(tag).is_some_and(|(id, tag)| ours(&id, &tag)) {
                    found = Some(name);
                }
            }
            _ => {}
        }
    }
    let found = found?;
    ports.into_iter().find(|(name, _)| *name == found).map(|(_, port)| port)
}

/// a name in a dns packet and where it ends, names can point back at earlier ones
#[cfg(any(test, not(target_os = "macos")))]
fn dns_name(packet: &[u8], mut at: usize) -> Option<(Vec<u8>, usize)> {
    let (mut name, mut end) = (Vec::new(), None);
    // a bad packet could point in circles
    for _ in 0..128 {
        let length = *packet.get(at)?;
        match length {
            0 => return Some((name, end.unwrap_or(at + 1))),
            0xc0.. => {
                end.get_or_insert(at + 2);
                at = usize::from(length & 0x3f) << 8 | usize::from(*packet.get(at + 1)?);
            }
            _ => {
                let next = at + 1 + usize::from(length);
                name.extend(packet.get(at + 1..next)?.to_ascii_lowercase());
                name.push(b'.');
                at = next;
            }
        }
    }
    None
}

/// picks the port out of dns-sd's zone listing, an SRV and a TXT line for each phone
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn port_in(zone: &str, ours: impl Fn(&str, &str) -> bool) -> Option<u16> {
    let field = |line: &str, name: &str| Some(line.split_once(&format!("\"{name}="))?.1.split_once('"')?.0.to_string());
    let service = zone.lines().filter(|l| l.contains(" TXT ")).find_map(|line| {
        ours(&field(line, "identifier")?, &field(line, "authTag")?).then(|| line.split_whitespace().next())?
    })?;
    let srv = zone.lines().find(|l| l.starts_with(service) && l.contains(" SRV "))?;
    srv.split_once(" SRV ")?.1.split_whitespace().nth(2)?.parse().ok()
}

/// the set-up phones answering at their addresses right now, tried at once so ones that are off don't add up
pub async fn phones() -> Vec<Phone> {
    let udids = std::fs::read_dir(dir()).into_iter().flatten().flatten().filter_map(|file| {
        Some(file.file_name().to_str()?.strip_suffix(".plist")?.to_string())
    });
    let tries: Vec<_> = udids
        .map(|udid| {
            tokio::spawn(async move {
                let saved = load(&udid)?;
                let addresses = resolve(&saved.address).await.ok()?;
                dial(&addresses, saved.port, GLANCE).await?;
                Some(Phone { udid, name: saved.name, link: Link::Away, developer_mode: None })
            })
        })
        .collect();
    let mut found = Vec::new();
    for phone in tries {
        found.extend(phone.await.ok().flatten());
    }
    found
}

async fn dial(addresses: &[IpAddr], port: u16, wait: Duration) -> Option<(TcpStream, IpAddr)> {
    for &ip in addresses {
        if let Ok(Ok(stream)) = tokio::time::timeout(wait, TcpStream::connect(SocketAddr::new(ip, port))).await {
            return Some((stream, ip));
        }
    }
    None
}

/// opens apple's developer tunnel to the phone at its saved address, none if it was never set up
pub(crate) async fn connect(udid: &str) -> Result<Option<(AdapterHandle, RsdHandshake)>> {
    let Some(saved) = load(udid) else { return Ok(None) };
    let addresses = resolve(&saved.address).await?;
    open(udid, &saved, &addresses).await.map(Some)
}

async fn open(udid: &str, saved: &Saved, addresses: &[IpAddr]) -> Result<(AdapterHandle, RsdHandshake)> {
    let (stream, ip) = dial(addresses, saved.port, PATIENT).await.ok_or_else(|| {
        Error::Other(format!(
            "No answer from the iPhone at {}. Unlock it, and check that it's on Wi-Fi with Tailscale connected on both. Mobile data alone doesn't work.",
            saved.address
        ))
    })?;
    let mut key = RpPairingFile::from_bytes(saved.key.as_ref())?;
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), LABEL);
    client.attempt_pair_verify().await.during("greeting the iPhone")?;
    // idevice's connect() would start a new pairing here if the phone says no, which should only happen in set up
    client.validate_pairing(&mut key).await.map_err(|e| match e {
        IdeviceError::RemotePairing(RemotePairingError::PairVerifyFailed) => Error::Refused,
        e => Error::During("checking the pairing", e),
    })?;
    let port = client.create_tcp_listener().await.during("asking for a developer tunnel")?;
    let tunnel = connect_tls_psk_tunnel_native(TcpStream::connect(SocketAddr::new(ip, port)).await?, client.encryption_key())
        .await
        .during("opening the developer tunnel")?;
    let info = tunnel.info.clone();
    let parse = |ip: &str| ip.parse::<IpAddr>().map_err(|_| Error::Other("The iPhone gave a bad tunnel address.".into()));
    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), parse(&info.client_address)?, parse(&info.server_address)?);
    adapter.set_mss((info.mtu as usize).saturating_sub(60));
    let mut adapter = adapter.to_async_handle();
    let rsd = adapter.connect(info.server_rsd_port).await.during("connecting through the developer tunnel")?;
    let handshake = RsdHandshake::new(rsd).await.during("listing the iPhone's developer services")?;
    if handshake.properties.get("UniqueDeviceID").and_then(plist::Value::as_string) != Some(udid) {
        return Err(Error::Other(format!("{} is a different iPhone.", saved.address)));
    }
    Ok((adapter, handshake))
}

async fn resolve(address: &str) -> Result<Vec<IpAddr>> {
    let found: Vec<IpAddr> = match address.parse() {
        Ok(ip) => vec![ip],
        Err(_) => tokio::time::timeout(GLANCE, tokio::net::lookup_host((address, 0)))
            .await
            .ok()
            .and_then(|r| r.ok())
            .map(|all| all.map(|a| a.ip()).collect())
            .unwrap_or_default(),
    };
    if found.is_empty() {
        return Err(Error::Other(format!("Couldn't find {address}. Try the iPhone's IP address from the Tailscale app.")));
    }
    let private: Vec<IpAddr> = found.into_iter().filter(is_private).collect();
    if private.is_empty() {
        return Err(Error::Other(
            "That address isn't on a private network. Use the iPhone's Tailscale address, it usually starts with 100.".into(),
        ));
    }
    Ok(private)
}

/// home networks and vpns only, a phone's developer services should never be reached over the open internet
fn is_private(ip: &IpAddr) -> bool {
    match ip {
        // 100.64.0.0/10 is tailscale's range
        IpAddr::V4(v4) => v4.is_private() || (v4.octets()[0] == 100 && v4.octets()[1] & 0xc0 == 64),
        // fc00::/7, tailscale's fd7a:115c:a1e0:: is in it
        IpAddr::V6(v6) => v6.is_unique_local(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_private_addresses() {
        for ok in ["100.64.0.1", "100.101.102.103", "100.127.255.254", "192.168.1.5", "10.0.0.2", "172.16.0.1", "fd7a:115c:a1e0::1"] {
            assert!(is_private(&ok.parse().unwrap()), "{ok}");
        }
        for bad in ["100.63.0.1", "100.128.0.1", "8.8.8.8", "172.32.0.1", "127.0.0.1", "0.0.0.0", "2001:4860:4860::8888", "::1"] {
            assert!(!is_private(&bad.parse().unwrap()), "{bad}");
        }
    }

    #[test]
    fn finds_the_right_phones_port() {
        let zone = r#"
_remotepairing._tcp        PTR     AAAA._remotepairing._tcp
AAAA._remotepairing._tcp SRV     0 0 49152 Other.local. ; Replace with unicast FQDN of target host
AAAA._remotepairing._tcp TXT     "identifier=AAAA" "authTag=one" "ver=26"
_remotepairing._tcp        PTR     BBBB._remotepairing._tcp
BBBB._remotepairing._tcp SRV     0 0 55744 Mine.local. ; Replace with unicast FQDN of target host
BBBB._remotepairing._tcp TXT     "identifier=BBBB" "authTag=two" "ver=26"
"#;
        assert_eq!(port_in(zone, |id, tag| id == "BBBB" && tag == "two"), Some(55744));
        assert_eq!(port_in(zone, |_, _| false), None);
    }

    /// two phones in one answer, named by pointing back at the question like real ones
    fn answer() -> Vec<u8> {
        let mut p = vec![0, 1, 0x84, 0, 0, 1, 0, 0, 0, 0, 0, 4];
        p.extend(b"\x0e_remotepairing\x04_tcp\x05local\0\0\x0c\0\x01");
        for (id, tag, port) in [("AAAA", "one", 49152_u16), ("BBBB", "two", 55744)] {
            let name = [b"\x04", id.as_bytes(), b"\xc0\x0c"].concat();
            let srv = [&[0; 4][..], &port.to_be_bytes(), b"\x04mine\0"].concat();
            let txt: Vec<u8> = [format!("identifier={id}"), format!("authTag={tag}")]
                .iter()
                .flat_map(|t| [&[t.len() as u8], t.as_bytes()].concat())
                .collect();
            for (kind, data) in [(33, srv), (16, txt)] {
                p.extend(&name);
                p.extend([0, kind, 0x80, 1, 0, 0, 0, 10, 0, data.len() as u8]);
                p.extend(data);
            }
        }
        p
    }

    #[test]
    fn finds_the_right_phones_port_without_dns_sd() {
        assert_eq!(port_in_answer(&answer(), |id, tag| id == "BBBB" && tag == "two"), Some(55744));
        assert_eq!(port_in_answer(&answer(), |_, _| false), None);
    }

    #[test]
    fn survives_broken_answers() {
        let whole = answer();
        for end in 0..whole.len() {
            port_in_answer(&whole[..end], |_, _| true);
        }
        for at in 0..whole.len() {
            for byte in [0, 1, 0x3f, 0xc0, 0xff] {
                let mut bad = whole.clone();
                bad[at] = byte;
                port_in_answer(&bad, |_, _| true);
            }
        }
        // a name pointing at itself
        assert_eq!(dns_name(&[0xc0, 0], 0), None);
    }

    /// needs an iphone on this wi-fi
    #[tokio::test]
    #[ignore]
    async fn an_iphone_here_answers() {
        assert!(asked_port(|_, _| true).await.is_some());
    }
}
