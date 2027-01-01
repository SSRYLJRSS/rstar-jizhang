#![allow(clippy::unwrap_used, clippy::expect_used)]
use super::*;
use rstar_autoparse::ocr::{
    ocr_order_id, parse_ocr_candidates_with_diag, OcrCandidates, OcrInput, OcrLine, OcrParseError,
    OcrParsed,
};
use rstar_storage::repo::{BookRepo, DetailRepo};
use rusqlite::OptionalExtension;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

pub(crate) const OFFSET_MS: i64 = 8 * 3_600_000;
pub(crate) const WECHAT: &str = "com.tencent.mm";
pub(crate) const VER: &str = "8.0.50";
static SEQ: AtomicU64 = AtomicU64::new(0);
static TEST_LOCK: Mutex<()> = Mutex::new(());

/// 同一进程内 OCR 页面状态是全局静态，测试必须串行执行。
pub(crate) fn ocr_test_lock() -> std::sync::MutexGuard<'static, ()> {
    TEST_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub(crate) fn unique_token(tag: &str) -> String {
    format!(
        "{tag}-{}-{}",
        std::process::id(),
        SEQ.fetch_add(1, Ordering::Relaxed)
    )
}

pub(crate) fn temp_db(tag: &str) -> PathBuf {
    let path = std::env::temp_dir().join(format!("rstar_ocr_{}_{}.db", tag, unique_token("db")));
    let _ = std::fs::remove_file(&path);
    let conn = rstar_storage::open_new(&path).unwrap();
    rstar_storage::seed::seed_default_data(&conn).unwrap();
    path
}

pub(crate) fn open_conn(path: &Path) -> Connection {
    rstar_storage::open(path).unwrap()
}

pub(crate) fn enable_auto(conn: &Connection, book_id: i64, mode: &str) {
    let cfg = ConfigRepo::new(conn);
    cfg.set(CONFIG_AUTO_ENABLED, "1").unwrap();
    cfg.set(CONFIG_AUTO_MODE, mode).unwrap();
    cfg.set_i64(CONFIG_AUTO_BOOK, book_id).unwrap();
}

pub(crate) fn set_auto_book(conn: &Connection, book_id: i64) {
    ConfigRepo::new(conn)
        .set_i64(CONFIG_AUTO_BOOK, book_id)
        .unwrap();
}

pub(crate) fn set_default_cny_audit(conn: &Connection, audit: i64) {
    conn.execute(
        "UPDATE books SET currency_id = ?1, currency_audit = ?2 WHERE id = ?3",
        rusqlite::params![seed::RMB_ID, audit, seed::DEFAULT_BOOK_ID],
    )
    .unwrap();
}

pub(crate) fn create_currency_book(
    conn: &Connection,
    code: &str,
    audit: i64,
    tag: &str,
) -> (i64, i64) {
    let existing: Option<i64> = conn
        .query_row(
            "SELECT id FROM currencies WHERE code = ?1 LIMIT 1",
            [code],
            |r| r.get(0),
        )
        .optional()
        .unwrap();
    let currency_id = match existing {
        Some(id) => id,
        None => {
            let id: i64 = conn
                .query_row("SELECT COALESCE(MAX(id), 0) + 1 FROM currencies", [], |r| {
                    r.get(0)
                })
                .unwrap();
            conn.execute(
                "INSERT INTO currencies(id, code, name) VALUES (?1, ?2, ?3)",
                rusqlite::params![id, code, code],
            )
            .unwrap();
            id
        }
    };
    let book_id = BookRepo::new(conn)
        .insert(&rstar_storage::repo::Book {
            name: format!("合成账本-{code}-{tag}"),
            currency_id,
            ..Default::default()
        })
        .unwrap();
    conn.execute(
        "UPDATE books SET currency_id = ?1, currency_audit = ?2 WHERE id = ?3",
        rusqlite::params![currency_id, audit, book_id],
    )
    .unwrap();
    (book_id, currency_id)
}

pub(crate) fn line(text: &str, left: i32, top: i32) -> OcrLine {
    line_conf(text, left, top, 980)
}

pub(crate) fn line_conf(text: &str, left: i32, top: i32, conf_permille: i32) -> OcrLine {
    let width = (text.chars().count() as i32 * 20).max(60);
    OcrLine {
        text: text.to_string(),
        left,
        top,
        right: left + width,
        bottom: top + 36,
        conf_permille,
    }
}

pub(crate) fn row_pair(pairs: &[(&str, &str)]) -> Vec<OcrLine> {
    let mut out = Vec::new();
    for (i, (label, value)) in pairs.iter().enumerate() {
        let top = 100 + i as i32 * 60;
        out.push(line(label, 80, top));
        if !value.is_empty() {
            out.push(line(value, 480, top));
        }
    }
    out
}

pub(crate) fn cn_pay_lines(
    amount: &str,
    merchant: &str,
    time: &str,
    order: Option<&str>,
) -> Vec<OcrLine> {
    // 官方 v5 微信 OCR 为无约束组：账单详情通用样式要求「当前状态」与单号标签，
    // 方向由金额符号决定；`US$` 金额改写成带负号的纯数字并在邻行标注币种。
    let mut pairs = vec![("支付成功", "")];
    pairs.push(("当前状态", "支付成功"));
    let cleaned;
    let (amount_text, explicit_usd) = match amount.strip_prefix("US$") {
        Some(rest) => {
            cleaned = format!("-{rest}");
            (cleaned.as_str(), true)
        }
        None => (amount, false),
    };
    pairs.push(("支付金额", amount_text));
    if explicit_usd {
        pairs.push(("币种", "USD"));
    }
    pairs.push(("商户全称", merchant));
    pairs.push(("支付时间", time));
    pairs.push(("交易单号", order.unwrap_or("")));
    row_pair(&pairs)
}

pub(crate) fn en_pay_lines(
    status: &str,
    amount: &str,
    merchant: &str,
    time: &str,
    order: Option<&str>,
) -> Vec<OcrLine> {
    let mut out = vec![
        line(status, 80, 100),
        line("Amount", 80, 160),
        line(amount, 480, 160),
        line("Merchant", 80, 220),
        line(merchant, 480, 220),
        line("Payment Time", 80, 280),
        line(time, 480, 280),
    ];
    if let Some(order) = order {
        out.push(line("Transaction No.", 80, 340));
        out.push(line(order, 480, 340));
    }
    out
}

fn official_v2_packs() -> &'static [rstar_autoparse::V2CompiledPack] {
    static PACKS: OnceLock<Vec<rstar_autoparse::V2CompiledPack>> = OnceLock::new();
    PACKS.get_or_init(|| {
        let raw = include_bytes!("../../../rules-source/official-v2.json");
        let text = std::str::from_utf8(raw).expect("official-v2.json utf8");
        let doc = rstar_autoparse::v1json::parse(text).expect("parse official-v2.json");
        let pack =
            rstar_autoparse::v2compile::compile_v2_pack(&doc).expect("compile official-v2.json");
        assert_eq!(pack.schema, 2, "official-v2.json must compile as schema 2");
        vec![pack]
    })
}

pub(crate) fn parse_page(
    package: &str,
    version: &str,
    lines: &[OcrLine],
) -> Result<OcrParsed, OcrParseError> {
    let input = OcrInput {
        package,
        version: rstar_autoparse::VersionInfo::normalized(Some(version), None),
        lines,
        now_ms: 1_796_000_000_000,
        utc_offset_ms: OFFSET_MS,
        hour: 12,
    };
    let candidates = OcrCandidates {
        subscriptions: official_v2_packs(),
        preferred_pack_id: None,
    };
    parse_ocr_candidates_with_diag(
        &input,
        &candidates,
        &rstar_autoparse::overrides::Overrides::empty(),
    )
    .map(|parsed| parsed.parsed)
}

pub(crate) fn store_parsed(
    db: &Path,
    package: &str,
    lines: &[OcrLine],
    parsed: &OcrParsed,
    scan_ms: i64,
    signature: &str,
    lang: Lang,
    diag: &mut Vec<String>,
) -> Result<StoreResult, OcrStoreError> {
    let draft = parsed.outcome.draft.as_ref().unwrap();
    let order = ocr_order_id(lines);
    let mut on_diag = |line: &str| diag.push(line.to_string());
    store_ocr(
        db,
        package,
        signature,
        scan_ms,
        draft,
        parsed.outcome.account_name.as_deref(),
        parsed.outcome.target_account_name.as_deref(),
        parsed.outcome.category_name.as_deref(),
        order.as_deref(),
        &parsed.currency,
        parsed.notes.low_confidence,
        lang,
        &mut on_diag,
    )
}

pub(crate) fn parse_and_store(
    db: &Path,
    package: &str,
    version: &str,
    lines: &[OcrLine],
    scan_ms: i64,
    signature: &str,
    lang: Lang,
    diag: &mut Vec<String>,
) -> Result<Result<StoreResult, OcrStoreError>, OcrParseError> {
    let parsed = parse_page(package, version, lines)?;
    Ok(store_parsed(
        db, package, lines, &parsed, scan_ms, signature, lang, diag,
    ))
}

pub(crate) fn store_page_code(
    db: &Path,
    package: &str,
    version: &str,
    lines: &[OcrLine],
    scan_ms: i64,
    signature: &str,
    lang: Lang,
    diag: &mut Vec<String>,
) -> i32 {
    match parse_and_store(db, package, version, lines, scan_ms, signature, lang, diag) {
        Err(error) => crate::ocr_result::parse_error_code(&error),
        Ok(Ok(result)) => crate::ocr_result::store_result_code(&result),
        Ok(Err(error)) => crate::ocr_result::store_error_code(&error),
    }
}

pub(crate) fn create_ocr_draft(db: &Path, lines: &[OcrLine], scan_ms: i64, signature: &str) -> i64 {
    let mut diag = Vec::new();
    let parsed = parse_page(WECHAT, VER, lines).unwrap();
    let result = store_parsed(
        db,
        WECHAT,
        lines,
        &parsed,
        scan_ms,
        signature,
        Lang::Zh,
        &mut diag,
    )
    .unwrap();
    match result {
        StoreResult::Drafted { draft_id } => draft_id,
        other => panic!("expected drafted, got {other:?}"),
    }
}

pub(crate) fn config_value(conn: &Connection, key: &str) -> Option<String> {
    ConfigRepo::new(conn).get(key).unwrap()
}

pub(crate) fn config_prefix_count(conn: &Connection, prefix: &str) -> usize {
    ConfigRepo::new(conn).list_prefix(prefix).unwrap().len()
}

pub(crate) fn active_details_count(conn: &Connection) -> i64 {
    conn.query_row("SELECT COUNT(*) FROM details WHERE deleted = 0", [], |r| {
        r.get(0)
    })
    .unwrap()
}

pub(crate) fn details_in_book(conn: &Connection, book_id: i64) -> i64 {
    conn.query_row(
        "SELECT COUNT(*) FROM details WHERE deleted = 0 AND book_id = ?1",
        [book_id],
        |r| r.get(0),
    )
    .unwrap()
}

pub(crate) fn insert_auto_detail(
    conn: &Connection,
    book_id: i64,
    amount_cents: i64,
    import_row_key: Option<&str>,
    now_ms: i64,
) -> i64 {
    DetailRepo::new(conn)
        .insert(&rstar_storage::repo::Detail {
            book_id,
            detail_type: detail_type::EXPENSE,
            from_src: source::AUTO,
            time_ms: now_ms,
            amount_cents,
            currency_id: seed::RMB_ID,
            currency_rate_x1000: 1000,
            last_update_ms: now_ms,
            import_row_key: import_row_key.map(str::to_string),
            ..Default::default()
        })
        .unwrap()
}

pub(crate) fn test_panel_token(seq: u8) -> String {
    format!(
        "{:032x}",
        0x0123456789abcdefu64.wrapping_add(u64::from(seq))
    )
    .chars()
    .take(32)
    .collect()
}

pub(crate) fn temp_panel_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("rstar_ocr_panel_{}", unique_token(tag)));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

pub(crate) fn write_stage_file(files_dir: &Path, token: &str, seq: u32, bytes: &[u8]) {
    let dir = files_dir.join("panel-photo-stage").join(token);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join(format!("{seq}.jpg")), bytes).unwrap();
}
