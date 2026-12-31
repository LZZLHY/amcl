//! AMCL 应用内签名核心。仅有五种本地操作，不提供命令、自选算法脚本、下载地址或远程签名入口。
//! 由侧载原生模块静态链接，密钥仅随一次异步请求传递，错误只向 ArkTS 返回固定类型。
mod identity;
#[cfg(test)]
mod interop;
mod package;
mod sign;
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::time::{SystemTime, UNIX_EPOCH};
use zeroize::Zeroize;

const BUNDLE: &str = "com.amcl.launcher";
type R<T> = Result<T, &'static str>;
mod err {
    pub const PATH: &str = "Invalid private update path";
}
fn sha(v: &[u8]) -> String {
    format!("{:x}", Sha256::digest(v))
}
fn hex_id(s: &str, n: usize) -> bool {
    s.len() == n
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
fn require(x: bool, msg: &'static str) -> R<()> {
    if x {
        Ok(())
    } else {
        Err(msg)
    }
}
fn field<'a>(v: &'a Value, k: &str) -> R<&'a str> {
    v[k].as_str()
        .filter(|s| !s.is_empty())
        .ok_or("Invalid signing request")
}
fn bytes(v: &Value, k: &str, limit: usize) -> R<Vec<u8>> {
    let text = field(v, k)?;
    require(text.len() <= limit * 2, "Invalid material size")?;
    let b = STANDARD
        .decode(text)
        .map_err(|_| "Invalid material encoding")?;
    require(!b.is_empty() && b.len() <= limit, "Invalid material size")?;
    Ok(b)
}
fn now() -> R<u64> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| "Invalid system time")?
        .as_millis() as u64)
}
fn run(v: &Value) -> R<Value> {
    match field(v, "op")? {
        "generate" => identity::generate(),
        "restore" => identity::restore(&v["request"]),
        "profile" => sign::profile_info(v),
        "inspect" => package::inspect(&package::path(v, false)?, v["trial"] == true),
        "sign" => sign::sign(v),
        _ => Err("Unsupported signing operation"),
    }
}
fn wipe(v: &mut Value) {
    match v {
        Value::String(s) => s.zeroize(),
        Value::Array(items) => items.iter_mut().for_each(wipe),
        Value::Object(obj) => obj.values_mut().for_each(wipe),
        _ => {}
    }
}
/// 调用方独占输入与输出缓冲区。上限在两侧独立执行，所有错误均清除解析材料，不回显输入。
pub fn process_for_product(input: &[u8], output: &mut [u8], allow_trial: bool) -> usize {
    if input.len() > 4 * 1024 * 1024 {
        return 0;
    }
    let mut request: Value = match serde_json::from_slice(input) {
        Ok(x) => x,
        Err(_) => return 0,
    };
    // 原生产品开关来自 Hvigor，不接受 JS、路由或手选文件自行扩大到内部试用包。
    let outcome = if !allow_trial && (request["trial"] == true || request["job"]["trial"] == true) {
        Err("HAP product mismatch")
    } else {
        run(&request)
    };
    let mut result = match outcome {
        Ok(v) => v,
        Err(e) => json!({"failureReason":e,"error":true}),
    };
    wipe(&mut request);
    let mut writer = std::io::Cursor::new(output);
    let ok = serde_json::to_writer(&mut writer, &result).is_ok();
    wipe(&mut result);
    if ok {
        writer.position() as usize
    } else {
        writer.into_inner().zeroize();
        0
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fixed_failure_redacts_request() {
        let mut out = vec![0; 1024];
        let n = process_for_product(
            br#"{"op":"ignore","password":"never-print-me"}"#,
            &mut out,
            false,
        );
        assert!(n > 0);
        assert!(!std::str::from_utf8(&out[..n])
            .unwrap()
            .contains("never-print-me"));
        assert_eq!(process_for_product(b"{", &mut out, false), 0);
        let n = process_for_product(br#"{"op":"generate","trial":true}"#, &mut out, false);
        assert!(std::str::from_utf8(&out[..n])
            .unwrap()
            .contains("HAP product mismatch"));
    }
}
