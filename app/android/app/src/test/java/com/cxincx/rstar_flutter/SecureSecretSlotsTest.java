package com.cxincx.rstar_flutter;

import java.util.HashSet;
import java.util.List;
import java.util.Set;

/**
 * {@link SecureSecretSlots} 纯 JVM 回归（无 Android 运行时/JUnit 依赖）。
 *
 * <pre>
 * javac -d out SecureSecretSlots.java SecureSecretSlotsTest.java
 * java -cp out com.cxincx.rstar_flutter.SecureSecretSlotsTest
 * </pre>
 */
public final class SecureSecretSlotsTest {

    private static int checks = 0;

    private static void check(boolean condition, String message) {
        checks++;
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    public static void main(String[] args) {
        List<String> slots = SecureSecretSlots.slots();
        check(slots.size() == 3, "exactly three slots");
        check(
                slots.containsAll(
                        java.util.Arrays.asList(
                                SecureSecretSlots.SLOT_BACKUP_PASSWORD,
                                SecureSecretSlots.SLOT_ALIPAN_TOKEN,
                                SecureSecretSlots.SLOT_WEBDAV_CRED)),
                "all three named slots present");

        Set<String> prefs = new HashSet<>();
        Set<String> aliases = new HashSet<>();
        for (String slot : slots) {
            check(SecureSecretSlots.isKnown(slot), "known slot " + slot);
            String prefsName = SecureSecretSlots.prefsFor(slot);
            String alias = SecureSecretSlots.aliasFor(slot);
            check(prefsName != null && !prefsName.isEmpty(), "prefs for " + slot);
            check(alias != null && !alias.isEmpty(), "alias for " + slot);
            check(prefs.add(prefsName), "unique prefs " + prefsName);
            check(aliases.add(alias), "unique alias " + alias);
        }
        check(
                SecureSecretSlots.prefsFor(SecureSecretSlots.SLOT_BACKUP_PASSWORD)
                        .equals("rstar_backup_password"),
                "backup prefs name stays compatible");
        check(
                SecureSecretSlots.prefsFor(SecureSecretSlots.SLOT_ALIPAN_TOKEN)
                        .equals("rstar_alipan_token"),
                "alipan prefs name");
        check(
                SecureSecretSlots.aliasFor(SecureSecretSlots.SLOT_BACKUP_PASSWORD)
                        .equals("rstar_backup_password_v1"),
                "backup alias stays compatible");
        check(
                SecureSecretSlots.aliasFor(SecureSecretSlots.SLOT_ALIPAN_TOKEN)
                        .equals("rstar_alipan_token_v1"),
                "alipan alias");
        check(
                SecureSecretSlots.aliasFor(SecureSecretSlots.SLOT_WEBDAV_CRED)
                        .equals("rstar_webdav_cred_v1"),
                "webdav alias");

        check(!SecureSecretSlots.isKnown(null), "null slot unknown");
        check(!SecureSecretSlots.isKnown(""), "empty slot unknown");
        check(!SecureSecretSlots.isKnown("backup_password "), "whitespace slot unknown");
        check(SecureSecretSlots.prefsFor("nope") == null, "unknown prefs null");
        check(SecureSecretSlots.aliasFor("nope") == null, "unknown alias null");
        check(
                SecureSecretSlots.prefsFor(null) == null,
                "null slot prefs stays null");

        check(
                SecureSecretSlots.ERROR_KEYSTORE_INVALID.equals(
                        SecureSecretSlots.classifyDecryptFailure(null, true)),
                "missing key is invalid");
        check(
                SecureSecretSlots.ERROR_KEYSTORE_INVALID.equals(
                        SecureSecretSlots.classifyDecryptFailure(
                                "javax.crypto.AEADBadTagException", false)),
                "AEAD tag mismatch is invalid");
        check(
                SecureSecretSlots.ERROR_KEYSTORE_INVALID.equals(
                        SecureSecretSlots.classifyDecryptFailure(
                                "javax.crypto.BadPaddingException", false)),
                "bad padding is invalid");
        check(
                SecureSecretSlots.ERROR_KEYSTORE_INVALID.equals(
                        SecureSecretSlots.classifyDecryptFailure(
                                "android.security.keystore.KeyPermanentlyInvalidatedException",
                                false)),
                "permanently invalidated key is invalid");
        check(
                SecureSecretSlots.ERROR_KEYSTORE_INVALID.equals(
                        SecureSecretSlots.classifyDecryptFailure(
                                "java.security.UnrecoverableKeyException", false)),
                "unrecoverable key is invalid");
        check(
                SecureSecretSlots.ERROR_UNAVAILABLE.equals(
                        SecureSecretSlots.classifyDecryptFailure(
                                "java.security.KeyStoreException", false)),
                "keystore service failure is transient unavailable");
        check(
                SecureSecretSlots.ERROR_UNAVAILABLE.equals(
                        SecureSecretSlots.classifyDecryptFailure(
                                "java.lang.IllegalStateException", false)),
                "other failures are unavailable");
        check(
                SecureSecretSlots.ERROR_UNAVAILABLE.equals(
                        SecureSecretSlots.classifyDecryptFailure(null, false)),
                "unknown null class is unavailable");
        check(
                SecureSecretSlots.shouldClearSlot(SecureSecretSlots.ERROR_KEYSTORE_INVALID),
                "invalid clears slot");
        check(
                !SecureSecretSlots.shouldClearSlot(SecureSecretSlots.ERROR_UNAVAILABLE),
                "unavailable keeps ciphertext");
        check(
                !SecureSecretSlots.shouldClearSlot(
                        SecureSecretSlots.ERROR_UNKNOWN_SLOT),
                "unknown slot never clears");

        System.out.println("SecureSecretSlotsTest OK (" + checks + " checks)");
    }
}
