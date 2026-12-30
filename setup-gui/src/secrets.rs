//! 系统钥匙串：让明文密码不落 state.json。
//!
//! 这是一个薄层，不改变上层用法——密码在内存里仍然是普通的 String：
//! * 落盘前（`model::save_state`）把"要记住的"密钥写进系统凭据库
//!   （Windows 凭据管理器 / macOS Keychain / Linux Secret Service），
//!   JSON 里只留一个"已存入钥匙串"的标记；
//! * 启动时（`model::load_state`）按标记取回内存。
//!
//! 钥匙串不可用时退回明文落盘，并给出警告——行为与旧版一致。宁可明文，
//! 也不能让用户丢掉已经保存的密码。
//!
//! 存储后端抽成 trait：测试用内存实现，不碰真实凭据库。

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};

/// 凭据库里的服务名（Windows 凭据管理器里显示为 "linux-setup-gui.<key>"）
pub const SERVICE: &str = "linux-setup-gui";

/// 一类密钥在凭据库里的键
pub fn machine_key(machine_id: &str) -> String {
    format!("machine:{machine_id}")
}
/// 私钥口令的键（与机器密码分开一条；切换认证方式后旧条目由 prune 收拾）
pub fn keyfile_key(machine_id: &str) -> String {
    format!("keyfile:{machine_id}")
}
pub fn vm_key(host_machine_id: &str, vm_name: &str) -> String {
    format!("vm:{host_machine_id}:{vm_name}")
}
pub const PROXY_KEY: &str = "proxy";

pub trait Backend: Send + Sync {
    fn set(&self, key: &str, value: &str) -> Result<(), String>;
    /// 条目不存在返回 Ok(None)
    fn get(&self, key: &str) -> Result<Option<String>, String>;
    /// 条目不存在视为成功
    fn delete(&self, key: &str) -> Result<(), String>;
}

/// 系统凭据库
struct SystemBackend;

impl Backend for SystemBackend {
    fn set(&self, key: &str, value: &str) -> Result<(), String> {
        keyring::Entry::new(SERVICE, key)
            .and_then(|e| e.set_password(value))
            .map_err(|e| e.to_string())
    }
    fn get(&self, key: &str) -> Result<Option<String>, String> {
        match keyring::Entry::new(SERVICE, key) {
            Err(e) => Err(e.to_string()),
            Ok(e) => match e.get_password() {
                Ok(v) => Ok(Some(v)),
                Err(keyring::Error::NoEntry) => Ok(None),
                Err(e) => Err(e.to_string()),
            },
        }
    }
    fn delete(&self, key: &str) -> Result<(), String> {
        match keyring::Entry::new(SERVICE, key).and_then(|e| e.delete_credential()) {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(e) => Err(e.to_string()),
        }
    }
}

/// 钥匙串句柄：后端不可用时为 `backend = None`，此时所有操作都是空操作。
pub struct Store {
    backend: Option<Arc<dyn Backend>>,
    /// 已写进凭据库的值。保存 state 很频繁，值没变就不重写凭据库
    written: Mutex<HashMap<String, String>>,
}

impl Store {
    /// 用给定的后端组装（测试里注入会失败的后端）
    pub fn from_backend(backend: Arc<dyn Backend>) -> Self {
        Self { backend: Some(backend), written: Mutex::new(HashMap::new()) }
    }

    /// 打开系统凭据库；初始化失败时退化为不可用
    pub fn open_system() -> Self {
        match keyring::Entry::new(SERVICE, "probe") {
            Ok(_) => Self::from_backend(Arc::new(SystemBackend)),
            Err(e) => {
                tracing::warn!("系统钥匙串不可用，密码将按旧方式明文保存在 state.json: {e}");
                Self { backend: None, written: Mutex::new(HashMap::new()) }
            }
        }
    }

    /// 内存后端（测试用）
    #[cfg(test)]
    pub fn open_memory() -> Self {
        #[derive(Default)]
        struct Memory(Mutex<HashMap<String, String>>);
        impl Backend for Memory {
            fn set(&self, key: &str, value: &str) -> Result<(), String> {
                self.0.lock().unwrap().insert(key.to_string(), value.to_string());
                Ok(())
            }
            fn get(&self, key: &str) -> Result<Option<String>, String> {
                Ok(self.0.lock().unwrap().get(key).cloned())
            }
            fn delete(&self, key: &str) -> Result<(), String> {
                self.0.lock().unwrap().remove(key);
                Ok(())
            }
        }
        Self::from_backend(Arc::new(Memory::default()))
    }

    /// 一个永远不可用的钥匙串（测试降级路径）
    #[cfg(test)]
    pub fn open_unavailable() -> Self {
        Self { backend: None, written: Mutex::new(HashMap::new()) }
    }

    pub fn available(&self) -> bool {
        self.backend.is_some()
    }

    /// 写入密钥；返回是否已存入钥匙串
    pub fn set(&self, key: &str, value: &str) -> bool {
        let Some(backend) = &self.backend else { return false };
        {
            let written = self.written.lock().unwrap();
            if written.get(key).map(|v| v == value).unwrap_or(false) {
                return true;
            }
        }
        match backend.set(key, value) {
            Ok(()) => {
                self.written.lock().unwrap().insert(key.to_string(), value.to_string());
                true
            }
            Err(e) => {
                tracing::warn!("写入系统钥匙串失败（{key}）: {e}");
                false
            }
        }
    }

    /// 读取密钥：钥匙串不可用返回 None；条目不存在也返回 None
    pub fn get(&self, key: &str) -> Option<String> {
        let backend = self.backend.as_ref()?;
        if let Some(v) = self.written.lock().unwrap().get(key) {
            return Some(v.clone());
        }
        match backend.get(key) {
            Ok(v) => v,
            Err(e) => {
                tracing::warn!("读取系统钥匙串失败（{key}）: {e}");
                None
            }
        }
    }

    pub fn delete(&self, key: &str) {
        self.written.lock().unwrap().remove(key);
        let Some(backend) = &self.backend else { return };
        if let Err(e) = backend.delete(key) {
            tracing::warn!("删除系统钥匙串条目失败（{key}）: {e}");
        }
    }

    /// 删除本次会话写过、但已不在 keep 里的条目（机器被删、VM 凭据被替换后留下的孤儿）。
    /// 只认识本次会话写过的条目；之前会话留下的孤儿无从枚举，留着无害。
    pub fn prune(&self, keep: &std::collections::HashSet<String>) {
        let orphans: Vec<String> = {
            let written = self.written.lock().unwrap();
            written.keys().filter(|k| !keep.contains(*k)).cloned().collect()
        };
        for key in orphans {
            self.delete(&key);
        }
    }
}

static STORE: OnceLock<Store> = OnceLock::new();

/// 进程级共用的钥匙串句柄（首次访问时打开系统凭据库）
pub fn store() -> &'static Store {
    STORE.get_or_init(Store::open_system)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn memory_store_roundtrip_and_delete() {
        let s = Store::open_memory();
        assert!(s.available());
        assert_eq!(s.get("k"), None);
        assert!(s.set("k", "v1"));
        assert_eq!(s.get("k").as_deref(), Some("v1"));
        assert!(s.set("k", "v2"), "overwrites");
        assert_eq!(s.get("k").as_deref(), Some("v2"));
        s.delete("k");
        assert_eq!(s.get("k"), None);
        s.delete("k"); // deleting a missing entry is fine
    }

    #[test]
    fn unavailable_store_is_a_no_op() {
        let s = Store::open_unavailable();
        assert!(!s.available());
        assert!(!s.set("k", "v"), "caller falls back to plaintext");
        assert_eq!(s.get("k"), None);
        s.delete("k");
    }

    #[test]
    fn keys_are_namespaced() {
        assert_eq!(machine_key("m1"), "machine:m1");
        assert_eq!(vm_key("h1", "vm 1"), "vm:h1:vm 1");
    }

    // 真实系统凭据库的往返。会写一条测试条目并删除，所以默认不跑:
    //   cargo test real_system_keyring -- --ignored
    #[test]
    #[ignore]
    fn real_system_keyring_roundtrip() {
        let s = Store::open_system();
        assert!(s.available(), "this machine has no usable credential store");
        let key = "test:linux-setup-gui-selftest";
        assert!(s.set(key, "p@ss=word"));
        assert_eq!(s.get(key).as_deref(), Some("p@ss=word"));
        s.delete(key);
        assert_eq!(s.get(key), None);
    }
}
