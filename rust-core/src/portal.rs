//! The developer portal's own lists (Tools › Developer Portal): the devices
//! registered with the team, its App IDs, its app groups and its provisioning
//! profiles, what adds one, renames it or takes it away, the app groups an App
//! ID may use, and a profile as a file.
//! What changes a device, a listed profile, or the groups of an App ID, and the
//! names of the capabilities, come from SideInstaller 2.7.2's portal page.
//!
//! One FFI call carries a request as JSON and answers with JSON, on the
//! certificate session (`certs::CertSession`): developer portal only, no
//! device. Everything asked for is checked here before Apple sees it, so a typo
//! says what's wrong instead of coming back as "resultCode 35".

use std::ffi::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::time::UNIX_EPOCH;

use base64::{prelude::BASE64_STANDARD, Engine as _};
use isideload::dev::{
    app_groups::AppGroupsApi,
    app_ids::{AppId, AppIdsApi},
    developer_session::DeveloperSession,
    device_type::{dev_url, DeveloperDeviceType},
    devices::DevicesApi,
    teams::DeveloperTeam,
};
use plist::{Dictionary, Value};
use serde::{Deserialize, Serialize};

use crate::certs::CertSession;
use crate::error_text::report_text;
use crate::ffi_util::{cstr, opt_str};

/// An App ID's App Groups capability, as Apple's `features` name it.
const APP_GROUPS: &str = "APG3427HIY";

/// The names of an App ID's capabilities, by the keys Apple's `features` has
/// them under (fastlane's spaceship, `AppService`). Apple's own names, so
/// they aren't translated.
const FEATURES: [(&str, &str); 22] = [
    (APP_GROUPS, "App Groups"),
    ("SKC3T5S89Y", "Associated Domains"),
    ("CPEQ28MX4E", "AutoFill Credential Provider"),
    ("AWEQ28MY3E", "Access Wi-Fi Information"),
    ("OM633U5T5G", "Apple Pay"),
    ("PKTJAN2017", "ClassKit"),
    ("dataProtection", "Data Protection"),
    ("gameCenter", "Game Center"),
    ("HK421J6T7P", "HealthKit"),
    ("homeKit", "HomeKit"),
    ("HSC639VEI8", "Hotspot"),
    ("iCloud", "iCloud"),
    ("inAppPurchase", "In-App Purchase"),
    ("IAD53UNK2F", "Inter-App Audio"),
    ("MP49FN762P", "Multipath"),
    ("NWEXT04537", "Network Extensions"),
    ("NFCTRMAY17", "NFC Tag Reading"),
    ("V66P55NK2I", "Personal VPN"),
    ("push", "Push Notifications"),
    ("SI015DKUHP", "Siri"),
    ("passbook", "Wallet"),
    ("WC421J6T7P", "Wireless Accessory Configuration"),
];

/// What Swift asks for: `{"do": "add_device", "name": …, "udid": …}`.
#[derive(Deserialize, Debug, PartialEq)]
#[serde(tag = "do", rename_all = "snake_case")]
enum Request {
    /// Devices, App IDs and app groups at once.
    Overview,
    AddDevice { name: String, udid: String },
    AddAppId { name: String, identifier: String },
    /// `id`: Apple's opaque id (`appIdId`).
    DeleteAppId { id: String },
    AddGroup { name: String, identifier: String },
    /// `id`: Apple's opaque id (`applicationGroup`).
    DeleteGroup { id: String },
    /// The team's profile for one App ID, which Apple makes when it has none.
    Profile { id: String },
    /// `id`: Apple's opaque id (`applicationGroup`).
    RenameGroup { id: String, identifier: String, name: String },
    /// `id` may be "": not every device Apple lists has one.
    RenameDevice { udid: String, id: String, name: String, status: String },
    /// Takes a device off the team. Apple may keep it listed as disabled: its
    /// website's Disable is this call too (fastlane).
    DeleteDevice { udid: String, id: String },
    /// The app groups an App ID has now. Apple lists them nowhere but in its
    /// profile, which is made or renewed as it's asked for.
    GroupsOf { id: String },
    /// The app groups an App ID may use: these (Apple's ids), in place of the
    /// ones it had. `grouped` is false when its App Groups capability is off.
    SetGroups { id: String, groups: Vec<String>, grouped: bool },
    /// One of the listed profiles, the file.
    ListedProfile { id: String },
    DeleteProfiles { ids: Vec<String> },
}

#[derive(Serialize)]
struct Overview {
    team_id: String,
    team_name: String,
    devices: Vec<Device>,
    app_ids: Vec<Id>,
    groups: Vec<Group>,
    profiles: Vec<Listed>,
    /// Why the profiles couldn't be listed, "" when they were.
    profiles_error: String,
    /// How many App IDs Apple says are left, and the most it allows; null
    /// when it doesn't say (paid teams).
    app_ids_left: Option<u64>,
    app_ids_max: Option<u64>,
    /// Why the app groups couldn't be read, "" when they were: a team Apple
    /// refuses them to still has devices and App IDs to show.
    groups_error: String,
}

#[derive(Serialize)]
struct Device {
    /// Apple's id for it, "" when it gives none.
    id: String,
    name: String,
    udid: String,
    /// Apple's letter: `c` for one in use. "" when it gives none.
    status: String,
}

#[derive(Serialize)]
struct Id {
    app_id_id: String,
    identifier: String,
    name: String,
    /// Unix seconds; 0 when Apple gives no date (a paid team's).
    expires: i64,
    /// The capabilities it has on, by Apple's names for them.
    capabilities: Vec<&'static str>,
    /// Whether App Groups is one of them.
    grouped: bool,
}

/// How many profiles Apple didn't delete, and what it said of the first.
#[derive(Serialize, Default)]
struct Kept {
    count: usize,
    why: String,
}

/// One of the team's provisioning profiles.
#[derive(Serialize, Debug, PartialEq)]
struct Listed {
    id: String,
    name: String,
    identifier: String,
    /// Made and renewed by Apple for Xcode, rather than by hand.
    managed: bool,
    /// Unix seconds, 0 when Apple gives no date.
    expires: i64,
}

#[derive(Serialize)]
struct Group {
    id: String,
    identifier: String,
    name: String,
}

#[derive(Serialize)]
struct Profile {
    name: String,
    uuid: String,
    expires: i64,
    /// The `.mobileprovision`, base64-encoded.
    data: String,
}

/// Whether a feature is on: Apple says true, or names how (iCloud's version,
/// Data Protection's level).
fn is_on(feature: &Value) -> bool {
    match feature {
        Value::Boolean(on) => *on,
        Value::String(how) => !matches!(how.to_ascii_lowercase().as_str(), "" | "false" | "off"),
        _ => false,
    }
}

/// The capabilities among an App ID's `features` that are on.
fn capabilities(features: &Dictionary) -> Vec<&'static str> {
    FEATURES
        .iter()
        .filter(|(key, _)| features.get(key).is_some_and(is_on))
        .map(|(_, name)| *name)
        .collect()
}

fn text(entry: &Dictionary, key: &str) -> String {
    entry.get(key).and_then(Value::as_string).unwrap_or_default().to_string()
}

/// Apple's list of profiles. Their dates come as text or as dates (SideSign).
fn listed(reply: &Dictionary) -> Vec<Listed> {
    let profiles = reply.get("provisioningProfiles").and_then(Value::as_array).into_iter().flatten();
    profiles
        .filter_map(Value::as_dictionary)
        .map(|p| Listed {
            id: text(p, "provisioningProfileId"),
            name: text(p, "name"),
            identifier: p.get("appId").and_then(Value::as_dictionary).map(|a| text(a, "identifier")).unwrap_or_default(),
            managed: p.get("isTeamProfile").and_then(Value::as_boolean) == Some(true),
            expires: match p.get("dateExpire") {
                Some(Value::Date(date)) => seconds(date),
                Some(Value::String(date)) => plist::Date::from_xml_format(date).map_or(0, |d| seconds(&d)),
                _ => 0,
            },
        })
        .collect()
}

/// The app groups a .mobileprovision grants. Its plist is inside a CMS
/// signature, in one piece.
fn granted_groups(file: &[u8]) -> Vec<String> {
    let find = |needle: &[u8]| file.windows(needle.len()).position(|w| w == needle);
    let end = b"</plist>";
    let plist = match (find(b"<?xml"), find(end)) {
        (Some(from), Some(to)) if from < to => plist::from_bytes::<Dictionary>(&file[from..to + end.len()]),
        _ => return Vec::new(),
    };
    let Ok(plist) = plist else { return Vec::new() };
    let mut groups: Vec<String> = plist
        .get("Entitlements")
        .and_then(Value::as_dictionary)
        .and_then(|e| e.get("com.apple.security.application-groups"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|g| g.as_string().map(str::to_string))
        .collect();
    groups.sort();
    groups
}

/// Apple takes letters, digits and spaces in the name of an App ID or an app
/// group, and refuses the rest with error 35.
fn clean_name(name: &str) -> String {
    let spaced: String = name
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { ' ' })
        .collect();
    let words: Vec<&str> = spaced.split_whitespace().collect();
    let joined: String = words.join(" ").chars().take(60).collect();
    match joined.trim_end() {
        "" => "App".to_string(),
        cleaned => cleaned.to_string(),
    }
}

fn seconds(date: &plist::Date) -> i64 {
    std::time::SystemTime::from(*date)
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64)
}

/// A UDID as Apple registers it: 40 hexadecimal digits (up to the iPhone X),
/// or 8, a dash and 16 (since the XS), however it was typed or pasted.
fn clean_udid(raw: &str) -> Result<String, String> {
    let digits: String = raw.chars().filter(|c| !c.is_whitespace() && *c != '-').collect();
    if !digits.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err("A UDID has only the digits 0-9 and the letters A-F.".into());
    }
    match digits.len() {
        40 => Ok(digits.to_ascii_lowercase()),
        24 => {
            let d = digits.to_ascii_uppercase();
            Ok(format!("{}-{}", &d[..8], &d[8..]))
        }
        n => Err(format!("A UDID has 24 or 40 digits; this one has {n}.")),
    }
}

/// A reverse-DNS identifier as Apple takes it: letters, digits, dashes and
/// dots, two parts at least, none of them empty.
fn clean_identifier(raw: &str) -> Result<String, String> {
    let id = raw.trim();
    let parts: Vec<&str> = id.split('.').collect();
    let fine = |p: &&str| !p.is_empty() && p.chars().all(|c| c.is_ascii_alphanumeric() || c == '-');
    if id.len() > 155 || parts.len() < 2 || !parts.iter().all(fine) {
        return Err(format!("“{id}” isn't an identifier. Write it like com.example.app."));
    }
    Ok(id.to_string())
}

/// An app group's identifier, with the `group.` Apple wants in front.
fn clean_group(raw: &str) -> Result<String, String> {
    let id = raw.trim();
    let rest = id.strip_prefix("group.").unwrap_or(id);
    Ok(format!("group.{}", clean_identifier(rest)?))
}

/// A device's name, which Apple refuses when it's empty.
fn clean_device_name(raw: &str) -> String {
    let name: String = raw.trim().chars().filter(|c| !c.is_control()).take(50).collect();
    if name.is_empty() { "iPhone".into() } else { name }
}

fn opaque(id: &str) -> Result<&str, String> {
    if !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_alphanumeric()) {
        Ok(id)
    } else {
        Err("That isn't one of the portal's ids.".into())
    }
}

const IOS: DeveloperDeviceType = DeveloperDeviceType::Ios;

async fn app_ids(dev: &mut DeveloperSession, team: &DeveloperTeam) -> Result<Vec<AppId>, String> {
    let listing = dev.list_app_ids(team, IOS).await.map_err(|e| report_text(&e))?;
    Ok(listing.app_ids)
}

/// One of the portal's own calls, for what isideload has none for; `sent` goes
/// with the team's id.
async fn call(
    dev: &mut DeveloperSession,
    team: &DeveloperTeam,
    endpoint: &str,
    mut sent: Dictionary,
) -> Result<Dictionary, String> {
    sent.insert("teamId".into(), team.team_id.clone().into());
    dev.send_dev_request_no_response(&dev_url(endpoint, IOS), sent)
        .await
        .map_err(|e| report_text(&e))
}

/// Strings for a request's body.
fn body<'a>(fields: impl IntoIterator<Item = (&'a str, &'a str)>) -> Dictionary {
    fields.into_iter().map(|(key, value)| (key.to_string(), Value::from(value))).collect()
}

/// How the calls that change a device name it. A UDID goes as Apple lists it.
fn device<'a>(udid: &'a str, id: &'a str) -> Result<Dictionary, String> {
    let mut sent = body([("deviceNumber", udid)]);
    if !id.is_empty() {
        sent.insert("deviceId".into(), opaque(id)?.into());
    }
    Ok(sent)
}

/// The .mobileprovision in Apple's reply.
fn encoded(reply: &Dictionary) -> Result<Vec<u8>, String> {
    reply
        .get("provisioningProfile")
        .and_then(Value::as_dictionary)
        .and_then(|p| p.get("encodedProfile"))
        .and_then(Value::as_data)
        .map(<[u8]>::to_vec)
        .ok_or_else(|| "Apple sent no provisioning profile.".to_string())
}

async fn answer(dev: &mut DeveloperSession, team: &DeveloperTeam, request: Request) -> Result<String, String> {
    match request {
        Request::Overview => {
            let devices = dev.list_devices(team, IOS).await.map_err(|e| report_text(&e))?;
            let ids = dev.list_app_ids(team, IOS).await.map_err(|e| report_text(&e))?;
            let (groups, groups_error) = match dev.list_app_groups(team, IOS).await {
                Ok(groups) => (groups, String::new()),
                Err(e) => (Vec::new(), report_text(&e)),
            };
            // Without it, those Apple keeps for Xcode are left out: all a free
            // team has.
            let mut with_team = Dictionary::new();
            with_team.insert("includeTeamProfiles".into(), true.into());
            let (profiles, profiles_error) = match call(dev, team, "listProvisioningProfiles", with_team).await {
                Ok(reply) => (listed(&reply), String::new()),
                Err(e) => (Vec::new(), e),
            };
            tracing::info!(
                "Portal: {} device(s), {} App ID(s), {} app group(s), {} profile(s)",
                devices.len(), ids.app_ids.len(), groups.len(), profiles.len()
            );
            json(&Overview {
                team_id: team.team_id.clone(),
                team_name: team.name.clone().unwrap_or_default(),
                devices: devices
                    .into_iter()
                    .map(|d| Device {
                        id: d.device_id.unwrap_or_default(),
                        name: d.name.unwrap_or_default(),
                        udid: d.device_number,
                        status: d.status.unwrap_or_default(),
                    })
                    .collect(),
                app_ids_left: ids.available_quantity.and_then(|n| u64::try_from(n).ok()),
                app_ids_max: ids.max_quantity,
                app_ids: ids
                    .app_ids
                    .into_iter()
                    .map(|a| Id {
                        expires: a.expiration_date.as_ref().map_or(0, seconds),
                        capabilities: capabilities(&a.features),
                        grouped: a.features.get(APP_GROUPS).is_some_and(is_on),
                        app_id_id: a.app_id_id,
                        identifier: a.identifier,
                        name: a.name,
                    })
                    .collect(),
                groups: groups
                    .into_iter()
                    .map(|g| Group {
                        id: g.application_group,
                        identifier: g.identifier,
                        name: g.name.unwrap_or_default(),
                    })
                    .collect(),
                groups_error,
                profiles,
                profiles_error,
            })
        }
        Request::AddDevice { name, udid } => {
            let udid = clean_udid(&udid)?;
            // Asking twice for the same one is an error to Apple.
            let known = dev.list_devices(team, IOS).await.map_err(|e| report_text(&e))?;
            if known.iter().any(|d| clean_udid(&d.device_number).as_deref() == Ok(&udid)) {
                return Err("This device is registered with the team already.".into());
            }
            dev.add_device(team, &clean_device_name(&name), &udid, IOS)
                .await
                .map_err(|e| report_text(&e))?;
            tracing::info!("Portal: registered a device");
            Ok("{}".into())
        }
        Request::AddAppId { name, identifier } => {
            let identifier = clean_identifier(&identifier)?;
            let name = if name.trim().is_empty() { identifier.clone() } else { name };
            dev.add_app_id(team, name.trim(), &identifier, IOS).await.map_err(|e| report_text(&e))?;
            tracing::info!("Portal: added the App ID {identifier}");
            Ok("{}".into())
        }
        Request::DeleteAppId { id } => {
            dev.delete_app_id(team, opaque(&id)?, IOS).await.map_err(|e| report_text(&e))?;
            tracing::info!("Portal: deleted the App ID {id}");
            Ok("{}".into())
        }
        Request::AddGroup { name, identifier } => {
            let identifier = clean_group(&identifier)?;
            let name = clean_name(if name.trim().is_empty() { &identifier } else { &name });
            dev.add_app_group(team, &name, &identifier, IOS).await.map_err(|e| report_text(&e))?;
            tracing::info!("Portal: added the app group {identifier}");
            Ok("{}".into())
        }
        Request::DeleteGroup { id } => {
            // isideload has no call for this one; Xcode's own action does it.
            call(dev, team, "deleteApplicationGroup", body([("applicationGroup", opaque(&id)?)])).await?;
            tracing::info!("Portal: deleted the app group {id}");
            Ok("{}".into())
        }
        Request::RenameGroup { id, identifier, name } => {
            let sent = body([
                ("applicationGroup", opaque(&id)?),
                ("identifier", &clean_group(&identifier)?),
                ("name", &clean_name(&name)),
            ]);
            call(dev, team, "updateApplicationGroup", sent).await?;
            tracing::info!("Portal: renamed the app group {identifier}");
            Ok("{}".into())
        }
        Request::RenameDevice { udid, id, name, status } => {
            let mut sent = device(&udid, &id)?;
            sent.insert("name".into(), clean_device_name(&name).into());
            if !status.is_empty() {
                sent.insert("status".into(), status.into());
            }
            call(dev, team, "updateDevice", sent).await?;
            tracing::info!("Portal: renamed a device");
            Ok("{}".into())
        }
        Request::DeleteDevice { udid, id } => {
            call(dev, team, "deleteDevice", device(&udid, &id)?).await?;
            tracing::info!("Portal: took a device off the team");
            Ok("{}".into())
        }
        Request::GroupsOf { id } => {
            let reply = call(dev, team, "downloadTeamProvisioningProfile", body([("appIdId", opaque(&id)?)])).await?;
            json(&granted_groups(&encoded(&reply)?))
        }
        Request::SetGroups { id, groups, grouped } => {
            let ids = groups.iter().map(|g| opaque(g).map(Value::from)).collect::<Result<Vec<_>, _>>()?;
            if !grouped && !ids.is_empty() {
                let mut on = body([("appIdId", opaque(&id)?)]);
                on.insert(APP_GROUPS.into(), true.into());
                call(dev, team, "updateAppId", on).await?;
            }
            let mut sent = body([("appIdId", opaque(&id)?)]);
            sent.insert("applicationGroups".into(), Value::Array(ids));
            call(dev, team, "assignApplicationGroupToAppId", sent).await?;
            tracing::info!("Portal: the App ID {id} has {} app group(s) now", groups.len());
            Ok("{}".into())
        }
        Request::ListedProfile { id } => {
            let sent = body([("provisioningProfileId", opaque(&id)?)]);
            let reply = call(dev, team, "downloadProvisioningProfile", sent).await?;
            let file = encoded(&reply)?;
            let profile = reply.get("provisioningProfile").and_then(Value::as_dictionary);
            json(&Profile {
                name: profile.map(|p| text(p, "name")).unwrap_or_default(),
                uuid: profile.map(|p| text(p, "UUID")).unwrap_or_default(),
                expires: 0,
                data: BASE64_STANDARD.encode(file),
            })
        }
        Request::DeleteProfiles { ids } => {
            let mut kept = Kept::default();
            for id in &ids {
                let sent = body([("provisioningProfileId", opaque(id)?)]);
                if let Err(e) = call(dev, team, "deleteProvisioningProfile", sent).await {
                    kept.count += 1;
                    if kept.why.is_empty() {
                        kept.why = e;
                    }
                }
            }
            tracing::info!("Portal: deleted {} of {} profile(s)", ids.len() - kept.count, ids.len());
            json(&kept)
        }
        Request::Profile { id } => {
            let app = app_ids(dev, team)
                .await?
                .into_iter()
                .find(|a| a.app_id_id == id)
                .ok_or("That App ID is no longer on the team.")?;
            let profile = dev
                .download_team_provisioning_profile(team, &app, IOS)
                .await
                .map_err(|e| report_text(&e))?;
            tracing::info!("Portal: got the profile of {}", app.identifier);
            json(&Profile {
                name: profile.name,
                uuid: profile.uuid,
                expires: seconds(&profile.date_expire),
                data: BASE64_STANDARD.encode(Vec::<u8>::from(profile.encoded_profile)),
            })
        }
    }
}

fn json(value: &impl Serialize) -> Result<String, String> {
    serde_json::to_string(value).map_err(|e| format!("serialize the portal's answer: {e}"))
}

/// Does what `request_json` (`Request`) asks; the answer as JSON in
/// `*out_json`: `Overview`, `Profile`, or `{}` for what only changes something.
///
/// # Safety
/// `session` must be a valid pointer from `cert_signin`; `request_json` a valid
/// C string; out pointers valid and writable.
pub unsafe fn portal(
    session: *mut CertSession,
    request_json: *const c_char,
    out_json: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        *out_error = cstr("null session");
        return 2;
    }
    let session = &mut *session;
    let request: Request = match serde_json::from_str(&opt_str(request_json, "")) {
        Ok(r) => r,
        Err(e) => {
            *out_error = cstr(format!("what to ask the portal: {e}"));
            return 2;
        }
    };
    let result = catch_unwind(AssertUnwindSafe(|| {
        let (rt, dev, team) = (&session.rt, &mut session.dev, &session.team);
        rt.block_on(answer(dev, team, request))
    }));
    match result {
        Ok(Ok(json)) => {
            *out_json = cstr(json);
            0
        }
        Ok(Err(e)) => {
            *out_error = cstr(e);
            1
        }
        Err(_) => {
            *out_error = cstr("panic while asking the developer portal");
            2
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn udids_as_apple_registers_them() {
        assert_eq!(clean_udid(" 00008110-001a2b3c4d5e6f70 ").unwrap(), "00008110-001A2B3C4D5E6F70");
        assert_eq!(clean_udid("00008110001A2B3C4D5E6F70").unwrap(), "00008110-001A2B3C4D5E6F70");
        let old = "A".repeat(40);
        assert_eq!(clean_udid(&old).unwrap(), "a".repeat(40));
        assert!(clean_udid("00008110-001A2B3C4D5E6F7").unwrap_err().contains("23"));
        assert!(clean_udid("00008110-001A2B3C4D5E6F7Z").is_err());
        assert!(clean_udid("").is_err());
        // Not one a slice could cut in the middle of a character.
        assert!(clean_udid(&"é".repeat(12)).is_err());
    }

    #[test]
    fn identifiers() {
        assert_eq!(clean_identifier(" com.example.My-App ").unwrap(), "com.example.My-App");
        for bad in ["", "app", "com..app", ".com.app", "com.app.", "com.my app", "com.app/x", "com.*", "com.àpp"] {
            assert!(clean_identifier(bad).is_err(), "{bad}");
        }
        assert!(clean_identifier(&format!("com.{}", "a".repeat(160))).is_err());
        assert_eq!(clean_group("com.example.app").unwrap(), "group.com.example.app");
        assert_eq!(clean_group("group.com.example.app").unwrap(), "group.com.example.app");
        assert!(clean_group("group.").is_err());
    }

    #[test]
    fn device_names() {
        assert_eq!(clean_device_name("  "), "iPhone");
        assert_eq!(clean_device_name(" Il mio iPhone\n"), "Il mio iPhone");
    }

    #[test]
    fn portal_ids_are_opaque_words() {
        assert!(opaque("ABC123").is_ok());
        assert!(opaque("").is_err());
        assert!(opaque("a/../b").is_err());
    }

    #[test]
    fn requests_as_swift_writes_them() {
        let read = |s: &str| serde_json::from_str::<Request>(s).unwrap();
        assert_eq!(read(r#"{"do":"overview"}"#), Request::Overview);
        assert_eq!(
            read(r#"{"do":"add_device","name":"a","udid":"b"}"#),
            Request::AddDevice { name: "a".into(), udid: "b".into() }
        );
        assert_eq!(read(r#"{"do":"delete_group","id":"X"}"#), Request::DeleteGroup { id: "X".into() });
        assert_eq!(
            read(r#"{"do":"set_groups","id":"A1","groups":["G1"],"grouped":false}"#),
            Request::SetGroups { id: "A1".into(), groups: vec!["G1".into()], grouped: false }
        );
        assert_eq!(
            read(r#"{"do":"rename_device","udid":"U","id":"","name":"b","status":"c"}"#),
            Request::RenameDevice { udid: "U".into(), id: String::new(), name: "b".into(), status: "c".into() }
        );
        assert!(serde_json::from_str::<Request>(r#"{"do":"delete_everything"}"#).is_err());
    }

    fn reply(xml: &str) -> Dictionary {
        let text = format!("<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>{xml}</dict></plist>");
        plist::from_bytes(text.as_bytes()).expect("a plist")
    }

    #[test]
    fn capabilities_that_are_on() {
        let features = reply(
            "<key>APG3427HIY</key><true/><key>push</key><false/><key>dataProtection</key><string></string>\
             <key>inAppPurchase</key><true/><key>iCloud</key><string>2</string>",
        );
        assert_eq!(capabilities(&features), ["App Groups", "iCloud", "In-App Purchase"]);
        assert!(capabilities(&Dictionary::new()).is_empty());
    }

    #[test]
    fn profiles_tell_apples_from_those_made_by_hand() {
        let reply = reply(
            "<key>provisioningProfiles</key><array>\
             <dict><key>provisioningProfileId</key><string>P1</string><key>name</key><string>iOS Team</string>\
             <key>isTeamProfile</key><true/><key>dateExpire</key><date>2030-01-02T03:04:05Z</date>\
             <key>appId</key><dict><key>identifier</key><string>com.example.one</string></dict></dict>\
             <dict><key>provisioningProfileId</key><string>P2</string><key>name</key><string>By hand</string>\
             <key>dateExpire</key><string>2030-01-02T03:04:05Z</string></dict></array>",
        );
        let of = |id: &str, name: &str, identifier: &str, managed| Listed {
            id: id.into(), name: name.into(), identifier: identifier.into(), managed, expires: 1_893_553_445,
        };
        assert_eq!(listed(&reply), [of("P1", "iOS Team", "com.example.one", true), of("P2", "By hand", "", false)]);
        assert!(listed(&Dictionary::new()).is_empty());
    }

    #[test]
    fn devices_are_named_by_udid_and_id() {
        assert_eq!(device("U1", "D1").unwrap(), body([("deviceNumber", "U1"), ("deviceId", "D1")]));
        assert_eq!(device("U1", "").unwrap(), body([("deviceNumber", "U1")]));
        assert!(device("U1", "../x").is_err());
    }

    #[test]
    fn a_profile_says_its_app_groups() {
        let plist = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>\
                     <key>Entitlements</key><dict><key>com.apple.security.application-groups</key>\
                     <array><string>group.two</string><string>group.one</string></array></dict></dict></plist>";
        // As Apple sends it: the plist with the bytes of a signature around it.
        let file = [&[0x30, 0x82, 0xFF, 0x00], plist.as_bytes(), &[0xA0, 0x82, 0x00]].concat();
        assert_eq!(granted_groups(&file), ["group.one", "group.two"]);
        assert!(granted_groups(b"no plist in here").is_empty());
        assert!(granted_groups(b"</plist><?xml").is_empty());
        assert!(encoded(&Dictionary::new()).is_err());
    }

    #[test]
    fn names_apple_takes() {
        assert_eq!(clean_name("  YouTube   Music+ "), "YouTube Music");
        assert_eq!(clean_name("group.com.example"), "group com example");
        assert_eq!(clean_name("微信"), "App");
        assert_eq!(clean_name(&"a".repeat(80)).len(), 60);
    }
}
