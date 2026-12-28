//! LiveContainer2 and LiveContainer3, made from LiveContainer's own IPA so
//! more of its apps can run at once.
//!
//! LiveContainer makes them itself (`archiveIPAWithBundleName`), but only when
//! SideStore or AltStore installed it, and hands them to those stores. This
//! makes the same IPA from the file, as siboot X does: another name, bundle ID,
//! URL scheme, icon, executable name and UUID, without its extensions, its
//! intents and the SideStore it may carry. The copies find each other by their
//! URL schemes (`livecontainer2`, …) and share apps through LiveContainer's app
//! group, so the copy notes which one that is (isideload's `COPY_GROUP_KEY`);
//! signing adds the team, which isn't known here.

use std::ffi::c_char;
use std::fs::File;
use std::io::{Read, Seek, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;

use isideload::sideload::application::COPY_GROUP_KEY;
use plist::{Dictionary, Value};
use zip::write::SimpleFileOptions;
use zip::{ZipArchive, ZipWriter};

use crate::ffi_util::{cstr, req_str};

const NAMES: [&str; 2] = ["LiveContainer2", "LiveContainer3"];

/// What LiveContainer leaves out of its copies, inside the app.
const LEFT_OUT: [&str; 8] = [
    "PlugIns/",
    "Frameworks/SideStoreSupport.framework/",
    "Frameworks/SideStore.framework/",
    "Frameworks/SideStoreApp.framework/",
    "Intents.intentdefinition",
    "ViewApp.intentdefinition",
    "Metadata.appintents",
    "_CodeSignature/",
];

/// Writes the copy of LiveContainer called `name` to `out_path`.
///
/// # Safety
/// The strings must be valid C strings; `out_error` must be valid.
pub unsafe fn livecontainer_copy(
    ipa_path: *const c_char,
    name: *const c_char,
    out_path: *const c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let (Some(ipa), Some(name), Some(out)) = (req_str(ipa_path), req_str(name), req_str(out_path)) else {
        *out_error = cstr("no path or name");
        return 2;
    };
    match catch_unwind(AssertUnwindSafe(|| copy(Path::new(&ipa), &name, Path::new(&out)))) {
        Ok(Ok(())) => {
            tracing::info!("Made {name} from {ipa}");
            0
        }
        Ok(Err(e)) => {
            let _ = std::fs::remove_file(&out);
            *out_error = cstr(e);
            1
        }
        Err(_) => {
            let _ = std::fs::remove_file(&out);
            *out_error = cstr("panic while making the copy");
            2
        }
    }
}

fn copy(ipa: &Path, name: &str, out: &Path) -> Result<(), String> {
    if !NAMES.contains(&name) {
        return Err(format!("{name} isn't a copy LiveContainer makes"));
    }
    let file = File::open(ipa).map_err(|e| format!("couldn't open the IPA: {e}"))?;
    let mut archive = ZipArchive::new(file).map_err(|e| format!("couldn't read the IPA: {e}"))?;
    let plist_path = archive
        .file_names()
        .find(|n| {
            let parts: Vec<&str> = n.split('/').collect();
            parts.len() == 3 && parts[0] == "Payload" && parts[1].ends_with(".app") && parts[2] == "Info.plist"
        })
        .map(str::to_string)
        .ok_or("there's no app in the IPA")?;
    let root = plist_path[..plist_path.len() - "Info.plist".len()].to_string();
    let info = plist::from_bytes::<Dictionary>(&read(&mut archive, &plist_path)?)
        .map_err(|e| format!("couldn't read the app's Info.plist: {e}"))?;
    let text = |key: &str| info.get(key).and_then(Value::as_string).unwrap_or_default().to_string();
    let id = text("CFBundleIdentifier");
    if id != "com.kdt.livecontainer" && !id.starts_with("com.kdt.livecontainer.") {
        return Err(format!("only LiveContainer can be made into {name}"));
    }
    let executable = text("CFBundleExecutable");
    if executable.is_empty() {
        return Err("the app names no executable".into());
    }
    let sidestore = format!("{root}Frameworks/SideStoreApp.framework/");
    let carries_sidestore = archive.file_names().any(|n| n.starts_with(&sidestore));
    let info = copy_info(info, name, carries_sidestore);
    let mut plist_bytes = Vec::new();
    Value::Dictionary(info)
        .to_writer_binary(&mut plist_bytes)
        .map_err(|e| format!("couldn't write the copy's Info.plist: {e}"))?;
    let old_executable = format!("{root}{executable}");

    let written = File::create(out).map_err(|e| format!("couldn't write the copy: {e}"))?;
    let mut writer = ZipWriter::new(std::io::BufWriter::new(written));
    let mut found = false;
    for index in 0..archive.len() {
        let entry = archive.by_index_raw(index).map_err(|e| format!("couldn't read the IPA: {e}"))?;
        let path = entry.name().to_string();
        let mode = entry.unix_mode().unwrap_or(0o644);
        let inside = path.strip_prefix(&root).unwrap_or("");
        if LEFT_OUT.iter().any(|gone| inside.starts_with(gone)) {
            continue;
        }
        let options = SimpleFileOptions::default().unix_permissions(mode);
        if path == plist_path {
            drop(entry);
            put(&mut writer, &path, options, &plist_bytes)?;
        } else if path == old_executable {
            drop(entry);
            let mut code = read(&mut archive, &path)?;
            new_uuids(&mut code, || *uuid::Uuid::new_v4().as_bytes());
            put(&mut writer, &format!("{root}{name}"), options, &code)?;
            found = true;
        } else {
            writer.raw_copy_file(entry).map_err(|e| format!("couldn't write the copy: {e}"))?;
        }
    }
    if !found {
        return Err("the app's executable isn't in the IPA".into());
    }
    writer
        .finish()
        .map_err(|e| e.to_string())
        .and_then(|mut buffer| buffer.flush().map_err(|e| e.to_string()))
        .map_err(|e| format!("couldn't write the copy: {e}"))
}

fn read<R: Read + Seek>(archive: &mut ZipArchive<R>, path: &str) -> Result<Vec<u8>, String> {
    let mut data = Vec::new();
    archive
        .by_name(path)
        .map_err(|e| e.to_string())
        .and_then(|mut entry| entry.read_to_end(&mut data).map_err(|e| e.to_string()))
        .map_err(|e| format!("couldn't read {path} in the IPA: {e}"))?;
    Ok(data)
}

fn put<W: Write + Seek>(
    writer: &mut ZipWriter<W>,
    path: &str,
    options: SimpleFileOptions,
    data: &[u8],
) -> Result<(), String> {
    writer
        .start_file(path, options)
        .map_err(|e| e.to_string())
        .and_then(|()| writer.write_all(data).map_err(|e| e.to_string()))
        .map_err(|e| format!("couldn't write the copy: {e}"))
}

/// LiveContainer's Info.plist as its copy `name` has it.
fn copy_info(mut info: Dictionary, name: &str, carries_sidestore: bool) -> Dictionary {
    let string = |s: &str| Value::String(s.to_string());
    info.insert("CFBundleDisplayName".into(), string(name));
    info.insert("CFBundleName".into(), string(name));
    info.insert("CFBundleIdentifier".into(), string(&format!("com.kdt.{name}")));
    info.insert("CFBundleExecutable".into(), string(name));
    // The first URL type alone, with the copy's own scheme.
    let mut link = info
        .get("CFBundleURLTypes")
        .and_then(Value::as_array)
        .and_then(|types| types.first())
        .and_then(Value::as_dictionary)
        .cloned()
        .unwrap_or_default();
    link.insert("CFBundleURLSchemes".into(), Value::Array(vec![string(&name.to_ascii_lowercase())]));
    info.insert("CFBundleURLTypes".into(), Value::Array(vec![Value::Dictionary(link)]));
    for key in ["UTExportedTypeDeclarations", "INIntentsSupported", "NSUserActivityTypes"] {
        info.remove(key);
    }
    // LiveContainer's grey icon, which it ships for its copies.
    info.insert("CFBundleIconName".into(), string("AppIconGrey"));
    for (key, files) in [
        ("CFBundleIcons", &["AppIconGrey60x60"][..]),
        ("CFBundleIcons~ipad", &["AppIconGrey60x60", "AppIconGrey76x76"][..]),
    ] {
        let mut icons = info.get(key).and_then(Value::as_dictionary).cloned().unwrap_or_default();
        let mut primary = Dictionary::new();
        primary.insert("CFBundleIconFiles".into(), Value::Array(files.iter().map(|f| string(f)).collect()));
        primary.insert("CFBundleIconName".into(), string("AppIconGrey"));
        icons.insert("CFBundlePrimaryIcon".into(), Value::Dictionary(primary));
        info.insert(key.into(), Value::Dictionary(icons));
    }
    // LiveContainer uses SideStore's group when it carries SideStore.
    let group = if carries_sidestore { "group.com.SideStore.SideStore" } else { "group.com.kdt.livecontainer" };
    info.insert(COPY_GROUP_KEY.into(), string(group));
    info
}

/// Gives each 64-bit slice of the executable a UUID of `uuid`'s: iOS mixes up
/// two apps that share one (LiveContainer's `LCChangeMachOUUID`).
fn new_uuids(code: &mut [u8], mut uuid: impl FnMut() -> [u8; 16]) {
    let word = |code: &[u8], at: usize, big: bool| -> Option<usize> {
        let bytes: [u8; 4] = code.get(at..at + 4)?.try_into().ok()?;
        Some(if big { u32::from_be_bytes(bytes) } else { u32::from_le_bytes(bytes) } as usize)
    };
    let slices: Vec<usize> = match word(code, 0, true) {
        Some(0xCAFE_BABE) => (0..word(code, 4, true).unwrap_or(0).min(16))
            .filter_map(|n| word(code, 8 + n * 20 + 8, true))
            .collect(),
        // The offset's low half: no executable here is over 4 GB.
        Some(0xCAFE_BABF) => (0..word(code, 4, true).unwrap_or(0).min(16))
            .filter_map(|n| word(code, 8 + n * 32 + 12, true))
            .collect(),
        _ => vec![0],
    };
    for start in slices {
        if word(code, start, false) != Some(0xFEED_FACF) {
            continue;
        }
        let commands = word(code, start + 16, false).unwrap_or(0);
        let mut at = start + 32;
        for _ in 0..commands {
            let (Some(kind), Some(size)) = (word(code, at, false), word(code, at + 4, false)) else { break };
            if size < 8 {
                break;
            }
            if kind == 0x1B && size >= 24 {
                if let Some(id) = code.get_mut(at + 8..at + 24) {
                    id.copy_from_slice(&uuid());
                }
            }
            at += size;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A 64-bit Mach-O with an LC_UUID of `id` and nothing else.
    fn macho(id: u8) -> Vec<u8> {
        let mut out = Vec::new();
        for word in [0xFEED_FACFu32, 0x0100_000C, 0, 2, 1, 24, 0, 0, 0x1B, 24] {
            out.extend_from_slice(&word.to_le_bytes());
        }
        out.extend_from_slice(&[id; 16]);
        out
    }

    fn livecontainer(id: &str, sidestore: bool) -> (std::path::PathBuf, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("lc-copy-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let ipa = dir.join("LiveContainer.ipa");
        let mut info = Dictionary::new();
        info.insert("CFBundleIdentifier".into(), id.into());
        info.insert("CFBundleExecutable".into(), "LiveContainer".into());
        info.insert("NSUserActivityTypes".into(), Value::Array(vec![]));
        let mut link = Dictionary::new();
        link.insert("CFBundleURLName".into(), "com.kdt".into());
        link.insert("CFBundleURLSchemes".into(), Value::Array(vec!["livecontainer".into(), "sidestore".into()]));
        info.insert("CFBundleURLTypes".into(), Value::Array(vec![Value::Dictionary(link)]));
        let mut plist = Vec::new();
        Value::Dictionary(info).to_writer_xml(&mut plist).unwrap();
        let mut zip = ZipWriter::new(File::create(&ipa).unwrap());
        let mut entries = vec![
            ("Payload/LiveContainer.app/Info.plist", plist),
            ("Payload/LiveContainer.app/LiveContainer", macho(7)),
            ("Payload/LiveContainer.app/Assets.car", vec![1; 5000]),
            ("Payload/LiveContainer.app/PlugIns/Share.appex/Info.plist", vec![1]),
            ("Payload/LiveContainer.app/Frameworks/TweakLoader.framework/TweakLoader", macho(9)),
        ];
        if sidestore {
            entries.push(("Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStoreApp", macho(8)));
        }
        for (name, data) in entries {
            zip.start_file(name, SimpleFileOptions::default().unix_permissions(0o755)).unwrap();
            zip.write_all(&data).unwrap();
        }
        zip.finish().unwrap();
        (dir, ipa)
    }

    #[test]
    fn makes_livecontainer2() {
        for sidestore in [true, false] {
            let (dir, ipa) = livecontainer("com.kdt.livecontainer", sidestore);
            let out = dir.join("LiveContainer2.ipa");
            copy(&ipa, "LiveContainer2", &out).unwrap();
            let mut archive = ZipArchive::new(File::open(&out).unwrap()).unwrap();
            let mut names: Vec<String> = archive.file_names().map(str::to_string).collect();
            names.sort();
            assert_eq!(names, [
                "Payload/LiveContainer.app/Assets.car",
                "Payload/LiveContainer.app/Frameworks/TweakLoader.framework/TweakLoader",
                "Payload/LiveContainer.app/Info.plist",
                "Payload/LiveContainer.app/LiveContainer2",
            ]);
            let info: Dictionary =
                plist::from_bytes(&read(&mut archive, "Payload/LiveContainer.app/Info.plist").unwrap()).unwrap();
            assert_eq!(info["CFBundleIdentifier"].as_string(), Some("com.kdt.LiveContainer2"));
            assert_eq!(info["CFBundleExecutable"].as_string(), Some("LiveContainer2"));
            assert!(!info.contains_key("NSUserActivityTypes"));
            let link = info["CFBundleURLTypes"].as_array().unwrap()[0].as_dictionary().unwrap();
            assert_eq!(link["CFBundleURLSchemes"].as_array().unwrap(), &vec![Value::from("livecontainer2")]);
            assert_eq!(link["CFBundleURLName"].as_string(), Some("com.kdt"));
            assert_eq!(info[COPY_GROUP_KEY].as_string(), Some(if sidestore {
                "group.com.SideStore.SideStore"
            } else {
                "group.com.kdt.livecontainer"
            }));
            let code = read(&mut archive, "Payload/LiveContainer.app/LiveContainer2").unwrap();
            assert_ne!(code, macho(7));
            assert_eq!(code[..40], macho(7)[..40]);
            assert_eq!(archive.by_name("Payload/LiveContainer.app/LiveContainer2").unwrap().unix_mode().unwrap() & 0o777, 0o755);
            // Signing takes it for LiveContainer, with the group it shares.
            let app = isideload::sideload::application::Application::new(out).unwrap();
            assert_eq!(app.get_special_app(), Some(isideload::sideload::application::SpecialApp::LiveContainer));
            assert_eq!(app.copied_group().as_deref(), info[COPY_GROUP_KEY].as_string());
            drop(app);
            std::fs::remove_dir_all(&dir).unwrap();
        }
    }

    #[test]
    fn only_from_livecontainer() {
        let (dir, ipa) = livecontainer("com.example.app", false);
        let out = dir.join("x.ipa");
        assert!(copy(&ipa, "LiveContainer2", &out).unwrap_err().contains("only LiveContainer"));
        assert!(copy(&ipa, "LiveContainer9", &out).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_new_uuid_in_every_slice() {
        for (magic, size) in [(0xCAFE_BABEu32, 20usize), (0xCAFE_BABF, 32)] {
            let mut fat = vec![0u8; 256];
            fat[..4].copy_from_slice(&magic.to_be_bytes());
            fat[4..8].copy_from_slice(&2u32.to_be_bytes());
            for (n, at) in [128usize, 192].into_iter().enumerate() {
                let field = 8 + n * size + if size == 20 { 8 } else { 12 };
                fat[field..field + 4].copy_from_slice(&(at as u32).to_be_bytes());
                fat[at..at + 56].copy_from_slice(&macho(3));
            }
            let mut next = 0u8;
            new_uuids(&mut fat, || { next += 1; [0xA0 + next; 16] });
            assert_eq!(fat[128 + 40..128 + 56], [0xA1; 16]);
            assert_eq!(fat[192 + 40..192 + 56], [0xA2; 16]);
        }
        // Cut short: left as it is.
        let mut cut = macho(3)[..36].to_vec();
        new_uuids(&mut cut, || [9; 16]);
        assert_eq!(cut, macho(3)[..36]);
    }
}
