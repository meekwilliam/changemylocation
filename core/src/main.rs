//! `changemylocation-cli`, the engine from the command line
//!
//!     changemylocation-cli list                     one phone per line, udid<TAB>name<TAB>usb|wifi<TAB>devmode
//!                                                   devmode is on, off or unknown
//!     changemylocation-cli set <udid> <lat> <lon>   hand the phone a location to hold
//!     changemylocation-cli clear <udid>             back to the real location
//!     changemylocation-cli reveal-developer-mode <udid>   show the developer mode switch in the phone's settings
//!     changemylocation-cli away                     the same for set-up phones answering at their saved address
//!     changemylocation-cli set-up-away <udid> <ip or name>   pair for reaching the phone there over tailscale
//!     changemylocation-cli forget-away <udid>       stop reaching it there
//!     changemylocation-cli route <udid> <speed> <lat,lon> <lat,lon>...   move along waypoints at speed m/s
//!     changemylocation-cli wander <udid> <lat> <lon> [radius in metres]   walk slowly around a small area, prints speed then the points

use std::process::ExitCode;

use changemylocation_core::{
    Link, Phone, WANDER_RADIUS_METRES, WANDER_SPEED, clear_location, phones, play_route, remote, reveal_developer_mode, set_location, wander_route,
    within_a_minute,
};

const USAGE: &str = "usage: changemylocation-cli list | set <udid> <lat> <lon> | clear <udid> | reveal-developer-mode <udid> | away | set-up-away <udid> <ip or name> | forget-away <udid> | route <udid> <speed> <lat,lon>... | wander <udid> <lat> <lon> [radius in metres]";

#[tokio::main]
async fn main() -> ExitCode {
    // RUST_LOG=debug shows what the iphone and apple's servers answered at each step
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_writer(std::io::stderr)
        .init();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let result = match args.as_slice() {
        ["list"] => phones().await.map(print),
        ["away"] => {
            print(remote::phones().await);
            Ok(())
        }
        ["set-up-away", udid, address] => within_a_minute(remote::set_up(udid, address)).await,
        ["forget-away", udid] => remote::forget(udid),
        ["set", udid, lat, lon] => match (lat.parse(), lon.parse()) {
            (Ok(lat), Ok(lon)) => within_a_minute(set_location(udid, lat, lon)).await,
            _ => return usage(),
        },
        ["clear", udid] => within_a_minute(clear_location(udid)).await,
        ["reveal-developer-mode", udid] => within_a_minute(reveal_developer_mode(udid)).await,
        ["route", udid, speed, points @ ..] if points.len() >= 2 => {
            let parsed: Option<Vec<(f64, f64)>> = points
                .iter()
                .map(|p| {
                    let (lat, lon) = p.split_once(',')?;
                    Some((lat.parse().ok()?, lon.parse().ok()?))
                })
                .collect();
            match (speed.parse(), parsed) {
                (Ok(speed), Some(points)) => within_a_minute(play_route(udid, &points, speed)).await,
                _ => return usage(),
            }
        }
        ["wander", udid, lat, lon, radius @ ..] if radius.len() < 2 => match (
            lat.parse(),
            lon.parse(),
            radius.first().map_or(Ok(WANDER_RADIUS_METRES), |r| r.parse()),
        ) {
            (Ok(lat), Ok(lon), Ok(radius)) if (5.0..=5000.0).contains(&radius) => {
                let points = wander_route(lat, lon, radius);
                let result = within_a_minute(play_route(udid, &points, WANDER_SPEED)).await;
                if result.is_ok() {
                    // the app draws the phone moving along these
                    println!("{WANDER_SPEED}");
                    for (lat, lon) in points {
                        println!("{lat:.6},{lon:.6}");
                    }
                }
                result
            }
            _ => return usage(),
        },
        _ => return usage(),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::FAILURE
        }
    }
}

fn print(phones: Vec<Phone>) {
    for p in phones {
        let link = match p.link {
            Link::Usb => "usb",
            Link::WiFi => "wifi",
            Link::Away => "away",
        };
        let devmode = match p.developer_mode {
            Some(true) => "on",
            Some(false) => "off",
            None => "unknown",
        };
        println!("{}\t{}\t{link}\t{devmode}", p.udid, p.name);
    }
}

fn usage() -> ExitCode {
    eprintln!("{USAGE}");
    ExitCode::from(2)
}
