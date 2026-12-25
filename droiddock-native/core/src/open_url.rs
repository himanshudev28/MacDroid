//! Continue browsing: hand a web page from one device to the other.
//!
//! Wire, both directions: `{"type":"open-url","url":"https://…","title"?}`.
//! The phone advertises `openurl` in its hello, the Mac in its welcome; neither
//! side sends the message to a peer that did not.
//!
//! A URL from the other device ends up in a browser, so both directions go
//! through [`validate`]: `http` / `https` only, at most [`MAX_LEN`] bytes, a
//! real host, no `user@` part (the classic `https://bank.com@evil.example/`
//! disguise) and no whitespace or control characters. A host in another script
//! is reported in its ASCII form (`xn--…`), so a look-alike (`аpple.com` with a
//! Cyrillic `а`) cannot be mistaken for the real name. The Mac never opens what
//! arrives on its own: it emits `open-url {url, host, title?}` and the host
//! decides (a banner with the host name; opening directly only if the user
//! turned that on, and never while the Mac is locked).

use crate::host::{AppHandle, Emitter, Manager};
use crate::ws_server::{self, SharedState};
use serde_json::{json, Value};
use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Capability name, in the phone's hello and the Mac's welcome.
pub const CAP: &str = "openurl";
/// Longest URL accepted, in bytes.
pub const MAX_LEN: usize = 2048;
/// Longest title kept, in characters.
const MAX_TITLE: usize = 200;

/// A URL that passed [`validate`], and the host to show the user: always ASCII,
/// lower-cased.
#[derive(Debug, Clone, PartialEq)]
pub struct Link {
    pub url: String,
    pub host: String,
}

/// Check a URL from the other device (or from a script on this one).
pub fn validate(raw: &str) -> Result<Link, &'static str> {
    let url = raw.trim();
    if url.is_empty() {
        return Err("No link to open");
    }
    if url.len() > MAX_LEN {
        return Err("That link is too long");
    }
    if url.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("That is not a web link");
    }
    let rest = strip_prefix_ci(url, "https://")
        .or_else(|| strip_prefix_ci(url, "http://"))
        .ok_or("Only http and https links can be opened")?;
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    // `\` is a path separator to some browsers and part of the host to others.
    if authority.contains('@') || authority.contains('\\') {
        return Err("That is not a web link");
    }
    let host = host_of(authority).ok_or("That is not a web link")?;
    Ok(Link { url: url.to_string(), host })
}

fn strip_prefix_ci<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    let head = s.get(..prefix.len())?;
    head.eq_ignore_ascii_case(prefix).then(|| &s[prefix.len()..])
}

/// The host out of `host`, `host:port` or `[v6]:port`, lower-cased and in the
/// ASCII form the browser will look up.
fn host_of(authority: &str) -> Option<String> {
    if let Some(v6) = authority.strip_prefix('[') {
        let (addr, after) = v6.split_once(']')?;
        let port_ok = after.is_empty() || after.strip_prefix(':').is_some_and(is_port);
        let addr_ok = !addr.is_empty() && addr.chars().all(|c| c.is_ascii_hexdigit() || c == ':' || c == '.');
        return (port_ok && addr_ok).then(|| format!("[{}]", addr.to_ascii_lowercase()));
    }
    let host = match authority.rsplit_once(':') {
        Some((h, port)) if is_port(port) => h,
        Some(_) => return None,
        None => authority,
    };
    if !labels_ok(host) {
        return None;
    }
    if host.is_ascii() {
        return Some(host.to_ascii_lowercase());
    }
    // The same mapping browsers use (UTS 46). It can turn one character into
    // several, so what came out is checked like any other host.
    idna::domain_to_ascii(host).ok().filter(|h| h.is_ascii() && labels_ok(h))
}

/// Dot-separated, non-empty labels of letters, digits, `-` and `_`. A trailing
/// dot is a fully qualified name; anything else empty is not a host.
fn labels_ok(host: &str) -> bool {
    let labels = host.strip_suffix('.').unwrap_or(host);
    let ok = |l: &str| !l.is_empty() && l.chars().all(|c| c.is_alphanumeric() || c == '-' || c == '_');
    !labels.is_empty() && labels.split('.').all(ok)
}

fn is_port(s: &str) -> bool {
    s.is_empty() || (s.len() <= 5 && s.chars().all(|c| c.is_ascii_digit()) && s.parse::<u32>().is_ok_and(|p| p <= 65535))
}

/// A page title fit to show: one line, no control characters, bounded.
pub fn clean_title(raw: &str) -> Option<String> {
    let one_line: String = raw
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect::<String>()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let cut: String = one_line.chars().take(MAX_TITLE).collect();
    (!cut.is_empty()).then_some(cut)
}

/// The message for the wire, or why not.
pub fn outgoing(url: &str, title: Option<&str>) -> Result<Value, &'static str> {
    let link = validate(url)?;
    let mut msg = json!({ "type": "open-url", "url": link.url });
    if let Some(t) = title.and_then(clean_title) {
        msg["title"] = Value::from(t);
    }
    Ok(msg)
}

/// What the host is told about an incoming link, or `None` if it is refused.
pub fn incoming(raw: &Value) -> Option<Value> {
    let link = validate(raw.get("url").and_then(Value::as_str)?).ok()?;
    let mut ev = json!({ "url": link.url, "host": link.host });
    if let Some(t) = raw.get("title").and_then(Value::as_str).and_then(clean_title) {
        ev["title"] = Value::from(t);
    }
    Some(ev)
}

/// At most this many links are passed on per window; the rest are dropped.
const BURST: usize = 4;
const WINDOW: Duration = Duration::from_secs(10);

/// A paired phone that misbehaves could otherwise fill the screen with
/// prompts (or, with auto-open on, with browser tabs).
#[derive(Default)]
pub struct Limiter(VecDeque<Instant>);

impl Limiter {
    pub fn allow(&mut self, now: Instant) -> bool {
        while self.0.front().is_some_and(|t| now.saturating_duration_since(*t) >= WINDOW) {
            self.0.pop_front();
        }
        if self.0.len() >= BURST {
            return false;
        }
        self.0.push_back(now);
        true
    }
}

static LIMITER: Mutex<Limiter> = Mutex::new(Limiter(VecDeque::new()));

/// `open-url` from the phone: check it and tell the host.
pub fn on_incoming(app: &AppHandle, raw: &Value) {
    let cfg = app.state::<crate::AppState>().config.lock().unwrap_or_else(|e| e.into_inner()).clone();
    if cfg.is_paused() {
        return;
    }
    let Some(ev) = incoming(raw) else {
        eprintln!("[open-url] refused a link from the phone");
        return;
    };
    if !LIMITER.lock().unwrap_or_else(|e| e.into_inner()).allow(Instant::now()) {
        eprintln!("[open-url] too many links at once; dropped one");
        return;
    }
    let _ = app.emit("open-url", ev);
}

/// `phone_open_url {url, title?}`: open a page on the phone.
pub async fn phone_open_url(state: &SharedState, url: String, title: Option<String>) -> Result<(), String> {
    let msg = outgoing(&url, title.as_deref())?;
    if !ws_server::is_connected(state).await {
        return Err("Phone not connected".into());
    }
    if !ws_server::phone_has_cap(state, CAP).await {
        return Err("Update DroidDock on your phone to open links there.".into());
    }
    if !ws_server::push(state, msg).await {
        return Err(ws_server::wifi_only_error(state).await);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn host(url: &str) -> Option<String> {
        validate(url).ok().map(|l| l.host)
    }

    #[test]
    fn ordinary_links_pass_and_report_their_host() {
        assert_eq!(host("https://example.com").as_deref(), Some("example.com"));
        assert_eq!(host("http://example.com/").as_deref(), Some("example.com"));
        assert_eq!(host("https://News.Example.co.uk/a/b?c=d#e").as_deref(), Some("news.example.co.uk"));
        assert_eq!(host("HTTPS://EXAMPLE.COM/Path").as_deref(), Some("example.com"));
        assert_eq!(host("https://example.com:8443/x").as_deref(), Some("example.com"));
        assert_eq!(host("http://192.168.1.10:8080/").as_deref(), Some("192.168.1.10"));
        assert_eq!(host("http://localhost:3000").as_deref(), Some("localhost"));
        assert_eq!(host("https://[2001:db8::1]:443/x").as_deref(), Some("[2001:db8::1]"));
        assert_eq!(host("https://example.com./").as_deref(), Some("example.com."));
        // The URL itself is passed on exactly as it came, minus outer spaces.
        assert_eq!(validate("  https://Example.com/A?b=C  ").unwrap().url, "https://Example.com/A?b=C");
    }

    #[test]
    fn only_http_and_https_are_ever_opened() {
        for bad in [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<script>1</script>",
            "ftp://example.com/",
            "droiddock://pair?token=x",
            "x-apple.systempreferences:com.apple.preference.security",
            "tel:+14155550100",
            "example.com",
            "//example.com",
            "https:/example.com",
            "https:example.com",
            "",
            "   ",
        ] {
            assert!(validate(bad).is_err(), "{bad:?} must be refused");
        }
    }

    #[test]
    fn a_link_needs_a_real_host() {
        for bad in [
            "https://",
            "https:///path",
            "https://?q=1",
            "https://#frag",
            "https://.",
            "https://..",
            "https://a..b/",
            "https://:443/",
            "https://example.com:port/",
            "https://example.com:99999/",
            "https://[]/",
            "https://[::1/",
            "https://[::1]x/",
            "https://exa mple.com/",
            "https://exam<ple.com/",
        ] {
            assert!(validate(bad).is_err(), "{bad:?} must be refused");
        }
    }

    #[test]
    fn a_disguised_host_is_refused() {
        // What the user would read as the host is not where it goes.
        assert!(validate("https://bank.example@evil.example/login").is_err());
        assert!(validate("https://user:pass@example.com/").is_err());
        assert!(validate("https://bank.example\\@evil.example/").is_err());
        // An `@` further along is just a path.
        assert_eq!(host("https://example.com/@user").as_deref(), Some("example.com"));
        assert_eq!(host("https://example.com/?mail=a@b.c").as_deref(), Some("example.com"));
    }

    #[test]
    fn a_host_in_another_script_is_shown_as_what_is_looked_up() {
        // Cyrillic а, е, о and р read exactly like Latin a, e, o and p.
        assert_eq!(host("https://\u{430}pple.com/login").as_deref(), Some("xn--pple-43d.com"));
        assert_eq!(host("https://g\u{43e}\u{43e}gle.com/").as_deref(), Some("xn--ggle-55da.com"));
        // Only the label that needs it changes; case and port behave as usual.
        assert_eq!(host("https://WWW.B\u{dc}CHER.example:8443/").as_deref(), Some("www.xn--bcher-kva.example"));
        assert_eq!(host("https://b\u{fc}cher.example./").as_deref(), Some("xn--bcher-kva.example."));
        // Already in that form: as it came.
        assert_eq!(host("https://xn--bcher-kva.example/").as_deref(), Some("xn--bcher-kva.example"));
        // Full-width letters and digits are the plain ones to a browser.
        assert_eq!(host("https://\u{ff45}xample.com/").as_deref(), Some("example.com"));
        assert_eq!(host("http://\u{ff11}\u{ff12}\u{ff17}.0.0.1/").as_deref(), Some("127.0.0.1"));
        // The host event carries it; the URL is passed on untouched.
        let ev = incoming(&json!({ "url": "https://\u{430}pple.com/" })).unwrap();
        assert_eq!(ev["host"], json!("xn--pple-43d.com"));
        assert_eq!(ev["url"], json!("https://\u{430}pple.com/"));
        // Nothing non-ASCII is ever shown, and what cannot be converted is not a host.
        for odd in ["https://\u{2488}com/", "https://a\u{338}b.example/", "https://xn--\u{fc}.example/", "https://\u{5d0}1a.example/"] {
            assert!(host(odd).is_none_or(|h| h.is_ascii()), "{odd}");
        }
    }

    #[test]
    fn whitespace_and_control_characters_are_refused() {
        assert!(validate("https://example.com/a b").is_err());
        assert!(validate("https://example.com/\nhttps://evil.example").is_err());
        assert!(validate("https://example.com/\u{0}").is_err());
        assert!(validate("https://example.com/\u{202e}").is_ok(), "bidi marks are not control characters here; the host is what is shown");
    }

    #[test]
    fn length_is_capped_at_2048_bytes() {
        let base = "https://example.com/";
        let ok = format!("{base}{}", "a".repeat(MAX_LEN - base.len()));
        assert_eq!(ok.len(), MAX_LEN);
        assert!(validate(&ok).is_ok());
        assert!(validate(&format!("{ok}a")).is_err());
    }

    #[test]
    fn the_incoming_message_becomes_a_host_event() {
        let ev = incoming(&json!({ "type": "open-url", "url": "https://example.com/a", "title": "  An\n article\t title " })).unwrap();
        assert_eq!(ev, json!({ "url": "https://example.com/a", "host": "example.com", "title": "An article title" }));
        // No title, or a useless one: no key.
        assert_eq!(incoming(&json!({ "url": "https://example.com" })).unwrap(), json!({ "url": "https://example.com", "host": "example.com" }));
        assert!(incoming(&json!({ "url": "https://example.com", "title": " \n " })).unwrap().get("title").is_none());
        assert!(incoming(&json!({ "url": "https://example.com", "title": 7 })).unwrap().get("title").is_none());
        // Refused: bad scheme, wrong type, missing.
        assert!(incoming(&json!({ "url": "file:///etc/passwd" })).is_none());
        assert!(incoming(&json!({ "url": 5 })).is_none());
        assert!(incoming(&json!({})).is_none());
    }

    #[test]
    fn titles_are_bounded() {
        let long = "x".repeat(1000);
        assert_eq!(clean_title(&long).unwrap().chars().count(), MAX_TITLE);
        assert_eq!(clean_title(""), None);
    }

    #[test]
    fn the_outgoing_message_matches_the_wire_shape() {
        assert_eq!(
            outgoing(" https://example.com/x ", Some("Page")).unwrap(),
            json!({ "type": "open-url", "url": "https://example.com/x", "title": "Page" })
        );
        assert_eq!(outgoing("https://example.com/x", None).unwrap(), json!({ "type": "open-url", "url": "https://example.com/x" }));
        assert!(outgoing("javascript:alert(1)", None).is_err());
    }

    #[test]
    fn a_burst_of_links_is_cut_off_and_recovers() {
        let mut l = Limiter::default();
        let t = Instant::now();
        for i in 0..BURST {
            assert!(l.allow(t + Duration::from_millis(i as u64)), "link {i}");
        }
        assert!(!l.allow(t + Duration::from_secs(1)));
        assert!(!l.allow(t + Duration::from_secs(9)));
        // The window has passed.
        assert!(l.allow(t + WINDOW + Duration::from_millis(10)));
    }
}
