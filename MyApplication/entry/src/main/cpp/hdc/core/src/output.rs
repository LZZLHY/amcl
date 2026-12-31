//! 每个HDC客户端独占的有界返回缓冲。只收集命令返回帧，不重定向进程stdout。
use std::io::{Error, ErrorKind, Result};

/// 仅在 daemon 的失败回显中分类系统授权。等待确认和终止拒绝都不能成为 shell 执行成功。
/// 两个定长标记只经过嵌入式 host 的私有通道，不复制系统消息、设备名称及密钥。
const PENDING: &[u8] = b"[Fail]AMCL-HDC-E000002";
const REFUSED: &[u8] = b"[Fail]AMCL-HDC-E000003";
pub(crate) fn failed_echo(body: &[u8]) -> &[u8] {
    if body.starts_with(b"[E000002]:") { return PENDING; }
    if body.starts_with(b"[E000003]:") { return REFUSED; }
    b"[Fail]HDC command rejected"
}

#[derive(Debug)]
struct AuthorizationStatus(i32);
impl std::fmt::Display for AuthorizationStatus {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "HDC authorization status {}", self.0)
    }
}
impl std::error::Error for AuthorizationStatus {}

pub(crate) fn rejection(body: &[u8]) -> Error {
    match body {
        REFUSED => Error::new(ErrorKind::PermissionDenied, AuthorizationStatus(-10)),
        PENDING => Error::new(ErrorKind::WouldBlock, AuthorizationStatus(-11)),
        _ => Error::new(ErrorKind::Other, "HDC command rejected"),
    }
}

/// 普通文件权限、网络超时和协议错误都不能冒充用户在系统弹窗中的选择。
pub(crate) fn error_code(error: &Error) -> i32 {
    error.get_ref().and_then(|cause| cause.downcast_ref::<AuthorizationStatus>())
        .map(|status| status.0).unwrap_or(-6)
}

pub(crate) struct CapturedOutput { bytes: Vec<u8> }
impl CapturedOutput {
    pub(crate) fn new() -> Self { Self { bytes: Vec::new() } }
    /// 先检查总量再追加，超限不保留半帧；64KiB足够设备标识等固定短查询。
    pub(crate) fn append(&mut self, packet: &[u8]) -> Result<()> {
        if packet.len() > 65536 - self.bytes.len() {
            return Err(Error::new(ErrorKind::InvalidData, "HDC response exceeds limit"));
        }
        self.bytes.extend_from_slice(packet); Ok(())
    }
    pub(crate) fn into_bytes(self) -> Vec<u8> { self.bytes }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_typed_daemon_failures_report_trust_status() {
        assert_eq!(error_code(&rejection(failed_echo(b"[E000002]:waiting"))), -11);
        assert_eq!(error_code(&rejection(failed_echo(b"[E000003]:refused"))), -10);
        for msg in [b"[E000001]:sdk".as_slice(), b"x[E000003]:", b"[E0000039]:", b""] {
            assert_eq!(error_code(&rejection(failed_echo(msg))), -6);
        }
        assert_eq!(error_code(&Error::new(ErrorKind::PermissionDenied, "file")), -6);
        assert_eq!(error_code(&rejection(b"[Fail]AMCL-HDC-E000003extra")), -6);
    }
    #[test]
    fn fragmented_and_independent_responses() {
        let mut first = CapturedOutput::new(); let mut second = CapturedOutput::new();
        first.append(b"udid\r").unwrap(); second.append(b"unrelated").unwrap();
        first.append(b"\nvalue\n").unwrap();
        assert_eq!(first.into_bytes(), b"udid\r\nvalue\n");
        assert_eq!(second.into_bytes(), b"unrelated");
    }
    #[test]
    fn overflow_does_not_append_partial_frame() {
        let mut output = CapturedOutput::new(); output.append(&vec![7; 65535]).unwrap();
        assert!(output.append(&[8, 9]).is_err()); output.append(&[10]).unwrap();
        let bytes = output.into_bytes(); assert_eq!(bytes.len(), 65536); assert_eq!(bytes[65535], 10);
    }
}
