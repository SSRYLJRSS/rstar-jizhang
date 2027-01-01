package com.cxincx.rstar_flutter;

import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * SecureSecretStore 的纯 JVM 槽位映射与错误分类（无 Android 依赖）。
 *
 * <p>为什么单独抽 Java：Kotlin/Android Keystore 只能在 Android 上验证，但这张表
 * 属于安全边界（槽位之间不能共用 prefs/alias，瞬时异常不能删密文），必须在宿主
 * 侧可用 {@code javac}/{@code java} 直接做回归。
 */
public final class SecureSecretSlots {

    public static final String SLOT_BACKUP_PASSWORD = "backup_password";
    public static final String SLOT_ALIPAN_TOKEN = "alipan_token";
    public static final String SLOT_WEBDAV_CRED = "webdav_cred";

    public static final String ERROR_UNKNOWN_SLOT = "unknown_slot";
    public static final String ERROR_KEYSTORE_INVALID = "keystore_invalid";
    public static final String ERROR_UNAVAILABLE = "unavailable";

    private static final Map<String, String> PREFS;
    private static final Map<String, String> ALIASES;

    static {
        Map<String, String> prefs = new LinkedHashMap<>();
        prefs.put(SLOT_BACKUP_PASSWORD, "rstar_backup_password");
        prefs.put(SLOT_ALIPAN_TOKEN, "rstar_alipan_token");
        prefs.put(SLOT_WEBDAV_CRED, "rstar_webdav_cred");
        PREFS = Collections.unmodifiableMap(prefs);

        Map<String, String> aliases = new LinkedHashMap<>();
        aliases.put(SLOT_BACKUP_PASSWORD, "rstar_backup_password_v1");
        aliases.put(SLOT_ALIPAN_TOKEN, "rstar_alipan_token_v1");
        aliases.put(SLOT_WEBDAV_CRED, "rstar_webdav_cred_v1");
        ALIASES = Collections.unmodifiableMap(aliases);
    }

    private SecureSecretSlots() {}

    public static List<String> slots() {
        return Collections.unmodifiableList(
                Arrays.asList(
                        SLOT_BACKUP_PASSWORD,
                        SLOT_ALIPAN_TOKEN,
                        SLOT_WEBDAV_CRED));
    }

    public static boolean isKnown(String slot) {
        return slot != null && PREFS.containsKey(slot);
    }

    /** 未知槽位返回 null，调用方必须拒绝而不是回退到某个默认槽。 */
    public static String prefsFor(String slot) {
        return isKnown(slot) ? PREFS.get(slot) : null;
    }

    /** 未知槽位返回 null，绝不与其它槽位共享 Keystore alias。 */
    public static String aliasFor(String slot) {
        return isKnown(slot) ? ALIASES.get(slot) : null;
    }

    /**
     * 判定解密失败是否属于「密文永久不可用」。
     *
     * <p>只有密钥缺失、AEAD 标签/填充校验失败、Keystore 明确宣告密钥永久失效才
     * 清掉该槽密文；Keystore 暂时不可用/服务异常一律归为 unavailable，保留密文
     * 等待下次重试，避免瞬时错误导致用户重新登录或重设密码。
     */
    public static String classifyDecryptFailure(
            String exceptionClassName, boolean keyMissing) {
        if (keyMissing) return ERROR_KEYSTORE_INVALID;
        if (exceptionClassName == null) return ERROR_UNAVAILABLE;
        String simple = exceptionClassName;
        int dot = simple.lastIndexOf('.');
        if (dot >= 0) simple = simple.substring(dot + 1);
        if ("AEADBadTagException".equals(simple)
                || "BadPaddingException".equals(simple)
                || "KeyPermanentlyInvalidatedException".equals(simple)
                || "UnrecoverableKeyException".equals(simple)) {
            return ERROR_KEYSTORE_INVALID;
        }
        return ERROR_UNAVAILABLE;
    }

    public static boolean shouldClearSlot(String classification) {
        return ERROR_KEYSTORE_INVALID.equals(classification);
    }
}
