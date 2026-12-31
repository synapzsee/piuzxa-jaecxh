// Android JNI entry points for the patcher app.
//
// Java side: io.piuzxa.jaecxh.PatchCore with native methods:
//   static native String identify(String apkPath);
//   static native String patch(String apkPath, String outPath, String strategy);
//   static native String exportModzip(String outPath);
// All return JSON. patch runs synchronously; the app calls it from a worker
// thread (the core is memcpy-bound and finishes in seconds on phone storage).

use crate::{identify, inject, json, payload, zip, PatchOptions, Strategy};
use jni::{objects::JString, JNIEnv};
use std::path::Path;

fn err_json<'a>(env: &mut JNIEnv<'a>, msg: &str) -> JString<'a> {
    let s = json::obj(&["ok", &json::b(false), "error", &json::s(msg)]);
    env.new_string(s).expect("new_string")
}

#[no_mangle]
pub extern "system" fn Java_io_piuzxa_jaecxh_PatchCore_identify<'a>(
    mut env: JNIEnv<'a>,
    _this: jni::objects::JClass<'a>,
    path: JString<'a>,
) -> JString<'a> {
    let path_str: String = match env.get_string(&path) {
        Ok(s) => s.into(),
        Err(e) => return err_json(&mut env, &e.to_string()),
    };
    let arch = match zip::Archive::read(Path::new(&path_str)) {
        Ok(a) => a,
        Err(e) => return err_json(&mut env, &e),
    };
    let r = identify::identify(&arch);
    let roster: Vec<String> = r.roster.iter().map(|m| json::s(m)).collect();
    let markers: Vec<String> = r.markers.iter().map(|m| json::s(m)).collect();
    let notes: Vec<String> = r.notes.iter().map(|m| json::s(m)).collect();
    let strategy = match r.strategy {
        Some(s) => json::s(s.as_str()),
        None => "null".to_string(),
    };
    let out = json::obj(&[
        "ok",
        &json::b(r.is_target),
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
        "entries",
        &json::n(arch.entries.len() as u64),
    ]);
    env.new_string(out).expect("new_string")
}

#[no_mangle]
pub extern "system" fn Java_io_piuzxa_jaecxh_PatchCore_patch<'a>(
    mut env: JNIEnv<'a>,
    _this: jni::objects::JClass<'a>,
    path: JString<'a>,
    out_path: JString<'a>,
    strategy: JString<'a>,
) -> JString<'a> {
    let path_str: String = match env.get_string(&path) {
        Ok(s) => s.into(),
        Err(e) => return err_json(&mut env, &e.to_string()),
    };
    let out_str: String = match env.get_string(&out_path) {
        Ok(s) => s.into(),
        Err(e) => return err_json(&mut env, &e.to_string()),
    };
    let strat: String = match env.get_string(&strategy) {
        Ok(s) => s.into(),
        Err(e) => return err_json(&mut env, &e.to_string()),
    };
    let arch = match zip::Archive::read(Path::new(&path_str)) {
        Ok(a) => a,
        Err(e) => return err_json(&mut env, &e),
    };
    let bundle = payload::bundle();
    let mut opts = PatchOptions::default();
    match strat.as_str() {
        "" | "auto" => {}
        "A" => opts.strategy = Some(Strategy::StubReplace),
        "B" => opts.strategy = Some(Strategy::GlobalInject),
        "C" => opts.strategy = Some(Strategy::BootInject),
        _ => return err_json(&mut env, &format!("bad strategy '{}'", strat)),
    }
    match inject::patch(&arch, &bundle, &opts, Path::new(&out_str)) {
        Ok(rep) => {
            let log: Vec<String> = rep.log.iter().map(|l| json::s(l)).collect();
            let added: Vec<String> = rep.added.iter().map(|l| json::s(l)).collect();
            let out = json::obj(&[
                "ok",
                &json::b(true),
                "strategy",
                &json::s(rep.strategy.as_str()),
                "kept",
                &json::n(rep.stats.kept as u64),
                "replaced",
                &json::n(rep.stats.replaced as u64),
                "added",
                &json::n(rep.stats.added as u64),
                "deleted",
                &json::n(rep.stats.deleted as u64),
                "entries",
                &json::n(rep.stats.entries_out as u64),
                "bytes",
                &json::n(rep.stats.bytes_out),
                "log",
                &json::arr(&log),
                "payload_files",
                &json::arr(&added),
            ]);
            env.new_string(out).expect("new_string")
        }
        Err(e) => err_json(&mut env, &e),
    }
}

#[no_mangle]
pub extern "system" fn Java_io_piuzxa_jaecxh_PatchCore_exportModzip<'a>(
    mut env: JNIEnv<'a>,
    _this: jni::objects::JClass<'a>,
    out_path: JString<'a>,
) -> JString<'a> {
    let out_str: String = match env.get_string(&out_path) {
        Ok(s) => s.into(),
        Err(e) => return err_json(&mut env, &e.to_string()),
    };
    let bundle = payload::bundle();
    match crate::modzip::write_modzip(&bundle, Path::new(&out_str)) {
        Ok(n) => {
            let out = json::obj(&[
                "ok",
                &json::b(true),
                "files",
                &json::n(n as u64),
                "path",
                &json::s(&out_str),
            ]);
            env.new_string(out).expect("new_string")
        }
        Err(e) => err_json(&mut env, &e),
    }
}
