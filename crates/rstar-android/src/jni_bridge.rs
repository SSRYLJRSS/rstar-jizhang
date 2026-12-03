//! Java 无障碍桩 → Rust 的 JNI 桥。
//!
//! Java 侧（java/com/cxincx/rstar/RstarAccessibilityService.java，实例方法）调用
//! `nativeOnEvent(String pkg, String activity, long nowMs, int hour, String[] texts)`。
//! WP-09 端到端接线：预检去重（[`crate::auto`]）→ 规则引擎解析 → 草稿映射入库
//! （服务线程短连接，用完即关）→ 经 Java 桩 `notifyAdded` 发系统通知。
//! JNI 失败一律兜底返回 false，不 panic。
//!
//! WP-05 追加平台信息查询（全部失败时返回 None，由调用方兜底）：
//! 系统语言 / 本地时区偏移 / 系统栏安全区 / 应用私有目录。

// no_mangle/extern 导出与 JavaVM::from_raw 是 unsafe 边界（AGENTS.md §3 允许的例外，ADR-0012）
#![allow(unsafe_code)]

use jni::objects::{JObject, JObjectArray, JString, JValue};
use jni::sys::jboolean;
use jni::JNIEnv;
use rstar_core::i18n::Lang;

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
    let now = now_ms as i64;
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
    let result = crate::auto::store_draft(
        &db_path,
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
            notify_added(&mut env, &thiz, title, &notice);
            1
        }
        Ok(crate::auto::StoreResult::SkippedTransfer { reason }) => {
            // 转账目标账户映射不到：跳过并在通知里说明（WP-09 §3）
            crate::auto::mark_handled(&list, now);
            notify_added(&mut env, &thiz, title, &reason);
            1
        }
        Ok(crate::auto::StoreResult::Duplicate) => {
            // 窗口内重复（原 e.j 语义静默丢弃），拦住同页后续事件
            crate::auto::mark_handled(&list, now);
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

// ---------- 平台信息查询（WP-05） ----------
//
// android_main 所在线程本身已挂在 JVM 上（NativeActivity 生命周期内），
// attach_current_thread 幂等安全；所有查询失败一律返回 None 兜底，不 panic。

use std::path::PathBuf;

/// java.util.Calendar.ZONE_OFFSET 字段编号（稳定 API 常量）。
const CALENDAR_ZONE_OFFSET: i32 = 15;
/// java.util.Calendar.DST_OFFSET 字段编号。
const CALENDAR_DST_OFFSET: i32 = 16;

/// 在已挂载的 JNIEnv 上执行一次查询。
fn with_env<T>(
    app: &android_activity::AndroidApp,
    f: impl FnOnce(&mut JNIEnv<'_>) -> Option<T>,
) -> Option<T> {
    let vm_raw = app.vm_as_ptr();
    if vm_raw.is_null() {
        return None;
    }
    // SAFETY: vm_as_ptr 是 android-activity 持有的有效 JavaVM 指针（android_main 生命周期内）
    let vm = unsafe { jni::JavaVM::from_raw(vm_raw.cast()) }.ok()?;
    let mut guard = vm.attach_current_thread().ok()?;
    f(&mut guard)
}

/// NativeActivity 实例（android-activity 持有的全局引用；此处的 JObject 仅借用不释放）。
fn activity_object(app: &android_activity::AndroidApp) -> JObject<'static> {
    // SAFETY: activity_as_ptr 返回的是 android-activity 创建的全局引用，
    // 生命周期覆盖 android_main；JObject 构造不拥有引用、不删除。
    unsafe { JObject::from_raw(app.activity_as_ptr().cast()) }
}

/// 系统语言 → [`Lang`]（java.util.Locale.getDefault().getLanguage()）。
pub fn system_lang(app: &android_activity::AndroidApp) -> Option<Lang> {
    with_env(app, |env| {
        let locale = env
            .call_static_method(
                "java/util/Locale",
                "getDefault",
                "()Ljava/util/Locale;",
                &[],
            )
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
    })
}

/// 本地时区相对 UTC 的偏移（毫秒，东区为正；Calendar.ZONE_OFFSET + DST_OFFSET）。
pub fn utc_offset_ms(app: &android_activity::AndroidApp) -> Option<i64> {
    with_env(app, |env| {
        let cal = env
            .call_static_method(
                "java/util/Calendar",
                "getInstance",
                "()Ljava/util/Calendar;",
                &[],
            )
            .ok()?
            .l()
            .ok()?;
        let mut get = |field: i32| -> Option<i64> {
            env.call_method(&cal, "get", "(I)I", &[JValue::Int(field)])
                .ok()?
                .i()
                .ok()
                .map(i64::from)
        };
        let zone = get(CALENDAR_ZONE_OFFSET)?;
        let dst = get(CALENDAR_DST_OFFSET)?;
        Some(zone + dst)
    })
}

/// android.content.res.Configuration.uiMode 的夜间模式掩码（UI_MODE_NIGHT_MASK）。
const UI_MODE_NIGHT_MASK: i32 = 0x30;
/// uiMode 夜间开启位（UI_MODE_NIGHT_YES）。
const UI_MODE_NIGHT_YES: i32 = 0x20;

/// 系统是否处于夜间（深色）模式（WP-10a 主题）：
/// NativeActivity `getResources().getConfiguration().uiMode` 判 night 位。
/// 查询失败返回 None，由调用方兜底浅色。
pub fn system_night_mode(app: &android_activity::AndroidApp) -> Option<bool> {
    with_env(app, |env| {
        let act = activity_object(app);
        let res = env
            .call_method(
                &act,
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
        let ui_mode: i32 = env.get_field(&conf, "uiMode", "I").ok()?.i().ok()?;
        Some((ui_mode & UI_MODE_NIGHT_MASK) == UI_MODE_NIGHT_YES)
    })
}

/// 系统栏安全区（状态栏/导航条）：`(top_px, bottom_px)`（View.getRootWindowInsets）。
pub fn system_bar_insets_px(app: &android_activity::AndroidApp) -> Option<(i32, i32)> {
    with_env(app, |env| {
        let act = activity_object(app);
        let window = env
            .call_method(&act, "getWindow", "()Landroid/view/Window;", &[])
            .ok()?
            .l()
            .ok()?;
        let decor = env
            .call_method(&window, "getDecorView", "()Landroid/view/View;", &[])
            .ok()?
            .l()
            .ok()?;
        let insets = env
            .call_method(
                &decor,
                "getRootWindowInsets",
                "()Landroid/view/WindowInsets;",
                &[],
            )
            .ok()?
            .l()
            .ok()?;
        let top = env
            .call_method(&insets, "getSystemWindowInsetTop", "()I", &[])
            .ok()?
            .i()
            .ok()?;
        let bottom = env
            .call_method(&insets, "getSystemWindowInsetBottom", "()I", &[])
            .ok()?
            .i()
            .ok()?;
        Some((top, bottom))
    })
}

/// 应用私有目录（Activity.getFilesDir().getAbsolutePath()），存 `ledger.db` 用。
pub fn files_dir(app: &android_activity::AndroidApp) -> Option<PathBuf> {
    with_env(app, |env| {
        let act = activity_object(app);
        let file = env
            .call_method(&act, "getFilesDir", "()Ljava/io/File;", &[])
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
            Some(PathBuf::from(s))
        }
    })
}
