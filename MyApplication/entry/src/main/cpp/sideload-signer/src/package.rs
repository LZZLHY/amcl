//! 应用内只处理当前程序拥有的更新目录。先对照真实 ZIP 声明，随后才允许使用签名材料。
use crate::{err, field, require, R};
use serde_json::{json, Value};
use std::{
    collections::BTreeSet,
    fs::File,
    io::{Read, Seek},
    path::{Path, PathBuf},
};
const META: &str = "HAP identity mismatch";

/// 用户选取的包仍不可信。只允许读取两项小元数据，拒绝重复文件名、越界声明和不支持的产品。
fn read_json<T: Read + Seek>(z: &mut zip::ZipArchive<T>, name: &str) -> R<Value> {
    let mut f = z.by_name(name).map_err(|_| META)?;
    require(f.is_file() && f.size() > 0 && f.size() <= 65536, META)?;
    let mut bytes = Vec::with_capacity(f.size() as usize);
    (&mut f)
        .take(65537)
        .read_to_end(&mut bytes)
        .map_err(|_| META)?;
    require(bytes.len() == f.size() as usize, META)?;
    serde_json::from_slice(&bytes).map_err(|_| META)
}
fn list(v: &Value, key: &str, default: Vec<Value>, limit: usize) -> R<Vec<Value>> {
    match v.get(key) {
        Some(Value::Array(a)) if a.len() <= limit => Ok(a.clone()),
        Some(_) => Err(META),
        None => Ok(default),
    }
}
fn numbers(values: Vec<Value>, min: u64) -> R<Vec<u64>> {
    let mut out = vec![];
    for n in values {
        let x = n.as_u64().ok_or(META)?;
        require((min..=999).contains(&x) && !out.contains(&x), META)?;
        out.push(x);
    }
    Ok(out)
}
fn digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}
/// 四段数字不编码阶段，必须由原件中的产品声明区分；旧三段仍核对真实历史后缀。
fn kind(v: &str, declared: Option<&Value>) -> R<&'static str> {
    let parts: Vec<_> = v.split('.').collect();
    if parts.len() == 4 && !v.contains('-') {
        require(
            v.len() <= 76
                && parts[3] != "0"
                && parts.iter().all(|part| {
                    digits(part)
                        && (!part.starts_with('0') || *part == "0")
                        && part.parse::<u64>().is_ok_and(|n| n <= 9_007_199_254_740_991)
                }),
            META,
        )?;
        return match declared.and_then(Value::as_str) {
            Some("preview") => Ok("preview"),
            Some("stable") => Ok("stable"),
            _ => Err(META),
        };
    }
    let (core, suffix) = v.split_once('-').unwrap_or((v, ""));
    require(
        v.len() <= 80 && core.split('.').count() == 3 && core.split('.').all(digits),
        META,
    )?;
    if suffix.is_empty() {
        require(core == v, META)?;
        return Ok("stable");
    }
    for prefix in ["dev", "pre"] {
        if let Some(n) = suffix.strip_prefix(prefix) {
            if digits(n) && !n.starts_with('0') {
                return Ok(if prefix == "dev" {
                    "developer"
                } else {
                    "preview"
                });
            }
        }
    }
    if let Some((s, n)) = suffix.split_once('.') {
        if matches!(s, "alpha" | "beta" | "rc" | "pre") && digits(n) {
            return Ok("preview");
        }
    }
    Err(META)
}
/// 生产构建只接受发行包。default 试用原件还必须由上层持有授权收据，不能从选择器自报。
pub fn inspect(path: &Path, allow_trial: bool) -> R<Value> {
    let file = File::open(path).map_err(|_| META)?;
    let size = file.metadata().map_err(|_| META)?.len();
    require(size > 22 && size <= 2_147_483_648, META)?;
    // ZipArchive 为同名条目提供最后一项。用中央目录实际数量对照，拒绝覆盖式重复元数据。
    let count = directory_count(&file, size)?;
    let mut z = zip::ZipArchive::new(file).map_err(|_| META)?;
    require(count == z.len() && count <= 65534 && z.offset() == 0, META)?;
    require(
        z.by_name("libs/arm64-v8a/libentry.so")
            .map(|x| x.is_file() && x.size() > 0)
            .unwrap_or(false),
        "HAP ABI incompatible",
    )?;
    let m = read_json(&mut z, "module.json")?;
    let p = read_json(&mut z, "resources/rawfile/product-profile.json")?;
    let a = &m["app"];
    let module = &m["module"];
    let name = field(&p, "name")?;
    let trial = allow_trial
        && name == "default"
        && p["updateTrialProtocol"] == 1
        && p["publishable"] == false
        && p["developerDiagnostics"] == true;
    require(!allow_trial || trial, "HAP product mismatch")?;
    require(
        a["bundleName"] == crate::BUNDLE
            && module["type"] == "entry"
            && field(module, "name")? == "entry",
        META,
    )?;
    require(
        trial
            || (matches!(name, "sideload" | "desktop")
                && p["publishable"] == true
                && p["developerDiagnostics"] == false),
        "HAP product mismatch",
    )?;
    let version = field(a, "versionName")?;
    let release = kind(version, p.get("releaseKind"))?;
    require(!trial || release == "preview", META)?;
    require(p.get("releaseKind").map_or(true, |v| v == release), META)?;
    let code = a["versionCode"].as_u64().ok_or(META)?;
    let api = a["minAPIVersion"].as_u64().ok_or(META)? % 1000;
    require(code > 0 && code <= i32::MAX as u64 && api > 0, META)?;
    let source = field(&p, "sourceRevision")?;
    require(crate::hex_id(source, 40), META)?;
    let mut protocols = numbers(list(&p, "runtimeHostProtocols", vec![json!(1)], 8)?, 1)?;
    require(!protocols.is_empty(), META)?;
    protocols.sort_unstable();
    let plan = match p.get("runtimePlanProtocol") {
        None => 0,
        Some(v) => v.as_u64().ok_or(META)?,
    };
    require(plan <= 2, META)?;
    let majors = numbers(list(&p, "runtimeRequiredMajors", vec![], 64)?, 8)?;
    let capabilities = list(&p, "runtimeRequiredCapabilities", vec![], 24)?;
    let mut seen = BTreeSet::new();
    for item in &capabilities {
        let s = item.as_str().ok_or(META)?;
        require(
            !s.is_empty()
                && s.len() <= 96
                && s.as_bytes()[0].is_ascii_alphanumeric()
                && s.bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b"._-".contains(&b))
                && seen.insert(s),
            META,
        )?;
    }
    require(capabilities.is_empty() || !majors.is_empty(), META)?;
    let devices = module["deviceTypes"].as_array().ok_or(META)?;
    require(
        !devices.is_empty()
            && devices.len() <= 32
            && devices
                .iter()
                .all(|v| v.as_str().is_some_and(|s| !s.is_empty() && s.len() < 50)),
        META,
    )?;
    Ok(
        json!({"inspected":true,"bundleName":crate::BUNDLE,"versionCode":code,"versionName":version,"product":name,
   "minApi":api,"deviceTypes":devices,"sourceRevision":source,"releaseKind":release,"runtimeHostProtocols":protocols,
   "runtimePlanProtocol":plan,"runtimeRequiredCapabilities":capabilities,"runtimeRequiredMajors":majors}),
    )
}
fn directory_count(file: &File, len: u64) -> R<usize> {
    use std::io::SeekFrom;
    let mut reader = file.try_clone().map_err(|_| META)?;
    let n = len.min(65557) as usize;
    let mut buf = vec![0; n];
    reader.seek(SeekFrom::End(-(n as i64))).map_err(|_| META)?;
    reader.read_exact(&mut buf).map_err(|_| META)?;
    for i in (0..=n - 22).rev() {
        if &buf[i..i + 4] != b"PK\x05\x06" {
            continue;
        }
        let u = |offset: usize| u16::from_le_bytes([buf[i + offset], buf[i + offset + 1]]) as usize;
        if i + 22 + u(20) != n {
            continue;
        }
        require(
            u(4) == 0 && u(6) == 0 && u(8) == u(10) && u(10) > 0 && u(10) < 65535,
            META,
        )?;
        let pos = |o: usize| u32::from_le_bytes(buf[i + o..i + o + 4].try_into().unwrap()) as u64;
        require(
            pos(12) + pos(16) == len - n as u64 + i as u64 && pos(12) < 32 * 1024 * 1024,
            META,
        )?;
        return Ok(u(10));
    }
    Err(META)
}
/// 标准未签 HAP 仅从本次导入或任务目录读取。输出名固定，拒绝链接与路径逃逸。
pub fn path(input: &Value, sign: bool) -> R<PathBuf> {
    let raw = field(input, "input")?;
    let path = Path::new(raw);
    require(
        path.is_absolute() && !raw.contains('\0') && raw.len() < 1024,
        err::PATH,
    )?;
    let dir = path.parent().ok_or(err::PATH)?;
    let item = dir.file_name().and_then(|n| n.to_str()).ok_or(err::PATH)?;
    let group = dir.parent().ok_or(err::PATH)?;
    let root = group.parent().ok_or(err::PATH)?;
    let good = |p: &Path| {
        p.symlink_metadata()
            .is_ok_and(|m| m.is_dir() && !m.is_symlink())
    };
    require(
        root.ends_with("sideload-update")
            && crate::hex_id(item, 32)
            && good(root)
            && good(group)
            && good(dir),
        err::PATH,
    )?;
    #[cfg(target_env = "ohos")]
    require(
        root == Path::new("/data/storage/el2/base/haps/entry/files/sideload-update")
            || root == Path::new("/data/storage/el2/base/files/sideload-update"),
        err::PATH,
    )?;
    let task = group.ends_with("tasks") && path.ends_with("unsigned.hap");
    let import = group.ends_with("imports") && path.ends_with("candidate.hap");
    require(
        (task || (!sign && import))
            && path
                .symlink_metadata()
                .is_ok_and(|m| m.is_file() && !m.is_symlink()),
        err::PATH,
    )?;
    Ok(path.to_owned())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reject_wrong_kind_and_duplicates() {
        for bad in [
            "1.0.8-",
            "1..2",
            "bad",
            "1.0.9-pre0",
            "1.0.8-dev01",
            "1.0.7-dev2-fake",
        ] {
            assert!(kind(bad, None).is_err())
        }
        assert_eq!(kind("1.0.8-pre2", None).unwrap(), "preview");
        for stage in ["preview", "stable"] {
            assert_eq!(kind("1.0.11.60", Some(&json!(stage))).unwrap(), stage);
        }
        assert!(kind("1.0.11.60", None).is_err());
        assert!(kind("1.0.11.60", Some(&json!("developer"))).is_err());
        for bad in ["1.0.11.0", "1.0.11.060", "1.0.11.60-beta", "1.0.11.9007199254740992"] {
            assert!(kind(bad, Some(&json!("preview"))).is_err());
        }
        assert!(numbers(vec![json!(1), json!(1)], 1).is_err());
        assert!(numbers(vec![json!("1")], 1).is_err());
        assert!(numbers(vec![json!(1.2)], 1).is_err())
    }
}
