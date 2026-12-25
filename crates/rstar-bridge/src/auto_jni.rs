//! Java 无障碍桩 → Rust 的 JNI 桥（WP-14 迁入）。
//!
//! Java 侧三个事件/OCR 原生入口（均带应用版本证据 `versionName`/`versionCode`，经
//! `VersionInfo::normalized` 归一后用于版本约束评估）：
//! - `RstarAccessibilityService.java` 实例方法
//!   `nativeOnEvent(pkg, activity, versionName, versionCode, nowMs, hour, texts)`；
//! - `RstarNotificationListener.java` 实例方法
//!   `nativeOnNotification(pkg, key, title, body, versionName, versionCode, nowMs, hour)`；
//! - `AutoOcr.java` 静态方法
//!   `nativeOnOcr(svc, pkg, versionName, versionCode, nowMs, hour, texts, left, top, right, bottom, confPermille, imageWidth, imageHeight)`。
//! 端到端接线：预检去重（[`crate::auto`]）→ 规则引擎解析 → 草稿映射入库
//! （服务线程短连接，用完即关）→ 经 Java 桩 `notifyAdded` 发系统通知。
//! 三个入口返回 ADR-0065 的结果码（0 未识别 / 1 已入账 / 2 草稿 / 3 判重 /
//! 4 禁用 / 5 转账跳过），供 Java 诊断与决定是否重试。
//! JNI 失败一律兜底返回 0（`NOT_RECOGNIZED`），不 panic。
//!
//! 迁移说明（逐函数对齐旧 JNI 桥实现，业务逻辑零改动）：
//! - 导出符号名不变（`Java_com_cxincx_rstar_RstarAccessibilityService_nativeOnEvent`、
//!   `Java_com_cxincx_rstar_RstarNotificationListener_nativeOnNotification`、
//!   `Java_com_cxincx_rstar_AutoOcr_nativeOnOcr`），仍由上述 Java 类调用；
//! - 仅 `crate::auto::*` 指向本 crate 的 [`crate::auto`]；`rstar_core::i18n` 与
//!   `rstar_autoparse` 依赖不变；
//! - 平台信息查询（system_lang/utc_offset_ms/night_mode/bar_insets/files_dir）属旧
//!   egui NativeActivity 专用，本包不迁（Flutter 侧走 path_provider + Dart 平台通道）。

// no_mangle/extern 导出与 JavaVM 操作是 unsafe 边界：workspace lints 为
// `unsafe_code = "deny"`（根 Cargo.toml），本模块以 `#![allow(unsafe_code)]` 豁免。
#![allow(unsafe_code)]

use std::path::PathBuf;
use std::sync::Mutex;

use jni::objects::{JClass, JIntArray, JObject, JObjectArray, JString, JValue};
use jni::sys::{jboolean, jint, jlong, jstring};
use jni::JNIEnv;
use rstar_core::i18n::Lang;

/// 用户覆盖阻断诊断节流：键 `(channel|pkg|scene|reason)` -> 上次写入毫秒。
static BLOCK_DIAG_LAST: Mutex<Option<std::collections::HashMap<String, i64>>> = Mutex::new(None);

/// 每 `(channel,pkg,scene,reason)` 60 秒最多一行脱敏阻断诊断。
fn auto_block_diag(
    env: &mut JNIEnv<'_>,
    thiz: &JObject<'_>,
    channel: &str,
    pkg: &str,
    scene: &str,
    reason: &str,
) {
    let now = wall_clock_ms();
    let key = format!("{channel}|{pkg}|{scene}|{reason}");
    let should_write = {
        let Ok(mut guard) = BLOCK_DIAG_LAST.lock() else {
            return;
        };
        let map = guard.get_or_insert_with(std::collections::HashMap::new);
        let last = map.get(&key).copied().unwrap_or(i64::MIN);
        if now.saturating_sub(last) < 60_000 {
            false
        } else {
            map.insert(key, now);
            true
        }
    };
    if should_write {
        let line = format!(
            "auto_block channel={} pkg={} scene={} reason={} result={}",
            jni_diag_token(channel),
            jni_diag_token(pkg),
            jni_diag_token(scene),
            jni_diag_token(reason),
            crate::auto_result::RESULT_DISABLED
        );
        auto_write_diag(env, thiz, &line);
    }
}

/// 读取 Java `int[]`（null 视为空数组；读取失败返回 None 由调用方按参数异常兜底）。
fn read_jint_array(env: &mut JNIEnv<'_>, array: &JIntArray<'_>) -> Option<Vec<i32>> {
    if array.is_null() {
        return Some(Vec::new());
    }
    let len = env.get_array_length(array).ok()?;
    if len < 0 {
        return None;
    }
    let mut buf = vec![0i32; len as usize];
    if !buf.is_empty() {
        env.get_int_array_region(array, 0, &mut buf).ok()?;
    }
    Some(buf)
}

/// 诊断字段净化：空白替换为下划线，保证一行可读且不夹带换行。
fn jni_diag_token(s: &str) -> String {
    let trimmed = s.trim();
    if trimmed.is_empty() {
        return "-".to_string();
    }
    trimmed
        .chars()
        .map(|c| if c.is_whitespace() { '_' } else { c })
        .collect()
}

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
    if crate::subscription::jni_is_watched_package(&pkg) {
        1
    } else {
        0
    }
}

/// JNI 导出：重扫订阅/覆盖、重算三类集合并原子写快照；非阻塞探测恢复门。
/// 返回当前 version（u64 以 jlong 位模式返回；失效/拒绝时为高位置 1）。
fn native_refresh_watched_impl(env: &mut JNIEnv<'_>, files_dir: JString<'_>) -> jlong {
    let files_dir = jstring_to_string(env, &files_dir);
    if files_dir.is_empty() {
        return crate::subscription::native_watched_version() as jlong;
    }
    crate::subscription::native_refresh_watched(std::path::Path::new(&files_dir)) as jlong
}

/// JNI 导出（`RstarAccessibilityService` 形态）。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_RstarAccessibilityService_nativeRefreshWatched<
    'local,
>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    files_dir: JString<'local>,
) -> jlong {
    native_refresh_watched_impl(&mut env, files_dir)
}

/// JNI 导出（`WatchedPackages` 形态，供 M2 Java 类声明使用）。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_WatchedPackages_nativeRefreshWatched<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    files_dir: JString<'local>,
) -> jlong {
    native_refresh_watched_impl(&mut env, files_dir)
}

/// JNI 导出：当前快照 version（未初始化 0；失效/恢复中/待救援为高位置 1）。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_RstarAccessibilityService_nativeWatchedVersion<
    'local,
>(
    _env: JNIEnv<'local>,
    _class: JClass<'local>,
) -> jlong {
    crate::subscription::native_watched_version() as jlong
}

/// JNI 导出（`WatchedPackages` 形态）。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_WatchedPackages_nativeWatchedVersion<'local>(
    _env: JNIEnv<'local>,
    _class: JClass<'local>,
) -> jlong {
    crate::subscription::native_watched_version() as jlong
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
    version_name: JString<'local>,
    version_code: jni::sys::jlong,
    now_ms: jni::sys::jlong,
    hour: jni::sys::jint,
    texts: JObjectArray<'local>,
) -> jint {
    let pkg = jstring_to_string(&mut env, &package);
    let act = jstring_to_string(&mut env, &activity);
    let raw_version_name = jstring_to_string(&mut env, &version_name);
    let version = rstar_autoparse::VersionInfo::normalized(
        Some(raw_version_name.as_str()),
        Some(version_code),
    );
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

    // 预检只拦自身 UI；同页相似度不再在解析前判断（会把金额末位
    // 变化的真实第二笔误杀），去重统一由解析后的完整事件键负责；忽略页在
    // parse() 内建拦截，draft 为 None。
    let (last_fp, last_ms) = crate::auto::snapshot_state();
    let last = if last_fp.is_empty() {
        None
    } else {
        Some((last_fp.as_str(), last_ms))
    };
    if crate::auto::precheck(&list, now, last) == crate::auto::Verdict::Skip {
        return crate::auto_result::RESULT_NOT_RECOGNIZED;
    }

    // 入库目录先取：规则文件也放在 filesDir/rules/ 下（ADR-0058）
    let Some(dir) = service_files_dir(&mut env, &thiz) else {
        log::error!("自动记账取 filesDir 失败，跳过入库 pkg={pkg}");
        return crate::auto_result::RESULT_NOT_RECOGNIZED;
    };
    let ext = service_external_files_dir(&mut env, &thiz);
    let rules = crate::rules::load_rules(&dir, ext.as_deref());
    let rules_dir = dir.join("rules");
    let overrides = crate::overrides::load_overrides(&rules_dir);
    let packs = crate::subscription::active_packs(&rules_dir);
    let source_prefs = crate::source_priority::load_source_priority(&rules_dir);
    let preferred_pack =
        rstar_autoparse::source_priority::preferred_pack_id(&source_prefs.preferred, &pkg);
    // 详情页本地时间换算 UTC 需要当前时区偏移（不新增 JNI 签名，直接查 Java 默认时区）。
    let utc_offset_ms = local_utc_offset_ms(&mut env, now);
    // 规则引擎解析（引擎内部对 own UI / 忽略页再兜一次）
    let input = rstar_autoparse::PageInput {
        package: &pkg,
        activity: &act,
        version,
        texts: &list,
        now_ms: now,
        utc_offset_ms,
        hour,
        extra_ali_activities: crate::rules::bridge_wiring::extra_ali_activities(&rules),
    };
    let candidates = rstar_autoparse::RuleCandidates {
        builtin: Some(&rules),
        subscriptions: &packs,
        preferred_pack_id: preferred_pack.as_deref(),
    };
    let outcome = rstar_autoparse::parse_candidates_with_overrides(input, &candidates, &overrides);
    if let Some(reason) = outcome.blocked {
        auto_block_diag(
            &mut env,
            &thiz,
            "a11y",
            &pkg,
            outcome.scene_id.as_str(),
            reason.as_str(),
        );
        return crate::auto_result::RESULT_DISABLED;
    }
    let Some(draft) = outcome.draft else {
        if rstar_autoparse::is_stale_detail(outcome.page, &list, now, utc_offset_ms) {
            // 旧账单详情页不产草稿：只记诊断计数身份，不落页面原文。
            let line = format!("stale_detail_dropped pkg={pkg} act={act}");
            auto_write_diag(&mut env, &thiz, &line);
        }
        // 未识别 / 忽略页 / 无草稿：仍可重试，交给调用方决定。
        return crate::auto_result::RESULT_NOT_RECOGNIZED;
    };

    // 入库（服务线程短连接，用完即关；锁冲突重试 1 次）。失败兜底：记日志、不 panic。
    let db_path = dir.join("ledger.db");
    // 页面指纹进持久去重键：同一支付页的重复事件（含重启后重放）只入库一次，
    // 两笔内容不同（单号/时间不同）的真实交易仍各自保留（RP-21）。
    // 用 dedup_identity（含交易单号、不丢末尾节点），避免 fingerprint 的有损截断
    // 把「金额相同、单号不同」的两笔交易误判为同一笔。
    let page_fp = rstar_autoparse::dedup_identity(&list);
    // 订单号强身份：写入 details.import_row_key，与 CSV 导入共用唯一索引。
    // v1 规则产出净化订单号优先；None 时回退现有强订单号查找。
    let order_id = outcome
        .order_id
        .clone()
        .or_else(|| rstar_autoparse::find_strong_order_id(&list));
    let result = {
        // 诊断回调借 env/thiz 写 Java DiagLog；作用域限定在本调用内，
        // 之后 finish_store 还要再借 env。
        let mut on_diag = |line: &str| auto_write_diag(&mut env, &thiz, line);
        crate::auto::store_draft_with_order_diag(
            &db_path,
            &pkg,
            &page_fp,
            crate::auto::Channel::A11y,
            &draft,
            outcome.account_name.as_deref(),
            outcome.target_account_name.as_deref(),
            outcome.category_name.as_deref(),
            order_id.as_deref(),
            now,
            lang,
            &mut on_diag,
        )
    };
    finish_store(&mut env, &thiz, &list, now, result, lang)
}

/// JNI 导出：截图 OCR 入口（ADR-0079）。static native，首参 JClass，`svc` 是服务实例。
///
/// parse-first：解析失败按解析码返回（含币种歧义 5 / 方向不明 6 / 无文字 7），
/// 不进入存储事务；解析成功后才走 C6 写门 + 账本主币一致性并返回独立 OCR 结果码。
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub extern "system" fn Java_com_cxincx_rstar_AutoOcr_nativeOnOcr<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    svc: JObject<'local>,
    pkg: JString<'local>,
    version_name: JString<'local>,
    version_code: jlong,
    now_ms: jlong,
    hour: jint,
    texts: JObjectArray<'local>,
    left: JIntArray<'local>,
    top: JIntArray<'local>,
    right: JIntArray<'local>,
    bottom: JIntArray<'local>,
    conf_permille: JIntArray<'local>,
    image_width: jint,
    image_height: jint,
) -> jint {
    let pkg = jstring_to_string(&mut env, &pkg);
    let raw_version_name = jstring_to_string(&mut env, &version_name);
    let version = rstar_autoparse::VersionInfo::normalized(
        Some(raw_version_name.as_str()),
        Some(version_code),
    );
    let hour = hour.clamp(0, 23) as u32;
    let now = now_ms;
    let text_len = env.get_array_length(&texts).unwrap_or(0).max(0);
    let mut text_list: Vec<String> = Vec::with_capacity(text_len as usize);
    for i in 0..text_len {
        let Ok(obj) = env.get_object_array_element(&texts, i) else {
            text_list.push(String::new());
            continue;
        };
        if obj.is_null() {
            text_list.push(String::new());
            continue;
        }
        let js = JString::from(obj);
        let text = match env.get_string(&js) {
            Ok(value) => value.to_string_lossy().into_owned(),
            Err(_) => String::new(),
        };
        text_list.push(text);
    }
    let (Some(lefts), Some(tops), Some(rights), Some(bottoms), Some(confs)) = (
        read_jint_array(&mut env, &left),
        read_jint_array(&mut env, &top),
        read_jint_array(&mut env, &right),
        read_jint_array(&mut env, &bottom),
        read_jint_array(&mut env, &conf_permille),
    ) else {
        let line = format!(
            "auto_ocr stage=params pkg={} result={} reason=InternalError",
            jni_diag_token(&pkg),
            crate::ocr_result::OCR_INTERNAL_ERROR
        );
        auto_write_diag(&mut env, &svc, &line);
        return crate::ocr_result::OCR_INTERNAL_ERROR;
    };
    let expected = text_list.len();
    if lefts.len() != expected
        || tops.len() != expected
        || rights.len() != expected
        || bottoms.len() != expected
        || confs.len() != expected
    {
        let line = format!(
            "auto_ocr stage=params pkg={} lines={} result={} reason=InternalError",
            jni_diag_token(&pkg),
            expected,
            crate::ocr_result::OCR_INTERNAL_ERROR
        );
        auto_write_diag(&mut env, &svc, &line);
        return crate::ocr_result::OCR_INTERNAL_ERROR;
    }
    let width = image_width.max(0);
    let height = image_height.max(0);
    let mut bbox_clamped = 0usize;
    let mut lines = Vec::with_capacity(expected);
    for i in 0..expected {
        let original = (lefts[i], tops[i], rights[i], bottoms[i]);
        let (mut l, mut t, mut r, mut b) = original;
        if width > 0 {
            l = l.clamp(0, width);
            r = r.clamp(0, width);
        }
        if height > 0 {
            t = t.clamp(0, height);
            b = b.clamp(0, height);
        }
        if r < l {
            std::mem::swap(&mut l, &mut r);
        }
        if b < t {
            std::mem::swap(&mut t, &mut b);
        }
        if (l, t, r, b) != original {
            bbox_clamped += 1;
        }
        lines.push(rstar_autoparse::ocr::OcrLine {
            text: std::mem::take(&mut text_list[i]),
            left: l,
            top: t,
            right: r,
            bottom: b,
            conf_permille: confs[i].clamp(0, 1000),
        });
    }
    let lang = service_lang(&mut env, &svc);
    let utc_offset_ms = local_utc_offset_ms(&mut env, now);
    let input = rstar_autoparse::ocr::OcrInput {
        package: &pkg,
        version,
        lines: &lines,
        now_ms: now,
        utc_offset_ms,
        hour,
    };
    // ADR-0082：先取 filesDir，再加载覆盖，再解析；目录失败一律返回 8。
    let Some(dir) = service_files_dir(&mut env, &svc) else {
        let line = format!(
            "auto_ocr stage=files_dir pkg={} lines={} result={} reason=StorageError",
            jni_diag_token(&pkg),
            lines.len(),
            crate::ocr_result::OCR_STORAGE_ERROR
        );
        auto_write_diag(&mut env, &svc, &line);
        return crate::ocr_result::OCR_STORAGE_ERROR;
    };
    let rules_dir = dir.join("rules");
    let overrides = crate::overrides::load_overrides(&rules_dir);
    let packs = crate::subscription::active_packs(&rules_dir);
    let source_prefs = crate::source_priority::load_source_priority(&rules_dir);
    let preferred_pack =
        rstar_autoparse::source_priority::preferred_pack_id(&source_prefs.preferred, &pkg);
    let candidates = rstar_autoparse::ocr::OcrCandidates {
        builtin: rstar_autoparse::ocr::OCR_RULES,
        subscriptions: &packs,
        preferred_pack_id: preferred_pack.as_deref(),
    };
    let rstar_autoparse::ocr::OcrParsedWithDiag { parsed, diag } =
        match rstar_autoparse::ocr::parse_ocr_candidates_with_diag(&input, &candidates, &overrides)
        {
            Ok(parsed) => parsed,
            Err(error) => {
                let code = crate::ocr_result::parse_error_code(&error);
                let diag = rstar_autoparse::ocr::ocr_line_diag(&lines);
                let line = format!(
                    "auto_ocr stage=parse pkg={} lines={} result={} reason={} bbox_clamped={} {}",
                    jni_diag_token(&pkg),
                    lines.len(),
                    code,
                    error.name(),
                    bbox_clamped,
                    diag.summary()
                );
                auto_write_diag(&mut env, &svc, &line);
                return code;
            }
        };
    let Some(draft) = parsed.outcome.draft.as_ref() else {
        let line = format!(
            "auto_ocr stage=parse pkg={} lines={} result={} reason=InternalError",
            jni_diag_token(&pkg),
            lines.len(),
            crate::ocr_result::OCR_INTERNAL_ERROR
        );
        auto_write_diag(&mut env, &svc, &line);
        return crate::ocr_result::OCR_INTERNAL_ERROR;
    };
    let db_path = dir.join("ledger.db");
    let signature = rstar_autoparse::ocr::ocr_page_signature(&lines);
    let order_id = parsed
        .outcome
        .order_id
        .clone()
        .or_else(|| rstar_autoparse::ocr::ocr_order_id(&lines));
    let diag_fields = crate::rules::bridge_wiring::ocr_diag_fields(&parsed, &diag);
    let rule = diag_fields.rule_id;
    let conf_min = diag_fields.min_conf_permille;
    let low_confidence = diag_fields.low_confidence;
    let budget_exceeded = diag_fields.budget_exceeded;
    let notes_reason = diag_fields.reason;
    let result = {
        let mut on_diag = |line: &str| auto_write_diag(&mut env, &svc, line);
        crate::auto::store_ocr(
            &db_path,
            &pkg,
            &signature,
            now,
            draft,
            parsed.outcome.account_name.as_deref(),
            parsed.outcome.target_account_name.as_deref(),
            parsed.outcome.category_name.as_deref(),
            order_id.as_deref(),
            &parsed.currency,
            low_confidence,
            lang,
            &mut on_diag,
        )
    };
    match result {
        Ok(store_result) => {
            let code = crate::ocr_result::store_result_code(&store_result);
            let line = format!(
                "auto_ocr stage=store pkg={} lines={} conf_min_permille={} rule={} result={} reason={} bbox_clamped={} low_confidence={} budget_exceeded={}",
                jni_diag_token(&pkg),
                lines.len(),
                conf_min,
                jni_diag_token(rule),
                code,
                jni_diag_token(notes_reason),
                bbox_clamped,
                low_confidence,
                budget_exceeded
            );
            auto_write_diag(&mut env, &svc, &line);
            // 仅复用 finish_store 的草稿面板/入库通知副作用，忽略旧 AutoResult 返回值。
            let _ = finish_store(&mut env, &svc, &[], now, Ok(store_result), lang);
            code
        }
        Err(error) => {
            let code = crate::ocr_result::store_error_code(&error);
            let reason = match &error {
                crate::auto::OcrStoreError::CurrencyMismatch => "CurrencyMismatch",
                crate::auto::OcrStoreError::Storage(_) => "StorageError",
            };
            let line = format!(
                "auto_ocr stage=store pkg={} lines={} conf_min_permille={} rule={} result={} reason={} bbox_clamped={} low_confidence={} budget_exceeded={}",
                jni_diag_token(&pkg),
                lines.len(),
                conf_min,
                jni_diag_token(rule),
                code,
                reason,
                bbox_clamped,
                low_confidence,
                budget_exceeded
            );
            auto_write_diag(&mut env, &svc, &line);
            code
        }
    }
}

/// JNI 导出：当前加载到的规则条数（诊断用，不返回规则内容）。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_RstarAccessibilityService_nativeRulesInfo<'local>(
    mut env: JNIEnv<'local>,
    thiz: JObject<'local>,
) -> jstring {
    let info = match service_files_dir(&mut env, &thiz) {
        Some(dir) => {
            let ext = service_external_files_dir(&mut env, &thiz);
            let r = crate::rules::load_rules(&dir, ext.as_deref());
            let rules_dir = dir.join("rules");
            let (overrides, status) = crate::overrides::load_overrides_with_status(&rules_dir);
            let override_state = if !status.loaded {
                if crate::overrides::overrides_path(&rules_dir).exists() {
                    "warn"
                } else {
                    "missing"
                }
            } else {
                "ok"
            };
            let scenes_off = overrides
                .scenes
                .iter()
                .filter(|s| s.enabled == Some(false))
                .count();
            let modes_off: usize = overrides.scenes.iter().map(|s| s.modes_off.len()).sum();
            format!(
                "extra={} categories={} overrides={} scenes_off={} modes_off={}",
                r.extra_ali_activities.len(),
                r.category_overrides.len(),
                override_state,
                scenes_off,
                modes_off
            )
        }
        None => "no-files-dir".to_string(),
    };
    match env.new_string(info) {
        Ok(s) => s.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

/// JNI 导出：通知监听回调（C4 / ADR-0059）。
///
/// `key` 为 `StatusBarNotification.getKey()`（同一通知多次更新稳定）；`title`/`body`
/// 来自 `Notification.extras`，`body` 已由 Java 侧合并 text/bigText/subText/textLines
/// 并按行用 `\n` 连接。只做高置信支付/收款关键词，与无障碍共用
/// `store_draft`/`event_key`，同一笔不会重复入库。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_RstarNotificationListener_nativeOnNotification<
    'local,
>(
    mut env: JNIEnv<'local>,
    thiz: JObject<'local>,
    package: JString<'local>,
    key: JString<'local>,
    title: JString<'local>,
    body: JString<'local>,
    version_name: JString<'local>,
    version_code: jlong,
    now_ms: jlong,
    hour: jint,
) -> jint {
    let pkg = jstring_to_string(&mut env, &package);
    let key = jstring_to_string(&mut env, &key);
    let title = jstring_to_string(&mut env, &title);
    let body = jstring_to_string(&mut env, &body);
    let raw_version_name = jstring_to_string(&mut env, &version_name);
    let version = rstar_autoparse::VersionInfo::normalized(
        Some(raw_version_name.as_str()),
        Some(version_code),
    );
    // 固定把标题放在第 0 段（Rust 侧约定 `texts[0]` 为标题，空标题也不能错位）。
    let mut texts = vec![title];
    // 正文按行拆成独立文本段：金额/账户识别依赖「单个节点」语义，整段拼接会漏判。
    for line in body.split('\n') {
        let line = line.trim();
        if !line.is_empty() {
            texts.push(line.to_string());
        }
    }
    let now = now_ms;
    let hour = hour.clamp(0, 23) as u32;
    let lang = service_lang(&mut env, &thiz);
    // ADR-0082：先取 filesDir，再加载覆盖，再解析；目录失败脱敏诊断并直接返回 0。
    let Some(dir) = service_files_dir(&mut env, &thiz) else {
        let line = format!(
            "auto_notice stage=files_dir pkg={} result=0 reason=StorageError",
            jni_diag_token(&pkg)
        );
        auto_write_diag(&mut env, &thiz, &line);
        return crate::auto_result::RESULT_NOT_RECOGNIZED;
    };
    if texts.iter().all(|t| t.is_empty()) {
        return crate::auto_result::RESULT_NOT_RECOGNIZED;
    }
    if crate::auto::precheck(&texts, now, None) == crate::auto::Verdict::Skip {
        return crate::auto_result::RESULT_NOT_RECOGNIZED;
    }
    let rules_dir = dir.join("rules");
    let ext = service_external_files_dir(&mut env, &thiz);
    let rules = crate::rules::load_rules(&dir, ext.as_deref());
    let overrides = crate::overrides::load_overrides(&rules_dir);
    let packs = crate::subscription::active_packs(&rules_dir);
    let source_prefs = crate::source_priority::load_source_priority(&rules_dir);
    let preferred_pack =
        rstar_autoparse::source_priority::preferred_pack_id(&source_prefs.preferred, &pkg);
    let candidates =
        crate::rules::bridge_wiring::notice_candidates(&rules, &packs, preferred_pack.as_deref());
    let outcome = rstar_autoparse::parse_notification_candidates_with_overrides(
        &pkg,
        &texts,
        now,
        hour,
        version,
        &candidates,
        &overrides,
    );
    if let Some(reason) = outcome.blocked {
        auto_block_diag(
            &mut env,
            &thiz,
            "notice",
            &pkg,
            outcome.scene_id.as_str(),
            reason.as_str(),
        );
        return crate::auto_result::RESULT_DISABLED;
    }
    let Some(draft) = outcome.draft else {
        return crate::auto_result::RESULT_NOT_RECOGNIZED;
    };
    // 通知身份用 `sbn.getKey()`（同一条通知的多次更新稳定）+ 金额：
    // - 正文更新（追加余额/状态行）不会改变身份，避免同一笔被记两次；
    // - 不同支付是不同 key；同一 key 同额重投才视为同一笔。
    // 不能用 postTime——部分 ROM 每次更新都会刷新 postTime。
    // key 为空时退到「标题 + 金额」：正文会随更新变化，dedup_identity 会漂移。
    let page_fp = if key.is_empty() {
        format!("notify:t:{}:{}", texts[0], draft.amount)
    } else {
        format!("notify:{}:{}", key, draft.amount)
    };
    let order_id = outcome
        .order_id
        .clone()
        .or_else(|| rstar_autoparse::find_strong_order_id(&texts));
    // 通知的 postTime 只作为「交易发生时间」；跨通道窗口/TTL/草稿时间必须用处理时刻，
    // 否则重放旧通知会把任意间隔都算成 12 秒内，草稿也会落在过去。
    let store_ms = wall_clock_ms();
    let result = crate::auto::store_draft_with_order(
        &dir.join("ledger.db"),
        &pkg,
        &page_fp,
        crate::auto::Channel::Notification,
        &draft,
        outcome.account_name.as_deref(),
        outcome.target_account_name.as_deref(),
        outcome.category_name.as_deref(),
        order_id.as_deref(),
        store_ms,
        lang,
    );
    finish_store(&mut env, &thiz, &texts, store_ms, result, lang)
}

/// 统一处理入库结果：通知/悬浮窗/消费标记（无障碍与通知监听共用）。
///
/// 副作用按变体执行；返回 ADR-0065 的结果码，让 Java 区分处置结果并决定是否重试。
fn finish_store(
    env: &mut JNIEnv<'_>,
    thiz: &JObject<'_>,
    texts: &[String],
    now: i64,
    result: Result<crate::auto::StoreResult, rstar_storage::StorageError>,
    lang: Lang,
) -> jint {
    let title = rstar_core::i18n::strings(lang).auto_notice_title;
    match result {
        Ok(r) => {
            match &r {
                crate::auto::StoreResult::Stored { notice, .. } => {
                    crate::auto::mark_handled(texts, now);
                    // WP-23a：通知关闭时 notice 为空串 → 只入库不打扰
                    if !notice.is_empty() {
                        notify_added(env, thiz, title, notice);
                    }
                }
                crate::auto::StoreResult::SkippedTransfer { reason } => {
                    // 转账目标账户映射不到：跳过并在通知里说明（WP-09 §3）
                    crate::auto::mark_handled(texts, now);
                    if !reason.is_empty() {
                        notify_added(env, thiz, title, reason);
                    }
                }
                crate::auto::StoreResult::Duplicate => {
                    // 窗口内重复（原 e.j 语义静默丢弃），拦住同页后续事件
                    crate::auto::mark_handled(texts, now);
                }
                crate::auto::StoreResult::CrossChannelDuplicate => {
                    // 另一通道已在 12 秒内记录了同应用/同类型/同金额的一笔。
                    // 不写库、不弹窗、不发通知；也不更新 AUTO_STATE（两通道文本集合不同）。
                    log::info!("跨通道重复已抑制（另一通道先记录）");
                }
                crate::auto::StoreResult::Disabled => {
                    // WP-23a：总开关关闭 / 应用被禁用 —— 不通知，但消费本页事件。
                    crate::auto::mark_handled(texts, now);
                }
                crate::auto::StoreResult::Drafted { draft_id } => {
                    // WP-23a2：草稿模式 —— 已存草稿，弹悬浮窗让用户确认（不写明细、不发通知）
                    crate::auto::mark_handled(texts, now);
                    if let Err(e) =
                        env.call_method(thiz, "showPanel", "(J)V", &[JValue::Long(*draft_id)])
                    {
                        log::error!("自动记账悬浮窗唤起失败 draft={draft_id}: {e}");
                    }
                }
            }
            crate::auto_result::result_code(&r)
        }
        Err(e) => {
            // 存储故障没有专属结果码：保留旧的可重试行为，错误细节在日志里。
            log::error!("自动记账入库失败: {e}");
            crate::auto_result::RESULT_NOT_RECOGNIZED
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

/// 服务外部私有目录（/sdcard/Android/data/<pkg>/files）；PC 可 adb push 规则。
/// 不可用（未挂载/权限）时返回 None，规则回退内部 filesDir。
fn service_external_files_dir(
    env: &mut JNIEnv<'_>,
    thiz: &JObject<'_>,
) -> Option<std::path::PathBuf> {
    let null = JObject::null();
    let file = env
        .call_method(
            thiz,
            "getExternalFilesDir",
            "(Ljava/lang/String;)Ljava/io/File;",
            &[JValue::Object(&null)],
        )
        .ok()?
        .l()
        .ok()?;
    if file.is_null() {
        return None;
    }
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

/// 把一行解析诊断交给 Java `AutoEventPipeline.diagResolution(Context, String)`。
///
/// 不新增 JNI 符号：仍是 `nativeOnEvent` 内部对已有 Java 类的静态调用；失败
/// 只记 Rust 日志，绝不影响入账。
fn auto_write_diag(env: &mut JNIEnv<'_>, thiz: &JObject<'_>, msg: &str) {
    let line = match env.new_string(msg) {
        Ok(s) => s,
        Err(e) => {
            log::warn!("自动记账诊断字符串构造失败: {e}");
            return;
        }
    };
    if let Err(e) = env.call_static_method(
        "com/cxincx/rstar/AutoEventPipeline",
        "diagResolution",
        "(Landroid/content/Context;Ljava/lang/String;)V",
        &[JValue::Object(thiz), JValue::Object(&line)],
    ) {
        log::warn!("自动记账诊断写入失败: {e}");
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
    let fallback = try_probe().unwrap_or_default();
    if let Some(db_path) = service_db_path(env, thiz) {
        return crate::auto::app_language_from_db(&db_path, fallback);
    }
    fallback
}

fn jstring_to_string(env: &mut JNIEnv<'_>, s: &JString<'_>) -> String {
    env.get_string(s)
        .map(|m| m.to_string_lossy().into_owned())
        .unwrap_or_default()
}

/// 当前时区相对 UTC 的偏移（毫秒）。查询失败兜底 0（仅影响详情页页面时间换算精度）。
fn local_utc_offset_ms(env: &mut JNIEnv<'_>, now_ms: i64) -> i64 {
    #[allow(unused_mut)]
    let mut probe = || -> Option<i64> {
        let tz = env
            .call_static_method(
                "java/util/TimeZone",
                "getDefault",
                "()Ljava/util/TimeZone;",
                &[],
            )
            .ok()?
            .l()
            .ok()?;
        let off = env
            .call_method(&tz, "getOffset", "(J)I", &[JValue::Long(now_ms)])
            .ok()?
            .i()
            .ok()?;
        Some(i64::from(off))
    };
    probe().unwrap_or(0)
}

/// JNI 导出：悬浮窗数据（JSON；失败返回空串，Java 侧不弹面板）。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_RstarAccessibilityService_nativePanelData<'local>(
    mut env: JNIEnv<'local>,
    thiz: JObject<'local>,
    draft_id: jlong,
) -> jstring {
    let lang = service_lang(&mut env, &thiz);
    let Some(path) = service_db_path(&mut env, &thiz) else {
        return std::ptr::null_mut();
    };
    let files_dir = service_files_dir(&mut env, &thiz);
    let _gate = match crate::recovery_gate::try_read() {
        Ok(guard) => guard,
        Err(error) => {
            log::warn!("悬浮窗数据被恢复门拒绝 draft={draft_id}: {}", error.message);
            return std::ptr::null_mut();
        }
    };
    let now = wall_clock_ms();
    let json = rstar_storage::open(&path)
        .map_err(|e| e.to_string())
        .and_then(|conn| {
            if let Some(dir) = files_dir.as_deref() {
                let _ = crate::panel_photo::reclaim_orphan_panel_photos(&conn, dir, now);
            }
            crate::auto::panel_json_at(&conn, draft_id, lang, now).map_err(|e| e.to_string())
        });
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
    photos_json: JString<'local>,
    occurred_at_ms: jlong,
) -> jint {
    let Some(path) = service_db_path(&mut env, &thiz) else {
        return crate::ocr_result::confirm_early_failure_code();
    };
    let Some(files_dir) = service_files_dir(&mut env, &thiz) else {
        return crate::ocr_result::confirm_early_failure_code();
    };
    let remark = jstring_to_string(&mut env, &remark);
    let photos_json = jstring_to_string(&mut env, &photos_json);
    let occurred_at = (occurred_at_ms > 0).then_some(occurred_at_ms);
    let lang = service_lang(&mut env, &thiz);
    let now = wall_clock_ms();
    let _gate = match crate::recovery_gate::try_read() {
        Ok(guard) => guard,
        Err(error) => {
            log::warn!("悬浮窗确认被恢复门拒绝 draft={draft_id}: {}", error.message);
            return crate::ocr_result::confirm_early_failure_code();
        }
    };
    let _panel_lock = crate::panel_photo::lock_panel_photo();
    let result: Result<
        Result<
            crate::auto::StoreResult,
            crate::panel_photo::ConfirmError<crate::auto::ConfirmDraftError>,
        >,
        String,
    > = rstar_storage::open(&path)
        .map_err(|e| e.to_string())
        .and_then(|conn| {
            let expected_book_id = crate::auto::auto_config(&conn)
                .map_err(|e| e.to_string())?
                .book_id;
            Ok(crate::panel_photo::run_confirm_with_photos(
                &conn,
                &files_dir,
                expected_book_id,
                &photos_json,
                now,
                |photos| {
                    crate::auto::confirm_draft_on_at(
                        &conn,
                        draft_id,
                        kind,
                        amount_cents,
                        category_id,
                        account_id,
                        target_account_id,
                        &remark,
                        photos,
                        occurred_at,
                        now,
                        lang,
                    )
                },
            ))
        });
    match result {
        Ok(Ok(crate::auto::StoreResult::Stored { notice, .. })) => {
            if !notice.is_empty() {
                let title = rstar_core::i18n::strings(lang).auto_notice_title;
                notify_added(&mut env, &thiz, title, &notice);
            }
            crate::ocr_result::CONFIRM_OK
        }
        Ok(Ok(_)) => crate::ocr_result::CONFIRM_OK,
        Ok(Err(confirm_error)) => {
            let code = confirm_error.confirm_code();
            log::error!("悬浮窗确认入库失败 draft={draft_id} code={code}: {confirm_error:?}");
            code
        }
        Err(e) => {
            log::error!("悬浮窗确认打开账本/配置失败 draft={draft_id}: {e}");
            crate::ocr_result::confirm_early_failure_code()
        }
    }
}

/// JNI 导出：通知常驻栏「+」快速记账（无草稿，ADR-0066）。
///
/// `QuickEntry` 不是 Android 组件，拿不到 Service/Context，所以库路径由 Java 侧
/// 传入（`filesDir/ledger.db`）；Rust 侧只按显式参数校验与入库。
/// 返回 [`crate::auto::quick_result`] 结果码（0 成功，非 0 由 Java 本地化原因）。
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub extern "system" fn Java_com_cxincx_rstar_QuickEntry_nativeQuickConfirm<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    db_path: JString<'local>,
    book_id: jlong,
    kind: jint,
    amount_cents: jlong,
    category_id: jlong,
    account_id: jlong,
    target_account_id: jlong,
    remark: JString<'local>,
    photos_json: JString<'local>,
    occurred_at_ms: jlong,
    local_date: JString<'local>,
) -> jint {
    let path = jstring_to_string(&mut env, &db_path);
    if path.is_empty() {
        log::error!("快速记账缺少账本路径");
        return crate::auto::quick_result::STORAGE;
    }
    if occurred_at_ms <= 0 {
        log::error!("快速记账 occurred_at_ms 非法: {occurred_at_ms}");
        return crate::auto::quick_result::PARAM;
    }
    let remark = jstring_to_string(&mut env, &remark);
    let photos_json = jstring_to_string(&mut env, &photos_json);
    let local_date = jstring_to_string(&mut env, &local_date);
    let now = wall_clock_ms();
    let _gate = match crate::recovery_gate::try_read() {
        Ok(guard) => guard,
        Err(error) => {
            log::warn!("快速记账被恢复门拒绝 book={book_id}: {}", error.message);
            return crate::auto::quick_result::STORAGE;
        }
    };
    let _panel_lock = crate::panel_photo::lock_panel_photo();
    let db_path = std::path::Path::new(&path);
    let Some(files_dir) = db_path.parent() else {
        log::error!("快速记账账本路径缺少父目录");
        return crate::auto::quick_result::STORAGE;
    };
    match rstar_storage::open(db_path) {
        Ok(conn) => {
            if let Err(e) = crate::auto::validate_quick_book(&conn, book_id) {
                log::error!("快速记账账本校验失败 book={book_id} code={}: {e}", e.code);
                return e.code;
            }
            match crate::panel_photo::run_confirm_with_photos(
                &conn,
                files_dir,
                book_id,
                &photos_json,
                now,
                |photos| {
                    crate::auto::quick_entry_on_at(
                        &conn,
                        book_id,
                        kind,
                        amount_cents,
                        category_id,
                        account_id,
                        target_account_id,
                        &remark,
                        photos,
                        occurred_at_ms,
                        &local_date,
                        now,
                    )
                },
            ) {
                Ok(detail_id) => {
                    log::info!("快速记账已入库 detail={detail_id}");
                    crate::auto::quick_result::OK
                }
                Err(crate::panel_photo::ConfirmError::Photo(
                    crate::panel_photo::PhotoError::Param(message),
                )) => {
                    log::error!("快速记账照片参数非法 book={book_id}: {message}");
                    crate::auto::quick_result::PARAM
                }
                Err(crate::panel_photo::ConfirmError::Photo(
                    crate::panel_photo::PhotoError::Storage(storage),
                )) => {
                    log::error!("快速记账照片落盘失败 book={book_id}: {storage}");
                    crate::auto::quick_result::STORAGE
                }
                Err(crate::panel_photo::ConfirmError::Core(e)) => {
                    log::error!("快速记账失败 book={book_id} code={}: {e}", e.code);
                    e.code
                }
            }
        }
        Err(e) => {
            log::error!("快速记账打开账本失败: {e}");
            crate::auto::quick_result::STORAGE
        }
    }
}

/// 面板新建分类的结果码（负值；正值为新分类 id），与 Java
/// `QuickEntry.CAT_ERR_*` 逐值一致（跨语言契约，改值前先改 ADR-0073）。
mod category_result {
    pub const EMPTY_NAME: i64 = -1;
    pub const DUPLICATE_NAME: i64 = -2;
    pub const PARENT: i64 = -3;
    pub const STORAGE: i64 = -4;
}

/// 把分类写入错误映射为面板结果码。
fn category_error_code(e: &rstar_storage::StorageError) -> i64 {
    match e {
        rstar_storage::StorageError::NotFound(..) => category_result::PARENT,
        rstar_storage::StorageError::Invalid(msg) if msg == crate::api::CATEGORY_NAME_EMPTY => {
            category_result::EMPTY_NAME
        }
        rstar_storage::StorageError::Invalid(msg) if msg == crate::api::CATEGORY_NAME_DUPLICATE => {
            category_result::DUPLICATE_NAME
        }
        // 非法账单类型等参数问题按父级无效处理，便于 Java 侧统一提示。
        rstar_storage::StorageError::Invalid(_) => category_result::PARENT,
        _ => category_result::STORAGE,
    }
}

/// JNI 导出：悬浮面板内新建一级分类（ADR-0073）。
///
/// 挂在 `QuickEntry` 而非 `RstarAccessibilityService`（后者行数只减不增）。
/// `dbPath` 由 Java 侧传入（面板不是 Android 组件拿不到 Context），Rust 侧复用
/// 主应用的新建路径（同名查重、队尾排序），返回新 id 或负的结果码。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_QuickEntry_nativeCreateGroup<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    db_path: JString<'local>,
    book_id: jlong,
    detail_type: jint,
    name: JString<'local>,
) -> jlong {
    let path = jstring_to_string(&mut env, &db_path);
    if path.is_empty() {
        log::error!("面板新建一级分类缺少账本路径");
        return category_result::STORAGE;
    }
    let name = jstring_to_string(&mut env, &name);
    let _gate = match crate::recovery_gate::try_read() {
        Ok(guard) => guard,
        Err(error) => {
            log::warn!(
                "面板新建一级分类被恢复门拒绝 book={book_id}: {}",
                error.message
            );
            return category_result::STORAGE;
        }
    };
    match rstar_storage::open(std::path::Path::new(&path)) {
        Ok(conn) => match crate::api::insert_group_on(&conn, book_id, i64::from(detail_type), name)
        {
            Ok(id) => id,
            Err(e) => {
                log::error!("面板新建一级分类失败 book={book_id} type={detail_type}: {e}");
                category_error_code(&e)
            }
        },
        Err(e) => {
            log::error!("面板新建一级分类打开账本失败: {e}");
            category_result::STORAGE
        }
    }
}

/// JNI 导出：悬浮面板内新建二级分类（ADR-0073）。
///
/// 与 [`Java_com_cxincx_rstar_QuickEntry_nativeCreateGroup`] 同一条路径；返回
/// 新 id 或负的结果码。
#[unsafe(no_mangle)]
pub extern "system" fn Java_com_cxincx_rstar_QuickEntry_nativeCreateCategory<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    db_path: JString<'local>,
    book_id: jlong,
    group_id: jlong,
    name: JString<'local>,
) -> jlong {
    let path = jstring_to_string(&mut env, &db_path);
    if path.is_empty() {
        log::error!("面板新建二级分类缺少账本路径");
        return category_result::STORAGE;
    }
    let name = jstring_to_string(&mut env, &name);
    let _gate = match crate::recovery_gate::try_read() {
        Ok(guard) => guard,
        Err(error) => {
            log::warn!(
                "面板新建二级分类被恢复门拒绝 book={book_id}: {}",
                error.message
            );
            return category_result::STORAGE;
        }
    };
    match rstar_storage::open(std::path::Path::new(&path)) {
        Ok(conn) => match crate::api::insert_category_on(&conn, book_id, group_id, name) {
            Ok(id) => id,
            Err(e) => {
                log::error!("面板新建二级分类失败 book={book_id} group={group_id}: {e}");
                category_error_code(&e)
            }
        },
        Err(e) => {
            log::error!("面板新建二级分类打开账本失败: {e}");
            category_result::STORAGE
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
    let _gate = match crate::recovery_gate::try_read() {
        Ok(guard) => guard,
        Err(error) => {
            log::warn!(
                "悬浮窗丢弃草稿被恢复门拒绝 draft={draft_id}: {}",
                error.message
            );
            return;
        }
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

/// 当前时间（毫秒）：与 JNI 参数 `now_ms`（通知 postTime）区分，命名带 wall_clock。
fn wall_clock_ms() -> i64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}
