//! The phone's call history, a page at a time.
//!
//! Wire (phone cap `calllog`: the app knows this request, whether or not it may
//! read the call log at the moment):
//!
//! request  `{"type":"call-log","reqId":N,"before":<ms|null>,"limit":50}`
//! reply    `{"type":"call-log","reqId":N,"items":[{id,number,name,kind,date,duration}],"more":bool}`
//! or       `{"type":"call-log","reqId":N,"error":"permission"}` without
//! READ_CALL_LOG. It can be granted at any time, so the host just asks again.
//!
//! `kind` is `in|out|missed|rejected|blocked|voicemail`; `date` is epoch ms,
//! `duration` seconds. `before` pages backwards: the next page is everything
//! older than the oldest `date` already shown.
//!
//! Nothing here is written to disk. The reply is checked and handed to the host,
//! which keeps it in memory for as long as the phone is linked.

use crate::ws_server::{self, SharedState};
use serde_json::{json, Map, Value};
use std::time::Duration;

pub const CAP: &str = "calllog";
const DEFAULT_LIMIT: u32 = 50;
/// The phone clamps to this too; a longer reply is cut here regardless.
const MAX_LIMIT: u32 = 100;
const KINDS: &[&str] = &["in", "out", "missed", "rejected", "blocked", "voicemail"];
/// Latest `date` believed: 2100-01-01 in epoch ms. A row past it is as unusable
/// as one without a date (it would also break paging, which goes by date).
const MAX_DATE_MS: i64 = 4_102_444_800_000;
/// Longest call believed, in seconds (30 days). Longer ones are shown as this.
const MAX_DURATION_S: i64 = 30 * 24 * 60 * 60;
/// Longest id and number kept, and where a name is cut, in characters.
const MAX_ID: usize = 64;
const MAX_NUMBER: usize = 128;
const MAX_NAME: usize = 200;
/// A ContentResolver query on a large log, on a phone that may be dozing.
const TIMEOUT: Duration = Duration::from_secs(15);

/// The request body (`reqId` is added by `ws_server::request`).
pub fn request_body(before: Option<i64>, limit: Option<u32>) -> Map<String, Value> {
    let limit = limit.unwrap_or(DEFAULT_LIMIT).clamp(1, MAX_LIMIT);
    let before = before.filter(|b| *b > 0);
    crate::map_of(json!({ "type": "call-log", "before": before, "limit": limit }))
}

fn text(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.trim().to_string(),
        _ => String::new(),
    }
}

fn whole(v: Option<&Value>) -> Option<i64> {
    let v = v?;
    v.as_i64().or_else(|| v.as_f64().filter(|f| f.is_finite() && f.fract() == 0.0).map(|f| f as i64))
}

/// The number, or empty (shown as a private number, with nothing to dial) when
/// it is too long to be one: a number cut short would dial somebody else.
fn number(v: Option<&Value>) -> String {
    let n = text(v);
    if n.chars().count() > MAX_NUMBER { String::new() } else { n }
}

/// One row, or `None` if it cannot be shown (no usable date).
fn item(raw: &Value) -> Option<Value> {
    let date = whole(raw.get("date")).filter(|d| (1..=MAX_DATE_MS).contains(d))?;
    // CallLog ids are numbers; some builds send them as strings. Either way the
    // host gets a string, and a row with no id is keyed by its date.
    let id = match raw.get("id") {
        Some(Value::String(s)) if !s.trim().is_empty() && s.len() <= MAX_ID => s.trim().to_string(),
        Some(Value::Number(n)) => n.to_string(),
        _ => format!("d{date}"),
    };
    let kind = raw
        .get("kind")
        .and_then(Value::as_str)
        .map(str::to_ascii_lowercase)
        .filter(|k| KINDS.contains(&k.as_str()))
        // Anything the Mac does not know (a vendor's own call type) is shown as
        // an incoming call rather than hidden.
        .unwrap_or_else(|| "in".to_string());
    Some(json!({
        "id": id,
        "number": number(raw.get("number")),
        "name": text(raw.get("name")).chars().take(MAX_NAME).collect::<String>(),
        "kind": kind,
        "date": date,
        "duration": whole(raw.get("duration")).map_or(0, |d| d.clamp(0, MAX_DURATION_S)),
    }))
}

/// `{items, more}` out of the phone's reply, or its error (`"permission"`).
pub fn parse_reply(reply: &Value) -> Result<Value, String> {
    if let Some(err) = reply.get("error") {
        return Err(err.as_str().filter(|e| !e.is_empty()).unwrap_or("error").to_string());
    }
    let rows = reply.get("items").and_then(Value::as_array).ok_or("Phone sent no call history")?;
    let items: Vec<Value> = rows.iter().take(MAX_LIMIT as usize).filter_map(item).collect();
    // A page that was cut here still has more behind it.
    let more = reply.get("more").and_then(Value::as_bool).unwrap_or(false) || rows.len() > MAX_LIMIT as usize;
    Ok(json!({ "items": items, "more": more }))
}

/// `phone_call_log {before?, limit?}` → `{items, more}`. Errors: `"unsupported"`
/// (the phone did not advertise `calllog`: an older app), `"permission"` (the
/// app may not read the call log now), or a link error.
pub async fn phone_call_log(state: &SharedState, before: Option<i64>, limit: Option<u32>) -> Result<Value, String> {
    if !ws_server::phone_has_cap(state, CAP).await {
        return Err("unsupported".into());
    }
    let reply = ws_server::request(state, request_body(before, limit), TIMEOUT).await?;
    parse_reply(&reply)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_request_matches_the_wire_shape() {
        assert_eq!(Value::Object(request_body(None, None)), json!({ "type": "call-log", "before": null, "limit": 50 }));
        assert_eq!(
            Value::Object(request_body(Some(1_700_000_000_000), Some(20))),
            json!({ "type": "call-log", "before": 1_700_000_000_000i64, "limit": 20 })
        );
        // Out-of-range values are brought back in range, not sent as they are.
        assert_eq!(request_body(None, Some(0))["limit"], json!(1));
        assert_eq!(request_body(None, Some(5000))["limit"], json!(100));
        assert_eq!(request_body(Some(0), None)["before"], Value::Null);
        assert_eq!(request_body(Some(-4), None)["before"], Value::Null);
    }

    #[test]
    fn a_normal_page_parses() {
        let reply = json!({
            "type": "call-log", "reqId": 7, "more": true,
            "items": [
                { "id": 41, "number": "+14155550134", "name": "Ada Lovelace", "kind": "in", "date": 1_700_000_300_000i64, "duration": 65 },
                { "id": 40, "number": "+14155550111", "name": "", "kind": "missed", "date": 1_700_000_200_000i64, "duration": 0 },
                { "id": "39", "number": "", "kind": "out", "date": 1_700_000_100_000i64, "duration": 12 },
            ]
        });
        assert_eq!(
            parse_reply(&reply).unwrap(),
            json!({
                "more": true,
                "items": [
                    { "id": "41", "number": "+14155550134", "name": "Ada Lovelace", "kind": "in", "date": 1_700_000_300_000i64, "duration": 65 },
                    { "id": "40", "number": "+14155550111", "name": "", "kind": "missed", "date": 1_700_000_200_000i64, "duration": 0 },
                    { "id": "39", "number": "", "name": "", "kind": "out", "date": 1_700_000_100_000i64, "duration": 12 },
                ]
            })
        );
    }

    #[test]
    fn every_documented_kind_is_kept_and_unknown_ones_read_as_incoming() {
        for k in KINDS {
            let r = parse_reply(&json!({ "items": [{ "id": 1, "kind": k, "date": 5 }] })).unwrap();
            assert_eq!(r["items"][0]["kind"], json!(k));
        }
        for odd in [json!("wifi-in"), json!("MISSED-ish"), json!(7), Value::Null] {
            let r = parse_reply(&json!({ "items": [{ "id": 1, "kind": odd, "date": 5 }] })).unwrap();
            assert_eq!(r["items"][0]["kind"], json!("in"));
        }
        let upper = parse_reply(&json!({ "items": [{ "id": 1, "kind": "Missed", "date": 5 }] })).unwrap();
        assert_eq!(upper["items"][0]["kind"], json!("missed"));
    }

    #[test]
    fn rows_that_cannot_be_shown_are_skipped_not_fatal() {
        let reply = json!({ "items": [
            { "id": 1, "number": "1", "kind": "in", "date": 100 },
            { "id": 2, "number": "2", "kind": "in" },                 // no date
            { "id": 3, "number": "3", "kind": "in", "date": "soon" }, // not a number
            { "id": 4, "number": "4", "kind": "in", "date": -1 },
            "not an object",
            { "number": 5, "name": 9, "kind": "out", "date": 200.0, "duration": -3 },
        ]});
        let r = parse_reply(&reply).unwrap();
        assert_eq!(
            r["items"],
            json!([
                { "id": "1", "number": "1", "name": "", "kind": "in", "date": 100, "duration": 0 },
                // Wrong-typed number / name become empty; no id is keyed by the date; a negative duration is 0.
                { "id": "d200", "number": "", "name": "", "kind": "out", "date": 200, "duration": 0 },
            ])
        );
        assert_eq!(r["more"], json!(false));
    }

    #[test]
    fn dates_and_durations_stay_in_a_range_the_host_can_convert() {
        let one = |row: Value| parse_reply(&json!({ "items": [row] })).unwrap()["items"].clone();
        for bad in [json!(MAX_DATE_MS + 1), json!(i64::MAX), json!(u64::MAX), json!(1e300), json!(i64::MIN), json!(0)] {
            assert_eq!(one(json!({ "id": 1, "kind": "in", "date": bad })), json!([]), "{bad}");
        }
        assert_eq!(one(json!({ "id": 1, "kind": "in", "date": MAX_DATE_MS }))[0]["date"], json!(MAX_DATE_MS));
        for long in [json!(MAX_DURATION_S + 1), json!(i64::MAX), json!(u64::MAX), json!(1e300)] {
            assert_eq!(one(json!({ "id": 1, "kind": "in", "date": 5, "duration": long }))[0]["duration"], json!(MAX_DURATION_S), "{long}");
        }
        assert_eq!(one(json!({ "id": 1, "kind": "in", "date": 5, "duration": i64::MIN }))[0]["duration"], json!(0));
    }

    #[test]
    fn numbers_and_names_are_bounded() {
        let row = |number: String, name: String, id: Value| {
            parse_reply(&json!({ "items": [{ "id": id, "number": number, "name": name, "kind": "in", "date": 5 }] })).unwrap()["items"][0].clone()
        };
        let digits = "7".repeat(MAX_NUMBER);
        assert_eq!(row(digits.clone(), String::new(), json!(1))["number"], json!(digits));
        // Not cut: the first 128 digits would be a different number to call.
        assert_eq!(row(format!("{digits}7"), String::new(), json!(1))["number"], json!(""));
        // Characters, not bytes, so nothing is split.
        let name = row("1".into(), "é".repeat(5000), json!(1))["name"].as_str().unwrap().to_string();
        assert_eq!(name.chars().count(), MAX_NAME);
        assert_eq!(row("1".into(), String::new(), json!("9".repeat(MAX_ID + 1)))["id"], json!("d5"), "keyed by its date instead");
    }

    #[test]
    fn the_permission_error_is_passed_through() {
        assert_eq!(parse_reply(&json!({ "type": "call-log", "reqId": 1, "error": "permission" })).unwrap_err(), "permission");
        // An error with nothing in it is still an error.
        assert_eq!(parse_reply(&json!({ "error": "" })).unwrap_err(), "error");
        assert_eq!(parse_reply(&json!({ "error": 3 })).unwrap_err(), "error");
        // No items at all is not an empty history.
        assert!(parse_reply(&json!({ "type": "call-log" })).is_err());
        assert!(parse_reply(&json!({ "items": "none" })).is_err());
    }

    #[test]
    fn an_empty_history_is_fine() {
        assert_eq!(parse_reply(&json!({ "items": [], "more": false })).unwrap(), json!({ "items": [], "more": false }));
        assert_eq!(parse_reply(&json!({ "items": [] })).unwrap()["more"], json!(false));
    }

    #[test]
    fn an_oversized_reply_is_cut_and_says_there_is_more() {
        let rows: Vec<Value> = (1..=250).map(|i| json!({ "id": i, "kind": "in", "date": 1000 - i })).collect();
        let r = parse_reply(&json!({ "items": rows, "more": false })).unwrap();
        assert_eq!(r["items"].as_array().unwrap().len(), 100);
        assert_eq!(r["more"], json!(true));
    }
}
