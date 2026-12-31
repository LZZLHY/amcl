//! 测试仅使用上游的公开开发夹具，不触碰用户证书。输出只能作为宿主验签样本，禁止部署。
use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use der::Decode;
use hapsigner::development::{DevelopmentMaterialBuilder, DevelopmentProfileOptions};
use serde_json::Value;
use std::{fs, path::PathBuf};
use x509_cert::Certificate;
/// 直接从构建完成的真实包提取两个已固定模板，不允许重新生成密钥替代对照。
/// 只验证 PKCS#8、CSR 公钥、安装 appId 和 P12 回读，不输出密钥正文或测试包的任何凭据。
#[test]
#[ignore = "明确指定包含两种公开模板的已审 AMCL 包"]
fn bundled_profiles() {
    use der::DecodePem;
    use x509_cert::request::CertReq;
    let file = fs::File::open(std::env::var_os("AMCL_TEMPLATE_HAP").unwrap()).unwrap();
    let mut zip = zip::ZipArchive::new(file).unwrap();
    let entry = zip
        .by_name("resources/rawfile/sideload/public-signing-templates.json")
        .unwrap();
    assert!(entry.size() < 65536);
    let value: Value = serde_json::from_reader(entry).unwrap();
    let templates = value["templates"].as_array().unwrap();
    assert_eq!(templates.len(), 2);
    let mut passed = 0;
    for t in templates {
        let pem = t["csr"]
            .as_str()
            .unwrap()
            .replace("NEW CERTIFICATE REQUEST", "CERTIFICATE REQUEST");
        let req = CertReq::from_pem(pem.trim().as_bytes()).expect("公开模板 CSR 读取失败");
        let id = identity::app_id(&req.info.public_key).unwrap();
        assert_eq!(sha(id.as_bytes()), t["appIdSha256"]);
        let input = json!({"op":"restore","request":{"appId":id,"bundleName":BUNDLE,"provider":"bundled-template","privatePem":t["privatePem"],"csr":t["csr"],"defaultTeamId":"fixture","certificates":[]}});
        match run(&input) {
            Ok(v) => {
                let key = identity::saved_key(&v).unwrap();
                assert!(
                    identity::app_id(&identity::public(&key.private_key_der).unwrap()).unwrap()
                        == id
                );
                passed += 1;
                println!("{} ✓", t["provider"]);
            }
            Err(e) => println!("{} failed: {}", t["provider"], e),
        }
    }
    assert_eq!(passed, 2);
}
fn test_data() -> (Value, String) {
    let root = PathBuf::from(
        std::env::var_os("AMCL_INTEROP_FIXTURES").expect("需要明确指定上游公开开发夹具"),
    );
    let key = fs::read(root.join("app-key.pk8")).unwrap();
    let public = identity::public(&key).unwrap();
    let app_id = identity::app_id(&public).unwrap();
    let mat = DevelopmentMaterialBuilder::new(DevelopmentProfileOptions {
        bundle_name: BUNDLE.into(),
        allowed_acls: vec!["ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY".into()],
        device_ids: vec!["local-host-test".into()],
        ..Default::default()
    })
    .build()
    .unwrap();
    let payload = mat.certificate_chain().concat();
    let leaf = mat.certificate_chain().first().unwrap();
    let actual = Certificate::from_der(leaf).unwrap();
    assert_eq!(actual.tbs_certificate.subject_public_key_info, public);
    let cert = sha(&payload);
    let profile = sha(mat.signed_profile());
    let revision = sha(format!("imported|{cert}|{profile}|").as_bytes());
    let password = "host-fixture-only";
    let bag = p12::PFX::new(leaf, &key, None, password, "fixture")
        .unwrap()
        .to_der();
    let vault = json!({"material":{"keyAlias":"fixture","signAlg":"SHA256withECDSA","storePassword":password,"keyPassword":password,"p12Base64":STANDARD.encode(bag),"profileBase64":STANDARD.encode(mat.signed_profile()),"certificateBase64":STANDARD.encode(payload)},
 "proof":{"schema":1,"revision":revision,"origin":"imported","appIdentifier":"","certificateSha256":cert,"profileSha256":profile}});
    (vault, app_id)
}

/// 用本轮随机 P384 生成独立的测试证书，模拟云端已有同公钥证书。开发夹具只给本机校验器使用。
/// 不模拟系统信任，不使用维护者或测试者的任何证书，不安装此产物。
#[test]
#[ignore = "需明确指定隔离的官方原件样本和外部输出"]
fn p384_package_and_profile() {
    use der::EncodePem;
    use hapsigner::{ProfileSigner, ProfileVerifier, SigningAlgorithm, SigningKey};
    use p384::pkcs8::EncodePrivateKey;
    let root = PathBuf::from(std::env::var_os("AMCL_INTEROP_FIXTURES").unwrap());
    let base = PathBuf::from(std::env::var_os("AMCL_INTEROP_ROOT").unwrap());
    let path = base.join("sideload-update/tasks/11111111111111111111111111111111/unsigned.hap");
    let meta = package::inspect(&path, false).unwrap();
    let key = p384::ecdsa::SigningKey::random(&mut rand::rngs::OsRng)
        .to_pkcs8_der()
        .unwrap();
    let app = identity::app_id(&identity::public(key.as_bytes()).unwrap()).unwrap();
    let input = json!({"provider":"bundled-template","bundleName":BUNDLE,"appId":app,"defaultTeamId":"test","certificates":[],
        "privatePem":format!("-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n",STANDARD.encode(key.as_bytes()))});
    let initial = identity::restore(&input).unwrap();
    let certificate = identity::saved_key(&initial).unwrap().cert_chain[0].clone();
    let cert = Certificate::from_der(&certificate).unwrap();
    let mut matched = input.clone();
    matched["certificates"] = json!([{"id":"fixture","objectId":"test-object","teamId":"test","certificateBase64":STANDARD.encode(&certificate)}]);
    let mut material = identity::restore(&matched).unwrap();
    assert_eq!(material["originalCertificateId"], "fixture");
    let (other, _) = test_data();
    let mut profile: Value = serde_json::from_slice(
        &ProfileVerifier::verify(&bytes(&other["material"], "profileBase64", 131072).unwrap())
            .unwrap()
            .content,
    )
    .unwrap();
    profile["bundle-info"]["development-certificate"] =
        json!(cert.to_pem(der::pem::LineEnding::LF).unwrap());
    let fixture = SigningKey {
        private_key_der: fs::read(root.join("profile-key.pk8")).unwrap(),
        cert_chain: vec![fs::read(root.join("profile-leaf.der")).unwrap()],
    };
    let p7 = ProfileSigner::new(fixture, SigningAlgorithm::EcdsaSha256)
        .sign(&serde_json::to_vec(&profile).unwrap())
        .unwrap();
    let ch = sha(&certificate);
    let ph = sha(&p7);
    let rev = sha(format!("imported|{ch}|{ph}|").as_bytes());
    material["certificateBase64"] = json!(STANDARD.encode(&certificate));
    material["profileBase64"] = json!(STANDARD.encode(&p7));
    let mut job = json!({"op":"sign","input":path,"vault":{"material":material,"proof":{"schema":1,"revision":rev,"origin":"imported","appIdentifier":"","certificateSha256":ch,"profileSha256":ph}},
        "job":{"bundleName":BUNDLE,"appId":app,"appIdentifier":"","product":"sideload","deviceUdid":"local-host-test","deviceType":"tablet","apiVersion":26,
        "versionCode":meta["versionCode"],"versionName":meta["versionName"],"sha256":sha(&fs::read(&path).unwrap()),"sourceRevision":meta["sourceRevision"]}});
    let original = job["vault"]["material"]["profileBase64"].take();
    job["vault"]["material"]["profileBase64"] = other["material"]["profileBase64"].clone();
    assert_eq!(run(&job).unwrap_err(), "Profile certificate mismatch");
    job["vault"]["material"]["profileBase64"] = original;
    let res = run(&job).unwrap();
    assert_eq!(res["verified"], true);
    assert_eq!(res["identityMode"], "app-id");
    fs::write(
        base.join("result-p384.json"),
        serde_json::to_vec_pretty(&res).unwrap(),
    )
    .unwrap();
}
#[test]
#[ignore = "显式传入实际官方未签包与独占外部输出"]
fn real_hap() {
    let base = PathBuf::from(std::env::var_os("AMCL_INTEROP_ROOT").unwrap());
    let input = base.join("sideload-update/tasks/11111111111111111111111111111111/unsigned.hap");
    let real = package::inspect(&input, false).unwrap();
    let (vault, appid) = test_data();
    let mut job = json!({"op":"sign","vault":vault,"input":input,"job":{"bundleName":BUNDLE,"appId":appid,"appIdentifier":"","product":"sideload","deviceUdid":"local-host-test","deviceType":"tablet","apiVersion":26,
   "versionCode":real["versionCode"],"versionName":real["versionName"],"sha256":sha(&fs::read(&input).unwrap()),"sourceRevision":real["sourceRevision"]}});
    let target = input.with_file_name("signed.hap");
    for (field, value) in [
        ("appId", json!("not-the-installed-key")),
        ("deviceUdid", json!("unselected")),
        ("sourceRevision", json!("0".repeat(40))),
        ("versionCode", json!(1)),
        ("sha256", json!("0".repeat(64))),
    ] {
        let saved = job["job"][field].take();
        job["job"][field] = value;
        assert!(run(&job).is_err(), "{field}");
        job["job"][field] = saved;
    }
    let result = run(&job).expect("生产入口须能签署和读回所给原件");
    assert_eq!(result["verified"], true);
    assert_eq!(result["sha256"], sha(&fs::read(&target).unwrap()));
    println!(
        "native interop {} / {} bytes, HAP and profile verified, 5 negative controls",
        real["versionName"], result["bytes"]
    );
    fs::write(
        base.join("result.json"),
        serde_json::to_vec_pretty(&result).unwrap(),
    )
    .unwrap();
}
