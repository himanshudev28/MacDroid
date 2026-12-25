//! The phone's status extras on `device-info`: signal, network, storage, ringer.
//!
//! `device-info` used to be forwarded to the host verbatim. The host decodes it
//! into a typed struct in one go, so a single field of the wrong type would
//! throw the whole message away and take the battery level with it. The extras
//! are therefore checked here first: a value that is out of range or of the
//! wrong type is dropped, on its own, and everything else goes through as it
//! came. A phone that sends none of them (an older app) is untouched.
//!
//! `battery` is not an extra, but it is a number the host converts to an integer
//! like the rest, so an impossible one is dropped here too.
//!
//! Wire (all optional, phone → Mac, no capability needed):
//! `signal` 0-4 · `net` wifi|5g|4g|3g|2g|none · `storageFree` / `storageTotal`
//! in bytes · `ringer` normal|vibrate|silent.

use serde_json::Value;

const NETS: &[&str] = &["wifi", "5g", "4g", "3g", "2g", "none"];
const RINGERS: &[&str] = &["normal", "vibrate", "silent"];

/// The largest whole number that survives the trip: the host reads JSON numbers
/// as doubles, which are exact up to 2^53, and converts them to signed 64-bit.
/// As a size it is 9 petabytes, so nothing real is lost by refusing more.
const MAX_WHOLE: u64 = 1 << 53;

/// A whole number from 0 to [`MAX_WHOLE`], whether the phone wrote `4` or `4.0`.
fn whole(v: &Value) -> Option<u64> {
    v.as_u64()
        .or_else(|| {
            v.as_f64()
                .filter(|f| *f >= 0.0 && f.fract() == 0.0 && *f <= MAX_WHOLE as f64)
                .map(|f| f as u64)
        })
        .filter(|n| *n <= MAX_WHOLE)
}

fn word(v: &Value, allowed: &[&str]) -> Option<String> {
    let s = v.as_str()?.trim().to_ascii_lowercase();
    allowed.contains(&s.as_str()).then_some(s)
}

/// `raw` with the status extras checked. Returns it unchanged (cloned) when it
/// is not an object.
pub fn sanitize(raw: &Value) -> Value {
    let Value::Object(src) = raw else { return raw.clone() };
    let mut out = src.clone();

    // A null battery (the phone could not read it) is the phone's to send.
    if src.get("battery").and_then(Value::as_f64).is_some_and(|b| !(0.0..=100.0).contains(&b)) {
        out.remove("battery");
    }

    match src.get("signal").and_then(whole).filter(|s| *s <= 4) {
        Some(s) => out.insert("signal".into(), Value::from(s)),
        None => out.remove("signal"),
    };
    match src.get("net").and_then(|v| word(v, NETS)) {
        Some(n) => out.insert("net".into(), Value::from(n)),
        None => out.remove("net"),
    };
    match src.get("ringer").and_then(|v| word(v, RINGERS)) {
        Some(r) => out.insert("ringer".into(), Value::from(r)),
        None => out.remove("ringer"),
    };

    let free = src.get("storageFree").and_then(whole);
    let total = src.get("storageTotal").and_then(whole).filter(|t| *t > 0);
    // Free space larger than the disk is a broken reading: show neither.
    let (free, total) = match (free, total) {
        (Some(f), Some(t)) if f > t => (None, None),
        other => other,
    };
    match free {
        Some(f) => out.insert("storageFree".into(), Value::from(f)),
        None => out.remove("storageFree"),
    };
    match total {
        Some(t) => out.insert("storageTotal".into(), Value::from(t)),
        None => out.remove("storageTotal"),
    };

    Value::Object(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn an_older_phones_message_passes_through_untouched() {
        let old = json!({ "type": "device-info", "model": "Pixel 8", "android": "15", "sdk": 35, "battery": 82, "charging": false });
        assert_eq!(sanitize(&old), old);
        // A null battery (the phone could not read it) is the phone's to send.
        let null_batt = json!({ "type": "device-info", "battery": null, "charging": true });
        assert_eq!(sanitize(&null_batt), null_batt);
    }

    #[test]
    fn valid_extras_are_kept() {
        let m = json!({
            "type": "device-info", "battery": 50, "charging": true,
            "signal": 3, "net": "5g", "storageFree": 64_000_000_000u64, "storageTotal": 128_000_000_000u64, "ringer": "vibrate"
        });
        assert_eq!(sanitize(&m), m);
    }

    #[test]
    fn every_documented_word_is_accepted_in_any_case() {
        for n in NETS {
            assert_eq!(sanitize(&json!({ "net": n }))["net"], json!(n));
        }
        for r in RINGERS {
            assert_eq!(sanitize(&json!({ "ringer": r }))["ringer"], json!(r));
        }
        assert_eq!(sanitize(&json!({ "net": "5G", "ringer": " Silent " })), json!({ "net": "5g", "ringer": "silent" }));
    }

    #[test]
    fn a_bad_extra_is_dropped_on_its_own() {
        let m = json!({
            "type": "device-info", "battery": 77, "charging": false,
            "signal": 9, "net": "lte-advanced", "ringer": 2, "storageFree": -5, "storageTotal": "big"
        });
        // The battery survives: that is the whole point of checking here.
        assert_eq!(sanitize(&m), json!({ "type": "device-info", "battery": 77, "charging": false }));

        assert_eq!(sanitize(&json!({ "signal": "3" })), json!({}));
        assert_eq!(sanitize(&json!({ "signal": 2.5 })), json!({}));
        assert_eq!(sanitize(&json!({ "signal": -1 })), json!({}));
        assert_eq!(sanitize(&json!({ "signal": null, "net": null })), json!({}));
        // A whole number written as a float is still that number.
        assert_eq!(sanitize(&json!({ "signal": 4.0 })), json!({ "signal": 4 }));
        assert_eq!(sanitize(&json!({ "signal": 0 })), json!({ "signal": 0 }));
    }

    #[test]
    fn storage_is_only_shown_when_it_makes_sense() {
        // More free than total: neither.
        assert_eq!(sanitize(&json!({ "storageFree": 200, "storageTotal": 100 })), json!({}));
        // A zero-sized disk is not a disk.
        assert_eq!(sanitize(&json!({ "storageFree": 0, "storageTotal": 0 })), json!({ "storageFree": 0 }));
        // Full is fine.
        assert_eq!(sanitize(&json!({ "storageFree": 0, "storageTotal": 100 })), json!({ "storageFree": 0, "storageTotal": 100 }));
        // Either one alone is kept; the host shows what it has.
        assert_eq!(sanitize(&json!({ "storageFree": 5 })), json!({ "storageFree": 5 }));
        assert_eq!(sanitize(&json!({ "storageTotal": 5 })), json!({ "storageTotal": 5 }));
        assert_eq!(sanitize(&json!({ "storageFree": 1.5e9, "storageTotal": 4e9 })), json!({ "storageFree": 1_500_000_000u64, "storageTotal": 4_000_000_000u64 }));
    }

    #[test]
    fn a_number_too_large_for_the_host_never_reaches_it() {
        let max = 1u64 << 53;
        // The host converts these to a signed 64-bit integer; 2^63 and up used
        // to get through and end the app there.
        for huge in [json!(max + 1), json!(i64::MAX), json!(1u64 << 63), json!(u64::MAX), json!(1e19), json!(1e300)] {
            let m = json!({ "type": "device-info", "battery": 50, "storageFree": huge, "storageTotal": huge });
            assert_eq!(sanitize(&m), json!({ "type": "device-info", "battery": 50 }), "{huge}");
        }
        assert_eq!(sanitize(&json!({ "storageTotal": max })), json!({ "storageTotal": max }));
        assert_eq!(sanitize(&json!({ "storageTotal": max as f64 })), json!({ "storageTotal": max }));
        assert_eq!(sanitize(&json!({ "signal": u64::MAX })), json!({}));
    }

    #[test]
    fn an_impossible_battery_level_is_dropped() {
        for bad in [json!(-1), json!(101), json!(1e300), json!(u64::MAX), json!(i64::MIN)] {
            assert_eq!(sanitize(&json!({ "battery": bad, "charging": true })), json!({ "charging": true }), "{bad}");
        }
        for ok in [json!(0), json!(100), json!(82.5), json!(null)] {
            assert_eq!(sanitize(&json!({ "battery": ok })), json!({ "battery": ok }), "{ok}");
        }
    }

    #[test]
    fn something_that_is_not_an_object_is_returned_as_it_came() {
        assert_eq!(sanitize(&json!("nope")), json!("nope"));
        assert_eq!(sanitize(&Value::Null), Value::Null);
    }
}
