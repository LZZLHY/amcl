//! 离线互操作检查只报告公开包结构与是否通过，不输出证书或 Profile 正文。
use hapsigner::{ApplicationVerifier, InputFormat, ProfileVerifier};
fn main() {
    let path = std::env::args_os().nth(1).expect("需要已签 HAP 路径");
    let f = std::fs::File::open(path).unwrap();
    // 样本由调用方冻结，映射只读，不解包到工作树。
    let map = unsafe { memmap2::Mmap::map(&f) }.unwrap();
    let si = hapsigner::SigningBlockInspector::new(&map)
        .inspect()
        .unwrap();
    for block in si
        .blocks
        .iter()
        .filter(|b| b.kind() == hapsigner::SigningBlockType::Profile)
    {
        let profile = &map[block.offset..block.offset + block.length];
        match ProfileVerifier::verify(profile) {
            Ok(v) => println!("CMS signed profile verified: {} bytes", v.content.len()),
            Err(e) => println!("Profile rejected: {}", reason(&e)),
        }
    }
    let result = ApplicationVerifier::new(&map).verify(InputFormat::Zip);
    match result {
        Ok(r) => {
            println!(
                "external HAP verification passed, algorithm={:?} certificates={}",
                r.algorithm,
                r.certificates.len()
            );
            let p = r.profile.expect("signed Profile required");
            let v = ProfileVerifier::verify(&p).expect("Profile verification failed");
            println!(
                "profile verified, certificates={} bytes={}",
                v.certificates.len(),
                v.content.len()
            );
        }
        Err(e) => {
            eprintln!("rejected: {}", reason(&e));
            std::process::exit(1)
        }
    }
}
// 只取校验器的固定错误类别。证书正文、路径和别名不进输出。
fn reason(e: &hapsigner::SignError) -> String {
    if let hapsigner::SignError::VerificationFailed(s) = e {
        s.split(':')
            .next()
            .unwrap_or_default()
            .chars()
            .take(99)
            .collect()
    } else {
        format!("{:?}", std::mem::discriminant(e))
    }
}
