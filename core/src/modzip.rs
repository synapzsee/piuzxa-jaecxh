// Mode-B packaging: the same payload as a native mod zip for the game's own
// mod loader (installed into user://mods through the in-game file manager or
// any file manager with access to the app's data directory).
//
// Layout expected by ModLoader._init_mods:
//   pzx/_metadata   JSON with the full schema enforced by _verifyMetadata
//   pzx/ModMain.gd  entry point (matched case-insensitively as modmain*.gd)
//   pzx/*.gd        the payload scripts

use crate::json;
use crate::zip;
use std::collections::BTreeMap;
use std::path::Path;

pub const MOD_NAME: &str = "pzx";
pub const MOD_VERSION: &str = "0.6.0";

const MODMAIN: &str = "extends Node\n# PZX mod entry point (Mode B: installed through the game's own mod loader).\n# The engine bootstraps itself from here; the same payload also runs when the\n# patcher wires it directly into the APK.\n#\n# The mod loader instantiates this script with ModLoader as the argument\n# (item[0].new(self)), so _init must accept it.\n\nfunc _init(modLoader = null):\n\tpass\n\nfunc _ready():\n\tvar s = load(\"res://pzx/engine.gd\")\n\tif s != null:\n\t\tvar e = s.new()\n\t\te.name = \"PZXEngine\"\n\t\tadd_child(e)\n\t\te.start()\n";

fn metadata_json() -> String {
    json::obj(&[
        "name",
        &json::s(MOD_NAME),
        "friendly_name",
        &json::s("PZX Autoplay"),
        "description",
        &json::s("Adaptive autoplay agent and overlay menu."),
        "author",
        &json::s("pzx"),
        "version",
        &json::s(MOD_VERSION),
        "link",
        &json::s(""),
        "id",
        &json::s(MOD_NAME),
        "overwrites",
        &json::b(false),
        "requires",
        &json::arr(&[]),
        "priority",
        &json::n(100),
        "client_side",
        &json::b(true),
    ])
}

/// Write the mod zip to `out`. Returns the entry count.
pub fn write_modzip(bundle: &BTreeMap<Vec<u8>, Vec<u8>>, out: &Path) -> Result<usize, String> {
    if bundle.is_empty() {
        return Err("payload bundle is empty".into());
    }
    let mut entries: Vec<(Vec<u8>, Vec<u8>)> = Vec::with_capacity(bundle.len() + 2);
    entries.push((
        format!("{}/_metadata", MOD_NAME).into_bytes(),
        metadata_json().into_bytes(),
    ));
    entries.push((
        format!("{}/ModMain.gd", MOD_NAME).into_bytes(),
        MODMAIN.as_bytes().to_vec(),
    ));
    for (name, data) in bundle {
        let s = String::from_utf8_lossy(name);
        let rel = s.strip_prefix("assets/pzx/").unwrap_or(&s);
        entries.push((format!("{}/{}", MOD_NAME, rel).into_bytes(), data.clone()));
    }
    let buf = zip::build_stored_zip(&entries)?;
    std::fs::write(out, &buf).map_err(|e| format!("write {}: {}", out.display(), e))?;
    Ok(entries.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn modzip_roundtrip() {
        let mut b = BTreeMap::new();
        b.insert(b"assets/pzx/engine.gd".to_vec(), b"extends Node\n".to_vec());
        let out = std::env::temp_dir().join("pzx_test_mod.zip");
        let n = write_modzip(&b, &out).unwrap();
        assert_eq!(n, 3);
        let a = zip::Archive::read(&out).unwrap();
        assert!(a.find(b"pzx/_metadata").is_some());
        assert!(a.find(b"pzx/ModMain.gd").is_some());
        assert!(a.find(b"pzx/engine.gd").is_some());
        let md = String::from_utf8_lossy(
            &a.entry_content(a.find(b"pzx/_metadata").unwrap()).unwrap(),
        )
        .into_owned();
        for field in [
            "name",
            "friendly_name",
            "description",
            "author",
            "version",
            "link",
            "id",
            "overwrites",
            "requires",
            "priority",
        ] {
            assert!(md.contains(field), "metadata missing {}", field);
        }
        std::fs::remove_file(&out).ok();
    }

    #[test]
    fn build_stored_zip_basic() {
        let entries = vec![
            (b"one.txt".to_vec(), b"1".to_vec()),
            (b"dir/two.txt".to_vec(), b"22".to_vec()),
        ];
        let buf = zip::build_stored_zip(&entries).unwrap();
        let out = std::env::temp_dir().join("pzx_test_stored.zip");
        std::fs::write(&out, &buf).unwrap();
        let a = zip::Archive::read(&out).unwrap();
        assert_eq!(a.entries.len(), 2);
        assert_eq!(a.entry_content(a.find(b"dir/two.txt").unwrap()).unwrap(), b"22");
        std::fs::remove_file(&out).ok();
    }
}
