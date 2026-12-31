// Injection wiring: choose a strategy, build the zip plan, rewrite, verify.
//
// Strategies (in auto order):
//   A StubReplace — replace the dead ModOverride autoload stub with the bootstrap.
//   B GlobalInject — pattern-inject a boot call into Global.gd.
//   C BootInject   — same pattern into Boot.gd.
//
// All strategies are idempotent: an existing _pzx_boot marker means the host
// script was already wired (re-patch only refreshes the payload entries).

use crate::identify::{self, IdentifyReport, ModOverrideState, F_BOOT, F_GLOBAL, F_MODEOVR};
use crate::zip::{Archive, Plan, Stats};
use crate::{PatchOptions, Strategy};
use std::collections::BTreeMap;
use std::path::Path;

pub const MARKER: &[u8] = b"_pzx_boot";

/// Full-file replacement content for strategy A.
const BOOTSTRAP_A: &[u8] = b"extends Node\n# PZX bootstrap - injected by the patcher. Logic lives in res://pzx/engine.gd.\nvar _pzx_engine = null\n\nfunc _ready():\n\t_pzx_boot()\n\nfunc _pzx_boot():\n\tvar _s = load(\"res://pzx/engine.gd\")\n\tif _s != null:\n\t\t_pzx_engine = _s.new()\n\t\t_pzx_engine.name = \"PZXEngine\"\n\t\tadd_child(_pzx_engine)\n\t\t_pzx_engine.start()\n";

/// Appended to the host script for strategies B/C.
const INJECT_TAIL: &[u8] = b"\n\nvar _pzx_engine = null\n\nfunc _pzx_boot():\n\tvar _s = load(\"res://pzx/engine.gd\")\n\tif _s != null:\n\t\t_pzx_engine = _s.new()\n\t\t_pzx_engine.name = \"PZXEngine\"\n\t\tadd_child(_pzx_engine)\n\t\t_pzx_engine.start()\n";

/// Inserted as the first statement of the host's _ready.
const READY_CALL: &[u8] = b"\t_pzx_boot()\n";

pub struct InjectReport {
    pub strategy: Strategy,
    pub stats: Stats,
    pub added: Vec<String>,
    pub log: Vec<String>,
}

pub fn patch(
    arch: &Archive,
    bundle: &BTreeMap<Vec<u8>, Vec<u8>>,
    opts: &PatchOptions,
    out: &Path,
) -> Result<InjectReport, String> {
    if bundle.is_empty() {
        return Err("payload bundle is empty".into());
    }
    let report = identify::identify(arch);
    if !report.is_target {
        return Err(format!(
            "input does not match the target structure (markers found: {})",
            report.markers.join(", ")
        ));
    }

    let order: Vec<Strategy> = match opts.strategy {
        Some(s) => vec![s],
        None => vec![Strategy::StubReplace, Strategy::GlobalInject, Strategy::BootInject],
    };

    let mut log: Vec<String> = vec![];
    for &strategy in &order {
        let (replacements, additions) = match build_actions(arch, &report, bundle, strategy, &mut log) {
            Ok(Some(v)) => v,
            Ok(None) => continue,
            Err(e) => {
                log.push(format!("strategy {} skipped: {}", strategy.as_str(), e));
                continue;
            }
        };

        let rep_refs: Vec<(&[u8], &[u8])> =
            replacements.iter().map(|(n, d)| (n.as_slice(), d.as_slice())).collect();
        let add_refs: Vec<(&[u8], &[u8])> =
            additions.iter().map(|(n, d)| (n.as_slice(), d.as_slice())).collect();
        let plan = Plan {
            replacements: rep_refs,
            additions: add_refs,
            deletions: vec![],
        };
        let stats = crate::zip::rewrite(arch, &plan, out, false)?;

        verify(out, arch, &report, &bundle, strategy, &stats)?;
        let added: Vec<String> = bundle
            .keys()
            .map(|n| String::from_utf8_lossy(n).into_owned())
            .collect();
        log.push(format!("strategy {} applied", strategy.as_str()));
        return Ok(InjectReport {
            strategy,
            stats,
            added,
            log,
        });
    }
    Err(format!(
        "no viable injection strategy ({})",
        log.join("; ")
    ))
}

/// Returns (replacements, additions) for the strategy, or None when the
/// strategy is not applicable (try the next one).
fn build_actions(
    arch: &Archive,
    report: &IdentifyReport,
    bundle: &BTreeMap<Vec<u8>, Vec<u8>>,
    strategy: Strategy,
    log: &mut Vec<String>,
) -> Result<Option<(Vec<(Vec<u8>, Vec<u8>)>, Vec<(Vec<u8>, Vec<u8>)>)>, String> {
    let mut replacements: Vec<(Vec<u8>, Vec<u8>)> = vec![];

    match strategy {
        Strategy::StubReplace => match report.mod_override {
            ModOverrideState::Stub => {
                replacements.push((F_MODEOVR.to_vec(), BOOTSTRAP_A.to_vec()));
            }
            ModOverrideState::Modified => {
                if let Some(i) = arch.find(F_MODEOVR) {
                    let c = arch.entry_content(i)?;
                    if identify::find_sub(&c, MARKER).is_some() {
                        log.push("ModOverride already carries the bootstrap".into());
                    } else {
                        return Err("ModOverride.gd is no longer the shipped stub".into());
                    }
                } else {
                    return Err("ModOverride.gd missing".into());
                }
            }
            ModOverrideState::Missing => return Err("ModOverride.gd missing".into()),
        },
        Strategy::GlobalInject | Strategy::BootInject => {
            let host = if strategy == Strategy::GlobalInject { F_GLOBAL } else { F_BOOT };
            let i = match arch.find(host) {
                Some(i) => i,
                None => return Err("host script missing".into()),
            };
            let content = arch.entry_content(i)?;
            if identify::find_sub(&content, MARKER).is_some() {
                log.push(format!(
                    "{} already carries the bootstrap",
                    String::from_utf8_lossy(host)
                ));
            } else {
                let ready = identify::find_sub(&content, b"func _ready():")
                    .ok_or_else(|| "host script has no _ready()".to_string())?;
                let eol_rel = content[ready..]
                    .iter()
                    .position(|&b| b == b'\n')
                    .ok_or_else(|| "unterminated _ready line".to_string())?;
                let insert_at = ready + eol_rel + 1;
                let mut new_content =
                    Vec::with_capacity(content.len() + READY_CALL.len() + INJECT_TAIL.len());
                new_content.extend_from_slice(&content[..insert_at]);
                new_content.extend_from_slice(READY_CALL);
                new_content.extend_from_slice(&content[insert_at..]);
                new_content.extend_from_slice(INJECT_TAIL);
                if identify::find_sub(&new_content, MARKER).is_none() {
                    return Err("injected marker missing (internal error)".into());
                }
                replacements.push((host.to_vec(), new_content));
            }
        }
    }

    // Payload entries: additions for new names, replacements for existing
    // ones (re-patch of an already-patched APK).
    let mut additions: Vec<(Vec<u8>, Vec<u8>)> = vec![];
    for (name, data) in bundle {
        match arch.find(name) {
            None => additions.push((name.clone(), data.clone())),
            Some(_) => replacements.push((name.clone(), data.clone())),
        }
    }
    Ok(Some((replacements, additions)))
}

fn verify(
    out: &Path,
    _arch: &Archive,
    report: &IdentifyReport,
    bundle: &BTreeMap<Vec<u8>, Vec<u8>>,
    strategy: Strategy,
    stats: &Stats,
) -> Result<(), String> {
    let out_arch = Archive::read(out)?;
    if out_arch.entries.len() != stats.entries_out {
        return Err(format!(
            "entry count mismatch: {} vs {}",
            out_arch.entries.len(),
            stats.entries_out
        ));
    }
    for name in bundle.keys() {
        if out_arch.find(name).is_none() {
            return Err(format!(
                "verification failed: {} missing from output",
                String::from_utf8_lossy(name)
            ));
        }
    }
    match strategy {
        Strategy::StubReplace => {
            let i = out_arch
                .find(F_MODEOVR)
                .ok_or("ModOverride.gd missing from output")?;
            let c = out_arch.entry_content(i)?;
            if c != BOOTSTRAP_A {
                return Err("ModOverride.gd content mismatch after rewrite".into());
            }
        }
        Strategy::GlobalInject | Strategy::BootInject => {
            let host = if strategy == Strategy::GlobalInject { F_GLOBAL } else { F_BOOT };
            let i = out_arch.find(host).ok_or("host script missing from output")?;
            let c = out_arch.entry_content(i)?;
            if identify::find_sub(&c, MARKER).is_none() {
                return Err("bootstrap marker missing from injected host script".into());
            }
        }
    }
    let _ = report;
    Ok(())
}

/// Spot-check that untouched entries survived byte-identical.
pub fn verify_untouched(arch: &Archive, out: &Path, names: &[&[u8]]) -> Result<(), String> {
    let out_arch = Archive::read(out)?;
    for n in names {
        let a = arch.find(n).ok_or_else(|| format!("source missing {}", String::from_utf8_lossy(n)))?;
        let b = out_arch.find(n).ok_or_else(|| format!("output missing {}", String::from_utf8_lossy(n)))?;
        let da = arch.entry_data(a)?;
        let db = out_arch.entry_data(b)?;
        if da != db {
            return Err(format!("{} bytes differ after patch", String::from_utf8_lossy(n)));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fake_bundle() -> BTreeMap<Vec<u8>, Vec<u8>> {
        let mut b = BTreeMap::new();
        b.insert(b"assets/pzx/engine.gd".to_vec(), b"extends Node\n".to_vec());
        b.insert(b"assets/pzx/agent.gd".to_vec(), b"# agent\n".to_vec());
        b
    }

    #[test]
    fn strategy_a_on_stub() {
        let Ok(path) = std::env::var("PZX_TEST_APK") else {
            eprintln!("PZX_TEST_APK not set; skipping");
            return;
        };
        let arch = Archive::read(std::path::Path::new(&path)).expect("read");
        let out = std::env::temp_dir().join("pzx_test_patched.apk");
        let rep = patch(&arch, &fake_bundle(), &PatchOptions::default(), &out).expect("patch");
        assert_eq!(rep.strategy, Strategy::StubReplace);
        assert!(rep.stats.replaced >= 1);
        assert!(rep.stats.added >= 2);
        // untouched big entry survives byte-identical
        verify_untouched(&arch, &out, &[b"assets/Global.gd"]).expect("global untouched");
        std::fs::remove_file(&out).ok();
    }

    #[test]
    fn strategy_b_forced_on_real_apk() {
        let Ok(path) = std::env::var("PZX_TEST_APK") else {
            eprintln!("PZX_TEST_APK not set; skipping");
            return;
        };
        let arch = Archive::read(std::path::Path::new(&path)).expect("read");
        let out = std::env::temp_dir().join("pzx_test_patched_b.apk");
        let opts = PatchOptions {
            strategy: Some(Strategy::GlobalInject),
            movescan: true,
        };
        let rep = patch(&arch, &fake_bundle(), &opts, &out).expect("patch B");
        assert_eq!(rep.strategy, Strategy::GlobalInject);
        let out_arch = Archive::read(&out).unwrap();
        let i = out_arch.find(F_GLOBAL).unwrap();
        let c = out_arch.entry_content(i).unwrap();
        let s = String::from_utf8_lossy(&c);
        assert!(s.contains("func _ready():\n\t_pzx_boot()"));
        assert!(s.contains("func _pzx_boot():"));
        std::fs::remove_file(&out).ok();
    }
}
