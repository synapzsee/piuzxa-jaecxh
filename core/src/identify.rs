// Structural fingerprinting of the target APK.
//
// Identification is marker-based (no AXML parsing): the game's own modding
// surface files are the fingerprint. Version/hotfix/roster are extracted from
// Global.gd bytes. Everything here is byte-oriented and allocation-light.

use crate::zip::Archive;
use crate::Strategy;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModOverrideState {
    /// The shipped empty template (safe to replace).
    Stub,
    /// Present but no longer the template (do not touch).
    Modified,
    Missing,
}

impl ModOverrideState {
    pub fn as_str(&self) -> &'static str {
        match self {
            ModOverrideState::Stub => "stub",
            ModOverrideState::Modified => "modified",
            ModOverrideState::Missing => "missing",
        }
    }
}

pub struct IdentifyReport {
    pub is_target: bool,
    pub version: String,
    pub hotfix: String,
    pub roster: Vec<String>,
    pub mod_override: ModOverrideState,
    pub strategy: Option<Strategy>,
    pub markers: Vec<String>,
    pub notes: Vec<String>,
}

pub const F_MODLOADER: &[u8] = b"assets/modloader/ModLoader.gd";
pub const F_GLOBAL: &[u8] = b"assets/Global.gd";
pub const F_SIM: &[u8] = b"assets/bin/Simulation.gdns";
pub const F_MODEOVR: &[u8] = b"assets/ModOverride.gd";
pub const F_BOOT: &[u8] = b"assets/Boot.gd";

pub fn find_sub(hay: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || hay.len() < needle.len() {
        return None;
    }
    hay.windows(needle.len()).position(|w| w == needle)
}

fn extract_string_var(content: &[u8], prefix: &[u8]) -> String {
    if let Some(p) = find_sub(content, prefix) {
        let s = p + prefix.len();
        if content.get(s) == Some(&b'"') {
            if let Some(rel_end) = content[s + 1..].iter().position(|&b| b == b'"') {
                return String::from_utf8_lossy(&content[s + 1..s + 1 + rel_end]).into_owned();
            }
        }
    }
    String::new()
}

fn extract_name_paths(content: &[u8]) -> Vec<String> {
    let pat = b"var name_paths = {";
    let Some(start) = find_sub(content, pat) else {
        return Vec::new();
    };
    let block_start = start + pat.len();
    let Some(rel_end) = content[block_start..].iter().position(|&b| b == b'}') else {
        return Vec::new();
    };
    let block = &content[block_start..block_start + rel_end];
    let mut names = Vec::new();
    for line in block.split(|&b| b == b'\n') {
        let mut t = line;
        while t.first() == Some(&b' ') || t.first() == Some(&b'\t') || t.first() == Some(&b'\r') {
            t = &t[1..];
        }
        if t.first() == Some(&b'#') {
            continue; // commented-out roster line (e.g. disabled characters)
        }
        let mut i = 0;
        while i < t.len() {
            if t[i] == b'"' {
                if let Some(rel) = t[i + 1..].iter().position(|&b| b == b'"') {
                    let tok = &t[i + 1..i + 1 + rel];
                    let mut j = i + 1 + rel + 1;
                    while j < t.len() && (t[j] == b' ' || t[j] == b'\t') {
                        j += 1;
                    }
                    if j < t.len() && t[j] == b':' {
                        names.push(String::from_utf8_lossy(tok).into_owned());
                    }
                    i = i + 1 + rel + 1;
                    continue;
                }
            }
            i += 1;
        }
    }
    names
}

pub fn identify(arch: &Archive) -> IdentifyReport {
    let mut markers = Vec::new();
    let mut notes = Vec::new();

    let has = |n: &[u8]| arch.find(n).is_some();
    if has(F_MODLOADER) {
        markers.push("modloader".to_string());
    }
    if has(F_GLOBAL) {
        markers.push("global".to_string());
    }
    if has(F_SIM) {
        markers.push("simulation.gdns".to_string());
    }
    if has(F_BOOT) {
        markers.push("boot".to_string());
    }
    let godot_lib = arch
        .entries
        .iter()
        .any(|e| e.name.starts_with(b"lib/") && e.name.ends_with(b"libgodot_android.so"));
    if godot_lib {
        markers.push("libgodot_android.so".to_string());
    }

    let is_target = has(F_MODLOADER) && has(F_GLOBAL) && has(F_SIM) && godot_lib;

    let mut version = String::new();
    let mut hotfix = String::new();
    let mut roster = Vec::new();
    let mut global_content: Option<Vec<u8>> = None;
    if let Some(i) = arch.find(F_GLOBAL) {
        match arch.entry_content(i) {
            Ok(c) => {
                version = extract_string_var(&c, b"var VERSION = ");
                hotfix = extract_string_var(&c, b"var HOTFIX = ");
                roster = extract_name_paths(&c);
                global_content = Some(c);
            }
            Err(e) => notes.push(format!("Global.gd unreadable: {}", e)),
        }
    }

    let mod_override = match arch.find(F_MODEOVR) {
        None => ModOverrideState::Missing,
        Some(i) => match arch.entry_content(i) {
            Ok(c) => {
                let is_stub = c.len() < 700
                    && find_sub(&c, b"Declare member variables here").is_some()
                    && find_sub(&c, b"load(").is_none()
                    && find_sub(&c, b"_pzx_boot").is_none();
                if is_stub {
                    ModOverrideState::Stub
                } else {
                    ModOverrideState::Modified
                }
            }
            Err(_) => ModOverrideState::Modified,
        },
    };

    let strategy = if !is_target {
        None
    } else if mod_override == ModOverrideState::Stub {
        Some(Strategy::StubReplace)
    } else if global_content
        .as_ref()
        .map_or(false, |c| find_sub(c, b"func _ready():").is_some())
    {
        Some(Strategy::GlobalInject)
    } else if has(F_BOOT) {
        Some(Strategy::BootInject)
    } else {
        None
    };

    IdentifyReport {
        is_target,
        version,
        hotfix,
        roster,
        mod_override,
        strategy,
        markers,
        notes,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn string_var_extraction() {
        let c = b"# x\nvar VERSION = \"1.11.5\"\nvar HOTFIX = \" hotfix 1\"\n";
        assert_eq!(extract_string_var(c, b"var VERSION = "), "1.11.5");
        assert_eq!(extract_string_var(c, b"var HOTFIX = "), " hotfix 1");
        assert_eq!(extract_string_var(c, b"var NOPE = "), "");
    }

    #[test]
    fn name_paths_extraction_skips_comments() {
        let c = b"var name_paths = {\n\t\"Ninja\": \"res://characters/stickman/NinjaGuy.tscn\",\n\t\"Mutant\": \"res://characters/mutant/Mutant.tscn\",\n#\t\"Alien\": \"res://characters/alien/Alien.tscn\",\n}\nvar other = 1";
        let names = extract_name_paths(c);
        assert_eq!(names, vec!["Ninja".to_string(), "Mutant".to_string()]);
    }

    #[test]
    fn real_apk_identify() {
        let Ok(path) = std::env::var("PZX_TEST_APK") else {
            eprintln!("PZX_TEST_APK not set; skipping");
            return;
        };
        let arch = Archive::read(std::path::Path::new(&path)).expect("read apk");
        let r = identify(&arch);
        assert!(r.is_target, "markers: {:?}", r.markers);
        assert_eq!(r.version, "1.11.5");
        assert_eq!(r.hotfix, " hotfix 1");
        assert_eq!(r.roster, vec!["Ninja", "Cowboy", "Wizard", "Robot", "Mutant"].iter().map(|s| s.to_string()).collect::<Vec<_>>());
        assert_eq!(r.mod_override, ModOverrideState::Stub);
        assert_eq!(r.strategy, Some(Strategy::StubReplace));
    }
}
