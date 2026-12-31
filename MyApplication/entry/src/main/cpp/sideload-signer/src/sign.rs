//! 签名前检查安装身份、授权文件及原件，签后读取真实输出并复核。系统仍是信任根的最终裁决者。
use crate::{bytes, field, hex_id, identity, now, package, require, sha, BUNDLE, R};
use der::{Decode, DecodePem, Encode};
use hapsigner::{
    ApplicationVerifier, HapSigner, InputFormat, ProfileVerifier, SignOptions, SigningAlgorithm,
    SigningKey, SigningMaterial,
};
use serde_json::{json, Value};
use std::{
    fs::{self, File},
    path::Path,
    str::FromStr,
};
use x509_cert::Certificate;
const PROFILE: &str = "Profile verification failed";
const MATERIAL: &str = "Signature material proof mismatch";
const CONTENT: &str = "Input digest mismatch";

fn authenticated(bytes: &[u8]) -> R<Value> {
    let signed = ProfileVerifier::verify(bytes).map_err(|_| PROFILE)?;
    require(
        !signed.certificates.is_empty() && signed.content.len() <= 128 * 1024,
        PROFILE,
    )?;
    serde_json::from_slice(&signed.content).map_err(|_| PROFILE)
}
pub fn profile_info(input: &Value) -> R<Value> {
    let bytes = bytes(input, "profileBase64", 128 * 1024)?;
    let data = authenticated(&bytes)?;
    let b = &data["bundle-info"];
    Ok(
        json!({"bundleName":field(b,"bundle-name")?,"appIdentifier":b["app-identifier"].as_str().unwrap_or_default()}),
    )
}
fn file_sha(p: &Path) -> R<String> {
    use sha2::{Digest, Sha256};
    let mut d = Sha256::new();
    let mut f = File::open(p).map_err(|_| CONTENT)?;
    std::io::copy(&mut f, &mut d).map_err(|_| CONTENT)?;
    Ok(format!("{:x}", d.finalize()))
}
/// 复核由 HUKS 保护的来源证明。新密钥不能单凭自带的 Profile 声称能延续旧安装。
fn identity_mode(
    job: &Value,
    proof: &Value,
    pub_id: &str,
    bundle: &Value,
    cert: &[u8],
    profile: &[u8],
) -> R<(&'static str, String, bool)> {
    let origin = field(proof, "origin")?;
    require(
        matches!(origin, "imported" | "cloud-bound") && proof["schema"] == 1,
        MATERIAL,
    )?;
    let cert_hash = sha(cert);
    let profile_hash = sha(profile);
    let ident = proof["appIdentifier"].as_str().unwrap_or_default();
    let id = proof["recordId"].as_str().unwrap_or_default();
    require(
        (id.is_empty() || hex_id(id, 32))
            && proof["certificateSha256"] == cert_hash
            && proof["profileSha256"] == profile_hash,
        MATERIAL,
    )?;
    let mut key = format!("{origin}|{cert_hash}|{profile_hash}|{ident}");
    if !id.is_empty() {
        key.push('|');
        key.push_str(id)
    }
    let revision = sha(key.as_bytes());
    require(proof["revision"] == revision, MATERIAL)?;
    let original = job["appIdentifier"].as_str().unwrap_or_default();
    let verified = proof["verifiedAt"].as_u64().unwrap_or(0);
    let bound = origin == "cloud-bound"
        && !original.is_empty()
        && ident == original
        && proof["bundleName"] == BUNDLE
        && verified > 0
        && verified <= now()?;
    let mode = if !pub_id.is_empty() && job["appId"] == pub_id {
        "app-id"
    } else {
        require(
            !original.is_empty() && bundle["app-identifier"] == original,
            "Profile identifier mismatch",
        )?;
        require(bound, "Profile identifier trust unavailable")?;
        "cloud-identifier"
    };
    Ok((mode, revision, bound))
}
fn target(meta: &Value, job: &Value) -> R<()> {
    require(
        job["bundleName"] == BUNDLE
            && meta["versionName"] == job["versionName"]
            && meta["versionCode"] == job["versionCode"]
            && meta["sourceRevision"] == job["sourceRevision"],
        "HAP identity mismatch",
    )?;
    require(
        meta["product"] == job["product"]
            || (job["trial"] == true
                && meta["product"] == "default"
                && job["product"] == "sideload"),
        "HAP product mismatch",
    )?;
    require(
        meta["minApi"].as_u64().unwrap_or(u64::MAX)
            <= job["apiVersion"].as_u64().unwrap_or_default(),
        "HAP API incompatible",
    )?;
    let device = field(job, "deviceType")?;
    require(
        meta["deviceTypes"]
            .as_array()
            .is_some_and(|a| a.iter().any(|d| d == device)),
        "HAP device incompatible",
    )
}
fn authorization(p: &Value, leaf: &[u8], job: &Value) -> R<(u64, u64)> {
    let b = &p["bundle-info"];
    require(b["bundle-name"] == BUNDLE, "Profile bundle mismatch")?;
    require(p["type"] == "debug", "Profile debug required")?;
    let text = field(b, "development-certificate")?;
    let cert = Certificate::from_pem(text.trim().as_bytes()).map_err(|_| PROFILE)?;
    require(
        cert.to_der().map_err(|_| PROFILE)? == leaf,
        "Profile certificate mismatch",
    )?;
    require(
        p["acls"]["allowed-acls"].as_array().is_some_and(|a| {
            a.iter()
                .any(|s| s == "ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY")
        }),
        "Profile JIT permission missing",
    )?;
    let udid = job["deviceUdid"]
        .as_str()
        .filter(|x| !x.is_empty())
        .ok_or("Profile device missing")?;
    require(
        p["debug-info"]["device-ids"].as_array().is_some_and(|a| {
            a.iter()
                .any(|d| d.as_str().is_some_and(|x| x.eq_ignore_ascii_case(udid)))
        }),
        "Profile device missing",
    )?;
    let stamp = now()?;
    let limit = |key: &str| {
        p["validity"][key]
            .as_u64()
            .and_then(|t| t.checked_mul(1000))
            .ok_or(PROFILE)
    };
    let (lo, hi) = (limit("not-before")?, limit("not-after")?);
    require(lo <= stamp && stamp < hi, "Profile expired")?;
    let (a, b) = identity::dates(&cert);
    require(a <= stamp && stamp < b, "Signing certificate expired")?;
    Ok((lo.max(a), hi.min(b)))
}
/// 未验签完成的输出从不返回给协调器。仅输出固定路径，失败立即丢弃本次新建的候选。
pub fn sign(input: &Value) -> R<Value> {
    let path = package::path(input, true)?;
    let output = path.with_file_name("signed.hap");
    let job = &input["job"];
    let vault = &input["vault"];
    let m = &vault["material"];
    let hash = file_sha(&path)?;
    require(job["sha256"] == hash, CONTENT)?;
    let meta = package::inspect(&path, job["trial"] == true)?;
    target(&meta, job)?;
    let signed_profile = bytes(m, "profileBase64", 128 * 1024)?;
    let profile = authenticated(&signed_profile)?;
    let cert = bytes(m, "certificateBase64", 128 * 1024)?;
    let chain = SigningKey::cert_chain_from_bytes(&cert)
        .map_err(|_| "Signing certificate chain invalid")?;
    let leaf = chain
        .first()
        .ok_or("Signing certificate missing from chain")?
        .to_vec();
    let (lo, hi) = authorization(&profile, &leaf, job)?;
    let mut private = identity::saved_key(m)?;
    let spki = identity::public(&private.private_key_der)?;
    let mut matches = chain.iter().filter(|c| {
        Certificate::from_der(c).is_ok_and(|x| x.tbs_certificate.subject_public_key_info == spki)
    });
    require(
        matches.next() == Some(&leaf),
        "Signing certificate missing from chain",
    )?;
    require(matches.next().is_none(), "Ambiguous signing certificate")?;
    let (mode, revision, bound) = identity_mode(
        job,
        &vault["proof"],
        &identity::app_id(&spki)?,
        &profile["bundle-info"],
        &cert,
        &signed_profile,
    )?;
    let alg = match field(m, "signAlg")? {
        "SHA256withRSA" => SigningAlgorithm::RsaPssSha256,
        s => SigningAlgorithm::from_str(s).map_err(|_| "Unsupported signing algorithm")?,
    };
    let material = SigningMaterial::from_der(
        std::mem::take(&mut private.private_key_der),
        chain,
        signed_profile.clone(),
        alg,
    )
    .map_err(|_| MATERIAL)?;
    let signer = HapSigner::new(material, SignOptions::default());
    // 在同一私有目录内原子写入。禁止向链接或旧目录交付，不能把历史文件冒充本轮生成。
    if let Ok(old) = output.symlink_metadata() {
        require(old.is_file() && !old.is_symlink(), crate::err::PATH)?;
        fs::remove_file(&output).map_err(|_| crate::err::PATH)?;
    }
    signer
        .sign_file(&path, &output)
        .map_err(|_| "HAP signing failed")?;
    let result = (|| {
        require(file_sha(&path)? == hash, CONTENT)?;
        let f = File::open(&output).map_err(|_| "HAP output missing")?;
        let size = f.metadata().map_err(|_| CONTENT)?.len();
        require(
            size > 0 && size <= 2_147_483_648 + 32 * 1024 * 1024,
            CONTENT,
        )?;
        // 只有该 worker 持有新生成文件，映射只读且在返回前释放，避免额外分配完整 HAP。
        let mapped = unsafe { memmap2::Mmap::map(&f) }.map_err(|_| "HAP output missing")?;
        let result = ApplicationVerifier::new(&mapped)
            .verify(InputFormat::Zip)
            .map_err(|_| "HAP verification failed")?;
        require(
            result.profile.as_deref() == Some(&signed_profile)
                && result.certificates.iter().any(|v| v == &leaf)
                && result.algorithm == Some(alg),
            "HAP verification failed",
        )?;
        let at = now()?;
        require(at >= lo && at < hi, "Profile expired")?;
        Ok(
            json!({"signed":true,"verified":true,"payloadIdentity":meta["sourceRevision"],"identityMode":mode,
   "profileTrust":if bound{"cloud-bound"}else{"system-installation-required"},"inputSha256":hash,"sha256":sha(&mapped),"bytes":size,
   "materialRevision":revision,"signatureValidFrom":lo,"signatureValidUntil":hi,"signatureVerifiedAt":at}),
        )
    })();
    if result.is_err() {
        let _ = fs::remove_file(&output);
    }
    result
}
