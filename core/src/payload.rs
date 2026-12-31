// Embedded payload bundle (generated file list from build.rs).

pub mod generated {
    include!(concat!(env!("OUT_DIR"), "/payload_list.rs"));
}

/// name (APK entry path) -> content
pub fn bundle() -> std::collections::BTreeMap<Vec<u8>, Vec<u8>> {
    generated::bundle()
}

pub fn file_count() -> usize {
    generated::FILE_COUNT
}
