//! Which local network this Mac is on, as an opaque fingerprint.
//!
//! Quick Share auto-accept trusts the paired phone's *network address*. An
//! address only means something on the network it was seen on: `192.168.1.20`
//! at home is the phone, and in a café it is a stranger. So the setting
//! remembers the network it was turned on in and is inert everywhere else.
//!
//! The network is identified by its IPv4 default gateway: the router's address
//! *and* its hardware (MAC) address. The address alone would not do
//! (`192.168.1.1` is every second router); the pair is, for practical purposes,
//! one router. The Wi-Fi name is not used: macOS only reveals it to apps with
//! Location permission. What is stored is a SHA-256 of the pair, so the config
//! file does not carry the router's MAC.
//!
//! Anything that cannot be read (no IPv4 default route, the gateway not in the
//! ARP table) is "unknown", and unknown never matches.

use sha2::{Digest, Sha256};
use std::net::Ipv4Addr;
use std::time::Duration;

/// The default gateway out of `netstat -rn -f inet`: the first `default` route
/// through a real interface whose gateway is an address. A VPN's default route
/// (`default  link#27  UCSIg  utun12`) names no gateway and is skipped, so the
/// physical network is still found while a VPN is up.
pub fn parse_default_gateway(netstat: &str) -> Option<(Ipv4Addr, String)> {
    netstat.lines().find_map(|line| {
        let mut cols = line.split_whitespace();
        if cols.next()? != "default" {
            return None;
        }
        let gateway: Ipv4Addr = cols.next()?.parse().ok()?;
        let _flags = cols.next()?;
        let netif = cols.next()?;
        let physical = netif.starts_with("en") || netif.starts_with("bridge");
        (physical && !gateway.is_unspecified() && !gateway.is_loopback()).then(|| (gateway, netif.to_string()))
    })
}

/// The MAC out of `arp -n <ip>` (`? (192.168.1.1) at a4:2b:b0:1:2:3 on en0 …`),
/// as six lower-case two-digit octets. `(incomplete)` and anything else is `None`.
pub fn parse_arp_mac(arp: &str) -> Option<String> {
    let mut words = arp.split_whitespace();
    while let Some(w) = words.next() {
        if w == "at" {
            return normalize_mac(words.next()?);
        }
    }
    None
}

fn normalize_mac(raw: &str) -> Option<String> {
    let parts: Vec<&str> = raw.split(':').collect();
    if parts.len() != 6 {
        return None;
    }
    let mut octets = Vec::with_capacity(6);
    for p in parts {
        if p.is_empty() || p.len() > 2 {
            return None;
        }
        octets.push(u8::from_str_radix(p, 16).ok()?);
    }
    // All-zero and broadcast are not a router.
    if octets.iter().all(|o| *o == 0) || octets.iter().all(|o| *o == 0xff) {
        return None;
    }
    Some(octets.iter().map(|o| format!("{o:02x}")).collect::<Vec<_>>().join(":"))
}

/// The stored form: a hash of the gateway's address and MAC.
pub fn fingerprint(gateway: Ipv4Addr, mac: &str) -> String {
    let digest = Sha256::digest(format!("droiddock-net-v1|{gateway}|{mac}").as_bytes());
    digest.iter().take(16).map(|b| format!("{b:02x}")).collect()
}

/// Whether the network the setting was armed on is the one the Mac is on now.
/// Unknown on either side is never a match.
pub fn same_network(armed: Option<&str>, now: Option<&str>) -> bool {
    matches!((armed, now), (Some(a), Some(n)) if !a.is_empty() && a == n)
}

async fn run(bin: &str, args: &[&str]) -> Option<String> {
    let out = tokio::time::timeout(
        Duration::from_secs(3),
        tokio::process::Command::new(bin).args(args).kill_on_drop(true).output(),
    )
    .await
    .ok()?
    .ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

/// The fingerprint of the network the Mac is on right now, or `None`.
#[cfg(target_os = "macos")]
pub async fn current() -> Option<String> {
    let routes = run("/usr/sbin/netstat", &["-rn", "-f", "inet"]).await?;
    let (gateway, _netif) = parse_default_gateway(&routes)?;
    // `gateway` was parsed as an address above: nothing else reaches the command line.
    let arp = run("/usr/sbin/arp", &["-n", &gateway.to_string()]).await?;
    let mac = parse_arp_mac(&arp)?;
    Some(fingerprint(gateway, &mac))
}

#[cfg(not(target_os = "macos"))]
pub async fn current() -> Option<String> {
    let _ = run;
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    const HOME: &str = "Routing tables\n\nInternet:\n\
Destination        Gateway            Flags               Netif Expire\n\
default            192.168.31.1       UGScg                 en0       \n\
default            link#27            UCSIg              utun12       \n\
127                127.0.0.1          UCS                   lo0       \n\
192.168.31         link#14            UCS                   en0      !\n";

    #[test]
    fn the_default_gateway_is_found() {
        assert_eq!(parse_default_gateway(HOME), Some(("192.168.31.1".parse().unwrap(), "en0".to_string())));
    }

    #[test]
    fn a_vpn_default_route_is_skipped_for_the_physical_one() {
        let vpn_first = "Destination Gateway Flags Netif Expire\n\
default            link#27            UCSg               utun12\n\
default            10.8.0.1           UGScg              utun3\n\
default            192.168.1.254      UGScIg             en1\n";
        assert_eq!(parse_default_gateway(vpn_first), Some(("192.168.1.254".parse().unwrap(), "en1".to_string())));
    }

    #[test]
    fn no_usable_default_route_is_unknown() {
        assert_eq!(parse_default_gateway(""), None);
        assert_eq!(parse_default_gateway("Routing tables\n\nInternet:\nDestination Gateway Flags Netif Expire\n127 127.0.0.1 UCS lo0\n"), None);
        // Only a VPN, only loopback, a malformed line, an unspecified gateway.
        assert_eq!(parse_default_gateway("default link#27 UCSg utun12\n"), None);
        assert_eq!(parse_default_gateway("default 10.8.0.1 UGScg utun3\n"), None);
        assert_eq!(parse_default_gateway("default 127.0.0.1 UGScg en0\n"), None);
        assert_eq!(parse_default_gateway("default 0.0.0.0 UGScg en0\n"), None);
        assert_eq!(parse_default_gateway("default 192.168.1.1\n"), None);
        assert_eq!(parse_default_gateway("defaults 192.168.1.1 UGScg en0\n"), None);
    }

    #[test]
    fn the_gateways_mac_is_read_and_normalised() {
        assert_eq!(
            parse_arp_mac("? (192.168.31.1) at a4:2b:b0:1:2:3 on en0 ifscope [ethernet]\n").as_deref(),
            Some("a4:2b:b0:01:02:03")
        );
        assert_eq!(parse_arp_mac("? (192.168.31.1) at A4:2B:B0:C1:D2:E3 on en0\n").as_deref(), Some("a4:2b:b0:c1:d2:e3"));
    }

    #[test]
    fn an_unresolved_gateway_is_unknown() {
        assert_eq!(parse_arp_mac("? (192.168.31.1) at (incomplete) on en0 ifscope [ethernet]\n"), None);
        assert_eq!(parse_arp_mac("192.168.31.1 (192.168.31.1) -- no entry\n"), None);
        assert_eq!(parse_arp_mac(""), None);
        assert_eq!(parse_arp_mac("? (192.168.31.1) at"), None);
        assert_eq!(parse_arp_mac("? (1.1.1.1) at 0:0:0:0:0:0 on en0"), None);
        assert_eq!(parse_arp_mac("? (1.1.1.1) at ff:ff:ff:ff:ff:ff on en0"), None);
        assert_eq!(parse_arp_mac("? (1.1.1.1) at a4:2b:b0:1:2 on en0"), None);
        assert_eq!(parse_arp_mac("? (1.1.1.1) at a4:2b:b0:1:2:zz on en0"), None);
        assert_eq!(parse_arp_mac("? (1.1.1.1) at a4:2b:b0:1:2:333 on en0"), None);
    }

    #[test]
    fn the_fingerprint_separates_networks_and_hides_the_mac() {
        let gw: Ipv4Addr = "192.168.1.1".parse().unwrap();
        let home = fingerprint(gw, "a4:2b:b0:01:02:03");
        assert_eq!(home, fingerprint(gw, "a4:2b:b0:01:02:03"), "stable");
        assert_eq!(home.len(), 32);
        assert!(!home.contains("a4:2b"));
        // The same router address on a different router is a different network.
        assert_ne!(home, fingerprint(gw, "a4:2b:b0:01:02:04"));
        assert_ne!(home, fingerprint("192.168.1.2".parse().unwrap(), "a4:2b:b0:01:02:03"));
    }

    #[test]
    fn only_a_known_identical_network_matches() {
        assert!(same_network(Some("abc"), Some("abc")));
        assert!(!same_network(Some("abc"), Some("abd")));
        // Unknown never matches, on either side: an old config with the switch
        // on and no network, or a network that cannot be read right now.
        assert!(!same_network(None, Some("abc")));
        assert!(!same_network(Some("abc"), None));
        assert!(!same_network(None, None));
        assert!(!same_network(Some(""), Some("")));
    }
}
