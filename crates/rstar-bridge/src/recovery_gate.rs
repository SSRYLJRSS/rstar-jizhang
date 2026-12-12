//! 恢复并发门（进程级，内部模块；不导出 FRB）。
//!
//! 恢复在「关连接 → rename 旧库 → 装候选 → 重开复验」之间时，任何走全局连接
//! 的 bridge 调用或自动记账的独立短连接都可能把进行中的恢复当成启动收敛
//! （`recover_pending_db_swap` 会搬回 rollback / 删候选 / 清日志），从而破坏
//! 回滚链。这里用一把进程内读写锁把恢复临界区与所有数据库调用隔开：
//!
//! - 三条恢复入口持写锁（[`enter`]），临界区结束即释放；
//! - [`crate::api::with_conn`] 先 `try_read`，恢复中立即返回错误而不是阻塞；
//! - 自动记账的短连接在调用启动收敛前查 [`is_active`]，命中即拒绝。
//!
//! 只加 static/锁与错误消息，不改 bridge 签名/DTO/JNI 契约。

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{RwLock, RwLockReadGuard, RwLockWriteGuard, TryLockError};

use crate::api::BridgeError;

/// 是否有恢复正在进行（供不走连接锁的短连接路径快速判断）。
static ACTIVE: AtomicBool = AtomicBool::new(false);

/// 恢复临界区锁：写 = 恢复中，读 = 普通数据库调用。
static GATE: RwLock<()> = RwLock::new(());

/// 恢复临界区守卫；Drop 时清除 [`ACTIVE`] 并释放写锁。
pub(crate) struct RecoveryGuard {
    _write: RwLockWriteGuard<'static, ()>,
}

impl Drop for RecoveryGuard {
    fn drop(&mut self) {
        // 先清标志再释放写锁：调用方在 Drop 前已完成换库/换代/epoch 预写，
        // 此刻启动收敛即使被放行也只看到一致的库状态。
        ACTIVE.store(false, Ordering::SeqCst);
    }
}

/// 进入恢复临界区（非阻塞）。已有恢复或普通数据库调用持锁时返回可重试错误。
pub(crate) fn enter(reason: &str) -> Result<RecoveryGuard, BridgeError> {
    match GATE.try_write() {
        Ok(write) => {
            ACTIVE.store(true, Ordering::SeqCst);
            eprintln!("[rstar] 进入恢复临界区：{reason}");
            Ok(RecoveryGuard { _write: write })
        }
        // 中毒说明上一个恢复线程 panic；锁内没有数据，直接接管。
        Err(TryLockError::Poisoned(poisoned)) => {
            ACTIVE.store(true, Ordering::SeqCst);
            eprintln!("[rstar] 恢复锁中毒，接管进入恢复临界区：{reason}");
            Ok(RecoveryGuard {
                _write: poisoned.into_inner(),
            })
        }
        Err(TryLockError::WouldBlock) => Err(BridgeError {
            message: "已有恢复在进行，请稍后".into(),
        }),
    }
}

/// 是否有恢复正在进行。
pub(crate) fn is_active() -> bool {
    ACTIVE.load(Ordering::SeqCst)
}

/// 普通数据库调用的读锁入口：恢复中立即返回错误，不阻塞在恢复函数上。
pub(crate) fn try_read() -> Result<RwLockReadGuard<'static, ()>, BridgeError> {
    match GATE.try_read() {
        Ok(read) => Ok(read),
        Err(TryLockError::Poisoned(poisoned)) => Ok(poisoned.into_inner()),
        Err(TryLockError::WouldBlock) => Err(BridgeError {
            message: "恢复进行中，请稍后".into(),
        }),
    }
}

#[cfg(test)]
pub(crate) fn test_serial() -> std::sync::MutexGuard<'static, ()> {
    // 恢复门是全局 static：门相关用例必须串行，避免互相看到对方的 ACTIVE。
    static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}
