//! Java 无障碍桩 → Rust 的 JNI 桥（WP-14 自 `rstar-android/src/jni_bridge.rs` 迁入）。
//!
//! Java 侧（`app/android/app/src/main/java/com/cxincx/rstar/RstarAccessibilityService.java`，
//! 实例方法）调用 `nativeOnEvent(String pkg, String activity, long nowMs, int hour, String[] texts)`。
//! 端到端接线：预检去重（[`crate::auto`]）→ 规则引擎解析 → 草稿映射入库
//! （服务线程短连接，用完即关）→ 经 Java 桩 `notifyAdded` 发系统通知。
//! JNI 失败一律兜底返回 false，不 panic。
//!
//! 迁移说明（逐函数对齐旧 `rstar-android/src/jni_bridge.rs`，业务逻辑零改动）：
//! - 符号名不变（`Java_com_cxincx_rstar_RstarAccessibilityService_nativeOnEvent`），
//!   仍由同一 Java 类调用；
//! - 仅 `crate::auto::*` 指向本 crate 的 [`crate::auto`]；`rstar_core::i18n` 与
//!   `rstar_autoparse` 依赖不变；
//! - 平台信息查询（system_lang/utc_offset_ms/night_mode/bar_insets/files_dir）属旧
//!   egui NativeActivity 专用，本包不迁（Flutter 侧走 path_provider + Dart 平台通道）。

// no_mangle/extern 导出与 JavaVM 操作是 unsafe 边界（AGENTS.md §3 允许的例外，ADR-0012）
#![allow(unsafe_code)]

use std::path::PathBuf;

use jni::objects::{JClass, JObject, JObjectArray, JString, JValue};
use jni::sys::{jboolean, jint, jlong, jstring};
use jni::JNIEnv;
use rstar_core::i18n::Lang;

/// JNI 导出：包名是否属于自动记账监听范围（Java 侧先过滤，避免遍历无关应用的
/// 无障碍树；与 Rust 解析引擎共用同一份 `AUTO_APPS` 映射）。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_RstarAccessibilityService_nativeIsWatchedPackage<
    'local,
>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    package: JString<'local>,
) -> jboolean {
    let pkg = jstring_to_string(&mut env, &package);
    if crate::auto::app_key_for_pkg(&pkg).is_some() {
        1
    } else {
        0
    }
}

/// JNI 导出：处理一次无障碍事件（文本列表）。
///
/// 第二参数是服务实例（Java 侧为实例方法）：用于取 filesDir 与回调 notifyAdded，
/// 两者均为本次调用内的局部引用，用完即弃。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_RstarAccessibilityService_nativeOnEvent<'local>(
    mut env: JNIEnv<'local>,
    thiz: JObject<'local>,
    package: JString<'local>,
    activity: JString<'local>,
    now_ms: jni::sys::jlong,
    hour: jni::sys::jint,
    texts: JObjectArray<'local>,
) -> jboolean {
    let pkg = jstring_to_string(&mut env, &package);
    let act = jstring_to_string(&mut env, &activity);
    let mut list: Vec<String> = Vec::new();
    let len = env.get_array_length(&texts).unwrap_or(0);
    for i in 0..len {
        let obj = match env.get_object_array_element(&texts, i) {
            Ok(o) => o,
            Err(_) => continue,
        };
        let js = JString::from(obj);
        // 借用在 match 表达式内结束（MUTF8Chars 带 Drop，不能跨语句持有）
        let text = match env.get_string(&js) {
            Ok(m) => m.to_string_lossy().into_owned(),
            Err(_) => String::new(),
        };
        if !text.is_empty() {
            list.push(text);
        }
    }
    let now = now_ms;
    let hour = hour.clamp(0, 23) as u32;

    // 通知/备注文案语言：服务回调线程经 JNI 查系统 locale（WP-10a i18n 迁移）
    let lang = service_lang(&mut env, &thiz);

    // 预检①③：own UI / 与上次成功事件同页相似（进程级状态）；②忽略页由引擎 parse() 拦截
    let (last_fp, last_ms) = crate::auto::snapshot_state();
    let last = if last_fp.is_empty() {
        None
    } else {
        Some((last_fp.as_str(), last_ms))
    };
    if crate::auto::precheck(&list, now, last) == crate::auto::Verdict::Skip {
        return 0;
    }

    // 规则引擎解析（引擎内部对 own UI / 忽略页再兜一次）
    let input = rstar_autoparse::PageInput {
        package: &pkg,
        activity: &act,
        texts: &list,
        now_ms: now,
        hour,
        extra_ali_activities: &[],
    };
    let outcome = rstar_autoparse::parse(input);
    let Some(draft) = outcome.draft else {
        return 0; // 未识别 / 无草稿：不消费
    };

    // 入库（服务线程短连接，用完即关；锁冲突重试 1 次）。失败兜底：记日志、不 panic。
    let Some(dir) = service_files_dir(&mut env, &thiz) else {
        log::error!("自动记账取 filesDir 失败，跳过入库 pkg={pkg}");
        return 0;
    };
    let db_path = dir.join("ledger.db");
    // 页面指纹进持久去重键：同一支付页的重复事件（含重启后重放）只入库一次，
    // 两笔内容不同（单号/时间不同）的真实交易仍各自保留（RP-21）。
    let page_fp = rstar_autoparse::fingerprint(&list);
    let result = crate::auto::store_draft(
        &db_path,
        &pkg,
        &page_fp,
        &draft,
        outcome.account_name.as_deref(),
        outcome.target_account_name.as_deref(),
        outcome.category_name.as_deref(),
        now,
        lang,
    );
    let title = rstar_core::i18n::strings(lang).auto_notice_title;
    match result {
        Ok(crate::auto::StoreResult::Stored { notice, .. }) => {
            crate::auto::mark_handled(&list, now);
            // WP-23a：通知关闭时 notice 为空串 → 只入库不打扰
            if !notice.is_empty() {
                notify_added(&mut env, &thiz, title, &notice);
            }
            1
        }
        Ok(crate::auto::StoreResult::SkippedTransfer { reason }) => {
            // 转账目标账户映射不到：跳过并在通知里说明（WP-09 §3）
            crate::auto::mark_handled(&list, now);
            if !reason.is_empty() {
                notify_added(&mut env, &thiz, title, &reason);
            }
            1
        }
        Ok(crate::auto::StoreResult::Duplicate) => {
            // 窗口内重复（原 e.j 语义静默丢弃），拦住同页后续事件
            crate::auto::mark_handled(&list, now);
            1
        }
        Ok(crate::auto::StoreResult::Disabled) => {
            // WP-23a：总开关关闭 / 应用被禁用 —— 不通知，但消费本页事件。
            // ADR-0038：否则关闭状态下每个内容变化事件都会重新开库读配置；
            // 用户重新开启后从新页面重新识别，不会漏记。
            crate::auto::mark_handled(&list, now);
            0
        }
        Ok(crate::auto::StoreResult::Drafted { draft_id }) => {
            // WP-23a2：草稿模式 —— 已存草稿，弹悬浮窗让用户确认（不写明细、不发通知）
            crate::auto::mark_handled(&list, now);
            if let Err(e) = env.call_method(&thiz, "showPanel", "(J)V", &[JValue::Long(draft_id)]) {
                log::error!("自动记账悬浮窗唤起失败 draft={draft_id}: {e}");
            }
            1
        }
        Err(e) => {
            log::error!("自动记账入库失败 pkg={pkg} page={act}: {e}");
            0
        }
    }
}

/// 服务 Context 取 filesDir（服务回调线程已挂 JVM，直接在传入的 env 上查询）。
fn service_files_dir(env: &mut JNIEnv<'_>, thiz: &JObject<'_>) -> Option<std::path::PathBuf> {
    let file = env
        .call_method(thiz, "getFilesDir", "()Ljava/io/File;", &[])
        .ok()?
        .l()
        .ok()?;
    let path = env
        .call_method(&file, "getAbsolutePath", "()Ljava/lang/String;", &[])
        .ok()?
        .l()
        .ok()?;
    let s = jstring_to_string(env, &JString::from(path));
    if s.is_empty() {
        None
    } else {
        Some(std::path::PathBuf::from(s))
    }
}

/// 经 Java 桩 `notifyAdded(String, String)` 发系统通知（渠道/notify 都在 Java 侧）。
/// 任一步失败仅记日志，不 panic。
fn notify_added(env: &mut JNIEnv<'_>, thiz: &JObject<'_>, title: &str, text: &str) {
    let title_j = match env.new_string(title) {
        Ok(s) => s,
        Err(e) => {
            log::error!("自动记账通知标题构造失败: {e}");
            return;
        }
    };
    let text_j = match env.new_string(text) {
        Ok(s) => s,
        Err(e) => {
            log::error!("自动记账通知正文构造失败: {e}");
            return;
        }
    };
    if let Err(e) = env.call_method(
        thiz,
        "notifyAdded",
        "(Ljava/lang/String;Ljava/lang/String;)V",
        &[JValue::Object(&title_j), JValue::Object(&text_j)],
    ) {
        log::error!("自动记账通知发送失败: {e}");
    }
}

/// 服务回调线程探测系统语言（WP-10a i18n 迁移）：
/// `thiz.getResources().getConfiguration().locale.getLanguage()`。
/// 任一步失败兜底默认中文（目标用户与原 App 均为中文）。
fn service_lang(env: &mut JNIEnv<'_>, thiz: &JObject<'_>) -> Lang {
    // 闭包可变借用 env（JNI 调用需 &mut *env），闭包绑定本身必须声明为 mut
    #[allow(unused_mut)]
    let mut try_probe = || -> Option<Lang> {
        let res = env
            .call_method(
                thiz,
                "getResources",
                "()Landroid/content/res/Resources;",
                &[],
            )
            .ok()?
            .l()
            .ok()?;
        let conf = env
            .call_method(
                &res,
                "getConfiguration",
                "()Landroid/content/res/Configuration;",
                &[],
            )
            .ok()?
            .l()
            .ok()?;
        let locale = env
            .get_field(&conf, "locale", "Ljava/util/Locale;")
            .ok()?
            .l()
            .ok()?;
        let lang = env
            .call_method(&locale, "getLanguage", "()Ljava/lang/String;", &[])
            .ok()?
            .l()
            .ok()?;
        let s = jstring_to_string(env, &JString::from(lang));
        Some(Lang::from_tag(&s))
    };
    try_probe().unwrap_or_default()
}

fn jstring_to_string(env: &mut JNIEnv<'_>, s: &JString<'_>) -> String {
    env.get_string(s)
        .map(|m| m.to_string_lossy().into_owned())
        .unwrap_or_default()
}

/// JNI 导出：悬浮窗数据（JSON；失败返回空串，Java 侧不弹面板）。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_RstarAccessibilityService_nativePanelData<'local>(
    mut env: JNIEnv<'local>,
    thiz: JObject<'local>,
    draft_id: jlong,
) -> jstring {
    let Some(path) = service_db_path(&mut env, &thiz) else {
        return std::ptr::null_mut();
    };
    let json = rstar_storage::open(&path)
        .map_err(|e| e.to_string())
        .and_then(|conn| crate::auto::panel_json(&conn, draft_id).map_err(|e| e.to_string()));
    match json {
        Ok(json) => match env.new_string(json) {
            Ok(s) => s.into_raw(),
            Err(e) => {
                log::error!("悬浮窗数据转 jstring 失败: {e}");
                std::ptr::null_mut()
            }
        },
        Err(e) => {
            log::error!("悬浮窗数据构造失败 draft={draft_id}: {e}");
            std::ptr::null_mut()
        }
    }
}

/// JNI 导出：悬浮窗「保存」——确认草稿入库 + 发通知。
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub extern "system" fn Java_com_cxincx_rstar_RstarAccessibilityService_nativeConfirmDraft<
    'local,
>(
    mut env: JNIEnv<'local>,
    thiz: JObject<'local>,
    draft_id: jlong,
    kind: jint,
    amount_cents: jlong,
    category_id: jlong,
    account_id: jlong,
    target_account_id: jlong,
    remark: JString<'local>,
) -> jboolean {
    let Some(path) = service_db_path(&mut env, &thiz) else {
        return 0;
    };
    let remark = jstring_to_string(&mut env, &remark);
    let lang = service_lang(&mut env, &thiz);
    let now = now_ms();
    let result = rstar_storage::open(&path)
        .map_err(|e| e.to_string())
        .and_then(|conn| {
            crate::auto::confirm_draft_on(
                &conn,
                draft_id,
                kind,
                amount_cents,
                category_id,
                account_id,
                target_account_id,
                &remark,
                now,
                lang,
            )
            .map_err(|e| e.to_string())
        });
    match result {
        Ok(crate::auto::StoreResult::Stored { notice, .. }) => {
            if !notice.is_empty() {
                let title = rstar_core::i18n::strings(lang).auto_notice_title;
                notify_added(&mut env, &thiz, title, &notice);
            }
            1
        }
        Ok(_) => 1,
        Err(e) => {
            log::error!("悬浮窗确认入库失败 draft={draft_id}: {e}");
            0
        }
    }
}

/// JNI 导出：悬浮窗「取消」——删除草稿。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_RstarAccessibilityService_nativeDiscardDraft<
    'local,
>(
    mut env: JNIEnv<'local>,
    thiz: JObject<'local>,
    draft_id: jlong,
) {
    let Some(path) = service_db_path(&mut env, &thiz) else {
        return;
    };
    let r = rstar_storage::open(&path)
        .map_err(|e| e.to_string())
        .and_then(|conn| crate::auto::delete_draft(&conn, draft_id).map_err(|e| e.to_string()));
    if let Err(e) = r {
        log::error!("悬浮窗丢弃草稿失败 draft={draft_id}: {e}");
    }
}

/// 服务 filesDir 下的账本库路径。
fn service_db_path(env: &mut JNIEnv<'_>, thiz: &JObject<'_>) -> Option<PathBuf> {
    service_files_dir(env, thiz).map(|d| d.join("ledger.db"))
}

/// 当前时间（毫秒）。
fn now_ms() -> i64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}
