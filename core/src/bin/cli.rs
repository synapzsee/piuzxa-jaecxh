// Host CLI for the patch core: testing and scripting without the Android app.

use std::path::Path;

fn usage() -> ! {
    eprintln!(
        "usage:\n  \
         patchcore-cli identify <apk>\n  \
         patchcore-cli patch <apk> <out.apk> [--strategy A|B|C] [--no-movescan]\n  \
         patchcore-cli modzip <out.zip>"
    );
    std::process::exit(2);
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        usage();
    }
    match args[0].as_str() {
        "identify" => {
            if args.len() < 2 {
                usage();
            }
            let arch =
                patchcore::zip::Archive::read(Path::new(&args[1])).expect("read failed");
            let r = patchcore::identify::identify(&arch);
            println!("{}", json_report(&r));
            if !r.is_target {
                std::process::exit(1);
            }
        }
        "patch" => {
            if args.len() < 3 {
                usage();
            }
            let mut opts = patchcore::PatchOptions::default();
            let mut i = 3;
            while i < args.len() {
                match args[i].as_str() {
                    "--strategy" => {
                        let v = args.get(i + 1).map(|s| s.as_str()).unwrap_or("auto");
                        opts.strategy = match v {
                            "A" => Some(patchcore::Strategy::StubReplace),
                            "B" => Some(patchcore::Strategy::GlobalInject),
                            "C" => Some(patchcore::Strategy::BootInject),
                            "auto" | "" => None,
                            _ => {
                                eprintln!("bad strategy");
                                std::process::exit(2);
                            }
                        };
                        i += 2;
                    }
                    "--no-movescan" => {
                        opts.movescan = false;
                        i += 1;
                    }
                    _ => {
                        eprintln!("unknown arg {}", args[i]);
                        std::process::exit(2);
                    }
                }
            }
            let arch =
                patchcore::zip::Archive::read(Path::new(&args[1])).expect("read failed");
            let bundle = patchcore::payload::bundle();
            eprintln!("payload files: {}", bundle.len());
            match patchcore::inject::patch(&arch, &bundle, &opts, Path::new(&args[2])) {
                Ok(rep) => {
                    println!(
                        "ok strategy={} kept={} replaced={} added={} deleted={} entries={} bytes={}",
                        rep.strategy.as_str(),
                        rep.stats.kept,
                        rep.stats.replaced,
                        rep.stats.added,
                        rep.stats.deleted,
                        rep.stats.entries_out,
                        rep.stats.bytes_out
                    );
                    for l in &rep.log {
                        println!("log: {}", l);
                    }
                }
                Err(e) => {
                    eprintln!("patch failed: {}", e);
                    std::process::exit(1);
                }
            }
        }
        "add" => {
            // patchcore-cli add <in.apk> <out.apk> <entryPath>=<localFile> [...]
            // Generic zip assembly step (dex/so merging). Existing entries with
            // the same name are replaced; signature files are preserved.
            if args.len() < 4 {
                usage();
            }
            let arch =
                patchcore::zip::Archive::read(Path::new(&args[1])).expect("read failed");
            let mut adds: Vec<(Vec<u8>, Vec<u8>)> = vec![];
            let mut reps: Vec<(Vec<u8>, Vec<u8>)> = vec![];
            for spec in &args[3..] {
                let mut parts = spec.splitn(2, '=');
                let name = parts.next().unwrap_or("");
                let file = parts.next().unwrap_or("");
                let data = std::fs::read(file).unwrap_or_else(|e| {
                    eprintln!("read {}: {}", file, e);
                    std::process::exit(1);
                });
                if name.is_empty() || file.is_empty() {
                    eprintln!("bad spec '{}' (want entryPath=file)", spec);
                    std::process::exit(2);
                }
                if arch.find(name.as_bytes()).is_some() {
                    reps.push((name.as_bytes().to_vec(), data));
                } else {
                    adds.push((name.as_bytes().to_vec(), data));
                }
            }
            let rep_refs: Vec<(&[u8], &[u8])> =
                reps.iter().map(|(n, d)| (n.as_slice(), d.as_slice())).collect();
            let add_refs: Vec<(&[u8], &[u8])> =
                adds.iter().map(|(n, d)| (n.as_slice(), d.as_slice())).collect();
            let plan = patchcore::zip::Plan {
                replacements: rep_refs,
                additions: add_refs,
                deletions: vec![],
            };
            let stats = patchcore::zip::rewrite(&arch, &plan, Path::new(&args[2]), true)
                .expect("rewrite failed");
            println!(
                "ok kept={} replaced={} added={} entries={} bytes={}",
                stats.kept, stats.replaced, stats.added, stats.entries_out, stats.bytes_out
            );
        }
        "modzip" => {
            // Mode-B packaging: emit the payload as a native mod zip for the
            // game's own mod loader (user://mods on mobile).
            if args.len() < 2 {
                usage();
            }
            let bundle = patchcore::payload::bundle();
            match patchcore::modzip::write_modzip(&bundle, Path::new(&args[1])) {
                Ok(n) => println!("ok entries={} bytes={}", n, std::fs::metadata(&args[1]).map(|m| m.len()).unwrap_or(0)),
                Err(e) => {
                    eprintln!("modzip failed: {}", e);
                    std::process::exit(1);
                }
            }
        }
        _ => usage(),
    }
}

fn json_report(r: &patchcore::identify::IdentifyReport) -> String {
    use patchcore::json;
    let markers: Vec<String> = r.markers.iter().map(|m| json::s(m)).collect();
    let roster: Vec<String> = r.roster.iter().map(|m| json::s(m)).collect();
    let notes: Vec<String> = r.notes.iter().map(|m| json::s(m)).collect();
    let strategy = match r.strategy {
        Some(s) => json::s(s.as_str()),
        None => "null".to_string(),
    };
    json::obj(&[
        "is_target",
        &json::b(r.is_target),
        "version",
        &json::s(&r.version),
        "hotfix",
        &json::s(&r.hotfix),
        "roster",
        &json::arr(&roster),
        "mod_override",
        &json::s(r.mod_override.as_str()),
        "strategy",
        &strategy,
        "markers",
        &json::arr(&markers),
        "notes",
        &json::arr(&notes),
    ])
}
