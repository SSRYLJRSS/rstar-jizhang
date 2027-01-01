package com.cxincx.rstar_flutter

import android.content.Context

/**
 * 备份密码旧门面（ADR-0070）：委托 [SecureSecretStore] 的
 * `backup_password` 槽，保持既有通道与兼容行为不变。
 */
object BackupPasswordStore {
    private const val SLOT = SecureSecretSlots.SLOT_BACKUP_PASSWORD

    /** 状态：`has` = 存在可解密的密码；`error` 非空 = 密码子系统不可用。 */
    fun status(context: Context): Map<String, Any> =
        SecureSecretStore.status(context, SLOT)

    /** 保存/覆盖密码；失败返回 false。 */
    fun setPassword(context: Context, password: String): Boolean =
        SecureSecretStore.set(context, SLOT, password)

    /** 读取密码明文；不存在或不可解密返回 null。 */
    fun getPassword(context: Context): String? =
        SecureSecretStore.get(context, SLOT)

    /** 清除密码：删 prefs 条目与 Keystore 别名（只动本槽）。 */
    fun clearPassword(context: Context): Boolean =
        SecureSecretStore.clear(context, SLOT)
}
