//! 生成和续用签名身份。只用 P12 内实际私钥对应的公钥，证书名称与账号名不充当证明。
use crate::{bytes, field, now, require, BUNDLE, R};
use base64::{
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
    Engine,
};
use der::{Decode, Encode, EncodePem};
use hapsigner::SigningKey;
use p256::pkcs8::{DecodePrivateKey, EncodePrivateKey, EncodePublicKey};
use rand::{rngs::OsRng, RngCore};
use rsa::pkcs1v15;
use serde_json::{json, Value};
use spki::SubjectPublicKeyInfoOwned;
use std::{str::FromStr, time::Duration};
use x509_cert::{
    builder::{Builder, CertificateBuilder, Profile, RequestBuilder},
    name::Name,
    serial_number::SerialNumber,
    time::Validity,
    Certificate,
};
use zeroize::Zeroizing;
const KEY: &str = "Signing alias unavailable";
const PUBLIC: &str = "Signing public key encoding unsupported";
const ALIAS: &str = "amclupdate";

/// 使用平台约定的 subjectPublicKey 原始位串。导出的只是公开安装标识。
pub fn app_id(spki: &SubjectPublicKeyInfoOwned) -> R<String> {
    let s = spki.subject_public_key.as_bytes().ok_or(PUBLIC)?;
    require(
        !s.is_empty()
            && matches!(
                spki.algorithm.oid.to_string().as_str(),
                "1.2.840.10045.2.1" | "1.2.840.113549.1.1.1"
            ),
        PUBLIC,
    )?;
    Ok(format!("{BUNDLE}_{}", STANDARD.encode(s)))
}
pub fn dates(c: &Certificate) -> (u64, u64) {
    let v = c.tbs_certificate.validity;
    (
        v.not_before.to_unix_duration().as_secs() * 1000,
        v.not_after.to_unix_duration().as_secs() * 1000,
    )
}
pub fn saved_key(m: &Value) -> R<SigningKey> {
    let b = Zeroizing::new(bytes(m, "p12Base64", 256 * 1024)?);
    let alias = field(m, "keyAlias")?;
    let load = |s: &str| {
        SigningKey::from_pkcs12(&b, field(m, "storePassword")?, s, field(m, "keyPassword")?)
            .map_err(|_| KEY)
    };
    // Java PKCS12 规范化其写出的别名为小写，旧版持久配置保留了原拼写。
    load(alias).or_else(|_| load(&alias.to_ascii_lowercase()))
}
pub fn public(key: &[u8]) -> R<SubjectPublicKeyInfoOwned> {
    let der = if let Ok(k) = p256::ecdsa::SigningKey::from_pkcs8_der(key) {
        k.verifying_key().to_public_key_der()
    } else if let Ok(k) = p384::ecdsa::SigningKey::from_pkcs8_der(key) {
        k.verifying_key().to_public_key_der()
    } else {
        let k = rsa::RsaPrivateKey::from_pkcs8_der(key).map_err(|_| KEY)?;
        k.to_public_key().to_public_key_der()
    }
    .map_err(|_| PUBLIC)?;
    SubjectPublicKeyInfoOwned::from_der(der.as_bytes()).map_err(|_| PUBLIC)
}

/// 临时自签的持有者仅用于兼容旧版 P12 读取器。正式签包一律另取本次授权的真实叶证书。
fn request(key: &[u8], holder: Option<&[u8]>) -> R<(String, Vec<u8>, &'static str)> {
    let name = Name::from_str("CN=AMCL Update").map_err(|_| KEY)?;
    let info = public(key)?;
    let profile = Profile::Leaf {
        issuer: name.clone(),
        enable_key_agreement: false,
        enable_key_encipherment: false,
    };
    let validity = Validity::from_now(Duration::from_secs(86400)).map_err(|_| KEY)?;
    let sn = SerialNumber::from(OsRng.next_u64() | 1);
    // 库为不同密钥提供类型化签名器，同一函数同时约束证书请求和本地占位证书。
    macro_rules! prepare {
        ($signer:expr,$signature:ty,$alg:expr) => {{
            let signer = $signer;
            let csr = RequestBuilder::new(name.clone(), &signer)
                .map_err(|_| KEY)?
                .build::<$signature>()
                .map_err(|_| KEY)?;
            let cert = if let Some(h) = holder {
                h.to_vec()
            } else {
                CertificateBuilder::new(profile, sn, validity, name, info, &signer)
                    .map_err(|_| KEY)?
                    .build::<$signature>()
                    .map_err(|_| KEY)?
                    .to_der()
                    .map_err(|_| KEY)?
            };
            Ok((
                csr.to_pem(der::pem::LineEnding::LF).map_err(|_| KEY)?,
                cert,
                $alg,
            ))
        }};
    }
    if let Ok(k) = p256::ecdsa::SigningKey::from_pkcs8_der(key) {
        prepare!(k, p256::ecdsa::DerSignature, "SHA256withECDSA")
    } else if let Ok(k) = p384::ecdsa::SigningKey::from_pkcs8_der(key) {
        prepare!(k, p384::ecdsa::DerSignature, "SHA256withECDSA")
    } else {
        let k = rsa::RsaPrivateKey::from_pkcs8_der(key).map_err(|_| KEY)?;
        prepare!(
            pkcs1v15::SigningKey::<sha2::Sha256>::new(k),
            pkcs1v15::Signature,
            "SHA256withRSA/PSS"
        )
    }
}

fn material(key: &[u8], issuer: Option<&[u8]>) -> R<Value> {
    let (csr, holder, alg) = request(key, issuer)?;
    let mut random = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(&mut *random);
    let secret = Zeroizing::new(URL_SAFE_NO_PAD.encode(&*random));
    let pfx = p12::PFX::new(&holder, key, None, &secret, ALIAS).ok_or(KEY)?;
    let data = Zeroizing::new(pfx.to_der());
    let v = json!({"keyAlias":ALIAS,"keyPassword":secret.as_str(),"storePassword":secret.as_str(),"signAlg":alg,
  "csr":csr,"p12Base64":STANDARD.encode(&*data)});
    // 在交给 HUKS 前先验证可回读，防止发布不支持的 P12 或别名。
    require(
        public(&saved_key(&v)?.private_key_der)? == public(key)?,
        KEY,
    )?;
    Ok(v)
}
pub fn generate() -> R<Value> {
    let private = p256::ecdsa::SigningKey::random(&mut OsRng)
        .to_pkcs8_der()
        .map_err(|_| KEY)?;
    material(private.as_bytes(), None)
}

/// 已保存密钥优先。默认模板只在当前已装公钥完全匹配时可用；无原私钥的换钥另走官方身份核实。
pub fn restore(input: &Value) -> R<Value> {
    require(
        field(input, "bundleName")? == BUNDLE,
        "Profile bundle mismatch",
    )?;
    let cached = input["provider"] == "cached-key";
    let key = if cached {
        let mut old = saved_key(&input["saved"])?;
        Zeroizing::new(std::mem::take(&mut old.private_key_der))
    } else {
        require(input["provider"] == "bundled-template", KEY)?;
        let pem = field(input, "privatePem")?;
        require(pem.len() <= 16384, KEY)?;
        // HoKit 兼容目录由原构建器输出单行 Base64，小白按 64 列换行。严格检查唯一 PKCS#8
        // 边界，只消除换行。禁止标签混用、嵌套材料或夹带其他正文。随后仍从私钥导出公钥核实 appId。
        let body = pem
            .trim()
            .strip_prefix("-----BEGIN PRIVATE KEY-----")
            .and_then(|value| value.strip_suffix("-----END PRIVATE KEY-----"))
            .ok_or("Invalid template encoding")?;
        let encoded = Zeroizing::new(body.lines().filter(|s| !s.is_empty()).collect::<String>());
        let der = STANDARD
            .decode(encoded.as_bytes())
            .map_err(|_| "Invalid template encoding")?;
        require(!der.is_empty(), "Invalid template encoding")?;
        Zeroizing::new(der)
    };
    let spki = public(&key)?;
    let actual = app_id(&spki)?;
    require(
        actual == field(input, "appId")? || (cached && input["allowProfileContinuation"] == true),
        "Profile identifier mismatch",
    )?;
    let mut team = field(input, "defaultTeamId")?;
    let candidates = input["certificates"].as_array().ok_or(KEY)?;
    require(candidates.len() <= 32, KEY)?;
    let mut winner: Option<(u64, u64, Vec<u8>, &Value)> = None;
    let time = now()?;
    let mut incomplete = false;
    for row in candidates {
        let bytes = bytes(row, "certificateBase64", 128 * 1024)?;
        // 有关或无关的过期链都不能参与签名。损坏列表不能被解释成允许再申请一张。
        let chain = match SigningKey::cert_chain_from_bytes(&bytes) {
            Ok(v) => v,
            Err(_) => {
                incomplete = true;
                continue;
            }
        };
        let der = chain.first().ok_or(KEY)?;
        let cert = Certificate::from_der(der).map_err(|_| KEY)?;
        if cert.tbs_certificate.subject_public_key_info != spki {
            continue;
        }
        let (begin, end) = dates(&cert);
        if time >= begin && time < end && winner.as_ref().map_or(true, |w| begin > w.0) {
            winner = Some((begin, end, der.clone(), row));
        }
    }
    let mut value = material(&key, winner.as_ref().map(|w| w.2.as_slice()))?;
    if let Some((begin, end, _, cert)) = winner {
        team = field(cert, "teamId")?;
        value["originalCertificateId"] = json!(field(cert, "id")?);
        value["originalCertificateObjectId"] = json!(field(cert, "objectId")?);
        value["originalCertificateValidFrom"] = json!(begin);
        value["originalCertificateValidUntil"] = json!(end);
    } else if incomplete {
        return Err("Certificate list incomplete");
    }
    value["teamId"] = json!(team);
    value["originalAppId"] = json!(actual);
    Ok(value)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn roundtrip() {
        for bytes in [
            p256::ecdsa::SigningKey::random(&mut OsRng)
                .to_pkcs8_der()
                .unwrap(),
            p384::ecdsa::SigningKey::random(&mut OsRng)
                .to_pkcs8_der()
                .unwrap(),
        ] {
            let k = bytes.as_bytes();
            let m = material(k, None).unwrap();
            let mut r = json!({"provider":"cached-key","saved":m,"bundleName":BUNDLE,"appId":app_id(&public(k).unwrap()).unwrap(),"defaultTeamId":"authorized","certificates":[]});
            let a = restore(&r).unwrap();
            assert_eq!(a["originalAppId"], r["appId"]);
            r["appId"] = json!("wrong");
            assert!(restore(&r).is_err());
            r["allowProfileContinuation"] = json!(true);
            assert!(restore(&r).is_ok());
            r["saved"]["keyPassword"] = json!("wrong");
            assert!(restore(&r).is_err());
        }
    }
}
