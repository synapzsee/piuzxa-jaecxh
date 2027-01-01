// patchcore — APK inspection and injection library.
//
// Pure Rust, no heavy dependencies. The Android build wraps this in a JNI
// cdylib (jni_bridge.rs); host builds expose the CLI binary used for tests.

pub mod zip;
pub mod identify;
pub mod inject;
pub mod payload;
pub mod modzip;
pub mod jni_bridge;

/// Version of the patch logic itself (bumped when strategies/payload change).
pub const PATCHER_VERSION: &str = "0.7.1";

/// Wiring strategy used for a given input APK.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Strategy {
    /// Replace the dead `ModOverride` autoload stub with the bootstrap.
    StubReplace,
    /// Pattern-inject into `Global.gd`.
    GlobalInject,
    /// Pattern-inject into `Boot.gd`.
    BootInject,
}

impl Strategy {
    pub fn as_str(&self) -> &'static str {
        match self {
            Strategy::StubReplace => "A:ModOverride",
            Strategy::GlobalInject => "B:Global.gd",
            Strategy::BootInject => "C:Boot.gd",
        }
    }
}

/// Options for one patch run.
#[derive(Debug, Clone)]
pub struct PatchOptions {
    /// Force a strategy; None = auto (try in order A, B, C).
    pub strategy: Option<Strategy>,
    /// Include the character/state listing snapshot in the report payload.
    pub movescan: bool,
}

impl Default for PatchOptions {
    fn default() -> Self {
        PatchOptions {
            strategy: None,
            movescan: true,
        }
    }
}

/// Small JSON helper (no serde): builds flat/nested objects from strings.
pub mod json {
    pub fn escape(s: &str) -> String {
        let mut out = String::with_capacity(s.len() + 8);
        for c in s.chars() {
            match c {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
                c => out.push(c),
            }
        }
        out
    }

    pub fn obj(parts: &[&str]) -> String {
        // parts: alternating key, value-JSON (values pre-serialized)
        let mut s = String::from("{");
        let mut first = true;
        let mut it = parts.iter();
        while let Some(k) = it.next() {
            if let Some(v) = it.next() {
                if !first {
                    s.push(',');
                }
                first = false;
                s.push('"');
                s.push_str(&escape(k));
                s.push_str("\":");
                s.push_str(v);
            }
        }
        s.push('}');
        s
    }

    pub fn arr(items: &[String]) -> String {
        let mut s = String::from("[");
        for (i, it) in items.iter().enumerate() {
            if i > 0 {
                s.push(',');
            }
            s.push_str(it);
        }
        s.push(']');
        s
    }

    pub fn s(v: &str) -> String {
        format!("\"{}\"", escape(v))
    }

    pub fn b(v: bool) -> String {
        if v { "true".into() } else { "false".into() }
    }

    pub fn n(v: u64) -> String {
        v.to_string()
    }
}
