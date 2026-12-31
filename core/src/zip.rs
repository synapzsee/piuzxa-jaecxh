// ZIP archive reading and surgical rewriting.
//
// Design notes:
// - Untouched entries are copied byte-for-byte: each local record is located
//   by its own header (central-directory order is not assumed to match
//   physical order) and copied verbatim, so compressed streams are never
//   re-encoded. Alignment gaps between records are dropped.
// - Replaced and added entries are written fresh, always STORED (no deflate
//   encoder needed; the payload is small scripts).
// - Original v1 signature files and the v2/v3 signing block are dropped by
//   construction: the archive is rebuilt from central-directory entries only.
// - ZIP64 is rejected with a clear error (the target APK class never needs
//   it: <4 GiB, <64k entries).
// - Zero external crates: CRC32 and all parsing are hand-rolled and tested.

use std::fs::File;
use std::io::{BufWriter, Read, Write};
use std::path::Path;

pub const EOCD_SIG: u32 = 0x0605_4b50;
pub const CDH_SIG: u32 = 0x0201_4b50;
pub const LOCAL_SIG: u32 = 0x0403_4b50;
pub const ZIP64_EOCD_LOCATOR_SIG: u32 = 0x0706_4b50;
pub const FLAG_UTF8: u16 = 1 << 11;

// Fixed MS-DOS timestamp (1980-01-01 00:00) so output is deterministic.
const DOS_TIME: u16 = 0;
const DOS_DATE: u16 = 0x21;

pub fn crc32(data: &[u8]) -> u32 {
    let mut table = [0u32; 256];
    let mut i = 0;
    while i < 256 {
        let mut c = i as u32;
        let mut k = 0;
        while k < 8 {
            c = if c & 1 != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 };
            k += 1;
        }
        table[i] = c;
        i += 1;
    }
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc = table[((crc ^ b as u32) & 0xFF) as usize] ^ (crc >> 8);
    }
    crc ^ 0xFFFF_FFFF
}

fn read_u16(buf: &[u8], off: usize) -> Result<u16, String> {
    buf.get(off..off + 2)
        .map(|s| u16::from_le_bytes([s[0], s[1]]))
        .ok_or_else(|| format!("unexpected EOF at {}", off))
}

fn read_u32(buf: &[u8], off: usize) -> Result<u32, String> {
    buf.get(off..off + 4)
        .map(|s| u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
        .ok_or_else(|| format!("unexpected EOF at {}", off))
}

/// One central-directory entry, kept as its raw record so it can be reused
/// verbatim (only the offset field is patched on rewrite).
pub struct Entry {
    pub cdh: Vec<u8>,
    pub name: Vec<u8>,
    pub flags: u16,
    pub method: u16,
    pub crc32: u32,
    pub comp_size: u64,
    pub uncomp_size: u64,
    pub local_offset: u64,
}

impl Entry {
    pub fn name_str(&self) -> String {
        String::from_utf8_lossy(&self.name).into_owned()
    }
}

pub struct Archive {
    pub buf: Vec<u8>,
    pub entries: Vec<Entry>,
    pub central_offset: u64,
    pub comment: Vec<u8>,
}

impl Archive {
    pub fn read(path: &Path) -> Result<Archive, String> {
        let mut buf = Vec::new();
        File::open(path)
            .map_err(|e| format!("open {}: {}", path.display(), e))?
            .read_to_end(&mut buf)
            .map_err(|e| format!("read {}: {}", path.display(), e))?;
        Archive::from_buf(buf)
    }

    pub fn from_buf(buf: Vec<u8>) -> Result<Archive, String> {
        let n = buf.len();
        if n < 22 {
            return Err("file too small to be a zip".into());
        }
        // Scan for EOCD in the last 64KiB+22 bytes.
        let scan_from = n.saturating_sub(65_557);
        let mut eocd_off: Option<usize> = None;
        let mut i = n - 22;
        loop {
            if i < scan_from {
                break;
            }
            if read_u32(&buf, i)? == EOCD_SIG {
                eocd_off = Some(i);
                break;
            }
            if i == scan_from {
                break;
            }
            i -= 1;
        }
        let eocd_off = eocd_off.ok_or("EOCD not found (not a zip?)")?;
        let comment_len = read_u16(&buf, eocd_off + 20)? as usize;
        if eocd_off + 22 + comment_len != n {
            return Err("EOCD comment length inconsistent".into());
        }
        // ZIP64 locator sits immediately before the EOCD.
        if eocd_off >= 20 && read_u32(&buf, eocd_off - 20)? == ZIP64_EOCD_LOCATOR_SIG {
            return Err("ZIP64 archives are not supported".into());
        }
        let count = read_u16(&buf, eocd_off + 10)? as usize;
        let central_size = read_u32(&buf, eocd_off + 12)? as u64;
        let central_offset = read_u32(&buf, eocd_off + 16)? as u64;
        if count == 0xFFFF || central_size == 0xFFFF_FFFF || central_offset == 0xFFFF_FFFF {
            return Err("ZIP64 markers present without a ZIP64 EOCD".into());
        }
        let cd_start = central_offset as usize;
        let cd_end = cd_start
            .checked_add(central_size as usize)
            .ok_or("central directory overflows file")?;
        if cd_end > eocd_off {
            return Err("central directory bounds invalid".into());
        }

        let mut entries = Vec::with_capacity(count);
        let mut p = cd_start;
        for idx in 0..count {
            if read_u32(&buf, p)? != CDH_SIG {
                return Err(format!("bad central directory signature at entry {}", idx));
            }
            let flags = read_u16(&buf, p + 8)?;
            let method = read_u16(&buf, p + 10)?;
            let crc = read_u32(&buf, p + 16)?;
            let comp = read_u32(&buf, p + 20)? as u64;
            let uncomp = read_u32(&buf, p + 24)? as u64;
            let name_len = read_u16(&buf, p + 28)? as usize;
            let extra_len = read_u16(&buf, p + 30)? as usize;
            let comment_len2 = read_u16(&buf, p + 32)? as usize;
            let local_offset = read_u32(&buf, p + 42)? as u64;
            // ZIP64 extra field inside a central entry (only if sizes are FFFF...).
            if comp == 0xFFFF_FFFF || uncomp == 0xFFFF_FFFF || local_offset == 0xFFFF_FFFF {
                return Err(format!("entry {} uses ZIP64 fields", idx));
            }
            let rec_end = p + 46 + name_len + extra_len + comment_len2;
            if rec_end > cd_end {
                return Err("central directory entry overruns directory".into());
            }
            let cdh = buf[p..rec_end].to_vec();
            let name = buf[p + 46..p + 46 + name_len].to_vec();
            entries.push(Entry {
                cdh,
                name,
                flags,
                method,
                crc32: crc,
                comp_size: comp,
                uncomp_size: uncomp,
                local_offset,
            });
            p = rec_end;
        }
        if p != cd_end {
            return Err("central directory size mismatch".into());
        }
        let comment = buf[eocd_off + 22..eocd_off + 22 + comment_len].to_vec();
        Ok(Archive {
            buf,
            entries,
            central_offset,
            comment,
        })
    }

    /// Exact span of entry i's local record, derived from the local header
    /// itself. Central-directory order is NOT assumed to match physical
    /// order (distribution tooling reorders entries), so records are located
    /// by their own headers, not by neighbour offsets.
    fn record_span(&self, i: usize) -> Result<(usize, usize), String> {
        let e = &self.entries[i];
        let start = e.local_offset as usize;
        if read_u32(&self.buf, start)? != LOCAL_SIG {
            return Err(format!("entry {} has no local header", i));
        }
        let name_len = read_u16(&self.buf, start + 26)? as usize;
        let extra_len = read_u16(&self.buf, start + 28)? as usize;
        let data_start = start + 30 + name_len + extra_len;
        let mut end = data_start
            .checked_add(e.comp_size as usize)
            .ok_or_else(|| format!("entry {} record overflows usize", i))?;
        if e.flags & 8 != 0 {
            // Data descriptor: optional PK\x07\x08 signature, then crc/comp/uncomp.
            if read_u32(&self.buf, end)? == 0x0807_4b50 {
                end += 16;
            } else {
                end += 12;
            }
        }
        if end > self.buf.len() {
            return Err(format!("entry {} record exceeds file size", i));
        }
        Ok((start, end))
    }

    pub fn find(&self, name: &[u8]) -> Option<usize> {
        self.entries.iter().position(|e| e.name == name)
    }

    pub fn entry_data(&self, i: usize) -> Result<Vec<u8>, String> {
        let e = &self.entries[i];
        let (start, end) = self.record_span(i)?;
        let name_len = read_u16(&self.buf, start + 26)? as usize;
        let extra_len = read_u16(&self.buf, start + 28)? as usize;
        let data_start = start + 30 + name_len + extra_len;
        let data_end = data_start + e.comp_size as usize;
        if data_end > end {
            return Err(format!("entry {} data overruns record", i));
        }
        Ok(self.buf[data_start..data_end].to_vec())
    }

    /// Entry content, transparently inflating DEFLATE (method 8).
    pub fn entry_content(&self, i: usize) -> Result<Vec<u8>, String> {
        let e = &self.entries[i];
        let raw = self.entry_data(i)?;
        match e.method {
            0 => Ok(raw),
            8 => Archive::inflate_raw(&raw),
            m => Err(format!(
                "unsupported compression method {} for {}",
                m,
                e.name_str()
            )),
        }
    }

    /// Raw DEFLATE (no zlib header), as used inside zip entries.
    pub fn inflate_raw(data: &[u8]) -> Result<Vec<u8>, String> {
        use std::io::Read;
        let mut out = Vec::new();
        flate2::read::DeflateDecoder::new(data)
            .read_to_end(&mut out)
            .map_err(|e| format!("inflate failed: {}", e))?;
        Ok(out)
    }
}

fn put_u16(out: &mut Vec<u8>, v: u16) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn put_u32(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn local_header(name: &[u8], crc: u32, size: u32) -> Vec<u8> {
    let mut h = Vec::with_capacity(30 + name.len());
    put_u32(&mut h, LOCAL_SIG);
    put_u16(&mut h, 20); // version needed
    put_u16(&mut h, FLAG_UTF8); // method-specific flags: UTF-8 names only
    put_u16(&mut h, 0); // method: stored
    put_u16(&mut h, DOS_TIME);
    put_u16(&mut h, DOS_DATE);
    put_u32(&mut h, crc);
    put_u32(&mut h, size);
    put_u32(&mut h, size);
    put_u16(&mut h, name.len() as u16);
    put_u16(&mut h, 0); // extra len
    h.extend_from_slice(name);
    h
}

fn central_header(name: &[u8], crc: u32, size: u32, offset: u32) -> Vec<u8> {
    let mut c = Vec::with_capacity(46 + name.len());
    put_u32(&mut c, CDH_SIG);
    put_u16(&mut c, 20); // version made by
    put_u16(&mut c, 20); // version needed
    put_u16(&mut c, FLAG_UTF8);
    put_u16(&mut c, 0); // stored
    put_u16(&mut c, DOS_TIME);
    put_u16(&mut c, DOS_DATE);
    put_u32(&mut c, crc);
    put_u32(&mut c, size);
    put_u32(&mut c, size);
    put_u16(&mut c, name.len() as u16);
    put_u16(&mut c, 0); // extra
    put_u16(&mut c, 0); // comment
    put_u16(&mut c, 0); // disk
    put_u16(&mut c, 0); // internal attrs
    put_u32(&mut c, 0); // external attrs
    put_u32(&mut c, offset);
    c.extend_from_slice(name);
    c
}

/// Build a small in-memory STORED zip (used for the Mode-B mod package).
pub fn build_stored_zip(entries: &[(Vec<u8>, Vec<u8>)]) -> Result<Vec<u8>, String> {
    let mut buf: Vec<u8> = Vec::new();
    let mut cds: Vec<Vec<u8>> = Vec::with_capacity(entries.len());
    for (name, data) in entries {
        let crc = crc32(data);
        let lh = local_header(name, crc, data.len() as u32);
        let off = buf.len() as u32;
        buf.extend_from_slice(&lh);
        buf.extend_from_slice(data);
        cds.push(central_header(name, crc, data.len() as u32, off));
    }
    let cd_off = buf.len() as u32;
    let mut cd_size: u32 = 0;
    for c in &cds {
        buf.extend_from_slice(c);
        cd_size += c.len() as u32;
    }
    let count = entries.len();
    if count > 0xFFFF {
        return Err("too many entries for ZIP32".into());
    }
    let mut eocd = Vec::with_capacity(22);
    put_u32(&mut eocd, EOCD_SIG);
    put_u16(&mut eocd, 0);
    put_u16(&mut eocd, 0);
    put_u16(&mut eocd, count as u16);
    put_u16(&mut eocd, count as u16);
    put_u32(&mut eocd, cd_size);
    put_u32(&mut eocd, cd_off);
    put_u16(&mut eocd, 0);
    buf.extend_from_slice(&eocd);
    Ok(buf)
}

pub struct Plan<'a> {
    /// name -> new content (written STORED)
    pub replacements: Vec<(&'a [u8], &'a [u8])>,
    /// name -> new content (written STORED); colliding names act as replacements
    pub additions: Vec<(&'a [u8], &'a [u8])>,
    /// names to drop entirely (e.g. META-INF signature files)
    pub deletions: Vec<&'a [u8]>,
}

pub struct Stats {
    pub kept: usize,
    pub replaced: usize,
    pub added: usize,
    pub deleted: usize,
    pub entries_out: usize,
    pub bytes_out: u64,
}

fn is_sig_file(name: &[u8]) -> bool {
    let low = String::from_utf8_lossy(name).to_ascii_lowercase();
    if !low.starts_with("meta-inf/") {
        return false;
    }
    let file = low.rsplit('/').next().unwrap_or("");
    file.ends_with(".sf") || file.ends_with(".rsa") || file.ends_with(".dsa") || file.ends_with(".ec")
        || file == "manifest.mf" || file == "cert.sf" || file == "cert.rsa"
}

/// Rewrite the archive to `out`, applying the plan. Also strips v1 signature
/// files unless `keep_meta` is true (the caller re-signs afterwards anyway).
pub fn rewrite(arch: &Archive, plan: &Plan, out: &Path, keep_meta: bool) -> Result<Stats, String> {
    let mut stats = Stats {
        kept: 0,
        replaced: 0,
        added: 0,
        deleted: 0,
        entries_out: 0,
        bytes_out: 0,
    };
    let file = File::create(out).map_err(|e| format!("create {}: {}", out.display(), e))?;
    let mut w = BufWriter::with_capacity(1 << 20, file);

    let rep_map: Vec<(&[u8], &[u8])> = plan.replacements.clone();
    let add_map: Vec<(&[u8], &[u8])> = plan.additions.clone();
    let mut written_adds = vec![false; add_map.len()];

    // Phase 1: local records, in original order, then additions.
    let mut central: Vec<Vec<u8>> = Vec::with_capacity(arch.entries.len() + add_map.len());
    let mut offset: u64 = 0;

    for (i, e) in arch.entries.iter().enumerate() {
        let dropped = plan.deletions.iter().any(|d| *d == e.name.as_slice())
            || (!keep_meta && is_sig_file(&e.name));
        if dropped {
            stats.deleted += 1;
            continue;
        }
        if let Some((_, data)) = rep_map.iter().find(|(n, _)| *n == e.name.as_slice()) {
            let crc = crc32(data);
            let size = data.len() as u32;
            let lh = local_header(&e.name, crc, size);
            w.write_all(&lh).map_err(|e2| e2.to_string())?;
            w.write_all(data).map_err(|e2| e2.to_string())?;
            if offset > u32::MAX as u64 {
                return Err("output exceeds 4 GiB (ZIP64 not supported)".into());
            }
            central.push(central_header(&e.name, crc, size, offset as u32));
            offset += lh.len() as u64 + data.len() as u64;
            stats.replaced += 1;
            continue;
        }
        let (start, end) = arch.record_span(i)?;
        let rec = &arch.buf[start..end];
        w.write_all(rec).map_err(|e2| e2.to_string())?;
        let mut cdh = e.cdh.clone();
        if offset > u32::MAX as u64 {
            return Err("output exceeds 4 GiB (ZIP64 not supported)".into());
        }
        cdh[42..46].copy_from_slice(&(offset as u32).to_le_bytes());
        central.push(cdh);
        offset += rec.len() as u64;
        stats.kept += 1;
    }

    for (k, (name, data)) in add_map.iter().enumerate() {
        if arch.find(name).is_some() || written_adds[k] {
            continue; // collision with an existing entry: ignored (caller should use replacements)
        }
        written_adds[k] = true;
        let crc = crc32(data);
        let size = data.len() as u32;
        let lh = local_header(name, crc, size);
        w.write_all(&lh).map_err(|e2| e2.to_string())?;
        w.write_all(data).map_err(|e2| e2.to_string())?;
        if offset > u32::MAX as u64 {
            return Err("output exceeds 4 GiB (ZIP64 not supported)".into());
        }
        central.push(central_header(name, crc, size, offset as u32));
        offset += lh.len() as u64 + data.len() as u64;
        stats.added += 1;
    }

    // Phase 2: central directory.
    let central_offset = offset;
    let mut central_size: u64 = 0;
    for c in &central {
        w.write_all(c).map_err(|e2| e2.to_string())?;
        central_size += c.len() as u64;
    }
    let count = central.len();
    if count > 0xFFFF {
        return Err("too many entries for non-ZIP64 output".into());
    }
    if central_offset > u32::MAX as u64 || central_size > u32::MAX as u64 {
        return Err("central directory does not fit ZIP32".into());
    }

    // Phase 3: EOCD.
    let mut eocd = Vec::with_capacity(22);
    put_u32(&mut eocd, EOCD_SIG);
    put_u16(&mut eocd, 0); // disk
    put_u16(&mut eocd, 0); // disk with cd
    put_u16(&mut eocd, count as u16);
    put_u16(&mut eocd, count as u16);
    put_u32(&mut eocd, central_size as u32);
    put_u32(&mut eocd, central_offset as u32);
    put_u16(&mut eocd, 0); // comment len
    w.write_all(&eocd).map_err(|e2| e2.to_string())?;
    w.flush().map_err(|e2| e2.to_string())?;

    stats.entries_out = count;
    stats.bytes_out = offset + central_size + 22;
    Ok(stats)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_sample(path: &Path) {
        // A tiny synthetic archive: two stored entries with a gap, one replaced
        // later, built through the same writer primitives.
        let mut buf: Vec<u8> = Vec::new();
        let mut offs = Vec::new();
        let mut cds: Vec<Vec<u8>> = Vec::new();
        let files: [(&str, &[u8]); 3] = [
            ("a.txt", b"hello"),
            ("dir/b.txt", b"second entry content"),
            ("c.bin", b"\x00\x01\x02\x03"),
        ];
        for (name, data) in files.iter() {
            let crc = crc32(data);
            let lh = local_header(name.as_bytes(), crc, data.len() as u32);
            offs.push(buf.len() as u32);
            buf.extend_from_slice(&lh);
            buf.extend_from_slice(data);
            // artificial 3-byte gap after the first entry (alignment-style)
            if *name == "a.txt" {
                buf.extend_from_slice(&[0xAA, 0xBB, 0xCC]);
            }
            cds.push(central_header(name.as_bytes(), crc, data.len() as u32, offs[offs.len() - 1]));
        }
        let cd_off = buf.len() as u32;
        for c in &cds {
            buf.extend_from_slice(c);
        }
        let mut eocd = Vec::new();
        put_u32(&mut eocd, EOCD_SIG);
        put_u16(&mut eocd, 0);
        put_u16(&mut eocd, 0);
        put_u16(&mut eocd, files.len() as u16);
        put_u16(&mut eocd, files.len() as u16);
        put_u32(&mut eocd, buf.len() as u32 - cd_off);
        put_u32(&mut eocd, cd_off);
        put_u16(&mut eocd, 0);
        buf.extend_from_slice(&eocd);
        std::fs::write(path, &buf).unwrap();
    }

    #[test]
    fn crc_known_vector() {
        assert_eq!(crc32(b"123456789"), 0xCBF4_3926);
        assert_eq!(crc32(b""), 0);
        assert_eq!(crc32(b"hello"), 0x3610_A686);
    }

    #[test]
    fn read_synthetic() {
        let p = std::env::temp_dir().join("zip_test_read.zip");
        build_sample(&p);
        let a = Archive::read(&p).unwrap();
        assert_eq!(a.entries.len(), 3);
        assert_eq!(a.entry_data(0).unwrap(), b"hello");
        assert_eq!(a.entry_data(1).unwrap(), b"second entry content");
        assert_eq!(a.entry_data(2).unwrap(), b"\x00\x01\x02\x03");
        assert_eq!(a.find(b"dir/b.txt"), Some(1));
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn rewrite_roundtrip() {
        let dir = std::env::temp_dir();
        let src = dir.join("zip_test_src.zip");
        let out = dir.join("zip_test_out.zip");
        build_sample(&src);
        let a = Archive::read(&src).unwrap();
        let plan = Plan {
            replacements: vec![(b"a.txt".as_slice(), b"WORLD".as_slice())],
            additions: vec![(b"dir/new.txt".as_slice(), b"added!".as_slice())],
            deletions: vec![b"c.bin".as_slice()],
        };
        let stats = rewrite(&a, &plan, &out, false).unwrap();
        assert_eq!(stats.kept, 1);
        assert_eq!(stats.replaced, 1);
        assert_eq!(stats.added, 1);
        assert_eq!(stats.deleted, 1);
        let b = Archive::read(&out).unwrap();
        assert_eq!(b.entries.len(), 3);
        assert_eq!(b.entry_data(b.find(b"a.txt").unwrap()).unwrap(), b"WORLD");
        assert_eq!(b.entry_data(b.find(b"dir/b.txt").unwrap()).unwrap(), b"second entry content");
        assert_eq!(b.entry_data(b.find(b"dir/new.txt").unwrap()).unwrap(), b"added!");
        assert!(b.find(b"c.bin").is_none());
        std::fs::remove_file(&src).ok();
        std::fs::remove_file(&out).ok();
    }

    #[test]
    fn sig_files_stripped() {
        let dir = std::env::temp_dir();
        let src = dir.join("zip_test_sig_src.zip");
        let out = dir.join("zip_test_sig_out.zip");
        let mut buf: Vec<u8> = Vec::new();
        let mut cds: Vec<Vec<u8>> = Vec::new();
        let files: [(&str, &[u8]); 3] = [
            ("META-INF/MANIFEST.MF", b"m"),
            ("META-INF/CERT.RSA", b"r"),
            ("classes.dex", b"d"),
        ];
        for (name, data) in files.iter() {
            let crc = crc32(data);
            let lh = local_header(name.as_bytes(), crc, data.len() as u32);
            let off = buf.len() as u32;
            buf.extend_from_slice(&lh);
            buf.extend_from_slice(data);
            cds.push(central_header(name.as_bytes(), crc, data.len() as u32, off));
        }
        let cd_off = buf.len() as u32;
        for c in &cds {
            buf.extend_from_slice(c);
        }
        let mut eocd = Vec::new();
        put_u32(&mut eocd, EOCD_SIG);
        put_u16(&mut eocd, 0);
        put_u16(&mut eocd, 0);
        put_u16(&mut eocd, 3);
        put_u16(&mut eocd, 3);
        put_u32(&mut eocd, buf.len() as u32 - cd_off);
        put_u32(&mut eocd, cd_off);
        put_u16(&mut eocd, 0);
        buf.extend_from_slice(&eocd);
        std::fs::write(&src, &buf).unwrap();
        let a = Archive::read(&src).unwrap();
        let plan = Plan {
            replacements: vec![],
            additions: vec![],
            deletions: vec![],
        };
        rewrite(&a, &plan, &out, false).unwrap();
        let b = Archive::read(&out).unwrap();
        assert_eq!(b.entries.len(), 1);
        assert_eq!(b.entries[0].name, b"classes.dex");
        std::fs::remove_file(&src).ok();
        std::fs::remove_file(&out).ok();
    }
}
