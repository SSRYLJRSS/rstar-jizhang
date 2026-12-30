//! 规则包 v2（`schema: 2`、`minEngine: 2`）静态校验器与 IR 编译器。
//!
//! 规范唯一事实源：`docs/rules/v2/rule-pack-v2.md`（冻结，含 ADR-0103）。
//! 本模块在完成全部静态校验/类型/DAG/上限/策略检查后，将已校验 JSON 降级为
//! `crate::v2::ir::V2CompiledPack` 可执行 IR（运行期求值归属 V2-2 I2–I5）。

use std::collections::{BTreeMap, BTreeSet};

use crate::catalog::{self, RuleMode};
use crate::rule_common::RuleError;
use crate::v1json::JsonValue;
use crate::v2::ir::*;
use crate::v2schema::*;
use crate::PageKind;

pub use crate::v2::ir::{V2CompiledApp, V2CompiledPack, V2CompiledRule, V2CompiledScene};

#[derive(Debug, Clone, PartialEq, Eq)]
enum DefValueKind {
    String,
    Int,
    StringArray,
    IntArray,
}

struct DefsEnv<'a> {
    tables: BTreeMap<String, &'a JsonValue>,
    values: BTreeMap<String, DefValueKind>,
    value_raw: BTreeMap<String, &'a JsonValue>,
    selectors: BTreeMap<String, &'a JsonValue>,
    templates: BTreeMap<String, String>,
}

impl<'a> DefsEnv<'a> {
    fn empty() -> Self {
        Self {
            tables: BTreeMap::new(),
            values: BTreeMap::new(),
            value_raw: BTreeMap::new(),
            selectors: BTreeMap::new(),
            templates: BTreeMap::new(),
        }
    }
}

struct RuleStats {
    steps: usize,
    branches: usize,
    selectors: usize,
    validate_checks: usize,
    classify_currency_vars: Vec<String>,
}

impl RuleStats {
    fn new() -> Self {
        Self {
            steps: 0,
            branches: 0,
            selectors: 0,
            validate_checks: 0,
            classify_currency_vars: Vec::new(),
        }
    }
}

#[derive(Clone)]
struct VarFrame {
    vars: BTreeMap<String, V2Type>,
}

impl VarFrame {
    fn new() -> Self {
        Self {
            vars: BTreeMap::new(),
        }
    }

    fn get(&self, name: &str) -> Option<V2Type> {
        self.vars.get(name).cloned()
    }

    fn set(&mut self, name: String, ty: V2Type) {
        self.vars.insert(name, ty);
    }

    fn merge_branch_frames(
        then_frame: &VarFrame,
        else_frame: &VarFrame,
        field: &str,
    ) -> Result<VarFrame, RuleError> {
        let mut out = VarFrame::new();
        for (k, v) in &then_frame.vars {
            match else_frame.vars.get(k) {
                Some(ev) => {
                    if v.base != ev.base {
                        return Err(err_at(
                            "invalid_json",
                            field,
                            "branch variable type mismatch on merge",
                        ));
                    }
                    out.vars.insert(
                        k.clone(),
                        V2Type {
                            base: v.base.clone(),
                            nullable: v.nullable || ev.nullable,
                        },
                    );
                }
                None => {
                    out.vars.insert(
                        k.clone(),
                        V2Type {
                            base: v.base.clone(),
                            nullable: true,
                        },
                    );
                }
            }
        }
        for (k, ev) in &else_frame.vars {
            if !then_frame.vars.contains_key(k) {
                out.vars.insert(
                    k.clone(),
                    V2Type {
                        base: ev.base.clone(),
                        nullable: true,
                    },
                );
            }
        }
        Ok(out)
    }
}

/// 校验并编译严格 JSON AST 为 `V2CompiledPack`。
pub fn compile_v2_pack(root: &JsonValue) -> Result<V2CompiledPack, RuleError> {
    check_no_controls(root, "")?;
    let root_entries = require_object(root, "", "root must be object")?;

    // schema 必须先于顶层未知键判定
    let schema_value = root
        .get("schema")
        .ok_or_else(|| err_at("invalid_json", "schema", "missing schema"))?;
    match schema_value.as_i64() {
        Some(2) => {}
        Some(_) => {
            return Err(err_at("unsupported_schema", "schema", "schema must be 2"));
        }
        None => {
            return Err(err_at("invalid_json", "schema", "schema must be integer"));
        }
    }
    check_unknown_keys(root_entries, V2_TOP_KEYS, "")?;

    // id
    let id_str = root
        .get("id")
        .ok_or_else(|| err_at("invalid_json", "id", "missing id"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", "id", "id must be string"))?;
    if !valid_pack_id(id_str) {
        return Err(err_at("invalid_json", "id", "invalid pack id"));
    }

    // name
    let name_value = root
        .get("name")
        .ok_or_else(|| err_at("invalid_json", "name", "missing name"))?;
    let name = check_trimmed_string(name_value, "name", 200)?;

    // version
    let version_value = root
        .get("version")
        .ok_or_else(|| err_at("invalid_json", "version", "missing version"))?;
    let version_i64 = require_i64(version_value, "version")?;
    if !(0..=i64::from(u32::MAX)).contains(&version_i64) {
        return Err(err_at("invalid_json", "version", "version out of range"));
    }
    let version = u32::try_from(version_i64)
        .map_err(|_| err_at("invalid_json", "version", "version out of range"))?;

    // minEngine
    let min_engine_value = root
        .get("minEngine")
        .ok_or_else(|| err_at("min_engine_required", "minEngine", "missing minEngine"))?;
    let min_engine_i64 = require_i64(min_engine_value, "minEngine")?;
    if min_engine_i64 < 0 {
        return Err(err_at(
            "invalid_json",
            "minEngine",
            "minEngine must be non-negative",
        ));
    }
    if min_engine_i64 < i64::from(ENGINE_V2) {
        return Err(err_at(
            "min_engine_required",
            "minEngine",
            "minEngine must be >= 2 for schema 2",
        ));
    }
    if min_engine_i64 > i64::from(ENGINE_V2) {
        return Err(err_at(
            "min_engine_too_new",
            "minEngine",
            "minEngine too new",
        ));
    }
    let min_engine = ENGINE_V2;

    // defs (optional)
    let defs = match root.get("defs") {
        None => DefsEnv::empty(),
        Some(v) => parse_defs(v, "defs")?,
    };

    // apps
    let apps_value = root
        .get("apps")
        .ok_or_else(|| err_at("invalid_json", "apps", "missing apps"))?;
    let apps_arr = apps_value
        .as_array()
        .ok_or_else(|| err_at("invalid_json", "apps", "apps must be array"))?;
    if apps_arr.is_empty() {
        return Err(err_at("invalid_json", "apps", "apps empty"));
    }

    let mut declared_scene_ids: BTreeSet<String> = BTreeSet::new();
    let mut rule_ids: BTreeSet<String> = BTreeSet::new();
    let mut apps = Vec::with_capacity(apps_arr.len());
    let mut total_rules = 0usize;
    for (app_index, app_value) in apps_arr.iter().enumerate() {
        if app_index >= crate::rule_common::MAX_APPS_PER_PACK {
            return Err(err_at(
                "too_many_rules",
                format!("apps[{app_index}]"),
                "too many apps",
            ));
        }
        let app = parse_app(
            app_value,
            app_index,
            id_str,
            &defs,
            &mut declared_scene_ids,
            &mut rule_ids,
            &mut total_rules,
        )?;
        apps.push(app);
    }

    let mut unique_packages: BTreeSet<&str> = BTreeSet::new();
    for app in &apps {
        for spec in &app.package_names {
            unique_packages.insert(spec.as_str());
        }
    }
    if unique_packages.len() > MAX_UNIQUE_PKGS_PER_PACK {
        return Err(err_at(
            "invalid_json",
            "apps",
            "too many unique package specs",
        ));
    }

    // trailing top-level metadata
    if let Some(v) = root.get("updateUrl") {
        check_url_string(v, "updateUrl")?;
    }
    if let Some(v) = root.get("checkUpdateUrl") {
        check_url_string(v, "checkUpdateUrl")?;
    }
    if let Some(v) = root.get("author") {
        check_trimmed_string(v, "author", 100)?;
    }
    if let Some(v) = root.get("supportUri") {
        check_url_string(v, "supportUri")?;
    }

    let compiled_defs = lower_defs(&defs);
    Ok(V2CompiledPack {
        schema: 2,
        id: id_str.to_string(),
        name,
        version,
        min_engine,
        apps,
        defs: compiled_defs,
    })
}

// ---------------------------------------------------------------------------
// defs (规范 §3.6, §6.11)
// ---------------------------------------------------------------------------

fn parse_defs<'a>(value: &'a JsonValue, base: &str) -> Result<DefsEnv<'a>, RuleError> {
    let entries = require_object(value, base, "defs must be object")?;
    check_unknown_keys(entries, V2_DEFS_KEYS, base)?;

    let mut env = DefsEnv::empty();
    let mut total = 0usize;

    if let Some(tables_val) = value.get("tables") {
        let field = format!("{base}.tables");
        let t_entries = require_object(tables_val, &field, "defs.tables must be object")?;
        if t_entries.len() > MAX_DEFS_PER_CATEGORY {
            return Err(err_at("invalid_json", &field, "too many defs.tables"));
        }
        for (k, v) in t_entries {
            let kf = join_path(&field, k);
            if !valid_ident(k) {
                return Err(err_at("invalid_json", &kf, "invalid def table key"));
            }
            total += 1;
            if total > MAX_DEFS_TOTAL {
                return Err(err_at("invalid_json", &kf, "too many total defs"));
            }
            let require_contains = V2_RESERVED_CATEGORY_TABLES.contains(&k.as_str());
            parse_table(v, &kf, require_contains)?;
            env.tables.insert(k.clone(), v);
        }
    }

    if let Some(values_val) = value.get("values") {
        let field = format!("{base}.values");
        let v_entries = require_object(values_val, &field, "defs.values must be object")?;
        if v_entries.len() > MAX_DEFS_PER_CATEGORY {
            return Err(err_at("invalid_json", &field, "too many defs.values"));
        }
        for (k, v) in v_entries {
            let kf = join_path(&field, k);
            if !valid_ident(k) {
                return Err(err_at("invalid_json", &kf, "invalid def value key"));
            }
            total += 1;
            if total > MAX_DEFS_TOTAL {
                return Err(err_at("invalid_json", &kf, "too many total defs"));
            }
            let kind = parse_def_value(v, &kf)?;
            env.values.insert(k.clone(), kind);
            env.value_raw.insert(k.clone(), v);
        }
    }

    if let Some(sel_val) = value.get("selectors") {
        let field = format!("{base}.selectors");
        let s_entries = require_object(sel_val, &field, "defs.selectors must be object")?;
        if s_entries.len() > MAX_DEFS_PER_CATEGORY {
            return Err(err_at("invalid_json", &field, "too many defs.selectors"));
        }
        for (k, v) in s_entries {
            let kf = join_path(&field, k);
            if !valid_ident(k) {
                return Err(err_at("invalid_json", &kf, "invalid def selector key"));
            }
            total += 1;
            if total > MAX_DEFS_TOTAL {
                return Err(err_at("invalid_json", &kf, "too many total defs"));
            }
            env.selectors.insert(k.clone(), v);
        }
        // 第一遍：按文档顺序校验每个 selector 对象结构。
        for (k, v) in s_entries {
            let kf = join_path(&field, k);
            parse_def_selector_shape(v, &kf, &env)?;
        }
        // 第二遍：检查 DAG 环与最大深度 ≤ 8；跨 def 冲突在展开合并后的调用点校验（规范 §6.11 ④）。
        for (k, _) in s_entries {
            let kf = join_path(&field, k);
            let mut visiting = BTreeSet::new();
            check_selector_dag(k, &env, &mut visiting, 0, &kf)?;
        }
    }

    if let Some(tpl_val) = value.get("templates") {
        let field = format!("{base}.templates");
        let tpl_entries = require_object(tpl_val, &field, "defs.templates must be object")?;
        if tpl_entries.len() > MAX_DEFS_PER_CATEGORY {
            return Err(err_at("invalid_json", &field, "too many defs.templates"));
        }
        for (k, v) in tpl_entries {
            let kf = join_path(&field, k);
            if !valid_ident(k) {
                return Err(err_at("invalid_json", &kf, "invalid def template key"));
            }
            total += 1;
            if total > MAX_DEFS_TOTAL {
                return Err(err_at("invalid_json", &kf, "too many total defs"));
            }
            let raw = v
                .as_str()
                .ok_or_else(|| err_at("invalid_json", &kf, "template must be string"))?;
            parse_template(raw, &kf)?;
            env.templates.insert(k.clone(), raw.to_string());
        }
    }

    Ok(env)
}

fn parse_table(value: &JsonValue, base: &str, require_contains: bool) -> Result<(), RuleError> {
    let entries = require_object(value, base, "table must be object")?;
    check_unknown_keys(entries, V2_TABLE_KEYS, base)?;

    let match_field = format!("{base}.match");
    let match_str = value
        .get("match")
        .ok_or_else(|| err_at("invalid_json", &match_field, "missing table match"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", &match_field, "match must be string"))?;
    if !matches!(
        match_str,
        "exact" | "contains" | "prefix" | "suffix" | "token"
    ) {
        return Err(err_at("invalid_json", &match_field, "invalid table match"));
    }
    if require_contains && match_str != "contains" {
        return Err(err_at(
            "invalid_json",
            &match_field,
            "reserved category table must use match=contains",
        ));
    }

    let ci = match value.get("asciiCaseInsensitive") {
        None => false,
        Some(v) => require_bool(v, &format!("{base}.asciiCaseInsensitive"))?,
    };

    let entries_field = format!("{base}.entries");
    let arr = value
        .get("entries")
        .ok_or_else(|| err_at("invalid_json", &entries_field, "missing table entries"))?
        .as_array()
        .ok_or_else(|| err_at("invalid_json", &entries_field, "entries must be array"))?;
    if arr.len() > MAX_TABLE_ENTRIES {
        return Err(err_at(
            "invalid_json",
            &entries_field,
            "too many table entries",
        ));
    }
    let mut seen_exact: BTreeSet<String> = BTreeSet::new();
    for (i, item) in arr.iter().enumerate() {
        let item_field = format!("{entries_field}[{i}]");
        let pair = item
            .as_array()
            .ok_or_else(|| err_at("invalid_json", &item_field, "table entry must be [k, v]"))?;
        if pair.len() != 2 {
            return Err(err_at(
                "invalid_json",
                &item_field,
                "table entry must have length 2",
            ));
        }
        let key_s =
            check_original_string(&pair[0], &format!("{item_field}[0]"), 1, MAX_TABLE_SCALARS)?;
        check_original_string(&pair[1], &format!("{item_field}[1]"), 0, MAX_TABLE_SCALARS)?;
        if match_str == "exact" {
            let norm = if ci { fold_ascii_lower(&key_s) } else { key_s };
            if !seen_exact.insert(norm) {
                return Err(err_at(
                    "invalid_json",
                    format!("{item_field}[0]"),
                    "duplicate exact table key",
                ));
            }
        }
    }

    if let Some(fb) = value.get("fallback") {
        let fb_field = format!("{base}.fallback");
        check_original_string(fb, &fb_field, 1, MAX_TABLE_SCALARS)?;
    }

    Ok(())
}

fn parse_def_value(value: &JsonValue, field: &str) -> Result<DefValueKind, RuleError> {
    if value.as_str().is_some() {
        check_original_string(value, field, 0, 4096)?;
        return Ok(DefValueKind::String);
    }
    if value.as_i64().is_some() {
        return Ok(DefValueKind::Int);
    }
    if let Some(arr) = value.as_array() {
        if arr.len() > 2000 {
            return Err(err_at("invalid_json", field, "def value array too long"));
        }
        if arr.is_empty() {
            return Ok(DefValueKind::StringArray);
        }
        if arr[0].as_str().is_some() {
            for (i, item) in arr.iter().enumerate() {
                check_original_string(item, &format!("{field}[{i}]"), 0, 4096)?;
            }
            return Ok(DefValueKind::StringArray);
        }
        if arr[0].as_i64().is_some() {
            for (i, item) in arr.iter().enumerate() {
                require_i64(item, &format!("{field}[{i}]"))?;
            }
            return Ok(DefValueKind::IntArray);
        }
        return Err(err_at(
            "invalid_json",
            field,
            "def value array must hold strings or integers",
        ));
    }
    Err(err_at(
        "invalid_json",
        field,
        "def value must be string, integer, or homogeneous array",
    ))
}

fn parse_def_selector_shape(
    value: &JsonValue,
    base: &str,
    defs: &DefsEnv<'_>,
) -> Result<(), RuleError> {
    let entries = require_object(value, base, "selector def must be object")?;
    check_unknown_keys(entries, V2_SELECTOR_KEYS, base)?;
    if value.get("where").is_none() && value.get("anchor").is_none() {
        return Err(err_at(
            "invalid_json",
            base,
            "selector def must contain where or anchor",
        ));
    }

    let mut is_ocr_source = false;
    if let Some(src_val) = value.get("source") {
        let src_field = format!("{base}.source");
        let src = src_val
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &src_field, "source must be string"))?;
        match src {
            "a11y.texts" | "a11y.extraActivities" | "notice.texts" | "ocr.rows" => {}
            "ocr.lines" => is_ocr_source = true,
            _ if src.starts_with("value:") => {
                let p = &src["value:".len()..];
                if parse_var_path(p).is_none() {
                    return Err(err_at("invalid_json", &src_field, "invalid value path"));
                }
            }
            _ => {
                return Err(err_at(
                    "invalid_json",
                    &src_field,
                    "selector source must be array source",
                ));
            }
        }
    }

    if let Some(where_val) = value.get("where") {
        let where_field = format!("{base}.where");
        let dummy_frame = VarFrame::new();
        let mut dummy_stats = RuleStats::new();
        parse_select_where(
            where_val,
            &where_field,
            None,
            defs,
            &dummy_frame,
            &mut dummy_stats,
            true,
        )?;
    }

    let mut has_anchor_offset = false;
    if let Some(anchor_val) = value.get("anchor") {
        let anchor_field = format!("{base}.anchor");
        let dummy_frame = VarFrame::new();
        let mut dummy_stats = RuleStats::new();
        has_anchor_offset = parse_anchor(
            anchor_val,
            &anchor_field,
            is_ocr_source,
            &dummy_frame,
            &mut dummy_stats,
            true,
        )?;
    }

    if let Some(off_val) = value.get("offset") {
        let off_field = format!("{base}.offset");
        let n = require_i64(off_val, &off_field)?;
        if !(i64::from(i32::MIN)..=i64::from(i32::MAX)).contains(&n) {
            return Err(err_at(
                "invalid_json",
                &off_field,
                "offset out of i32 range",
            ));
        }
    }

    if let Some(ai_val) = value.get("afterIndex") {
        let ai_field = format!("{base}.afterIndex");
        parse_index_or_var_syntax(ai_val, &ai_field)?;
    }

    if let Some(aim_val) = value.get("afterIndexMissing") {
        let aim_field = format!("{base}.afterIndexMissing");
        let s = aim_val
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &aim_field, "must be string"))?;
        if !matches!(s, "start" | "reject") {
            return Err(err_at(
                "invalid_json",
                &aim_field,
                "invalid afterIndexMissing",
            ));
        }
    }

    let has_take = value.get("take").is_some();
    if let Some(take_val) = value.get("take") {
        let take_field = format!("{base}.take");
        let s = take_val
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &take_field, "take must be string"))?;
        if !matches!(s, "first" | "last" | "all") {
            return Err(err_at("invalid_json", &take_field, "invalid take"));
        }
    }

    if let Some(occ_val) = value.get("occurrence") {
        let occ_field = format!("{base}.occurrence");
        let n = require_i64(occ_val, &occ_field)?;
        if !(1..=MAX_SELECT_OCCURRENCE).contains(&n) {
            return Err(err_at(
                "invalid_json",
                &occ_field,
                "occurrence out of range",
            ));
        }
    }

    if let Some(req_val) = value.get("require") {
        let req_field = format!("{base}.require");
        let s = req_val
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &req_field, "require must be string"))?;
        if !is_valid_select_require(s) {
            return Err(err_at("invalid_json", &req_field, "invalid select require"));
        }
    }

    if let Some(sort_val) = value.get("sort") {
        let sort_field = format!("{base}.sort");
        let s = sort_val
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &sort_field, "sort must be string"))?;
        if !matches!(s, "input" | "ocrRows") {
            return Err(err_at("invalid_json", &sort_field, "invalid sort"));
        }
    }

    parse_on_missing(value.get("onMissing"), &format!("{base}.onMissing"))?;
    // 跨字段互斥检查在全部字段顺序校验完成后执行（规范 §2.5、§3.6）。
    if has_anchor_offset && value.get("offset").is_some() {
        return Err(err_at(
            "invalid_json",
            format!("{base}.offset"),
            "offset conflicts with anchor.offset",
        ));
    }
    if has_take && value.get("occurrence").is_some() {
        return Err(err_at(
            "invalid_json",
            format!("{base}.occurrence"),
            "occurrence conflicts with take",
        ));
    }
    Ok(())
}

fn check_selector_dag(
    key: &str,
    defs: &DefsEnv<'_>,
    visiting: &mut BTreeSet<String>,
    depth: usize,
    field: &str,
) -> Result<(), RuleError> {
    if depth > MAX_DEFS_DAG_DEPTH {
        return Err(err_at(
            "invalid_json",
            field,
            "defs.selectors DAG depth exceeds limit",
        ));
    }
    if !visiting.insert(key.to_string()) {
        return Err(err_at(
            "invalid_json",
            field,
            "defs.selectors cycle detected",
        ));
    }
    if let Some(obj) = defs.selectors.get(key) {
        if let Some(where_val) = obj.get("where") {
            if let Some(next_key) = as_single_key_str(where_val, "def") {
                if !defs.selectors.contains_key(next_key) {
                    return Err(err_at(
                        "invalid_json",
                        format!("{field}.where.def"),
                        "undefined selector def",
                    ));
                }
                check_selector_dag(next_key, defs, visiting, depth + 1, field)?;
            }
        }
    }
    visiting.remove(key);
    Ok(())
}

// ---------------------------------------------------------------------------
// apps / scenes / rules (规范 §3.3, §3.4)
// ---------------------------------------------------------------------------

fn parse_app(
    value: &JsonValue,
    app_index: usize,
    pack_id: &str,
    defs: &DefsEnv<'_>,
    declared_scene_ids: &mut BTreeSet<String>,
    rule_ids: &mut BTreeSet<String>,
    total_rules: &mut usize,
) -> Result<V2CompiledApp, RuleError> {
    let base = format!("apps[{app_index}]");
    let entries = require_object(value, &base, "app must be object")?;
    check_unknown_keys(entries, V2_APP_KEYS, &base)?;

    // packageNames
    let pkg_field = format!("{base}.packageNames");
    let pkg_arr = value
        .get("packageNames")
        .ok_or_else(|| err_at("invalid_json", &pkg_field, "missing packageNames"))?
        .as_array()
        .ok_or_else(|| err_at("invalid_json", &pkg_field, "packageNames must be array"))?;
    if pkg_arr.is_empty() || pkg_arr.len() > 20 {
        return Err(err_at(
            "invalid_json",
            &pkg_field,
            "packageNames length out of range",
        ));
    }
    let mut package_names: Vec<String> = Vec::with_capacity(pkg_arr.len());
    for item in pkg_arr {
        let spec = item
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &pkg_field, "packageNames must be strings"))?;
        if !is_allowed_v2_pkg_spec(spec) {
            return Err(err_at(
                "invalid_json",
                &pkg_field,
                "packageName not allowed",
            ));
        }
        if package_names.iter().any(|p| p == spec) {
            return Err(err_at("invalid_json", &pkg_field, "duplicate package spec"));
        }
        package_names.push(spec.to_string());
    }

    // scenes
    let scenes_field = format!("{base}.scenes");
    let scenes_arr = value
        .get("scenes")
        .ok_or_else(|| err_at("invalid_scene", &scenes_field, "missing scenes"))?
        .as_array()
        .ok_or_else(|| err_at("invalid_scene", &scenes_field, "scenes must be array"))?;
    if scenes_arr.is_empty() || scenes_arr.len() > 100 {
        return Err(err_at(
            "invalid_scene",
            &scenes_field,
            "scenes length out of range",
        ));
    }
    let mut scenes = Vec::with_capacity(scenes_arr.len());
    let mut app_scene_ids: BTreeSet<String> = BTreeSet::new();
    for (si, sv) in scenes_arr.iter().enumerate() {
        let scene = parse_scene(sv, &format!("{scenes_field}[{si}]"), declared_scene_ids)?;
        app_scene_ids.insert(scene.id.clone());
        scenes.push(scene);
    }

    // rules
    let rules_field = format!("{base}.rules");
    let rules_arr = value
        .get("rules")
        .ok_or_else(|| err_at("invalid_json", &rules_field, "missing rules"))?
        .as_array()
        .ok_or_else(|| err_at("invalid_json", &rules_field, "rules must be array"))?;
    if rules_arr.is_empty() {
        return Err(err_at(
            "invalid_json",
            &rules_field,
            "rules must not be empty",
        ));
    }
    let mut rules = Vec::with_capacity(rules_arr.len());
    for (ri, rv) in rules_arr.iter().enumerate() {
        *total_rules += 1;
        let rule_base = format!("{rules_field}[{ri}]");
        if *total_rules > crate::rule_common::MAX_RULES_PER_PACK {
            return Err(err_at("too_many_rules", &rule_base, "too many rules"));
        }
        let rule = parse_rule(
            rv,
            &rule_base,
            pack_id,
            &package_names,
            &app_scene_ids,
            defs,
            rule_ids,
        )?;
        rules.push(rule);
    }

    let mut declared_modes: Vec<RuleMode> = Vec::new();
    for rule in &rules {
        if !declared_modes.contains(&rule.mode) {
            declared_modes.push(rule.mode);
        }
    }
    for spec in &package_names {
        for mode in &declared_modes {
            if !is_allowed_v2_pkg_spec_for_mode(spec, *mode) {
                return Err(err_at(
                    "invalid_json",
                    &pkg_field,
                    "packageName not allowed for mode",
                ));
            }
        }
    }

    let name = optional_trimmed(value.get("name"), &format!("{base}.name"), 200)?;

    // 仅保留被至少一条规则引用的声明场景。
    let referenced: BTreeSet<&str> = rules.iter().map(|r| r.scene.as_str()).collect();
    let scenes = scenes
        .into_iter()
        .filter(|s| referenced.contains(s.id.as_str()))
        .collect();

    Ok(V2CompiledApp {
        package_names,
        name,
        scenes,
        rules,
    })
}

fn parse_scene(
    value: &JsonValue,
    base: &str,
    declared_scene_ids: &mut BTreeSet<String>,
) -> Result<V2CompiledScene, RuleError> {
    let entries = require_object(value, base, "scene must be object")
        .map_err(|_| err_at("invalid_scene", base, "scene must be object"))?;
    check_unknown_keys(entries, V2_SCENE_KEYS, base)?;

    let id_field = format!("{base}.id");
    let id = value
        .get("id")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| err_at("invalid_scene", &id_field, "scene id missing"))?;
    if !catalog::is_valid_scene_id(id) {
        return Err(err_at("invalid_scene", &id_field, "invalid scene id"));
    }
    if !declared_scene_ids.insert(id.to_string()) {
        return Err(err_at("invalid_scene", &id_field, "duplicate scene id"));
    }

    let name = optional_trimmed(value.get("name"), &format!("{base}.name"), 100)?;
    let name_en = optional_trimmed(value.get("nameEn"), &format!("{base}.nameEn"), 100)?;
    let aliases = parse_aliases(value.get("aliases"), &format!("{base}.aliases"))?;
    Ok(V2CompiledScene {
        id: id.to_string(),
        name,
        name_en,
        aliases,
    })
}

fn parse_aliases(value: Option<&JsonValue>, field: &str) -> Result<Vec<String>, RuleError> {
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    let arr = value
        .as_array()
        .ok_or_else(|| err_at("invalid_scene", field, "aliases must be array"))?;
    if arr.len() > 10 {
        return Err(err_at("invalid_scene", field, "too many aliases"));
    }
    let mut out: Vec<String> = Vec::with_capacity(arr.len());
    for item in arr {
        let raw = item
            .as_str()
            .ok_or_else(|| err_at("invalid_scene", field, "alias must be string"))?;
        if raw.chars().any(is_forbidden_control) {
            return Err(err_at(
                "invalid_json",
                field,
                "string contains control character",
            ));
        }
        let trimmed = ascii_trim(raw);
        let len = trimmed.chars().count();
        if len == 0 || len > 50 {
            return Err(err_at("invalid_scene", field, "alias length out of range"));
        }
        let cleaned = trimmed.to_string();
        if out.contains(&cleaned) {
            return Err(err_at("invalid_scene", field, "duplicate alias"));
        }
        out.push(cleaned);
    }
    Ok(out)
}

fn parse_rule(
    value: &JsonValue,
    base: &str,
    pack_id: &str,
    package_names: &[String],
    app_scene_ids: &BTreeSet<String>,
    defs: &DefsEnv<'_>,
    rule_ids: &mut BTreeSet<String>,
) -> Result<V2CompiledRule, RuleError> {
    let entries = require_object(value, base, "rule must be object")?;
    check_unknown_keys(entries, V2_RULE_KEYS, base)?;

    // id
    let id_field = format!("{base}.id");
    let id = value
        .get("id")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| err_at("invalid_json", &id_field, "invalid rule id"))?;
    if !valid_rule_id(id) {
        return Err(err_at("invalid_json", &id_field, "invalid rule id"));
    }
    if !rule_ids.insert(id.to_string()) {
        return Err(err_at("invalid_json", &id_field, "duplicate rule id"));
    }

    // name
    let name = optional_trimmed(value.get("name"), &format!("{base}.name"), 200)?;

    // mode
    let mode_field = format!("{base}.mode");
    let mode_str = value
        .get("mode")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| err_at("invalid_json", &mode_field, "invalid mode"))?;
    let mode = match mode_str {
        "a11y" => RuleMode::A11y,
        "notice" => RuleMode::Notice,
        "ocr" => RuleMode::Ocr,
        _ => return Err(err_at("invalid_json", &mode_field, "invalid mode")),
    };

    // scene
    let scene_field = format!("{base}.scene");
    let scene = value
        .get("scene")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| err_at("invalid_scene", &scene_field, "rule.scene missing"))?;
    if !catalog::is_valid_scene_id(scene) {
        return Err(err_at("invalid_scene", &scene_field, "rule.scene invalid"));
    }
    if !app_scene_ids.contains(scene) {
        return Err(err_at(
            "invalid_scene",
            &scene_field,
            "rule.scene unresolved",
        ));
    }

    // version (optional, not null, not empty)
    let version = match value.get("version") {
        None => crate::rule_common::VersionConstraint::default(),
        Some(v) => parse_version_constraint(v, &format!("{base}.version"))?,
    };

    let mut frame = VarFrame::new();
    let mut stats = RuleStats::new();

    // when (required, may be {})
    let when_field = format!("{base}.when");
    let when_val = value
        .get("when")
        .ok_or_else(|| err_at("invalid_json", &when_field, "missing when"))?;
    parse_when_root(when_val, &when_field, mode, defs, &frame, &mut stats)?;

    // steps (optional)
    if let Some(steps_val) = value.get("steps") {
        parse_steps(
            steps_val,
            &format!("{base}.steps"),
            mode,
            pack_id,
            package_names,
            scene,
            id,
            defs,
            &mut frame,
            &mut stats,
            false,
            0,
        )?;
    }

    // emit (required)
    let emit_field = format!("{base}.emit");
    let emit_val = value
        .get("emit")
        .ok_or_else(|| err_at("invalid_json", &emit_field, "missing emit"))?;
    parse_emit(
        emit_val,
        &emit_field,
        mode,
        pack_id,
        package_names,
        scene,
        id,
        defs,
        &frame,
        &stats,
    )?;

    // examples (optional)
    if let Some(ex) = value.get("examples") {
        parse_examples(ex, &format!("{base}.examples"))?;
    }

    let version_group_id = crate::rule_common::version_constraint_id(&version);
    let ir_when = lower_when(when_val);
    let ir_steps = match value.get("steps") {
        None => Vec::new(),
        Some(steps_val) => lower_steps(steps_val, mode, defs),
    };
    let ir_emit = lower_emit(emit_val, mode);
    let auto_currency_var = if mode == RuleMode::Ocr && emit_val.get("currency").is_none() {
        stats.classify_currency_vars.first().cloned()
    } else {
        None
    };

    Ok(V2CompiledRule {
        id: id.to_string(),
        name,
        mode,
        scene: scene.to_string(),
        version,
        version_group_id,
        when: ir_when,
        steps: ir_steps,
        emit: ir_emit,
        auto_currency_var,
    })
}

fn parse_version_constraint(
    value: &JsonValue,
    base: &str,
) -> Result<crate::rule_common::VersionConstraint, RuleError> {
    let entries = require_object(value, base, "version must be object")?;
    check_unknown_keys(entries, V2_VERSION_KEYS, base)?;
    if entries.is_empty() {
        return Err(err_at("invalid_json", base, "version must not be empty"));
    }
    let mut out = crate::rule_common::VersionConstraint::default();
    if let Some(names_val) = value.get("names") {
        let nb = format!("{base}.names");
        let n_entries = require_object(names_val, &nb, "names must be object")?;
        check_unknown_keys(n_entries, V2_NAMES_KEYS, &nb)?;
        if n_entries.is_empty() {
            return Err(err_at("invalid_json", &nb, "names must not be empty"));
        }
        if let Some(pv) = names_val.get("prefix") {
            out.prefix = Some(check_trimmed_string(pv, &format!("{nb}.prefix"), 64)?);
        }
        if let Some(av) = names_val.get("any") {
            out.names_any = parse_unique_trimmed_strings(av, &format!("{nb}.any"), 1, 50, 64)?;
        }
        if out.prefix.is_none() && out.names_any.is_empty() {
            return Err(err_at(
                "invalid_json",
                &nb,
                "names must declare prefix or any",
            ));
        }
    }
    if let Some(codes_val) = value.get("codes") {
        let cb = format!("{base}.codes");
        let c_entries = require_object(codes_val, &cb, "codes must be object")?;
        check_unknown_keys(c_entries, V2_CODES_KEYS, &cb)?;
        if c_entries.is_empty() {
            return Err(err_at("invalid_json", &cb, "codes must not be empty"));
        }
        if let Some(mv) = codes_val.get("min") {
            out.codes_min = Some(require_nonneg_i64(mv, &format!("{cb}.min"))?);
        }
        if let Some(mv) = codes_val.get("max") {
            out.codes_max = Some(require_nonneg_i64(mv, &format!("{cb}.max"))?);
        }
        if let Some(av) = codes_val.get("any") {
            out.codes_any = parse_unique_i64_array(av, &format!("{cb}.any"), 1, 50, true)?;
        }
        if out.codes_min.is_none() && out.codes_max.is_none() && out.codes_any.is_empty() {
            return Err(err_at(
                "invalid_json",
                &cb,
                "codes must declare min, max or any",
            ));
        }
        if let (Some(min), Some(max)) = (out.codes_min, out.codes_max) {
            if min > max {
                return Err(err_at(
                    "invalid_json",
                    format!("{cb}.max"),
                    "codes min must be <= max",
                ));
            }
        }
    }
    if let Some(ex_val) = value.get("excludeCodes") {
        out.exclude_codes =
            parse_unique_i64_array(ex_val, &format!("{base}.excludeCodes"), 1, 50, true)?;
    }
    if out.is_any() {
        return Err(err_at(
            "invalid_json",
            base,
            "version constraint must be non-empty",
        ));
    }
    Ok(out)
}

fn parse_examples(value: &JsonValue, base: &str) -> Result<(), RuleError> {
    let arr = value
        .as_array()
        .ok_or_else(|| err_at("invalid_json", base, "examples must be array"))?;
    if arr.len() > 5 {
        return Err(err_at("invalid_json", base, "too many examples"));
    }
    for (i, item) in arr.iter().enumerate() {
        let ib = format!("{base}[{i}]");
        let entries = require_object(item, &ib, "example must be object")?;
        check_unknown_keys(entries, V2_EXAMPLE_KEYS, &ib)?;
        if let Some(nv) = item.get("name") {
            check_trimmed_string(nv, &format!("{ib}.name"), 100)?;
        }
        let tf = format!("{ib}.texts");
        let texts = item
            .get("texts")
            .ok_or_else(|| err_at("invalid_json", &tf, "missing example texts"))?
            .as_array()
            .ok_or_else(|| err_at("invalid_json", &tf, "texts must be array"))?;
        if texts.is_empty() || texts.len() > 50 {
            return Err(err_at("invalid_json", &tf, "texts length out of range"));
        }
        for (ti, tv) in texts.iter().enumerate() {
            check_original_string(tv, &format!("{tf}[{ti}]"), 1, 512)?;
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// when (规范 §6.1)
// ---------------------------------------------------------------------------

fn detect_when_signals(value: &JsonValue) -> (bool, bool) {
    let mut has_v1 = false;
    let mut has_v2 = false;
    let Some(entries) = value.as_object() else {
        return (false, false);
    };
    for (k, v) in entries {
        if matches!(
            k.as_str(),
            "activityIds" | "excludeActivityIds" | "pageKind"
        ) {
            has_v1 = true;
        }
        if matches!(k.as_str(), "source" | "op" | "left" | "right" | "not") {
            has_v2 = true;
        }
        if matches!(k.as_str(), "all" | "any" | "none") {
            if let Some(arr) = v.as_array() {
                for item in arr {
                    if let Some(ce) = item.as_object() {
                        if ce.len() == 1 && (ce[0].0 == "text" || ce[0].0 == "pair") {
                            has_v1 = true;
                        } else {
                            let (c1, c2) = detect_when_signals(item);
                            has_v1 |= c1;
                            has_v2 |= c2;
                        }
                    }
                }
            }
        }
    }
    (has_v1, has_v2)
}

fn parse_when_root(
    value: &JsonValue,
    base: &str,
    mode: RuleMode,
    defs: &DefsEnv<'_>,
    frame: &VarFrame,
    stats: &mut RuleStats,
) -> Result<(), RuleError> {
    let entries = require_object(value, base, "when must be object")?;
    if entries.is_empty() {
        return Ok(());
    }
    let (has_v1, has_v2) = detect_when_signals(value);
    if has_v1 && has_v2 {
        // 先检查未知键再报混用错误，保持规范首错顺序。
        for (k, _) in entries {
            if !V2_WHEN_V1_KEYS.contains(&k.as_str())
                && !V2_WHEN_COMBINATOR_KEYS.contains(&k.as_str())
                && !V2_WHEN_ATOMIC_KEYS.contains(&k.as_str())
            {
                return Err(err_at(
                    "unsupported_rule_feature",
                    join_path(base, k),
                    "unknown field",
                ));
            }
        }
        return Err(err_at(
            "invalid_json",
            base,
            "when mixes v1 and v2 condition syntax",
        ));
    }
    if has_v1 {
        return parse_when_v1(value, base, stats);
    }
    parse_when_v2(value, base, Some(mode), defs, frame, stats, 1, false, false)
}

fn parse_when_v1(value: &JsonValue, base: &str, stats: &mut RuleStats) -> Result<(), RuleError> {
    let entries = require_object(value, base, "when must be object")?;
    check_unknown_keys(entries, V2_WHEN_V1_KEYS, base)?;
    for key in ["activityIds", "excludeActivityIds"] {
        if let Some(av) = value.get(key) {
            let field = format!("{base}.{key}");
            let arr = av
                .as_array()
                .ok_or_else(|| err_at("invalid_json", &field, "activityIds must be array"))?;
            if arr.is_empty() || arr.len() > 50 {
                return Err(err_at(
                    "invalid_json",
                    &field,
                    "activityIds length out of range",
                ));
            }
            let mut seen = BTreeSet::new();
            for item in arr {
                let id = check_original_string(item, &field, 1, 256)?;
                if !seen.insert(id) {
                    return Err(err_at("invalid_json", &field, "duplicate activity id"));
                }
            }
        }
    }
    for key in ["all", "any", "none"] {
        if let Some(av) = value.get(key) {
            let field = format!("{base}.{key}");
            let arr = av
                .as_array()
                .ok_or_else(|| err_at("invalid_json", &field, "conditions must be array"))?;
            if arr.is_empty() || arr.len() > 50 {
                return Err(err_at(
                    "invalid_json",
                    &field,
                    "conditions length out of range",
                ));
            }
            for (i, item) in arr.iter().enumerate() {
                parse_condition_v1(item, &format!("{field}[{i}]"), stats)?;
            }
        }
    }
    if let Some(pv) = value.get("pageKind") {
        let field = format!("{base}.pageKind");
        let s = pv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &field, "invalid pageKind"))?;
        if !matches!(
            s,
            "PaySuccess" | "ReceiveSuccess" | "TransferSuccess" | "BillDetail" | "Unknown"
        ) {
            return Err(err_at("invalid_json", &field, "invalid pageKind"));
        }
    }
    Ok(())
}

fn parse_condition_v1(
    value: &JsonValue,
    base: &str,
    stats: &mut RuleStats,
) -> Result<(), RuleError> {
    let entries = require_object(value, base, "condition must be object")?;
    for (k, _) in entries {
        if k != "text" && k != "pair" {
            return Err(err_at(
                "unsupported_rule_feature",
                join_path(base, k),
                "unknown condition field",
            ));
        }
    }
    if entries.len() != 1 {
        return Err(err_at(
            "invalid_json",
            base,
            "condition must have a single key",
        ));
    }
    stats.selectors += 1;
    if stats.selectors > MAX_SELECTORS_PER_RULE {
        return Err(err_at("invalid_json", base, "selector limit exceeded"));
    }
    if let Some(tv) = value.get("text") {
        check_original_string(tv, &format!("{base}.text"), 1, 512)?;
        return Ok(());
    }
    if let Some(pv) = value.get("pair") {
        let pf = format!("{base}.pair");
        let pe = require_object(pv, &pf, "pair must be object")?;
        check_unknown_keys(pe, V2_PAIR_KEYS, &pf)?;
        let lf = format!("{pf}.label");
        let lv = pv
            .get("label")
            .ok_or_else(|| err_at("invalid_json", &lf, "pair.label missing"))?;
        check_trimmed_string(lv, &lf, 200)?;
        if let Some(mv) = pv.get("value") {
            let mf = format!("{pf}.value");
            let s = mv
                .as_str()
                .ok_or_else(|| err_at("invalid_json", &mf, "invalid pair value"))?;
            if !matches!(s, "nextLine" | "sameLine" | "nextText") {
                return Err(err_at("invalid_json", &mf, "invalid pair value"));
            }
        }
        return Ok(());
    }
    Err(err_at(
        "invalid_json",
        base,
        "condition must have text or pair",
    ))
}

fn count_selector(stats: &mut RuleStats, field: &str) -> Result<(), RuleError> {
    stats.selectors += 1;
    if stats.selectors > MAX_SELECTORS_PER_RULE {
        return Err(err_at("invalid_json", field, "selector limit exceeded"));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn parse_when_v2(
    value: &JsonValue,
    base: &str,
    mode: Option<RuleMode>,
    defs: &DefsEnv<'_>,
    frame: &VarFrame,
    stats: &mut RuleStats,
    depth: usize,
    element_only: bool,
    terminal_only: bool,
) -> Result<(), RuleError> {
    let entries = require_object(value, base, "when must be object")?;
    if entries.is_empty() {
        if element_only {
            return Err(err_at(
                "invalid_json",
                base,
                "element condition cannot be empty",
            ));
        }
        return Ok(());
    }

    // 区分组合节点 vs 原子节点
    let has_comb = entries
        .iter()
        .any(|(k, _)| V2_WHEN_COMBINATOR_KEYS.contains(&k.as_str()));
    let has_atomic = entries
        .iter()
        .any(|(k, _)| V2_WHEN_ATOMIC_KEYS.contains(&k.as_str()));

    if has_comb {
        // 先检查未知键
        for (k, _) in entries {
            if !V2_WHEN_COMBINATOR_KEYS.contains(&k.as_str())
                && !V2_WHEN_ATOMIC_KEYS.contains(&k.as_str())
            {
                return Err(err_at(
                    "unsupported_rule_feature",
                    join_path(base, k),
                    "unknown field",
                ));
            }
        }
        if has_atomic {
            return Err(err_at(
                "invalid_json",
                base,
                "cannot mix combinator and atomic keys in when",
            ));
        }
        if depth > MAX_WHEN_DEPTH {
            return Err(err_at("invalid_json", base, "when nesting depth exceeded"));
        }
        if value.get("not").is_some() && entries.len() > 1 {
            return Err(err_at(
                "invalid_json",
                format!("{base}.not"),
                "not cannot coexist with all/any/none",
            ));
        }
        for key in ["all", "any", "none"] {
            if let Some(av) = value.get(key) {
                let field = format!("{base}.{key}");
                let arr = av
                    .as_array()
                    .ok_or_else(|| err_at("invalid_json", &field, "expected array"))?;
                if arr.is_empty() || arr.len() > MAX_WHEN_ARRAY_LEN {
                    return Err(err_at(
                        "invalid_json",
                        &field,
                        "when array length out of range",
                    ));
                }
                for (i, item) in arr.iter().enumerate() {
                    parse_when_v2(
                        item,
                        &format!("{field}[{i}]"),
                        mode,
                        defs,
                        frame,
                        stats,
                        depth + 1,
                        element_only,
                        terminal_only,
                    )?;
                }
            }
        }
        if let Some(nv) = value.get("not") {
            parse_when_v2(
                nv,
                &format!("{base}.not"),
                mode,
                defs,
                frame,
                stats,
                depth + 1,
                element_only,
                terminal_only,
            )?;
        }
        return Ok(());
    }

    parse_when_atomic(
        value,
        base,
        mode,
        defs,
        frame,
        stats,
        element_only,
        terminal_only,
    )
}

#[allow(clippy::too_many_arguments)]
fn parse_when_atomic(
    value: &JsonValue,
    base: &str,
    mode: Option<RuleMode>,
    defs: &DefsEnv<'_>,
    frame: &VarFrame,
    stats: &mut RuleStats,
    element_only: bool,
    terminal_only: bool,
) -> Result<(), RuleError> {
    let entries = require_object(value, base, "condition must be object")?;

    // 先按 op 分支确定允许键，否则用原子键全集扫描未知键。
    let op_str = value.get("op").and_then(JsonValue::as_str);
    let allowed: &[&str] = match op_str {
        Some(
            "exact" | "contains" | "prefix" | "suffix" | "absentExact" | "absentContains"
            | "absentPrefix" | "notPrefix" | "notContains",
        ) => &["source", "op", "text", "asciiCaseInsensitive"],
        Some("token" | "tokenGuarded") => {
            &["source", "op", "text", "asciiCaseInsensitive", "guard"]
        }
        Some("in" | "notIn") => &["source", "op", "values"],
        Some("count") => &["source", "op", "where", "cmp", "value"],
        Some("first") => &["source", "op", "cond"],
        Some("nth") => &["source", "op", "index", "cond"],
        Some("unique") => &["source", "op", "where"],
        Some("intCmp") => &["op", "left", "cmp", "right"],
        Some("valueEq") => &["op", "left", "right"],
        _ => V2_WHEN_ATOMIC_KEYS,
    };
    check_unknown_keys(entries, allowed, base)?;

    if element_only && value.get("source").is_some() {
        return Err(err_at(
            "invalid_json",
            format!("{base}.source"),
            "element-level condition must omit source",
        ));
    }

    let op = op_str.ok_or_else(|| err_at("invalid_json", format!("{base}.op"), "missing op"))?;
    count_selector(stats, base)?;

    if terminal_only {
        if !matches!(
            op,
            "exact"
                | "contains"
                | "prefix"
                | "suffix"
                | "absentExact"
                | "absentContains"
                | "absentPrefix"
                | "token"
                | "tokenGuarded"
        ) {
            return Err(err_at(
                "invalid_json",
                format!("{base}.op"),
                "op not allowed in terminal condition",
            ));
        }
    } else if element_only
        && !matches!(
            op,
            "exact"
                | "contains"
                | "prefix"
                | "suffix"
                | "absentExact"
                | "absentContains"
                | "absentPrefix"
                | "token"
                | "tokenGuarded"
                | "valueEq"
        )
    {
        return Err(err_at(
            "invalid_json",
            format!("{base}.op"),
            "op not allowed in element condition",
        ));
    }

    match op {
        "exact" | "contains" | "prefix" | "suffix" | "absentExact" | "absentContains"
        | "absentPrefix" | "notPrefix" | "notContains" => {
            if let Some(sv) = value.get("source") {
                let ty =
                    parse_source_type(sv, &format!("{base}.source"), mode, defs, frame, false)?;
                if !is_text_or_line_source(&ty) {
                    return Err(err_at(
                        "invalid_json",
                        format!("{base}.source"),
                        "incompatible source type for text predicate",
                    ));
                }
            }
            let tf = format!("{base}.text");
            let tv = value
                .get("text")
                .ok_or_else(|| err_at("invalid_json", &tf, "missing text"))?;
            check_original_string(tv, &tf, 1, 4096)?;
            if let Some(ci) = value.get("asciiCaseInsensitive") {
                require_bool(ci, &format!("{base}.asciiCaseInsensitive"))?;
            }
        }
        "token" | "tokenGuarded" => {
            if let Some(sv) = value.get("source") {
                let ty =
                    parse_source_type(sv, &format!("{base}.source"), mode, defs, frame, false)?;
                if !is_text_or_line_source(&ty) {
                    return Err(err_at(
                        "invalid_json",
                        format!("{base}.source"),
                        "incompatible source type for token predicate",
                    ));
                }
            }
            let tf = format!("{base}.text");
            let tv = value
                .get("text")
                .ok_or_else(|| err_at("invalid_json", &tf, "missing text"))?;
            check_original_string(tv, &tf, 1, 4096)?;
            if let Some(ci) = value.get("asciiCaseInsensitive") {
                require_bool(ci, &format!("{base}.asciiCaseInsensitive"))?;
            }
            if let Some(gv) = value.get("guard") {
                let gf = format!("{base}.guard");
                let gs = gv
                    .as_str()
                    .ok_or_else(|| err_at("invalid_json", &gf, "guard must be string"))?;
                if gs != "ocrNegation" {
                    return Err(err_at("invalid_json", &gf, "invalid guard"));
                }
            }
        }
        "in" | "notIn" => {
            let sf = format!("{base}.source");
            let sv = value
                .get("source")
                .ok_or_else(|| err_at("invalid_json", &sf, "missing source"))?;
            let ty = parse_source_type(sv, &sf, mode, defs, frame, false)?;
            if ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "in/notIn requires string source",
                ));
            }
            let vf = format!("{base}.values");
            let vv = value
                .get("values")
                .ok_or_else(|| err_at("invalid_json", &vf, "missing values"))?;
            parse_in_values(vv, &vf, mode, defs)?;
        }
        "count" => {
            let sf = format!("{base}.source");
            let sv = value
                .get("source")
                .ok_or_else(|| err_at("invalid_json", &sf, "missing source"))?;
            let ty = parse_source_type(sv, &sf, mode, defs, frame, false)?;
            if !ty.is_array() {
                return Err(err_at("invalid_json", &sf, "count requires array source"));
            }
            if let Some(wv) = value.get("where") {
                parse_when_atomic(
                    wv,
                    &format!("{base}.where"),
                    mode,
                    defs,
                    frame,
                    stats,
                    true,
                    false,
                )?;
            }
            parse_cmp(value.get("cmp"), &format!("{base}.cmp"))?;
            let vf = format!("{base}.value");
            let n = require_i64(
                value
                    .get("value")
                    .ok_or_else(|| err_at("invalid_json", &vf, "missing value"))?,
                &vf,
            )?;
            if !(0..=256).contains(&n) {
                return Err(err_at("invalid_json", &vf, "count value out of range"));
            }
        }
        "first" => {
            let sf = format!("{base}.source");
            let sv = value
                .get("source")
                .ok_or_else(|| err_at("invalid_json", &sf, "missing source"))?;
            let ty = parse_source_type(sv, &sf, mode, defs, frame, false)?;
            if !ty.is_array() {
                return Err(err_at("invalid_json", &sf, "first requires array source"));
            }
            let cf = format!("{base}.cond");
            let cv = value
                .get("cond")
                .ok_or_else(|| err_at("invalid_json", &cf, "missing cond"))?;
            parse_when_v2(cv, &cf, mode, defs, frame, stats, 1, true, false)?;
        }
        "nth" => {
            let sf = format!("{base}.source");
            let sv = value
                .get("source")
                .ok_or_else(|| err_at("invalid_json", &sf, "missing source"))?;
            let ty = parse_source_type(sv, &sf, mode, defs, frame, false)?;
            if !ty.is_array() {
                return Err(err_at("invalid_json", &sf, "nth requires array source"));
            }
            let idxf = format!("{base}.index");
            let idx = require_i64(
                value
                    .get("index")
                    .ok_or_else(|| err_at("invalid_json", &idxf, "missing index"))?,
                &idxf,
            )?;
            if !(0..=255).contains(&idx) {
                return Err(err_at("invalid_json", &idxf, "nth index out of range"));
            }
            let cf = format!("{base}.cond");
            let cv = value
                .get("cond")
                .ok_or_else(|| err_at("invalid_json", &cf, "missing cond"))?;
            parse_when_v2(cv, &cf, mode, defs, frame, stats, 1, true, false)?;
        }
        "unique" => {
            let sf = format!("{base}.source");
            let sv = value
                .get("source")
                .ok_or_else(|| err_at("invalid_json", &sf, "missing source"))?;
            let ty = parse_source_type(sv, &sf, mode, defs, frame, false)?;
            if !ty.is_array() {
                return Err(err_at("invalid_json", &sf, "unique requires array source"));
            }
            let wf = format!("{base}.where");
            let wv = value
                .get("where")
                .ok_or_else(|| err_at("invalid_json", &wf, "missing where"))?;
            parse_when_atomic(wv, &wf, mode, defs, frame, stats, true, false)?;
        }
        "intCmp" => {
            let lf = format!("{base}.left");
            let lv = value
                .get("left")
                .ok_or_else(|| err_at("invalid_json", &lf, "missing left"))?;
            let lt = parse_value_source(lv, &lf, frame)?;
            if !is_int_like(&lt.base) {
                return Err(err_at(
                    "invalid_json",
                    &lf,
                    "intCmp left must be int or amountCents",
                ));
            }
            parse_cmp(value.get("cmp"), &format!("{base}.cmp"))?;
            let rf = format!("{base}.right");
            let rv = value
                .get("right")
                .ok_or_else(|| err_at("invalid_json", &rf, "missing right"))?;
            if rv.as_i64().is_some() {
                // constant ok
            } else {
                let rt = parse_value_source(rv, &rf, frame)?;
                if !is_int_like(&rt.base) || rt.base != lt.base {
                    return Err(err_at(
                        "invalid_json",
                        &rf,
                        "intCmp right must match left type",
                    ));
                }
            }
        }
        "valueEq" => {
            let lf = format!("{base}.left");
            let lv = value
                .get("left")
                .ok_or_else(|| err_at("invalid_json", &lf, "missing left"))?;
            let lt = parse_value_source(lv, &lf, frame)?;
            if lt.base != BaseType::String {
                return Err(err_at("invalid_json", &lf, "valueEq left must be string"));
            }
            let rf = format!("{base}.right");
            let rv = value
                .get("right")
                .ok_or_else(|| err_at("invalid_json", &rf, "missing right"))?;
            let rs = rv
                .as_str()
                .ok_or_else(|| err_at("invalid_json", &rf, "valueEq right must be string"))?;
            if let Some(p) = rs.strip_prefix("value:") {
                let rt = parse_var_path_in_frame(p, &rf, frame)?;
                if rt.base != BaseType::String {
                    return Err(err_at("invalid_json", &rf, "valueEq right must be string"));
                }
            } else {
                check_original_string(rv, &rf, 0, 4096)?;
            }
        }
        _ => {
            return Err(err_at(
                "invalid_json",
                format!("{base}.op"),
                "unknown when op",
            ))
        }
    }
    Ok(())
}

fn parse_cmp(value: Option<&JsonValue>, field: &str) -> Result<(), RuleError> {
    let s = value
        .ok_or_else(|| err_at("invalid_json", field, "missing cmp"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", field, "cmp must be string"))?;
    if !matches!(s, "eq" | "ne" | "lt" | "le" | "gt" | "ge") {
        return Err(err_at("invalid_json", field, "invalid cmp"));
    }
    Ok(())
}

fn is_text_or_line_source(ty: &V2Type) -> bool {
    match &ty.base {
        BaseType::String => true,
        BaseType::Array(inner) => matches!(
            inner.as_ref(),
            BaseType::String | BaseType::Record(RecordKind::OcrLine)
        ),
        _ => false,
    }
}

fn is_int_like(base: &BaseType) -> bool {
    matches!(base, BaseType::Int | BaseType::AmountCents)
}

fn parse_var_path_in_frame(
    path_str: &str,
    field: &str,
    frame: &VarFrame,
) -> Result<V2Type, RuleError> {
    let path = parse_var_path(path_str)
        .ok_or_else(|| err_at("invalid_json", field, "invalid variable path"))?;
    resolve_path_type(&path, &|name| frame.get(name), field)
}

fn parse_value_source(
    value: &JsonValue,
    field: &str,
    frame: &VarFrame,
) -> Result<V2Type, RuleError> {
    let s = value
        .as_str()
        .ok_or_else(|| err_at("invalid_json", field, "source must be string"))?;
    let Some(p) = s.strip_prefix("value:") else {
        return Err(err_at("invalid_json", field, "expected value:<path>"));
    };
    parse_var_path_in_frame(p, field, frame)
}

fn parse_source_type(
    value: &JsonValue,
    field: &str,
    mode: Option<RuleMode>,
    defs: &DefsEnv<'_>,
    frame: &VarFrame,
    allow_literal: bool,
) -> Result<V2Type, RuleError> {
    let s = value
        .as_str()
        .ok_or_else(|| err_at("invalid_json", field, "source must be string"))?;
    match s {
        "a11y.texts" | "notice.texts" => Ok(V2Type::non_null(BaseType::Array(Box::new(
            BaseType::String,
        )))),
        "a11y.extraActivities" => {
            if mode != Some(RuleMode::A11y) {
                return Err(err_at(
                    "invalid_json",
                    field,
                    "a11y.extraActivities is only allowed in a11y mode",
                ));
            }
            Ok(V2Type::non_null(BaseType::Array(Box::new(
                BaseType::String,
            ))))
        }
        "a11y.activity" | "notice.title" | "notice.body" => Ok(V2Type::nullable(BaseType::String)),
        "a11y.package" => Ok(V2Type::non_null(BaseType::String)),
        "ocr.lines" => Ok(V2Type::non_null(BaseType::Array(Box::new(
            BaseType::Record(RecordKind::OcrLine),
        )))),
        "ocr.rows" => Ok(V2Type::non_null(BaseType::Array(Box::new(
            BaseType::Array(Box::new(BaseType::Int)),
        )))),
        "now" | "event.utcOffsetMs" => Ok(V2Type::non_null(BaseType::Int)),
        "event.hour" => Ok(V2Type::nullable(BaseType::Int)),
        "literal" if allow_literal => Ok(V2Type::non_null(BaseType::String)),
        _ if s.starts_with("value:") => parse_var_path_in_frame(&s["value:".len()..], field, frame),
        _ if s.starts_with("defValues:") => {
            let key = &s["defValues:".len()..];
            let kind = defs
                .values
                .get(key)
                .ok_or_else(|| err_at("invalid_json", field, "undefined defs.values key"))?;
            Ok(match kind {
                DefValueKind::String => V2Type::non_null(BaseType::String),
                DefValueKind::Int => V2Type::non_null(BaseType::Int),
                DefValueKind::StringArray => {
                    V2Type::non_null(BaseType::Array(Box::new(BaseType::String)))
                }
                DefValueKind::IntArray => {
                    V2Type::non_null(BaseType::Array(Box::new(BaseType::Int)))
                }
            })
        }
        _ => Err(err_at("invalid_json", field, "invalid source")),
    }
}

fn parse_in_values(
    value: &JsonValue,
    field: &str,
    mode: Option<RuleMode>,
    defs: &DefsEnv<'_>,
) -> Result<(), RuleError> {
    if let Some(entries) = value.as_object() {
        check_unknown_keys(entries, V2_IN_VALUES_OBJECT_KEYS, field)?;
        if entries.len() != 1 {
            return Err(err_at(
                "invalid_json",
                field,
                "values object must have exactly one of valueRef or source",
            ));
        }
        let (k, v) = &entries[0];
        if k == "valueRef" {
            let key = v.as_str().ok_or_else(|| {
                err_at(
                    "invalid_json",
                    format!("{field}.valueRef"),
                    "expected string",
                )
            })?;
            match defs.values.get(key) {
                Some(DefValueKind::StringArray) => return Ok(()),
                _ => {
                    return Err(err_at(
                        "invalid_json",
                        format!("{field}.valueRef"),
                        "valueRef must refer to string array in defs.values",
                    ));
                }
            }
        }
        let sf = format!("{field}.source");
        let src = v
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &sf, "source must be string"))?;
        if src != "a11y.extraActivities" {
            return Err(err_at(
                "invalid_json",
                &sf,
                "in/notIn values.source only supports a11y.extraActivities",
            ));
        }
        if mode != Some(RuleMode::A11y) {
            return Err(err_at(
                "invalid_json",
                &sf,
                "a11y.extraActivities is only allowed in a11y mode",
            ));
        }
        return Ok(());
    }
    parse_string_list_or_ref(value, field, defs, 1, 2000)
}

fn parse_string_list_or_ref(
    value: &JsonValue,
    field: &str,
    defs: &DefsEnv<'_>,
    min_len: usize,
    max_len: usize,
) -> Result<(), RuleError> {
    if let Some(entries) = value.as_object() {
        check_unknown_keys(entries, V2_REF_KEYS_VALUE, field)?;
        let key = entries
            .first()
            .and_then(|(k, v)| if k == "valueRef" { v.as_str() } else { None })
            .ok_or_else(|| err_at("invalid_json", field, "expected valueRef"))?;
        match defs.values.get(key) {
            Some(DefValueKind::StringArray) => return Ok(()),
            _ => {
                return Err(err_at(
                    "invalid_json",
                    format!("{field}.valueRef"),
                    "valueRef must refer to string array in defs.values",
                ));
            }
        }
    }
    let arr = value
        .as_array()
        .ok_or_else(|| err_at("invalid_json", field, "expected string array or valueRef"))?;
    if arr.len() < min_len || arr.len() > max_len {
        return Err(err_at("invalid_json", field, "array length out of range"));
    }
    for (i, item) in arr.iter().enumerate() {
        check_original_string(item, &format!("{field}[{i}]"), 1, 4096)?;
    }
    Ok(())
}

fn parse_index_or_var_syntax(value: &JsonValue, field: &str) -> Result<(), RuleError> {
    if let Some(n) = value.as_i64() {
        if n < 0 {
            return Err(err_at("invalid_json", field, "index must be non-negative"));
        }
        return Ok(());
    }
    if let Some(s) = value.as_str() {
        if let Some(p) = s.strip_prefix("value:") {
            if parse_var_path(p).is_some() {
                return Ok(());
            }
        }
    }
    Err(err_at(
        "invalid_json",
        field,
        "expected non-negative int or value:<intPath>",
    ))
}

fn parse_index_or_var(value: &JsonValue, field: &str, frame: &VarFrame) -> Result<(), RuleError> {
    if let Some(n) = value.as_i64() {
        if n < 0 {
            return Err(err_at("invalid_json", field, "index must be non-negative"));
        }
        return Ok(());
    }
    let ty = parse_value_source(value, field, frame)?;
    if ty.base != BaseType::Int {
        return Err(err_at("invalid_json", field, "expected int variable"));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// steps[] (规范 §6.2 – §6.11)
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn parse_steps(
    value: &JsonValue,
    base: &str,
    mode: RuleMode,
    pack_id: &str,
    package_names: &[String],
    scene: &str,
    rule_id: &str,
    defs: &DefsEnv<'_>,
    frame: &mut VarFrame,
    stats: &mut RuleStats,
    in_branch: bool,
    branch_depth: usize,
) -> Result<(), RuleError> {
    let arr = value
        .as_array()
        .ok_or_else(|| err_at("invalid_json", base, "steps must be array"))?;
    for (i, step) in arr.iter().enumerate() {
        let sb = format!("{base}[{i}]");
        stats.steps += 1;
        if stats.steps > MAX_STEPS_PER_RULE {
            return Err(err_at("invalid_json", &sb, "step limit exceeded"));
        }
        let entries = require_object(step, &sb, "step must be object")?;
        check_unknown_keys(entries, V2_STEP_ALL_KEYS, &sb)?;
        let op_str = step.get("op").and_then(JsonValue::as_str);
        match op_str {
            Some("select") => parse_step_select(step, entries, &sb, mode, defs, frame, stats)?,
            Some("transform") => parse_step_transform(step, entries, &sb, mode, defs, frame)?,
            Some("extract") => parse_step_extract(step, entries, &sb, mode, defs, frame, stats)?,
            Some("map") => parse_step_map(step, entries, &sb, mode, defs, frame)?,
            Some("direction") => parse_step_direction(step, entries, &sb, mode, defs, frame)?,
            Some("time") => parse_step_time(step, entries, &sb, mode, defs, frame)?,
            Some("ocr") => parse_step_ocr(step, entries, &sb, mode, defs, frame, stats)?,
            Some("validate") => parse_step_validate(step, entries, &sb, mode, defs, frame, stats)?,
            Some("branch") => {
                check_unknown_keys(entries, V2_BRANCH_STEP_KEYS, &sb)?;
                stats.branches += 1;
                let next_depth = branch_depth + 1;
                if next_depth > MAX_BRANCH_DEPTH {
                    return Err(err_at("invalid_json", &sb, "branch nesting depth exceeded"));
                }
                if stats.branches > MAX_BRANCH_NODES {
                    return Err(err_at("invalid_json", &sb, "too many branch nodes"));
                }
                let wf = format!("{sb}.when");
                let wv = step
                    .get("when")
                    .ok_or_else(|| err_at("invalid_json", &wf, "missing branch when"))?;
                parse_when_root(wv, &wf, mode, defs, frame, stats)?;

                let tf = format!("{sb}.then");
                let tv = step
                    .get("then")
                    .ok_or_else(|| err_at("invalid_json", &tf, "missing branch then"))?;
                let then_arr = tv
                    .as_array()
                    .ok_or_else(|| err_at("invalid_json", &tf, "branch then must be array"))?;
                if then_arr.is_empty() {
                    return Err(err_at("invalid_json", &tf, "branch then must not be empty"));
                }
                let mut then_frame = frame.clone();
                parse_steps(
                    tv,
                    &tf,
                    mode,
                    pack_id,
                    package_names,
                    scene,
                    rule_id,
                    defs,
                    &mut then_frame,
                    stats,
                    true,
                    next_depth,
                )?;

                let mut else_frame = frame.clone();
                if let Some(ev) = step.get("else") {
                    let ef = format!("{sb}.else");
                    let else_arr = ev
                        .as_array()
                        .ok_or_else(|| err_at("invalid_json", &ef, "branch else must be array"))?;
                    if else_arr.is_empty() {
                        return Err(err_at("invalid_json", &ef, "branch else must not be empty"));
                    }
                    parse_steps(
                        ev,
                        &ef,
                        mode,
                        pack_id,
                        package_names,
                        scene,
                        rule_id,
                        defs,
                        &mut else_frame,
                        stats,
                        true,
                        next_depth,
                    )?;
                }
                *frame = VarFrame::merge_branch_frames(&then_frame, &else_frame, &sb)?;
            }
            Some("emit") => {
                check_unknown_keys(entries, V2_EMIT_STEP_KEYS, &sb)?;
                if !in_branch {
                    return Err(err_at(
                        "invalid_json",
                        format!("{sb}.op"),
                        "emit step only allowed inside branch",
                    ));
                }
                let ef = format!("{sb}.emit");
                let ev = step
                    .get("emit")
                    .ok_or_else(|| err_at("invalid_json", &ef, "missing emit"))?;
                parse_emit(
                    ev,
                    &ef,
                    mode,
                    pack_id,
                    package_names,
                    scene,
                    rule_id,
                    defs,
                    frame,
                    stats,
                )?;
            }
            Some(_) => {
                return Err(err_at(
                    "invalid_json",
                    format!("{sb}.op"),
                    "unknown step op",
                ));
            }
            None => {
                if step.get("op").is_none() {
                    return Err(err_at(
                        "invalid_json",
                        format!("{sb}.op"),
                        "missing step op",
                    ));
                }
                return Err(err_at(
                    "invalid_json",
                    format!("{sb}.op"),
                    "step op must be string",
                ));
            }
        }
    }
    Ok(())
}

fn require_var_name(value: Option<&JsonValue>, field: &str) -> Result<String, RuleError> {
    let s = value
        .ok_or_else(|| err_at("invalid_json", field, "missing variable name"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", field, "variable name must be string"))?;
    if !valid_var_name(s) {
        return Err(err_at(
            "invalid_json",
            field,
            "invalid or reserved variable name",
        ));
    }
    Ok(s.to_string())
}

fn parse_select_where(
    value: &JsonValue,
    field: &str,
    mode: Option<RuleMode>,
    defs: &DefsEnv<'_>,
    frame: &VarFrame,
    stats: &mut RuleStats,
    in_def: bool,
) -> Result<Option<String>, RuleError> {
    let entries = require_object(value, field, "select.where must be object")?;
    if entries.len() == 1 && entries[0].0 == "def" {
        let key = entries[0]
            .1
            .as_str()
            .ok_or_else(|| err_at("invalid_json", format!("{field}.def"), "def must be string"))?;
        if !defs.selectors.contains_key(key) {
            return Err(err_at(
                "invalid_json",
                format!("{field}.def"),
                "undefined selector def",
            ));
        }
        return Ok(Some(key.to_string()));
    }
    if entries.len() == 1 && entries[0].0 == "kind" {
        let kind = entries[0].1.as_str().ok_or_else(|| {
            err_at(
                "invalid_json",
                format!("{field}.kind"),
                "kind must be string",
            )
        })?;
        if !matches!(kind, "dotTwo" | "bareCents" | "unionpayMixedNode") {
            return Err(err_at(
                "invalid_json",
                format!("{field}.kind"),
                "unknown select.where kind",
            ));
        }
        if !in_def {
            // matcher itself counts under the owning select step
        }
        return Ok(None);
    }
    if in_def {
        // Inside defs.selectors, skip stats limit for element-level predicate shape check
        let mut local = RuleStats::new();
        parse_when_atomic(value, field, mode, defs, frame, &mut local, true, false)?;
    } else {
        parse_when_atomic(value, field, mode, defs, frame, stats, true, false)?;
    }
    Ok(None)
}

fn parse_anchor(
    value: &JsonValue,
    field: &str,
    is_ocr: bool,
    frame: &VarFrame,
    stats: &mut RuleStats,
    in_def: bool,
) -> Result<bool, RuleError> {
    let entries = require_object(value, field, "anchor must be object")?;
    if value.get("at").is_some() {
        check_unknown_keys(entries, V2_ANCHOR_INDEX_KEYS, field)?;
        let af = format!("{field}.at");
        let av = &entries[0].1;
        if let Some(n) = av.as_i64() {
            if !(0..=MAX_ANCHOR_AT).contains(&n) {
                return Err(err_at("invalid_json", &af, "anchor.at out of range"));
            }
        } else if av.as_str() == Some("last") {
            // ok
        } else if av.as_str().is_some_and(|s| s.starts_with("value:")) {
            if in_def {
                parse_index_or_var_syntax(av, &af)?;
            } else {
                let ty = parse_value_source(av, &af, frame)?;
                if ty.base != BaseType::Int {
                    return Err(err_at("invalid_json", &af, "anchor.at must be int"));
                }
            }
        } else {
            return Err(err_at("invalid_json", &af, "invalid anchor.at"));
        }
        return Ok(false);
    }
    if value.get("ocr").is_some() {
        check_unknown_keys(entries, V2_ANCHOR_OCR_KEYS, field)?;
        if !in_def && !is_ocr {
            return Err(err_at(
                "invalid_json",
                format!("{field}.ocr"),
                "ocr anchor only allowed in ocr mode",
            ));
        }
        let of = format!("{field}.ocr");
        let ocr_kind = value
            .get("ocr")
            .and_then(JsonValue::as_str)
            .ok_or_else(|| err_at("invalid_json", &of, "invalid anchor.ocr"))?;
        if !matches!(ocr_kind, "sameRowRight" | "nextLineBelow" | "continuation") {
            return Err(err_at("invalid_json", &of, "invalid anchor.ocr"));
        }
        let rf = format!("{field}.ref");
        let rv = value
            .get("ref")
            .ok_or_else(|| err_at("invalid_json", &rf, "missing anchor.ref"))?;
        if in_def {
            parse_index_or_var_syntax(rv, &rf)?;
        } else {
            parse_ocr_ref(rv, &rf, frame)?;
        }
        if let Some(tv) = value.get("terminal") {
            let tf = format!("{field}.terminal");
            if ocr_kind != "continuation" {
                return Err(err_at(
                    "invalid_json",
                    &tf,
                    "terminal only allowed for continuation anchor",
                ));
            }
            let empty = DefsEnv::empty();
            parse_when_v2(
                tv,
                &tf,
                Some(RuleMode::Ocr),
                &empty,
                frame,
                stats,
                1,
                true,
                true,
            )?;
        }
        return Ok(false);
    }
    // label anchor
    check_unknown_keys(entries, V2_ANCHOR_LABEL_KEYS, field)?;
    let lf = format!("{field}.label");
    let lv = value
        .get("label")
        .ok_or_else(|| err_at("invalid_json", &lf, "missing anchor.label"))?;
    check_original_string(lv, &lf, 1, 4096)?;
    let df = format!("{field}.dir");
    let dir = value
        .get("dir")
        .ok_or_else(|| err_at("invalid_json", &df, "missing anchor.dir"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", &df, "anchor.dir must be string"))?;
    if !matches!(dir, "next" | "prev" | "nextNonEmpty") {
        return Err(err_at("invalid_json", &df, "invalid anchor.dir"));
    }
    if let Some(ov) = value.get("offset") {
        let off_f = format!("{field}.offset");
        let n = require_i64(ov, &off_f)?;
        if !(i64::from(i32::MIN)..=i64::from(i32::MAX)).contains(&n) {
            return Err(err_at(
                "invalid_json",
                &off_f,
                "anchor.offset out of i32 range",
            ));
        }
        return Ok(true);
    }
    Ok(false)
}

fn parse_ocr_ref(value: &JsonValue, field: &str, frame: &VarFrame) -> Result<(), RuleError> {
    if let Some(n) = value.as_i64() {
        if n < 0 {
            return Err(err_at("invalid_json", field, "ref must be non-negative"));
        }
        return Ok(());
    }
    let ty = parse_value_source(value, field, frame)?;
    if !matches!(
        ty.base,
        BaseType::Int | BaseType::Record(RecordKind::OcrLine)
    ) {
        return Err(err_at(
            "invalid_json",
            field,
            "ocr ref must be int or ocrLine",
        ));
    }
    Ok(())
}

#[derive(Default)]
struct ExpandedSelector {
    source: Option<String>,
    has_anchor: bool,
    has_anchor_ocr: bool,
    has_anchor_offset: bool,
    has_top_offset: bool,
    take: Option<String>,
    has_occurrence: bool,
    sort: Option<String>,
    after_index_var: Option<String>,
    anchor_ocr_ref_var: Option<String>,
    anchor_at_var: Option<String>,
}

fn expand_selector_def_info(
    def_key: &str,
    defs: &DefsEnv<'_>,
    depth: usize,
    field: &str,
) -> Result<ExpandedSelector, RuleError> {
    if depth > MAX_DEFS_DAG_DEPTH {
        return Err(err_at("invalid_json", field, "selector def depth exceeded"));
    }
    let obj = defs
        .selectors
        .get(def_key)
        .ok_or_else(|| err_at("invalid_json", field, "undefined selector def"))?;
    let mut out = if let Some(w) = obj.get("where") {
        if let Some(next) = as_single_key_str(w, "def") {
            expand_selector_def_info(next, defs, depth + 1, field)?
        } else {
            ExpandedSelector::default()
        }
    } else {
        ExpandedSelector::default()
    };
    if let Some(src) = obj.get("source").and_then(JsonValue::as_str) {
        out.source = Some(src.to_string());
    }
    if let Some(anchor) = obj.get("anchor") {
        out.has_anchor = true;
        out.has_anchor_ocr = anchor.get("ocr").is_some();
        out.has_anchor_offset = anchor.get("offset").is_some();
        out.anchor_ocr_ref_var = if out.has_anchor_ocr {
            anchor
                .get("ref")
                .and_then(JsonValue::as_str)
                .map(str::to_string)
        } else {
            None
        };
        out.anchor_at_var = anchor
            .get("at")
            .and_then(JsonValue::as_str)
            .map(str::to_string);
    }
    if let Some(ai) = obj.get("afterIndex") {
        out.after_index_var = ai.as_str().map(str::to_string);
    }
    if obj.get("offset").is_some() {
        out.has_top_offset = true;
    }
    if let Some(tk) = obj.get("take").and_then(JsonValue::as_str) {
        out.take = Some(tk.to_string());
    }
    if obj.get("occurrence").is_some() {
        out.has_occurrence = true;
    }
    if let Some(s) = obj.get("sort").and_then(JsonValue::as_str) {
        out.sort = Some(s.to_string());
    }
    Ok(out)
}

fn parse_step_select(
    step: &JsonValue,
    entries: &[(String, JsonValue)],
    base: &str,
    mode: RuleMode,
    defs: &DefsEnv<'_>,
    frame: &mut VarFrame,
    stats: &mut RuleStats,
) -> Result<(), RuleError> {
    check_unknown_keys(entries, V2_SELECT_STEP_KEYS, base)?;
    count_selector(stats, base)?;

    let as_name = require_var_name(step.get("as"), &format!("{base}.as"))?;
    let sf = format!("{base}.source");
    // §6.11 ④：若 step 省略 source，先从 where.def 提升合并 source。
    let mut def_exp = ExpandedSelector::default();
    let src_val_owned: Option<JsonValue> = if step.get("source").is_some() {
        None
    } else if let Some(wv) = step.get("where") {
        if let Some(def_key) = as_single_key_str(wv, "def") {
            if defs.selectors.contains_key(def_key) {
                def_exp = expand_selector_def_info(def_key, defs, 0, &format!("{base}.where.def"))?;
                def_exp.source.clone().map(JsonValue::String)
            } else {
                None
            }
        } else {
            None
        }
    } else {
        None
    };
    let sv = step
        .get("source")
        .or(src_val_owned.as_ref())
        .ok_or_else(|| err_at("invalid_json", &sf, "missing select source"))?;
    let src_ty = parse_source_type(sv, &sf, Some(mode), defs, frame, false)?;
    let Some(elem_base) = src_ty.elem_type().cloned() else {
        return Err(err_at("invalid_json", &sf, "select requires array source"));
    };

    if let Some(wv) = step.get("where") {
        if let Some(def_key) = parse_select_where(
            wv,
            &format!("{base}.where"),
            Some(mode),
            defs,
            frame,
            stats,
            false,
        )? {
            def_exp = expand_selector_def_info(&def_key, defs, 0, &format!("{base}.where.def"))?;
        }
    }

    let mut has_anchor = def_exp.has_anchor;
    let has_anchor_ocr = def_exp.has_anchor_ocr;
    let mut has_anchor_offset = def_exp.has_anchor_offset;
    if let Some(av) = step.get("anchor") {
        has_anchor = true;
        has_anchor_offset = parse_anchor(
            av,
            &format!("{base}.anchor"),
            mode == RuleMode::Ocr,
            frame,
            stats,
            false,
        )?;
    } else {
        if has_anchor_ocr {
            if mode != RuleMode::Ocr {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.where.def"),
                    "ocr anchor only allowed in ocr mode",
                ));
            }
            if let Some(ref_str) = def_exp.anchor_ocr_ref_var.as_deref() {
                parse_ocr_ref(
                    &JsonValue::String(ref_str.to_string()),
                    &format!("{base}.anchor.ref"),
                    frame,
                )?;
            }
        }
        if let Some(at_str) = def_exp.anchor_at_var.as_deref() {
            if at_str.starts_with("value:") {
                parse_index_or_var(
                    &JsonValue::String(at_str.to_string()),
                    &format!("{base}.anchor.at"),
                    frame,
                )?;
            }
        }
    }

    if let Some(ov) = step.get("offset") {
        let off_f = format!("{base}.offset");
        let n = require_i64(ov, &off_f)?;
        if !(i64::from(i32::MIN)..=i64::from(i32::MAX)).contains(&n) {
            return Err(err_at("invalid_json", &off_f, "offset out of i32 range"));
        }
    }
    let has_top_offset = step.get("offset").is_some() || def_exp.has_top_offset;

    if let Some(ai) = step.get("afterIndex") {
        parse_index_or_var(ai, &format!("{base}.afterIndex"), frame)?;
    } else if let Some(ai_str) = def_exp.after_index_var.as_deref() {
        parse_index_or_var(
            &JsonValue::String(ai_str.to_string()),
            &format!("{base}.afterIndex"),
            frame,
        )?;
    }

    if let Some(aim) = step.get("afterIndexMissing") {
        let f = format!("{base}.afterIndexMissing");
        let s = aim
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &f, "must be string"))?;
        if !matches!(s, "start" | "reject") {
            return Err(err_at("invalid_json", &f, "invalid afterIndexMissing"));
        }
    }

    let matched_index = match step.get("matchedIndex") {
        None => None,
        Some(v) => Some(require_var_name(Some(v), &format!("{base}.matchedIndex"))?),
    };

    let explicit_take = match step.get("take") {
        None => None,
        Some(tv) => {
            let f = format!("{base}.take");
            let s = tv
                .as_str()
                .ok_or_else(|| err_at("invalid_json", &f, "take must be string"))?;
            if !matches!(s, "first" | "last" | "all") {
                return Err(err_at("invalid_json", &f, "invalid take"));
            }
            Some(s)
        }
    };
    if let Some(occ) = step.get("occurrence") {
        let f = format!("{base}.occurrence");
        let n = require_i64(occ, &f)?;
        if !(1..=MAX_SELECT_OCCURRENCE).contains(&n) {
            return Err(err_at("invalid_json", &f, "occurrence out of range"));
        }
    }
    if let Some(req) = step.get("require") {
        let f = format!("{base}.require");
        let s = req
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &f, "require must be string"))?;
        if !is_valid_select_require(s) {
            return Err(err_at("invalid_json", &f, "invalid select require"));
        }
    }
    let explicit_sort = match step.get("sort") {
        None => None,
        Some(sort) => {
            let f = format!("{base}.sort");
            let s = sort
                .as_str()
                .ok_or_else(|| err_at("invalid_json", &f, "sort must be string"))?;
            if !matches!(s, "input" | "ocrRows") {
                return Err(err_at("invalid_json", &f, "invalid sort"));
            }
            Some(s)
        }
    };

    let on_missing = parse_on_missing(step.get("onMissing"), &format!("{base}.onMissing"))?;
    let required = match step.get("required") {
        None => None,
        Some(v) => Some(require_bool(v, &format!("{base}.required"))?),
    };

    // 跨字段与 def 展开后互斥校验（规范 §6.2、§6.11）；def anchor/afterIndex 已在各自字段位置短路校验。
    if has_anchor_offset && has_top_offset {
        return Err(err_at(
            "invalid_json",
            format!("{base}.offset"),
            "offset conflicts with anchor.offset",
        ));
    }
    let effective_take = explicit_take.or(def_exp.take.as_deref());
    let has_any_take = effective_take.is_some();
    let has_any_occ = step.get("occurrence").is_some() || def_exp.has_occurrence;
    if has_any_take && has_any_occ {
        return Err(err_at(
            "invalid_json",
            format!("{base}.occurrence"),
            "occurrence conflicts with take",
        ));
    }
    if effective_take == Some("all") && matched_index.is_some() {
        return Err(err_at(
            "invalid_json",
            format!("{base}.matchedIndex"),
            "matchedIndex conflicts with take=all",
        ));
    }
    let effective_sort = explicit_sort.or(def_exp.sort.as_deref());
    if effective_sort == Some("ocrRows") && mode != RuleMode::Ocr {
        return Err(err_at(
            "invalid_json",
            format!("{base}.sort"),
            "sort=ocrRows only valid in ocr mode",
        ));
    }
    check_required_on_missing(
        required,
        on_missing.as_deref(),
        &format!("{base}.onMissing"),
    )?;

    let out_ty = if effective_take == Some("all") {
        V2Type::non_null(BaseType::Array(Box::new(elem_base)))
    } else if elem_base == BaseType::Record(RecordKind::OcrLine) && has_anchor {
        if required == Some(true) || on_missing.as_deref() == Some("reject") {
            V2Type::non_null(BaseType::String)
        } else {
            V2Type::nullable(BaseType::String)
        }
    } else if required == Some(true) || on_missing.as_deref() == Some("reject") {
        V2Type::non_null(elem_base)
    } else {
        V2Type::nullable(elem_base)
    };
    frame.set(as_name, out_ty);
    if let Some(mi) = matched_index {
        frame.set(mi, V2Type::nullable(BaseType::Int));
    }
    Ok(())
}

fn parse_step_transform(
    step: &JsonValue,
    entries: &[(String, JsonValue)],
    base: &str,
    mode: RuleMode,
    defs: &DefsEnv<'_>,
    frame: &mut VarFrame,
) -> Result<(), RuleError> {
    check_unknown_keys(entries, V2_TRANSFORM_STEP_KEYS, base)?;
    let as_name = require_var_name(step.get("as"), &format!("{base}.as"))?;
    let sf = format!("{base}.source");
    let sv = step
        .get("source")
        .ok_or_else(|| err_at("invalid_json", &sf, "missing transform source"))?;
    let is_literal = sv.as_str() == Some("literal");
    let mut cur_ty = parse_source_type(sv, &sf, Some(mode), defs, frame, true)?;

    if is_literal {
        let vf = format!("{base}.value");
        let vv = step
            .get("value")
            .ok_or_else(|| err_at("invalid_json", &vf, "missing value for literal source"))?;
        check_original_string(vv, &vf, 0, 4096)?;
        cur_ty = V2Type::non_null(BaseType::String);
    } else if step.get("value").is_some() {
        return Err(err_at(
            "invalid_json",
            format!("{base}.value"),
            "value only allowed when source=literal",
        ));
    }

    let ops_field = format!("{base}.ops");
    let ops = step
        .get("ops")
        .ok_or_else(|| err_at("invalid_json", &ops_field, "missing transform ops"))?
        .as_array()
        .ok_or_else(|| err_at("invalid_json", &ops_field, "ops must be array"))?;
    if ops.is_empty() || ops.len() > MAX_TRANSFORM_OPS {
        return Err(err_at(
            "invalid_json",
            &ops_field,
            "transform ops length out of range",
        ));
    }

    let mut saw_slice_from_node = false;
    for (i, op_val) in ops.iter().enumerate() {
        let ob = format!("{ops_field}[{i}]");
        let oe = require_object(op_val, &ob, "transform op must be object")?;
        check_unknown_keys(oe, V2_TRANSFORM_OP_ALL_KEYS, &ob)?;
        let op_name = op_val.get("op").and_then(JsonValue::as_str);
        match op_name {
            Some("trim" | "trimAscii" | "normalizeWidth" | "asciiLower" | "asciiUpper") => {
                check_unknown_keys(oe, &["op"], &ob)?;
                if cur_ty.base != BaseType::String {
                    return Err(err_at("invalid_json", &ob, "expected string input"));
                }
            }
            Some("stripPrefix" | "stripSuffix") => {
                check_unknown_keys(oe, &["op", "text", "require"], &ob)?;
                if cur_ty.base != BaseType::String {
                    return Err(err_at("invalid_json", &ob, "expected string input"));
                }
                let tf = format!("{ob}.text");
                let tv = op_val
                    .get("text")
                    .ok_or_else(|| err_at("invalid_json", &tf, "missing text"))?;
                check_original_string(tv, &tf, 1, 4096)?;
                if let Some(rv) = op_val.get("require") {
                    require_bool(rv, &format!("{ob}.require"))?;
                }
            }
            Some("removeLiteral" | "truncateBefore") => {
                check_unknown_keys(oe, &["op", "text"], &ob)?;
                if cur_ty.base != BaseType::String {
                    return Err(err_at("invalid_json", &ob, "expected string input"));
                }
                let tf = format!("{ob}.text");
                let tv = op_val
                    .get("text")
                    .ok_or_else(|| err_at("invalid_json", &tf, "missing text"))?;
                check_original_string(tv, &tf, 1, 4096)?;
            }
            Some("removeChars") => {
                check_unknown_keys(oe, &["op", "chars"], &ob)?;
                if cur_ty.base != BaseType::String {
                    return Err(err_at("invalid_json", &ob, "expected string input"));
                }
                let cf = format!("{ob}.chars");
                let cv = op_val
                    .get("chars")
                    .ok_or_else(|| err_at("invalid_json", &cf, "missing chars"))?;
                check_original_string(cv, &cf, 1, 4096)?;
            }
            Some("replace") => {
                check_unknown_keys(oe, &["op", "pairs"], &ob)?;
                if cur_ty.base != BaseType::String {
                    return Err(err_at("invalid_json", &ob, "expected string input"));
                }
                let pf = format!("{ob}.pairs");
                let pv = op_val
                    .get("pairs")
                    .ok_or_else(|| err_at("invalid_json", &pf, "missing pairs"))?;
                if let Some(pe) = pv.as_object() {
                    check_unknown_keys(pe, V2_REF_KEYS_VALUE, &pf)?;
                    let key = pe
                        .first()
                        .and_then(|(k, v)| if k == "valueRef" { v.as_str() } else { None })
                        .ok_or_else(|| err_at("invalid_json", &pf, "expected valueRef"))?;
                    if !defs.values.contains_key(key) {
                        return Err(err_at(
                            "invalid_json",
                            format!("{pf}.valueRef"),
                            "undefined defs.values key",
                        ));
                    }
                } else {
                    let pairs = pv
                        .as_array()
                        .ok_or_else(|| err_at("invalid_json", &pf, "pairs must be array"))?;
                    if pairs.is_empty() || pairs.len() > MAX_REPLACE_PAIRS {
                        return Err(err_at("invalid_json", &pf, "pairs length out of range"));
                    }
                    for (pi, pair_val) in pairs.iter().enumerate() {
                        let pif = format!("{pf}[{pi}]");
                        let pair = pair_val.as_array().ok_or_else(|| {
                            err_at("invalid_json", &pif, "pair must be [from, to]")
                        })?;
                        if pair.len() != 2 {
                            return Err(err_at("invalid_json", &pif, "pair must have length 2"));
                        }
                        check_original_string(&pair[0], &format!("{pif}[0]"), 1, 4096)?;
                        check_original_string(&pair[1], &format!("{pif}[1]"), 0, 4096)?;
                    }
                }
            }
            Some("split") => {
                check_unknown_keys(oe, &["op", "sep", "take", "trim"], &ob)?;
                if cur_ty.base != BaseType::String {
                    return Err(err_at("invalid_json", &ob, "expected string input"));
                }
                let sepf = format!("{ob}.sep");
                let sepv = op_val
                    .get("sep")
                    .ok_or_else(|| err_at("invalid_json", &sepf, "missing sep"))?;
                check_original_string(sepv, &sepf, 1, 4096)?;
                let has_take = if let Some(tkv) = op_val.get("take") {
                    let tf = format!("{ob}.take");
                    if let Some(s) = tkv.as_str() {
                        if !matches!(s, "first" | "last") {
                            return Err(err_at("invalid_json", &tf, "invalid split take"));
                        }
                    } else if let Some(n) = tkv.as_i64() {
                        if n < 0 {
                            return Err(err_at("invalid_json", &tf, "split take must be >= 0"));
                        }
                    } else {
                        return Err(err_at("invalid_json", &tf, "invalid split take"));
                    }
                    true
                } else {
                    false
                };
                parse_trim_mode(op_val.get("trim"), &format!("{ob}.trim"))?;
                cur_ty = if has_take {
                    V2Type::nullable(BaseType::String)
                } else {
                    V2Type::non_null(BaseType::Array(Box::new(BaseType::String)))
                };
            }
            Some("slice") => {
                check_unknown_keys(oe, &["op", "start", "end"], &ob)?;
                if cur_ty.base != BaseType::String {
                    return Err(err_at("invalid_json", &ob, "expected string input"));
                }
                let stf = format!("{ob}.start");
                require_i64(
                    op_val
                        .get("start")
                        .ok_or_else(|| err_at("invalid_json", &stf, "missing start"))?,
                    &stf,
                )?;
                if let Some(ev) = op_val.get("end") {
                    require_i64(ev, &format!("{ob}.end"))?;
                }
            }
            Some("sliceFromNode") => {
                check_unknown_keys(oe, &["op", "titles", "minIndex", "fallback"], &ob)?;
                if cur_ty.base != BaseType::Array(Box::new(BaseType::String)) {
                    return Err(err_at(
                        "invalid_json",
                        &ob,
                        "sliceFromNode requires array<string> input",
                    ));
                }
                let tf = format!("{ob}.titles");
                let tv = op_val
                    .get("titles")
                    .ok_or_else(|| err_at("invalid_json", &tf, "missing titles"))?;
                parse_string_list_or_ref(tv, &tf, defs, 1, 2000)?;
                if let Some(mv) = op_val.get("minIndex") {
                    let mf = format!("{ob}.minIndex");
                    let n = require_i64(mv, &mf)?;
                    if !(0..=255).contains(&n) {
                        return Err(err_at("invalid_json", &mf, "minIndex out of range"));
                    }
                }
                if let Some(fbv) = op_val.get("fallback") {
                    let ff = format!("{ob}.fallback");
                    let s = fbv
                        .as_str()
                        .ok_or_else(|| err_at("invalid_json", &ff, "invalid fallback"))?;
                    if !matches!(s, "all" | "empty") {
                        return Err(err_at("invalid_json", &ff, "invalid fallback"));
                    }
                }
                saw_slice_from_node = true;
            }
            Some("afterAnyKey") => {
                check_unknown_keys(oe, &["op", "keys", "stripColon"], &ob)?;
                if cur_ty.base != BaseType::String {
                    return Err(err_at("invalid_json", &ob, "expected string input"));
                }
                let kf = format!("{ob}.keys");
                let kv = op_val
                    .get("keys")
                    .ok_or_else(|| err_at("invalid_json", &kf, "missing keys"))?;
                parse_string_list_or_ref(kv, &kf, defs, 1, 2000)?;
                if let Some(scv) = op_val.get("stripColon") {
                    require_bool(scv, &format!("{ob}.stripColon"))?;
                }
                cur_ty = V2Type::nullable(BaseType::String);
            }
            Some("join") => {
                check_unknown_keys(oe, &["op", "sep"], &ob)?;
                if cur_ty.base != BaseType::Array(Box::new(BaseType::String)) {
                    return Err(err_at(
                        "invalid_json",
                        &ob,
                        "join requires array<string> input",
                    ));
                }
                let sepf = format!("{ob}.sep");
                let sepv = op_val
                    .get("sep")
                    .ok_or_else(|| err_at("invalid_json", &sepf, "missing sep"))?;
                check_original_string(sepv, &sepf, 0, 4096)?;
                cur_ty = V2Type::non_null(BaseType::String);
            }
            Some("dropTrailing") => {
                check_unknown_keys(oe, &["op", "suffixes"], &ob)?;
                if cur_ty.base != BaseType::String {
                    return Err(err_at("invalid_json", &ob, "expected string input"));
                }
                let sf2 = format!("{ob}.suffixes");
                let sv2 = op_val
                    .get("suffixes")
                    .ok_or_else(|| err_at("invalid_json", &sf2, "missing suffixes"))?;
                parse_string_list_or_ref(sv2, &sf2, defs, 1, 2000)?;
            }
            Some(_) | None => {
                return Err(err_at(
                    "invalid_json",
                    format!("{ob}.op"),
                    "invalid or missing transform op",
                ));
            }
        }
    }

    let matched_index = match step.get("matchedIndex") {
        None => None,
        Some(v) => {
            let mf = format!("{base}.matchedIndex");
            if !saw_slice_from_node {
                return Err(err_at(
                    "invalid_json",
                    &mf,
                    "matchedIndex only allowed when ops includes sliceFromNode",
                ));
            }
            Some(require_var_name(Some(v), &mf)?)
        }
    };

    let on_missing = parse_on_missing(step.get("onMissing"), &format!("{base}.onMissing"))?;
    let required = match step.get("required") {
        None => None,
        Some(v) => Some(require_bool(v, &format!("{base}.required"))?),
    };
    check_required_on_missing(
        required,
        on_missing.as_deref(),
        &format!("{base}.onMissing"),
    )?;

    if required == Some(true) || on_missing.as_deref() == Some("reject") {
        cur_ty.nullable = false;
    } else if on_missing.is_some() {
        cur_ty.nullable = true;
    }
    frame.set(as_name, cur_ty);
    if let Some(mi) = matched_index {
        frame.set(mi, V2Type::nullable(BaseType::Int));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn parse_step_extract(
    step: &JsonValue,
    entries: &[(String, JsonValue)],
    base: &str,
    mode: RuleMode,
    defs: &DefsEnv<'_>,
    frame: &mut VarFrame,
    stats: &mut RuleStats,
) -> Result<(), RuleError> {
    check_unknown_keys(entries, V2_EXTRACT_STEP_KEYS, base)?;
    let as_name = require_var_name(step.get("as"), &format!("{base}.as"))?;
    let sf = format!("{base}.source");
    let sv = step
        .get("source")
        .ok_or_else(|| err_at("invalid_json", &sf, "missing extract source"))?;
    let src_ty = parse_source_type(sv, &sf, Some(mode), defs, frame, false)?;

    let kf = format!("{base}.kind");
    let kind = step
        .get("kind")
        .ok_or_else(|| err_at("invalid_json", &kf, "missing extract kind"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", &kf, "kind must be string"))?;

    let pf = format!("{base}.params");
    let params = step.get("params");
    let out_base = match kind {
        "int" => {
            if src_ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "int extract requires string source",
                ));
            }
            if let Some(pv) = params {
                let pe = require_object(pv, &pf, "params must be object")?;
                check_unknown_keys(pe, &["min", "max", "excludeMin", "excludeMax"], &pf)?;
                let min_v = pv
                    .get("min")
                    .map(|v| require_i64(v, &format!("{pf}.min")))
                    .transpose()?;
                let max_v = pv
                    .get("max")
                    .map(|v| require_i64(v, &format!("{pf}.max")))
                    .transpose()?;
                if let Some(v) = pv.get("excludeMin") {
                    require_i64(v, &format!("{pf}.excludeMin"))?;
                }
                if let Some(v) = pv.get("excludeMax") {
                    require_i64(v, &format!("{pf}.excludeMax"))?;
                }
                if let (Some(a), Some(b)) = (min_v, max_v) {
                    if a > b {
                        return Err(err_at(
                            "invalid_json",
                            format!("{pf}.max"),
                            "min must be <= max",
                        ));
                    }
                }
            }
            BaseType::Int
        }
        "decimal" | "bareCents" | "toCents" => {
            if src_ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "extract requires string source",
                ));
            }
            check_empty_params(params, &pf)?;
            BaseType::AmountCents
        }
        "digits" => {
            if src_ty.base != BaseType::String {
                return Err(err_at("invalid_json", &sf, "digits requires string source"));
            }
            if let Some(pv) = params {
                let pe = require_object(pv, &pf, "params must be object")?;
                check_unknown_keys(pe, &["minLen", "maxLen"], &pf)?;
                let min_l = pv
                    .get("minLen")
                    .map(|v| require_nonneg_i64(v, &format!("{pf}.minLen")))
                    .transpose()?;
                let max_l = pv
                    .get("maxLen")
                    .map(|v| require_nonneg_i64(v, &format!("{pf}.maxLen")))
                    .transpose()?;
                if let (Some(a), Some(b)) = (min_l, max_l) {
                    if a > b {
                        return Err(err_at(
                            "invalid_json",
                            format!("{pf}.maxLen"),
                            "minLen must be <= maxLen",
                        ));
                    }
                }
            }
            BaseType::String
        }
        "between" => {
            if src_ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "between requires string source",
                ));
            }
            if let Some(pv) = params {
                let pe = require_object(pv, &pf, "params must be object")?;
                check_unknown_keys(pe, &["startsAfter", "endsBefore", "trim"], &pf)?;
                if let Some(v) = pv.get("startsAfter") {
                    check_original_string(v, &format!("{pf}.startsAfter"), 1, 4096)?;
                }
                if let Some(v) = pv.get("endsBefore") {
                    check_original_string(v, &format!("{pf}.endsBefore"), 1, 4096)?;
                }
                parse_trim_mode(pv.get("trim"), &format!("{pf}.trim"))?;
            }
            BaseType::String
        }
        "orderId" | "extractNumber" => {
            if src_ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "extract requires string source",
                ));
            }
            check_empty_params(params, &pf)?;
            BaseType::String
        }
        "ocrOrderId" => {
            if src_ty.base != BaseType::String
                && src_ty.base != BaseType::Array(Box::new(BaseType::Record(RecordKind::OcrLine)))
            {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "ocrOrderId requires string or array<ocrLine>",
                ));
            }
            if let Some(pv) = params {
                let pe = require_object(pv, &pf, "params must be object")?;
                check_unknown_keys(pe, &["labels"], &pf)?;
                if let Some(lv) = pv.get("labels") {
                    parse_string_list_or_ref(lv, &format!("{pf}.labels"), defs, 1, 2000)?;
                }
            }
            BaseType::String
        }
        "ocrContinuation" => {
            if src_ty.base != BaseType::Record(RecordKind::OrderedLines) {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "ocrContinuation requires orderedLines source",
                ));
            }
            let pv = params.ok_or_else(|| err_at("invalid_json", &pf, "missing params"))?;
            let pe = require_object(pv, &pf, "params must be object")?;
            check_unknown_keys(pe, &["ref", "terminal", "maxLines"], &pf)?;
            let rf = format!("{pf}.ref");
            let rv = pv
                .get("ref")
                .ok_or_else(|| err_at("invalid_json", &rf, "missing ref"))?;
            parse_index_or_var(rv, &rf, frame)?;
            if let Some(tv) = pv.get("terminal") {
                parse_when_v2(
                    tv,
                    &format!("{pf}.terminal"),
                    Some(mode),
                    defs,
                    frame,
                    stats,
                    1,
                    true,
                    true,
                )?;
            }
            if let Some(mv) = pv.get("maxLines") {
                let mf = format!("{pf}.maxLines");
                let n = require_i64(mv, &mf)?;
                if !(1..=MAX_CONTINUATION_LINES).contains(&n) {
                    return Err(err_at("invalid_json", &mf, "maxLines must be 1..8"));
                }
            }
            BaseType::String
        }
        "dotTwo" => {
            if src_ty.base != BaseType::String {
                return Err(err_at("invalid_json", &sf, "dotTwo requires string source"));
            }
            if let Some(pv) = params {
                let pe = require_object(pv, &pf, "params must be object")?;
                check_unknown_keys(pe, &["signed"], &pf)?;
                if let Some(v) = pv.get("signed") {
                    require_bool(v, &format!("{pf}.signed"))?;
                }
            }
            BaseType::AmountCents
        }
        "builtinMoney" => {
            if src_ty.base != BaseType::Array(Box::new(BaseType::String)) {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "builtinMoney requires array<string> source",
                ));
            }
            if let Some(pv) = params {
                let pe = require_object(pv, &pf, "params must be object")?;
                check_unknown_keys(
                    pe,
                    &[
                        "priorityLabels",
                        "amountLabels",
                        "orderHints",
                        "payContext",
                        "maxAbsCents",
                    ],
                    &pf,
                )?;
                for key in ["priorityLabels", "amountLabels", "orderHints", "payContext"] {
                    if let Some(lv) = pv.get(key) {
                        parse_string_list_or_ref(lv, &format!("{pf}.{key}"), defs, 1, 2000)?;
                    }
                }
                if let Some(mv) = pv.get("maxAbsCents") {
                    let mf = format!("{pf}.maxAbsCents");
                    require_i64(mv, &mf)?;
                }
            }
            BaseType::AmountCents
        }
        "notificationAmount" => {
            if src_ty.base != BaseType::Array(Box::new(BaseType::String)) {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "notificationAmount requires array<string> source",
                ));
            }
            check_empty_params(params, &pf)?;
            BaseType::AmountCents
        }
        "ocrSignedAmount" => {
            if src_ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "ocrSignedAmount requires string source",
                ));
            }
            check_empty_params(params, &pf)?;
            BaseType::Record(RecordKind::OcrSignedAmount)
        }
        "standaloneAmount" => {
            if mode != RuleMode::Ocr {
                return Err(err_at(
                    "invalid_json",
                    &kf,
                    "standaloneAmount is only allowed in ocr mode",
                ));
            }
            let src_ok = src_ty.base
                == BaseType::Array(Box::new(BaseType::Record(RecordKind::OcrLine)))
                || src_ty.base == BaseType::Record(RecordKind::OrderedLines);
            if !src_ok {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "standaloneAmount requires ocr.lines or orderedLines source",
                ));
            }
            if let Some(pv) = params {
                let pe = require_object(pv, &pf, "params must be object")?;
                check_unknown_keys(pe, V2_STANDALONE_AMOUNT_PARAM_KEYS, &pf)?;
                if let Some(epv) = pv.get("excludePairs") {
                    parse_ocr_pairs(
                        epv,
                        &format!("{pf}.excludePairs"),
                        frame,
                        Some(MAX_STANDALONE_EXCLUDE_PAIRS),
                    )?;
                }
                if let Some(cav) = pv.get("contextAnchors") {
                    parse_standalone_context_anchors(cav, &format!("{pf}.contextAnchors"), defs)?;
                }
            }
            BaseType::Record(RecordKind::OcrSignedAmount)
        }
        "groupTotal" => {
            if src_ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "groupTotal requires string source",
                ));
            }
            let pv = params.ok_or_else(|| err_at("invalid_json", &pf, "missing params"))?;
            let pe = require_object(pv, &pf, "params must be object")?;
            check_unknown_keys(pe, &["marker"], &pf)?;
            let mf = format!("{pf}.marker");
            let mv = pv
                .get("marker")
                .ok_or_else(|| err_at("invalid_json", &mf, "missing marker"))?;
            check_original_string(mv, &mf, 1, 4096)?;
            BaseType::Record(RecordKind::GroupTotal)
        }
        "merchantGuess" => {
            if src_ty.base != BaseType::Array(Box::new(BaseType::String)) {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "merchantGuess requires array<string> source",
                ));
            }
            if let Some(pv) = params {
                let pe = require_object(pv, &pf, "params must be object")?;
                check_unknown_keys(pe, &["accountName"], &pf)?;
                if let Some(av) = pv.get("accountName") {
                    let t = parse_value_source(av, &format!("{pf}.accountName"), frame)?;
                    if t.base != BaseType::String {
                        return Err(err_at(
                            "invalid_json",
                            format!("{pf}.accountName"),
                            "accountName must be string",
                        ));
                    }
                }
            }
            BaseType::String
        }
        "packetSender" => {
            if src_ty.base != BaseType::Array(Box::new(BaseType::String)) {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "packetSender requires array<string> source",
                ));
            }
            check_empty_params(params, &pf)?;
            BaseType::String
        }
        "unionpaySplitNode" => {
            if src_ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "unionpaySplitNode requires string source",
                ));
            }
            if let Some(pv) = params {
                let pe = require_object(pv, &pf, "params must be object")?;
                check_unknown_keys(pe, &["state"], &pf)?;
                if let Some(stv) = pv.get("state") {
                    let t = parse_value_source(stv, &format!("{pf}.state"), frame)?;
                    if t.base != BaseType::Record(RecordKind::UnionpayState) {
                        return Err(err_at(
                            "invalid_json",
                            format!("{pf}.state"),
                            "state must be unionpayState record",
                        ));
                    }
                }
            }
            BaseType::Record(RecordKind::UnionpayState)
        }
        "pddSplitPay" => {
            if src_ty.base != BaseType::Array(Box::new(BaseType::String)) {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "pddSplitPay requires array<string> source",
                ));
            }
            let pv = params.ok_or_else(|| err_at("invalid_json", &pf, "missing params"))?;
            let pe = require_object(pv, &pf, "params must be object")?;
            check_unknown_keys(pe, &["labelIndex"], &pf)?;
            let lf = format!("{pf}.labelIndex");
            let lv = pv
                .get("labelIndex")
                .ok_or_else(|| err_at("invalid_json", &lf, "missing labelIndex"))?;
            parse_index_or_var(lv, &lf, frame)?;
            BaseType::Record(RecordKind::PddSplitPay)
        }
        "categoryFor" => {
            if src_ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "categoryFor requires string source",
                ));
            }
            let pv = params.ok_or_else(|| err_at("invalid_json", &pf, "missing params"))?;
            let pe = require_object(pv, &pf, "params must be object")?;
            check_unknown_keys(pe, &["kind", "hour", "incoming"], &pf)?;
            let kf2 = format!("{pf}.kind");
            let ks = pv
                .get("kind")
                .ok_or_else(|| err_at("invalid_json", &kf2, "missing categoryFor kind"))?
                .as_str()
                .ok_or_else(|| err_at("invalid_json", &kf2, "kind must be string"))?;
            if !matches!(ks, "expense" | "income" | "transfer" | "borrow") {
                return Err(err_at("invalid_json", &kf2, "invalid categoryFor kind"));
            }
            if let Some(hv) = pv.get("hour") {
                let hf = format!("{pf}.hour");
                let hs = hv
                    .as_str()
                    .ok_or_else(|| err_at("invalid_json", &hf, "hour must be string"))?;
                if hs != "event.hour" {
                    let t = parse_value_source(hv, &hf, frame)?;
                    if t.base != BaseType::Int {
                        return Err(err_at("invalid_json", &hf, "hour must be int"));
                    }
                }
            }
            if let Some(iv) = pv.get("incoming") {
                require_bool(iv, &format!("{pf}.incoming"))?;
            }
            BaseType::String
        }
        _ => return Err(err_at("invalid_json", &kf, "unknown extract kind")),
    };

    if let Some(omv) = step.get("onMultiple") {
        let f = format!("{base}.onMultiple");
        let s = omv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &f, "onMultiple must be string"))?;
        if kind == "standaloneAmount" {
            if s != "reject" {
                return Err(err_at(
                    "invalid_json",
                    &f,
                    "standaloneAmount only allows onMultiple=reject",
                ));
            }
        } else if !matches!(s, "first" | "last" | "allSame" | "reject") {
            return Err(err_at("invalid_json", &f, "invalid onMultiple"));
        }
    }

    let on_missing = parse_on_missing(step.get("onMissing"), &format!("{base}.onMissing"))?;
    let required = match step.get("required") {
        None => None,
        Some(v) => Some(require_bool(v, &format!("{base}.required"))?),
    };
    check_required_on_missing(
        required,
        on_missing.as_deref(),
        &format!("{base}.onMissing"),
    )?;

    let nullable = !(required == Some(true) || on_missing.as_deref() == Some("reject"));
    frame.set(
        as_name,
        V2Type {
            base: out_base,
            nullable,
        },
    );
    Ok(())
}

fn check_empty_params(params: Option<&JsonValue>, field: &str) -> Result<(), RuleError> {
    if let Some(pv) = params {
        let pe = require_object(pv, field, "params must be object")?;
        if !pe.is_empty() {
            return Err(err_at(
                "unsupported_rule_feature",
                join_path(field, &pe[0].0),
                "unexpected param",
            ));
        }
    }
    Ok(())
}

fn parse_step_map(
    step: &JsonValue,
    entries: &[(String, JsonValue)],
    base: &str,
    mode: RuleMode,
    defs: &DefsEnv<'_>,
    frame: &mut VarFrame,
) -> Result<(), RuleError> {
    check_unknown_keys(entries, V2_MAP_STEP_KEYS, base)?;
    let as_name = require_var_name(step.get("as"), &format!("{base}.as"))?;
    let has_table = step.get("table").is_some();
    let has_by_hour = step.get("byHour").is_some();

    let sf = format!("{base}.source");
    let is_literal = step.get("source").and_then(JsonValue::as_str) == Some("literal");
    if has_table && step.get("source").is_none() {
        return Err(err_at(
            "invalid_json",
            &sf,
            "map with table requires source",
        ));
    }
    if let Some(sv) = step.get("source") {
        if is_literal {
            let vf = format!("{base}.value");
            let vv = step
                .get("value")
                .ok_or_else(|| err_at("invalid_json", &vf, "missing value for literal source"))?;
            if has_table {
                check_original_string(vv, &vf, 0, 4096)?;
            } else {
                require_i64(vv, &vf)?;
            }
        } else {
            let ty = parse_source_type(sv, &sf, Some(mode), defs, frame, false)?;
            if has_table {
                if ty.base != BaseType::String {
                    return Err(err_at(
                        "invalid_json",
                        &sf,
                        "map table requires string source",
                    ));
                }
            } else if has_by_hour && ty.base != BaseType::Int {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "map byHour requires int source",
                ));
            }
            if step.get("value").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.value"),
                    "value only allowed when source=literal",
                ));
            }
        }
    } else if step.get("value").is_some() {
        return Err(err_at(
            "invalid_json",
            format!("{base}.value"),
            "value only allowed when source=literal",
        ));
    }

    if let Some(tv) = step.get("table") {
        let tf = format!("{base}.table");
        if let Some(name) = tv.as_str() {
            if !defs.tables.contains_key(name) {
                return Err(err_at("invalid_json", &tf, "undefined defs.tables key"));
            }
        } else {
            parse_table(tv, &tf, false)?;
        }
    }

    if let Some(bhv) = step.get("byHour") {
        let bf = format!("{base}.byHour");
        let arr = bhv
            .as_array()
            .ok_or_else(|| err_at("invalid_json", &bf, "byHour must be array"))?;
        if arr.is_empty() || arr.len() > MAX_BY_HOUR_ENTRIES {
            return Err(err_at("invalid_json", &bf, "byHour length out of range"));
        }
        let mut covered = [false; 24];
        for (i, item) in arr.iter().enumerate() {
            let ib = format!("{bf}[{i}]");
            let ie = require_object(item, &ib, "byHour entry must be object")?;
            check_unknown_keys(ie, V2_BY_HOUR_KEYS, &ib)?;
            let from = require_i64(
                item.get("from")
                    .ok_or_else(|| err_at("invalid_json", format!("{ib}.from"), "missing from"))?,
                &format!("{ib}.from"),
            )?;
            let to = require_i64(
                item.get("to")
                    .ok_or_else(|| err_at("invalid_json", format!("{ib}.to"), "missing to"))?,
                &format!("{ib}.to"),
            )?;
            if !(0..=23).contains(&from) || !(0..=23).contains(&to) || from > to {
                return Err(err_at("invalid_json", &ib, "invalid byHour range"));
            }
            for h in from..=to {
                let idx = h as usize;
                if covered[idx] {
                    return Err(err_at("invalid_json", &ib, "overlapping byHour range"));
                }
                covered[idx] = true;
            }
            let vf = format!("{ib}.value");
            let vv = item
                .get("value")
                .ok_or_else(|| err_at("invalid_json", &vf, "missing value"))?;
            check_original_string(vv, &vf, 0, 4096)?;
        }
    }

    if let Some(bm) = step.get("byHourMode") {
        let f = format!("{base}.byHourMode");
        let s = bm
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &f, "byHourMode must be string"))?;
        if !matches!(s, "fallback" | "override") {
            return Err(err_at("invalid_json", &f, "invalid byHourMode"));
        }
    }

    parse_trim_mode(step.get("trim"), &format!("{base}.trim"))?;
    let on_missing = parse_on_missing(step.get("onMissing"), &format!("{base}.onMissing"))?;
    let required = match step.get("required") {
        None => None,
        Some(v) => Some(require_bool(v, &format!("{base}.required"))?),
    };
    if !has_table && !has_by_hour {
        return Err(err_at("invalid_json", base, "map requires table or byHour"));
    }
    check_required_on_missing(
        required,
        on_missing.as_deref(),
        &format!("{base}.onMissing"),
    )?;

    let nullable = !(required == Some(true) || on_missing.as_deref() == Some("reject"));
    frame.set(
        as_name,
        V2Type {
            base: BaseType::String,
            nullable,
        },
    );
    Ok(())
}

fn parse_step_direction(
    step: &JsonValue,
    entries: &[(String, JsonValue)],
    base: &str,
    mode: RuleMode,
    defs: &DefsEnv<'_>,
    frame: &mut VarFrame,
) -> Result<(), RuleError> {
    check_unknown_keys(entries, V2_DIRECTION_STEP_KEYS, base)?;
    let as_name = require_var_name(step.get("as"), &format!("{base}.as"))?;
    let stf = format!("{base}.strategy");
    let strategy = step
        .get("strategy")
        .ok_or_else(|| err_at("invalid_json", &stf, "missing strategy"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", &stf, "strategy must be string"))?;
    if !matches!(strategy, "sign" | "tokenScan" | "fixed" | "page" | "ocr") {
        return Err(err_at("invalid_json", &stf, "invalid direction strategy"));
    }
    if strategy == "ocr" && mode != RuleMode::Ocr {
        return Err(err_at(
            "invalid_json",
            &stf,
            "ocr strategy only allowed in ocr mode",
        ));
    }

    let forbid_field = |k: &str| -> Result<(), RuleError> {
        if step.get(k).is_some() {
            return Err(err_at(
                "invalid_json",
                format!("{base}.{k}"),
                "field not allowed for strategy",
            ));
        }
        Ok(())
    };

    // 按固定字段顺序逐字段短路校验（target → source → tokens → skipLabels → skipValuesOfLabels → skipNodes → conflict → onMissing → default）。
    if strategy == "fixed" {
        let tf = format!("{base}.target");
        let ts = step
            .get("target")
            .ok_or_else(|| err_at("invalid_json", &tf, "fixed requires target"))?
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &tf, "target must be string"))?;
        if !matches!(ts, "expense" | "income" | "transfer") {
            return Err(err_at("invalid_json", &tf, "invalid target"));
        }
    } else {
        forbid_field("target")?;
    }

    match strategy {
        "sign" => {
            let sf = format!("{base}.source");
            let sv = step
                .get("source")
                .ok_or_else(|| err_at("invalid_json", &sf, "sign requires source"))?;
            let ty = parse_source_type(sv, &sf, Some(mode), defs, frame, false)?;
            if ty.base != BaseType::String {
                return Err(err_at("invalid_json", &sf, "sign requires string source"));
            }
        }
        "tokenScan" => {
            let sf = format!("{base}.source");
            let sv = step
                .get("source")
                .ok_or_else(|| err_at("invalid_json", &sf, "tokenScan requires source"))?;
            let ty = parse_source_type(sv, &sf, Some(mode), defs, frame, false)?;
            if ty.base != BaseType::Array(Box::new(BaseType::String)) {
                return Err(err_at(
                    "invalid_json",
                    &sf,
                    "tokenScan requires array<string> source",
                ));
            }
        }
        "fixed" | "page" => {
            forbid_field("source")?;
        }
        "ocr" => {
            if let Some(sv) = step.get("source") {
                let sf = format!("{base}.source");
                let ty = parse_source_type(sv, &sf, Some(mode), defs, frame, false)?;
                if ty.base != BaseType::String {
                    return Err(err_at(
                        "invalid_json",
                        &sf,
                        "ocr direction source must be string",
                    ));
                }
            }
        }
        _ => {}
    }

    if strategy == "tokenScan" {
        let tkf = format!("{base}.tokens");
        let tkv = step
            .get("tokens")
            .ok_or_else(|| err_at("invalid_json", &tkf, "tokenScan requires tokens"))?;
        let tke = require_object(tkv, &tkf, "tokens must be object")?;
        check_unknown_keys(tke, V2_DIRECTION_TOKENS_KEYS, &tkf)?;
        let mut tokens_non_empty = false;
        for key in V2_DIRECTION_TOKENS_KEYS {
            if let Some(v) = tkv.get(key) {
                let kf = format!("{tkf}.{key}");
                if let Some(name) = v.as_str() {
                    if !defs.tables.contains_key(name) {
                        return Err(err_at("invalid_json", &kf, "undefined defs.tables key"));
                    }
                    tokens_non_empty = true;
                } else {
                    let arr = v.as_array().ok_or_else(|| {
                        err_at("invalid_json", &kf, "expected array or table ref")
                    })?;
                    if arr.len() > MAX_TABLE_ENTRIES {
                        return Err(err_at("invalid_json", &kf, "tokens array too long"));
                    }
                    for (i, item) in arr.iter().enumerate() {
                        check_original_string(item, &format!("{kf}[{i}]"), 1, 4096)?;
                    }
                    if !arr.is_empty() {
                        tokens_non_empty = true;
                    }
                }
            }
        }
        if !tokens_non_empty {
            return Err(err_at(
                "invalid_json",
                &tkf,
                "tokens must declare at least one non-empty direction list",
            ));
        }
    } else {
        forbid_field("tokens")?;
    }

    if strategy == "tokenScan" {
        if let Some(sl) = step.get("skipLabels") {
            parse_string_list_or_ref(
                sl,
                &format!("{base}.skipLabels"),
                defs,
                0,
                MAX_DIRECTION_SKIP_ITEMS,
            )?;
        }
        if let Some(svol) = step.get("skipValuesOfLabels") {
            require_bool(svol, &format!("{base}.skipValuesOfLabels"))?;
        }
        if let Some(sn) = step.get("skipNodes") {
            parse_string_list_or_ref(
                sn,
                &format!("{base}.skipNodes"),
                defs,
                0,
                MAX_DIRECTION_SKIP_ITEMS,
            )?;
        }
        if let Some(cf) = step.get("conflict") {
            let cff = format!("{base}.conflict");
            let s = cf
                .as_str()
                .ok_or_else(|| err_at("invalid_json", &cff, "conflict must be string"))?;
            if !matches!(s, "reject" | "first" | "last") {
                return Err(err_at("invalid_json", &cff, "invalid conflict"));
            }
        }
    } else {
        forbid_field("skipLabels")?;
        forbid_field("skipValuesOfLabels")?;
        forbid_field("skipNodes")?;
        forbid_field("conflict")?;
    }

    let on_missing = match step.get("onMissing") {
        None => None,
        Some(v) => {
            let f = format!("{base}.onMissing");
            let s = v
                .as_str()
                .ok_or_else(|| err_at("invalid_json", &f, "onMissing must be string"))?;
            if !matches!(s, "reject" | "default") {
                return Err(err_at("invalid_json", &f, "invalid direction onMissing"));
            }
            Some(s)
        }
    };
    if let Some(dv) = step.get("default") {
        let f = format!("{base}.default");
        let s = dv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &f, "default must be string"))?;
        if !matches!(s, "expense" | "income" | "transfer") {
            return Err(err_at("invalid_json", &f, "invalid direction default"));
        }
    }
    if on_missing == Some("default") && step.get("default").is_none() {
        return Err(err_at(
            "invalid_json",
            format!("{base}.default"),
            "default required when onMissing=default",
        ));
    }

    frame.set(as_name, V2Type::non_null(BaseType::String));
    Ok(())
}

fn parse_step_time(
    step: &JsonValue,
    entries: &[(String, JsonValue)],
    base: &str,
    mode: RuleMode,
    defs: &DefsEnv<'_>,
    frame: &mut VarFrame,
) -> Result<(), RuleError> {
    check_unknown_keys(entries, V2_TIME_STEP_KEYS, base)?;
    let as_name = require_var_name(step.get("as"), &format!("{base}.as"))?;
    let sf = format!("{base}.source");
    let sv = step
        .get("source")
        .ok_or_else(|| err_at("invalid_json", &sf, "missing time source"))?;
    let ty = parse_source_type(sv, &sf, Some(mode), defs, frame, false)?;
    let src_ok = matches!(ty.base, BaseType::String | BaseType::Int)
        || ty.base == BaseType::Array(Box::new(BaseType::String))
        || ty.base == BaseType::Array(Box::new(BaseType::Record(RecordKind::OcrLine)));
    if !src_ok {
        return Err(err_at("invalid_json", &sf, "incompatible time source type"));
    }

    let kf = format!("{base}.kind");
    let ks = step
        .get("kind")
        .ok_or_else(|| err_at("invalid_json", &kf, "missing time kind"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", &kf, "time kind must be string"))?;
    if !matches!(
        ks,
        "epochMs" | "v1DateTime" | "builtinPage" | "englishOcrTime" | "now"
    ) {
        return Err(err_at("invalid_json", &kf, "invalid time kind"));
    }

    if let Some(lv) = step.get("labels") {
        parse_string_list_or_ref(lv, &format!("{base}.labels"), defs, 1, 2000)?;
    }

    if let Some(fbv) = step.get("fallback") {
        let f = format!("{base}.fallback");
        let s = fbv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &f, "fallback must be string"))?;
        if !matches!(s, "now" | "none" | "reject") {
            return Err(err_at("invalid_json", &f, "invalid time fallback"));
        }
        if mode == RuleMode::Ocr && s != "reject" {
            return Err(err_at(
                "invalid_json",
                &f,
                "ocr time fallback must be reject",
            ));
        }
    }

    if let Some(stv) = step.get("stale") {
        let stf = format!("{base}.stale");
        let ste = require_object(stv, &stf, "stale must be object")?;
        check_unknown_keys(ste, V2_TIME_STALE_KEYS, &stf)?;
        let mf = format!("{stf}.maxAgeMs");
        require_nonneg_i64(
            stv.get("maxAgeMs")
                .ok_or_else(|| err_at("invalid_json", &mf, "missing maxAgeMs"))?,
            &mf,
        )?;
        if let Some(osv) = stv.get("onStale") {
            let osf = format!("{stf}.onStale");
            let s = osv
                .as_str()
                .ok_or_else(|| err_at("invalid_json", &osf, "onStale must be string"))?;
            if !matches!(s, "reject" | "clear") {
                return Err(err_at("invalid_json", &osf, "invalid onStale"));
            }
        }
        if let Some(opv) = stv.get("onlyIfTimePresent") {
            require_bool(opv, &format!("{stf}.onlyIfTimePresent"))?;
        }
    }

    let on_missing = parse_on_missing(step.get("onMissing"), &format!("{base}.onMissing"))?;
    let required = match step.get("required") {
        None => None,
        Some(v) => Some(require_bool(v, &format!("{base}.required"))?),
    };
    check_required_on_missing(
        required,
        on_missing.as_deref(),
        &format!("{base}.onMissing"),
    )?;

    let nullable = !(required == Some(true) || on_missing.as_deref() == Some("reject"));
    frame.set(
        as_name,
        V2Type {
            base: BaseType::Record(RecordKind::TimeValue),
            nullable,
        },
    );
    Ok(())
}

fn parse_step_ocr(
    step: &JsonValue,
    entries: &[(String, JsonValue)],
    base: &str,
    mode: RuleMode,
    defs: &DefsEnv<'_>,
    frame: &mut VarFrame,
    stats: &mut RuleStats,
) -> Result<(), RuleError> {
    check_unknown_keys(entries, V2_OCR_STEP_KEYS, base)?;
    if mode != RuleMode::Ocr {
        return Err(err_at(
            "invalid_json",
            base,
            "ocr step only allowed in ocr mode",
        ));
    }
    let as_name = require_var_name(step.get("as"), &format!("{base}.as"))?;
    let af = format!("{base}.action");
    let action = step
        .get("action")
        .ok_or_else(|| err_at("invalid_json", &af, "missing ocr action"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", &af, "action must be string"))?;

    let out_ty = match action {
        "orderLines" => {
            if step.get("template").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.template"),
                    "template only for classifyCurrency",
                ));
            }
            if step.get("pairs").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.pairs"),
                    "pairs only for classifyCurrency",
                ));
            }
            if step.get("terminal").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.terminal"),
                    "terminal only for continuation",
                ));
            }
            V2Type::non_null(BaseType::Record(RecordKind::OrderedLines))
        }
        "classifyCurrency" => {
            let tf = format!("{base}.template");
            let tv = step.get("template").ok_or_else(|| {
                err_at(
                    "invalid_json",
                    &tf,
                    "classifyCurrency requires explicit template",
                )
            })?;
            match tv {
                JsonValue::Null => {}
                JsonValue::String(s) if is_iso_4217_active(s) => {}
                _ => {
                    return Err(err_at(
                        "invalid_json",
                        &tf,
                        "template must be active ISO-4217 uppercase code or null",
                    ));
                }
            }
            if let Some(lv) = step.get("lines") {
                let lf = format!("{base}.lines");
                let lt = parse_source_type(lv, &lf, Some(mode), defs, frame, false)?;
                if lt.base != BaseType::Array(Box::new(BaseType::Record(RecordKind::OcrLine)))
                    && lt.base != BaseType::Record(RecordKind::OrderedLines)
                {
                    return Err(err_at(
                        "invalid_json",
                        &lf,
                        "lines must be ocr.lines or orderedLines",
                    ));
                }
            }
            if let Some(pv) = step.get("pairs") {
                parse_ocr_pairs(pv, &format!("{base}.pairs"), frame, None)?;
            }
            if step.get("terminal").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.terminal"),
                    "terminal only for continuation",
                ));
            }
            stats.classify_currency_vars.push(as_name.clone());
            V2Type::non_null(BaseType::String)
        }
        "sameRowRight" | "nextLineBelow" => {
            if step.get("template").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.template"),
                    "template only for classifyCurrency",
                ));
            }
            if step.get("pairs").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.pairs"),
                    "pairs only for classifyCurrency",
                ));
            }
            let rf = format!("{base}.ref");
            let rv = step
                .get("ref")
                .ok_or_else(|| err_at("invalid_json", &rf, "missing ref"))?;
            parse_ocr_ref(rv, &rf, frame)?;
            if step.get("terminal").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.terminal"),
                    "terminal only for continuation",
                ));
            }
            V2Type::nullable(BaseType::String)
        }
        "continuation" => {
            if step.get("template").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.template"),
                    "template only for classifyCurrency",
                ));
            }
            if step.get("pairs").is_some() {
                return Err(err_at(
                    "invalid_json",
                    format!("{base}.pairs"),
                    "pairs only for classifyCurrency",
                ));
            }
            let rf = format!("{base}.ref");
            let rv = step
                .get("ref")
                .ok_or_else(|| err_at("invalid_json", &rf, "missing ref"))?;
            parse_ocr_ref(rv, &rf, frame)?;
            if let Some(tv) = step.get("terminal") {
                parse_when_v2(
                    tv,
                    &format!("{base}.terminal"),
                    Some(mode),
                    defs,
                    frame,
                    stats,
                    1,
                    true,
                    true,
                )?;
            }
            V2Type::nullable(BaseType::String)
        }
        _ => return Err(err_at("invalid_json", &af, "invalid ocr action")),
    };

    frame.set(as_name, out_ty);
    Ok(())
}

fn parse_ocr_pairs(
    pv: &JsonValue,
    pf: &str,
    frame: &VarFrame,
    max_items: Option<usize>,
) -> Result<(), RuleError> {
    let arr = pv
        .as_array()
        .ok_or_else(|| err_at("invalid_json", pf, "pairs must be array"))?;
    if let Some(max) = max_items {
        if arr.len() > max {
            return Err(err_at("invalid_json", pf, "too many excludePairs"));
        }
    }
    for (i, item) in arr.iter().enumerate() {
        let ib = format!("{pf}[{i}]");
        let ie = require_object(item, &ib, "ocr pair must be object")?;
        check_unknown_keys(ie, V2_OCR_PAIR_KEYS, &ib)?;
        let ff = format!("{ib}.field");
        let fs = item
            .get("field")
            .ok_or_else(|| err_at("invalid_json", &ff, "missing pair field"))?
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &ff, "field must be string"))?;
        if !matches!(
            fs,
            "amount" | "merchant" | "remark" | "status" | "account" | "time" | "orderId"
        ) {
            return Err(err_at("invalid_json", &ff, "invalid ocr pair field"));
        }
        let llf = format!("{ib}.labelLine");
        let llv = item
            .get("labelLine")
            .ok_or_else(|| err_at("invalid_json", &llf, "missing labelLine"))?;
        parse_index_or_var(llv, &llf, frame)?;
        let vlf = format!("{ib}.valueLines");
        let vlv = item
            .get("valueLines")
            .ok_or_else(|| err_at("invalid_json", &vlf, "missing valueLines"))?;
        if let Some(varr) = vlv.as_array() {
            for (vi, item_i) in varr.iter().enumerate() {
                require_nonneg_i64(item_i, &format!("{vlf}[{vi}]"))?;
            }
        } else {
            let vt = parse_value_source(vlv, &vlf, frame)?;
            if vt.base != BaseType::Int && vt.base != BaseType::Array(Box::new(BaseType::Int)) {
                return Err(err_at(
                    "invalid_json",
                    &vlf,
                    "valueLines must be int array or int/int-array variable",
                ));
            }
        }
    }
    Ok(())
}

fn parse_standalone_context_anchors(
    value: &JsonValue,
    field: &str,
    defs: &DefsEnv<'_>,
) -> Result<(), RuleError> {
    let arr = if let Some(entries) = value.as_object() {
        check_unknown_keys(entries, V2_REF_KEYS_VALUE, field)?;
        let key = entries
            .first()
            .and_then(|(k, v)| if k == "valueRef" { v.as_str() } else { None })
            .ok_or_else(|| {
                err_at(
                    "invalid_json",
                    format!("{field}.valueRef"),
                    "expected valueRef",
                )
            })?;
        if defs.values.get(key) != Some(&DefValueKind::StringArray) {
            return Err(err_at(
                "invalid_json",
                format!("{field}.valueRef"),
                "valueRef must refer to string array in defs.values",
            ));
        }
        defs.value_raw
            .get(key)
            .and_then(|v| v.as_array())
            .ok_or_else(|| {
                err_at(
                    "invalid_json",
                    format!("{field}.valueRef"),
                    "valueRef must refer to string array in defs.values",
                )
            })?
    } else {
        value
            .as_array()
            .ok_or_else(|| err_at("invalid_json", field, "expected string array or valueRef"))?
    };
    if arr.len() > MAX_STANDALONE_CONTEXT_ANCHORS {
        return Err(err_at("invalid_json", field, "too many contextAnchors"));
    }
    for (i, item) in arr.iter().enumerate() {
        check_original_string(
            item,
            &format!("{field}[{i}]"),
            1,
            MAX_STANDALONE_ANCHOR_SCALARS,
        )?;
    }
    Ok(())
}

fn parse_step_validate(
    step: &JsonValue,
    entries: &[(String, JsonValue)],
    base: &str,
    mode: RuleMode,
    defs: &DefsEnv<'_>,
    frame: &VarFrame,
    stats: &mut RuleStats,
) -> Result<(), RuleError> {
    check_unknown_keys(entries, V2_VALIDATE_STEP_KEYS, base)?;
    let cf = format!("{base}.checks");
    let checks = step
        .get("checks")
        .ok_or_else(|| err_at("invalid_json", &cf, "missing validate checks"))?
        .as_array()
        .ok_or_else(|| err_at("invalid_json", &cf, "checks must be array"))?;
    if checks.is_empty() || checks.len() > MAX_VALIDATE_CHECKS {
        return Err(err_at("invalid_json", &cf, "checks length out of range"));
    }
    for (i, chk) in checks.iter().enumerate() {
        let cb = format!("{cf}[{i}]");
        stats.validate_checks += 1;
        if stats.validate_checks > MAX_VALIDATE_CHECKS {
            return Err(err_at(
                "invalid_json",
                &cb,
                "too many validate checks in rule",
            ));
        }
        let ce = require_object(chk, &cb, "check must be object")?;
        check_unknown_keys(ce, V2_VALIDATE_CHECK_ALL_KEYS, &cb)?;
        let kind = chk.get("kind").and_then(JsonValue::as_str);
        match kind {
            Some("required") => {
                check_unknown_keys(ce, &["kind", "ref"], &cb)?;
                let rf = format!("{cb}.ref");
                let rs = chk
                    .get("ref")
                    .ok_or_else(|| err_at("invalid_json", &rf, "missing ref"))?
                    .as_str()
                    .ok_or_else(|| err_at("invalid_json", &rf, "ref must be string"))?;
                parse_var_path_in_frame(rs, &rf, frame)?;
            }
            Some("equals") => {
                check_unknown_keys(ce, &["kind", "left", "right"], &cb)?;
                let lf = format!("{cb}.left");
                let ls = chk
                    .get("left")
                    .ok_or_else(|| err_at("invalid_json", &lf, "missing left"))?
                    .as_str()
                    .ok_or_else(|| err_at("invalid_json", &lf, "left must be string"))?;
                let lt = parse_var_path_in_frame(ls, &lf, frame)?;
                let rf = format!("{cb}.right");
                let rv = chk
                    .get("right")
                    .ok_or_else(|| err_at("invalid_json", &rf, "missing right"))?;
                if let Some(re) = rv.as_object() {
                    check_unknown_keys(re, V2_REF_KEYS_EQUAL_REF, &rf)?;
                    let rs = re
                        .first()
                        .and_then(|(k, v)| if k == "ref" { v.as_str() } else { None })
                        .ok_or_else(|| err_at("invalid_json", &rf, "expected ref"))?;
                    let rt = parse_var_path_in_frame(rs, &format!("{rf}.ref"), frame)?;
                    if lt.base != rt.base {
                        return Err(err_at(
                            "invalid_json",
                            format!("{rf}.ref"),
                            "equals operand types incompatible",
                        ));
                    }
                } else if rv.as_str().is_some() {
                    check_original_string(rv, &rf, 0, 4096)?;
                    if lt.base != BaseType::String {
                        return Err(err_at(
                            "invalid_json",
                            &rf,
                            "equals string literal requires string left",
                        ));
                    }
                } else if rv.as_i64().is_some() {
                    if !matches!(lt.base, BaseType::Int | BaseType::AmountCents) {
                        return Err(err_at(
                            "invalid_json",
                            &rf,
                            "equals integer literal requires int or amountCents left",
                        ));
                    }
                } else if rv.as_bool().is_some() {
                    if lt.base != BaseType::Bool {
                        return Err(err_at(
                            "invalid_json",
                            &rf,
                            "equals bool literal requires bool left",
                        ));
                    }
                } else {
                    return Err(err_at(
                        "invalid_json",
                        &rf,
                        "equals.right must be scalar or {ref}",
                    ));
                }
            }
            Some("allSame") => {
                check_unknown_keys(ce, &["kind", "ref", "field", "requireNonEmpty"], &cb)?;
                let rf = format!("{cb}.ref");
                let rs = chk
                    .get("ref")
                    .ok_or_else(|| err_at("invalid_json", &rf, "missing ref"))?
                    .as_str()
                    .ok_or_else(|| err_at("invalid_json", &rf, "ref must be string"))?;
                let rt = parse_var_path_in_frame(rs, &rf, frame)?;
                let Some(elem) = rt.elem_type() else {
                    return Err(err_at("invalid_json", &rf, "allSame requires array ref"));
                };
                if let Some(fv) = chk.get("field") {
                    let ff = format!("{cb}.field");
                    let fs = fv
                        .as_str()
                        .ok_or_else(|| err_at("invalid_json", &ff, "field must be string"))?;
                    let BaseType::Record(rk) = elem else {
                        return Err(err_at(
                            "invalid_json",
                            &ff,
                            "field requires array of records",
                        ));
                    };
                    if record_field_type(*rk, fs).is_none() {
                        return Err(err_at("invalid_json", &ff, "unknown record field"));
                    }
                }
                if let Some(rn) = chk.get("requireNonEmpty") {
                    require_bool(rn, &format!("{cb}.requireNonEmpty"))?;
                }
            }
            Some("unique") => {
                check_unknown_keys(ce, &["kind", "ref"], &cb)?;
                let rf = format!("{cb}.ref");
                let rs = chk
                    .get("ref")
                    .ok_or_else(|| err_at("invalid_json", &rf, "missing ref"))?
                    .as_str()
                    .ok_or_else(|| err_at("invalid_json", &rf, "ref must be string"))?;
                let rt = parse_var_path_in_frame(rs, &rf, frame)?;
                if !rt.is_array() {
                    return Err(err_at("invalid_json", &rf, "unique requires array ref"));
                }
            }
            Some("countEq") => {
                check_unknown_keys(ce, &["kind", "ref", "value"], &cb)?;
                let rf = format!("{cb}.ref");
                let rs = chk
                    .get("ref")
                    .ok_or_else(|| err_at("invalid_json", &rf, "missing ref"))?
                    .as_str()
                    .ok_or_else(|| err_at("invalid_json", &rf, "ref must be string"))?;
                let rt = parse_var_path_in_frame(rs, &rf, frame)?;
                if !rt.is_array() {
                    return Err(err_at("invalid_json", &rf, "countEq requires array ref"));
                }
                let vf = format!("{cb}.value");
                require_nonneg_i64(
                    chk.get("value")
                        .ok_or_else(|| err_at("invalid_json", &vf, "missing value"))?,
                    &vf,
                )?;
            }
            Some("min" | "max") => {
                check_unknown_keys(ce, &["kind", "ref", "value"], &cb)?;
                let rf = format!("{cb}.ref");
                let rs = chk
                    .get("ref")
                    .ok_or_else(|| err_at("invalid_json", &rf, "missing ref"))?
                    .as_str()
                    .ok_or_else(|| err_at("invalid_json", &rf, "ref must be string"))?;
                let rt = parse_var_path_in_frame(rs, &rf, frame)?;
                if !matches!(rt.base, BaseType::Int | BaseType::AmountCents) {
                    return Err(err_at(
                        "invalid_json",
                        &rf,
                        "min/max requires int or amountCents ref",
                    ));
                }
                let vf = format!("{cb}.value");
                require_i64(
                    chk.get("value")
                        .ok_or_else(|| err_at("invalid_json", &vf, "missing value"))?,
                    &vf,
                )?;
            }
            Some("present" | "absent") => {
                check_unknown_keys(ce, &["kind", "cond"], &cb)?;
                let cnf = format!("{cb}.cond");
                let cnv = chk
                    .get("cond")
                    .ok_or_else(|| err_at("invalid_json", &cnf, "missing cond"))?;
                parse_when_root(cnv, &cnf, mode, defs, frame, stats)?;
            }
            Some("match") => {
                check_unknown_keys(ce, &["kind", "ref", "values"], &cb)?;
                let rf = format!("{cb}.ref");
                let rs = chk
                    .get("ref")
                    .ok_or_else(|| err_at("invalid_json", &rf, "missing ref"))?
                    .as_str()
                    .ok_or_else(|| err_at("invalid_json", &rf, "ref must be string"))?;
                let rt = parse_var_path_in_frame(rs, &rf, frame)?;
                let vf = format!("{cb}.values");
                let vv = chk
                    .get("values")
                    .ok_or_else(|| err_at("invalid_json", &vf, "missing values"))?;
                if let Some(ve) = vv.as_object() {
                    check_unknown_keys(ve, V2_REF_KEYS_VALUE, &vf)?;
                    let key = ve
                        .first()
                        .and_then(|(k, v)| if k == "valueRef" { v.as_str() } else { None })
                        .ok_or_else(|| err_at("invalid_json", &vf, "expected valueRef"))?;
                    match defs.values.get(key) {
                        Some(DefValueKind::StringArray) => {
                            if rt.base != BaseType::String {
                                return Err(err_at(
                                    "invalid_json",
                                    format!("{vf}.valueRef"),
                                    "match string valueRef requires string ref",
                                ));
                            }
                        }
                        Some(DefValueKind::IntArray) => {
                            if !matches!(rt.base, BaseType::Int | BaseType::AmountCents) {
                                return Err(err_at(
                                    "invalid_json",
                                    format!("{vf}.valueRef"),
                                    "match int valueRef requires int or amountCents ref",
                                ));
                            }
                        }
                        _ => {
                            return Err(err_at(
                                "invalid_json",
                                format!("{vf}.valueRef"),
                                "valueRef must refer to array in defs.values",
                            ));
                        }
                    }
                } else {
                    let arr = vv.as_array().ok_or_else(|| {
                        err_at("invalid_json", &vf, "values must be array or valueRef")
                    })?;
                    if arr.is_empty() || arr.len() > 2000 {
                        return Err(err_at("invalid_json", &vf, "values length out of range"));
                    }
                    for (vi, item) in arr.iter().enumerate() {
                        if item.as_str().is_some() {
                            check_original_string(item, &format!("{vf}[{vi}]"), 0, 4096)?;
                            if rt.base != BaseType::String {
                                return Err(err_at(
                                    "invalid_json",
                                    format!("{vf}[{vi}]"),
                                    "match string value requires string ref",
                                ));
                            }
                        } else if item.as_i64().is_some() {
                            if !matches!(rt.base, BaseType::Int | BaseType::AmountCents) {
                                return Err(err_at(
                                    "invalid_json",
                                    format!("{vf}[{vi}]"),
                                    "match integer value requires int or amountCents ref",
                                ));
                            }
                        } else {
                            return Err(err_at(
                                "invalid_json",
                                format!("{vf}[{vi}]"),
                                "match value must be string or integer",
                            ));
                        }
                    }
                }
            }
            Some(_) | None => {
                return Err(err_at(
                    "invalid_json",
                    format!("{cb}.kind"),
                    "invalid or missing check kind",
                ));
            }
        }
    }

    if let Some(ofv) = step.get("onFail") {
        let f = format!("{base}.onFail");
        let s = ofv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &f, "onFail must be string"))?;
        if !matches!(s, "continue" | "stop") {
            return Err(err_at("invalid_json", &f, "invalid onFail"));
        }
    }
    if let Some(rv) = step.get("reason") {
        check_original_string(rv, &format!("{base}.reason"), 0, 4096)?;
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// emit (规范 §6.10)
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
fn parse_emit(
    value: &JsonValue,
    base: &str,
    mode: RuleMode,
    pack_id: &str,
    package_names: &[String],
    scene: &str,
    rule_id: &str,
    defs: &DefsEnv<'_>,
    frame: &VarFrame,
    stats: &RuleStats,
) -> Result<(), RuleError> {
    let entries = require_object(value, base, "emit must be object")?;
    check_unknown_keys(entries, V2_EMIT_KEYS, base)?;

    // type
    let tf = format!("{base}.type");
    let kind = value
        .get("type")
        .ok_or_else(|| err_at("invalid_json", &tf, "missing emit type"))?
        .as_str()
        .ok_or_else(|| err_at("invalid_json", &tf, "emit type must be string"))?;
    if !matches!(kind, "expense" | "income" | "transfer") {
        return Err(err_at(
            "invalid_json",
            &tf,
            "emit type must be literal kind",
        ));
    }

    // 固定字段顺序：type → amount → currency → time → timeFallback → merchant → note → accountFrom → accountTo → orderId → categoryHint → pageKind → sourcePolicy → empty → fallbacks
    let empty_is_true = value.get("empty").and_then(JsonValue::as_bool) == Some(true);
    let af = format!("{base}.amount");
    if let Some(av) = value.get("amount") {
        let raw = av
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &af, "emit.amount must be string"))?;
        let (phs, is_single) = parse_template(raw, &af)?;
        if !is_single {
            return Err(err_at(
                "invalid_json",
                &af,
                "emit.amount must be a single amountCents placeholder",
            ));
        }
        let ph = &phs[0];
        let ty = resolve_path_type(&ph.path, &|n| frame.get(n), &af)?;
        if ty.base != BaseType::AmountCents {
            return Err(err_at(
                "invalid_json",
                &af,
                "emit.amount placeholder must have type amountCents",
            ));
        }
    } else if !empty_is_true {
        return Err(err_at("invalid_json", &af, "missing emit amount"));
    }

    // currency（仅 OCR 规则强制 ISO-4217 白名单，a11y/notice 忽略该字段）
    if let Some(cv) = value.get("currency") {
        let cf = format!("{base}.currency");
        let raw = cv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &cf, "currency must be string"))?;
        let (phs, is_single) = parse_template(raw, &cf)?;
        if phs.is_empty() {
            if mode == RuleMode::Ocr && !is_iso_4217_active(raw) {
                return Err(err_at(
                    "invalid_json",
                    &cf,
                    "currency literal must be active ISO-4217 code",
                ));
            }
        } else {
            if !is_single {
                return Err(err_at(
                    "invalid_json",
                    &cf,
                    "currency template must be a single string placeholder",
                ));
            }
            let ty = resolve_path_type(&phs[0].path, &|n| frame.get(n), &cf)?;
            if ty.base != BaseType::String {
                return Err(err_at(
                    "invalid_json",
                    &cf,
                    "currency placeholder must have type string",
                ));
            }
        }
    }

    // time
    if let Some(tmv) = value.get("time") {
        let tmf = format!("{base}.time");
        let raw = tmv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &tmf, "time must be string"))?;
        let (phs, is_single) = parse_template(raw, &tmf)?;
        if !is_single {
            return Err(err_at(
                "invalid_json",
                &tmf,
                "emit.time must be a single placeholder",
            ));
        }
        let ty = resolve_path_type(&phs[0].path, &|n| frame.get(n), &tmf)?;
        if !matches!(ty.base, BaseType::Int | BaseType::String) {
            return Err(err_at(
                "invalid_json",
                &tmf,
                "emit.time placeholder must be int or string",
            ));
        }
    }

    // timeFallback
    if let Some(tfv) = value.get("timeFallback") {
        let tff = format!("{base}.timeFallback");
        let s = tfv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &tff, "timeFallback must be string"))?;
        if !matches!(s, "now" | "reject") {
            return Err(err_at("invalid_json", &tff, "invalid timeFallback"));
        }
        if mode == RuleMode::Ocr && s != "reject" {
            return Err(err_at(
                "invalid_json",
                &tff,
                "ocr emit.timeFallback must be reject",
            ));
        }
    }

    // text / templateRef fields
    for key in [
        "merchant",
        "note",
        "accountFrom",
        "accountTo",
        "orderId",
        "categoryHint",
    ] {
        if let Some(fv) = value.get(key) {
            let ff = format!("{base}.{key}");
            parse_emit_template_or_ref(fv, &ff, defs, frame)?;
        }
    }

    // pageKind
    if let Some(pkv) = value.get("pageKind") {
        let pkf = format!("{base}.pageKind");
        let s = pkv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &pkf, "pageKind must be string"))?;
        if !matches!(
            s,
            "PaySuccess" | "ReceiveSuccess" | "TransferSuccess" | "BillDetail" | "Unknown"
        ) {
            return Err(err_at("invalid_json", &pkf, "invalid pageKind"));
        }
    }

    // sourcePolicy
    if let Some(spv) = value.get("sourcePolicy") {
        let spf = format!("{base}.sourcePolicy");
        let s = spv
            .as_str()
            .ok_or_else(|| err_at("invalid_json", &spf, "sourcePolicy must be string"))?;
        match s {
            "default" => {}
            "redPacketIn" => {
                let ok = pack_id == OFFICIAL_PACK_ID
                    && mode == RuleMode::A11y
                    && package_names.len() == 1
                    && package_names[0] == "com.tencent.mm"
                    && scene == "wechat.red_packet_receive"
                    && rule_id == "wechat.a11y.red_packet_receive";
                if !ok {
                    return Err(err_at(
                        "invalid_json",
                        &spf,
                        "redPacketIn policy restricted to official wechat rule",
                    ));
                }
            }
            "redPacketOut" => {
                let ok = pack_id == OFFICIAL_PACK_ID
                    && mode == RuleMode::A11y
                    && package_names.len() == 1
                    && package_names[0] == "com.tencent.mm"
                    && scene == "wechat.red_packet_send"
                    && rule_id == "wechat.a11y.red_packet_send";
                if !ok {
                    return Err(err_at(
                        "invalid_json",
                        &spf,
                        "redPacketOut policy restricted to official wechat rule",
                    ));
                }
            }
            _ => {
                return Err(err_at("invalid_json", &spf, "invalid sourcePolicy"));
            }
        }
    }

    // empty
    let is_empty = match value.get("empty") {
        None => false,
        Some(v) => require_bool(v, &format!("{base}.empty"))?,
    };

    // fallbacks（仅接受 string 变量路径）
    if let Some(fbv) = value.get("fallbacks") {
        let fbf = format!("{base}.fallbacks");
        let fbe = require_object(fbv, &fbf, "fallbacks must be object")?;
        check_unknown_keys(fbe, V2_FALLBACKS_KEYS, &fbf)?;
        for key in V2_FALLBACKS_KEYS {
            if let Some(av) = fbv.get(key) {
                let af2 = format!("{fbf}.{key}");
                let arr = av
                    .as_array()
                    .ok_or_else(|| err_at("invalid_json", &af2, "fallback list must be array"))?;
                if arr.is_empty() {
                    return Err(err_at(
                        "invalid_json",
                        &af2,
                        "fallback list must not be empty",
                    ));
                }
                for (i, item) in arr.iter().enumerate() {
                    let iff = format!("{af2}[{i}]");
                    let ps = item.as_str().ok_or_else(|| {
                        err_at("invalid_json", &iff, "fallback path must be string")
                    })?;
                    let ty = parse_var_path_in_frame(ps, &iff, frame)?;
                    if ty.base != BaseType::String {
                        return Err(err_at(
                            "invalid_json",
                            &iff,
                            "fallback path must resolve to string",
                        ));
                    }
                }
            }
        }
    }

    // 跨字段检查：empty 与 amount 互斥/必填；OCR 币种绑定与 timeFallback 不被 empty 免除。
    if is_empty {
        if value.get("amount").is_some() {
            return Err(err_at(
                "invalid_json",
                &af,
                "emit.amount forbidden when emit.empty=true",
            ));
        }
    } else if value.get("amount").is_none() {
        return Err(err_at("invalid_json", &af, "missing emit amount"));
    }
    if mode == RuleMode::Ocr
        && value.get("currency").is_none()
        && stats.classify_currency_vars.len() != 1
    {
        return Err(err_at(
            "invalid_json",
            format!("{base}.currency"),
            "ocr rule omitting emit.currency requires exactly one classifyCurrency step",
        ));
    }
    if mode == RuleMode::Ocr && value.get("timeFallback").is_none() {
        return Err(err_at(
            "invalid_json",
            format!("{base}.timeFallback"),
            "ocr rule must set emit.timeFallback=reject",
        ));
    }

    Ok(())
}

fn parse_emit_template_or_ref(
    value: &JsonValue,
    field: &str,
    defs: &DefsEnv<'_>,
    frame: &VarFrame,
) -> Result<(), RuleError> {
    let raw = if let Some(obj) = value.as_object() {
        check_unknown_keys(obj, V2_REF_KEYS_TEMPLATE, field)?;
        let key = obj
            .first()
            .and_then(|(k, v)| if k == "templateRef" { v.as_str() } else { None })
            .ok_or_else(|| err_at("invalid_json", field, "expected templateRef"))?;
        defs.templates
            .get(key)
            .ok_or_else(|| {
                err_at(
                    "invalid_json",
                    format!("{field}.templateRef"),
                    "undefined defs.templates key",
                )
            })?
            .as_str()
    } else if let Some(s) = value.as_str() {
        s
    } else {
        return Err(err_at(
            "invalid_json",
            field,
            "expected template string or {templateRef}",
        ));
    };
    let (phs, _) = parse_template(raw, field)?;
    for ph in phs {
        let ty = resolve_path_type(&ph.path, &|n| frame.get(n), field)?;
        if !ty.can_interpolate() {
            return Err(err_at(
                "invalid_json",
                field,
                "cannot interpolate bool/array/record into text template",
            ));
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Post-validation IR lowering (all inputs already passed static validation)
// ---------------------------------------------------------------------------

fn lower_defs(defs: &DefsEnv<'_>) -> V2CompiledDefs {
    let mut tables = BTreeMap::new();
    for (k, v) in &defs.tables {
        if let Some(t) = lower_table(v) {
            tables.insert(k.clone(), t);
        }
    }
    let mut values = BTreeMap::new();
    for (k, v) in &defs.value_raw {
        if let Some(dv) = lower_def_value(v) {
            values.insert(k.clone(), dv);
        }
    }
    let mut templates = BTreeMap::new();
    for (k, raw) in &defs.templates {
        templates.insert(k.clone(), lower_template(raw));
    }
    V2CompiledDefs {
        tables,
        values,
        templates,
    }
}

fn lower_def_value(v: &JsonValue) -> Option<V2DefValue> {
    if let Some(s) = v.as_str() {
        return Some(V2DefValue::String(s.to_string()));
    }
    if let Some(n) = v.as_i64() {
        return Some(V2DefValue::Int(n));
    }
    if let Some(arr) = v.as_array() {
        if arr.is_empty() || arr.first().and_then(JsonValue::as_str).is_some() {
            let items = arr
                .iter()
                .filter_map(JsonValue::as_str)
                .map(str::to_string)
                .collect();
            return Some(V2DefValue::StringArray(items));
        }
        let items = arr.iter().filter_map(JsonValue::as_i64).collect();
        return Some(V2DefValue::IntArray(items));
    }
    None
}

fn lower_table(v: &JsonValue) -> Option<V2TableDef> {
    let match_kind = match v.get("match").and_then(JsonValue::as_str)? {
        "exact" => V2TableMatch::Exact,
        "contains" => V2TableMatch::Contains,
        "prefix" => V2TableMatch::Prefix,
        "suffix" => V2TableMatch::Suffix,
        "token" => V2TableMatch::Token,
        _ => return None,
    };
    let ascii_case_insensitive = v
        .get("asciiCaseInsensitive")
        .and_then(JsonValue::as_bool)
        .unwrap_or(false);
    let mut entries = Vec::new();
    if let Some(arr) = v.get("entries").and_then(JsonValue::as_array) {
        for pair in arr {
            if let Some(pa) = pair.as_array() {
                if let (Some(k), Some(val)) = (
                    pa.first().and_then(JsonValue::as_str),
                    pa.get(1).and_then(JsonValue::as_str),
                ) {
                    entries.push((k.to_string(), val.to_string()));
                }
            }
        }
    }
    let fallback = match v.get("fallback").and_then(JsonValue::as_str) {
        None | Some("empty") => V2TableFallback::Empty,
        Some("keep") => V2TableFallback::Keep,
        Some(lit) => V2TableFallback::Literal(lit.to_string()),
    };
    Some(V2TableDef {
        match_kind,
        ascii_case_insensitive,
        entries,
        fallback,
    })
}

fn lower_template(raw: &str) -> V2Template {
    let mut segments = Vec::new();
    let mut pos = 0usize;
    let bytes = raw.as_bytes();
    while pos < bytes.len() {
        if bytes[pos] == b'{' {
            let start = pos + 1;
            let Some(rel_close) = raw[start..].find('}') else {
                break;
            };
            let content = &raw[start..start + rel_close];
            let (path_str, optional) = match content.strip_suffix('?') {
                Some(rest) => (rest, true),
                None => (content, false),
            };
            if let Some(path) = parse_var_path(path_str) {
                segments.push(V2TemplateSeg::Placeholder { path, optional });
            }
            pos = start + rel_close + 1;
        } else {
            let next_open = raw[pos..].find('{').map(|i| pos + i);
            let next_close = raw[pos..].find('}').map(|i| pos + i);
            let end = match (next_open, next_close) {
                (Some(a), Some(b)) => a.min(b),
                (Some(a), None) => a,
                (None, Some(b)) => b,
                (None, None) => bytes.len(),
            };
            if end > pos {
                segments.push(V2TemplateSeg::Lit(raw[pos..end].to_string()));
            }
            pos = if end == pos { pos + 1 } else { end };
        }
    }
    V2Template {
        raw: raw.to_string(),
        segments,
    }
}

fn lower_template_ref(v: &JsonValue) -> Option<V2TemplateRef> {
    if let Some(s) = v.as_str() {
        return Some(V2TemplateRef::Inline(lower_template(s)));
    }
    if let Some(k) = v.get("templateRef").and_then(JsonValue::as_str) {
        return Some(V2TemplateRef::Def(k.to_string()));
    }
    None
}

fn lower_source(v: &JsonValue) -> V2SourceSpec {
    let s = v.as_str().unwrap_or("");
    match s {
        "a11y.texts" => V2SourceSpec::A11yTexts,
        "a11y.activity" => V2SourceSpec::A11yActivity,
        "a11y.extraActivities" => V2SourceSpec::A11yExtraActivities,
        "a11y.package" => V2SourceSpec::A11yPackage,
        "notice.texts" => V2SourceSpec::NoticeTexts,
        "notice.title" => V2SourceSpec::NoticeTitle,
        "notice.body" => V2SourceSpec::NoticeBody,
        "ocr.lines" => V2SourceSpec::OcrLines,
        "ocr.rows" => V2SourceSpec::OcrRows,
        "now" => V2SourceSpec::Now,
        "event.hour" => V2SourceSpec::EventHour,
        "event.utcOffsetMs" => V2SourceSpec::EventUtcOffsetMs,
        "literal" => V2SourceSpec::Literal,
        _ if s.starts_with("value:") => {
            V2SourceSpec::Value(parse_var_path(&s["value:".len()..]).unwrap_or(VarPath {
                root: String::new(),
                segments: Vec::new(),
            }))
        }
        _ if s.starts_with("defValues:") => {
            V2SourceSpec::DefValues(s["defValues:".len()..].to_string())
        }
        _ => V2SourceSpec::A11yTexts,
    }
}

fn lower_string_list_ref(v: &JsonValue) -> V2StringListRef {
    if let Some(k) = v.get("valueRef").and_then(JsonValue::as_str) {
        return V2StringListRef::ValueRef(k.to_string());
    }
    let items = v
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(JsonValue::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    V2StringListRef::Inline(items)
}

fn lower_in_values(v: &JsonValue) -> V2InValues {
    if let Some(k) = v.get("valueRef").and_then(JsonValue::as_str) {
        return V2InValues::ValueRef(k.to_string());
    }
    if let Some(src) = v.get("source") {
        return V2InValues::DynamicSource(lower_source(src));
    }
    let items = v
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(JsonValue::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    V2InValues::Static(items)
}

fn lower_cmp(v: Option<&JsonValue>) -> V2Cmp {
    match v.and_then(JsonValue::as_str) {
        Some("eq") => V2Cmp::Eq,
        Some("ne") => V2Cmp::Ne,
        Some("lt") => V2Cmp::Lt,
        Some("le") => V2Cmp::Le,
        Some("gt") => V2Cmp::Gt,
        Some("ge") => V2Cmp::Ge,
        _ => V2Cmp::Eq,
    }
}

fn lower_page_kind(s: &str) -> PageKind {
    match s {
        "PaySuccess" => PageKind::PaySuccess,
        "ReceiveSuccess" => PageKind::ReceiveSuccess,
        "TransferSuccess" => PageKind::TransferSuccess,
        "BillDetail" => PageKind::BillDetail,
        _ => PageKind::Unknown,
    }
}

fn lower_v1_cond(v: &JsonValue) -> Option<V2WhenV1Cond> {
    if let Some(s) = v.get("text").and_then(JsonValue::as_str) {
        return Some(V2WhenV1Cond::Text(s.to_string()));
    }
    if let Some(pair) = v.get("pair") {
        let label = pair.get("label").and_then(JsonValue::as_str)?.to_string();
        let value = pair
            .get("value")
            .and_then(JsonValue::as_str)
            .map(str::to_string);
        return Some(V2WhenV1Cond::Pair { label, value });
    }
    None
}

fn lower_when(v: &JsonValue) -> V2When {
    let Some(entries) = v.as_object() else {
        return V2When::AlwaysTrue;
    };
    if entries.is_empty() {
        return V2When::AlwaysTrue;
    }
    let (has_v1, has_v2) = detect_when_signals(v);
    if has_v1 && !has_v2 {
        let str_arr = |k: &str| {
            v.get(k)
                .and_then(JsonValue::as_array)
                .map(|a| {
                    a.iter()
                        .filter_map(JsonValue::as_str)
                        .map(str::to_string)
                        .collect()
                })
                .unwrap_or_default()
        };
        let cond_arr = |k: &str| {
            v.get(k)
                .and_then(JsonValue::as_array)
                .map(|a| a.iter().filter_map(lower_v1_cond).collect())
                .unwrap_or_default()
        };
        return V2When::V1(V2WhenV1 {
            activity_ids: str_arr("activityIds"),
            exclude_activity_ids: str_arr("excludeActivityIds"),
            all: cond_arr("all"),
            any: cond_arr("any"),
            none: cond_arr("none"),
            page_kind: v
                .get("pageKind")
                .and_then(JsonValue::as_str)
                .map(lower_page_kind),
        });
    }
    let has_comb = entries
        .iter()
        .any(|(k, _)| V2_WHEN_COMBINATOR_KEYS.contains(&k.as_str()));
    if has_comb {
        let sub_arr = |k: &str| {
            v.get(k)
                .and_then(JsonValue::as_array)
                .map(|a| a.iter().map(lower_when).collect())
                .unwrap_or_default()
        };
        return V2When::Comb(V2WhenComb {
            all: sub_arr("all"),
            any: sub_arr("any"),
            none: sub_arr("none"),
            not: v.get("not").map(|n| Box::new(lower_when(n))),
        });
    }
    V2When::Atom(Box::new(lower_when_atom(v)))
}

fn lower_operand_value_or_lit(v: &JsonValue) -> V2Operand {
    if let Some(n) = v.as_i64() {
        return V2Operand::IntLit(n);
    }
    if let Some(b) = v.as_bool() {
        return V2Operand::BoolLit(b);
    }
    if let Some(s) = v.as_str() {
        if let Some(p) = s.strip_prefix("value:") {
            if let Some(vp) = parse_var_path(p) {
                return V2Operand::Path(vp);
            }
        }
        return V2Operand::StrLit(s.to_string());
    }
    V2Operand::StrLit(String::new())
}

fn lower_literal_operand(v: &JsonValue) -> V2Operand {
    if let Some(n) = v.as_i64() {
        return V2Operand::IntLit(n);
    }
    if let Some(b) = v.as_bool() {
        return V2Operand::BoolLit(b);
    }
    if let Some(s) = v.as_str() {
        return V2Operand::StrLit(s.to_string());
    }
    V2Operand::StrLit(String::new())
}

fn lower_match_values(v: &JsonValue) -> V2MatchValues {
    if let Some(k) = v.get("valueRef").and_then(JsonValue::as_str) {
        return V2MatchValues::ValueRef(k.to_string());
    }
    if let Some(arr) = v.as_array() {
        if arr.first().and_then(JsonValue::as_i64).is_some() {
            return V2MatchValues::Ints(arr.iter().filter_map(JsonValue::as_i64).collect());
        }
        return V2MatchValues::Strings(
            arr.iter()
                .filter_map(JsonValue::as_str)
                .map(str::to_string)
                .collect(),
        );
    }
    V2MatchValues::Strings(Vec::new())
}

fn lower_var_path_from_value(v: &JsonValue) -> VarPath {
    let raw = v.as_str().unwrap_or("");
    let p = raw.strip_prefix("value:").unwrap_or(raw);
    parse_var_path(p).unwrap_or(VarPath {
        root: String::new(),
        segments: Vec::new(),
    })
}

fn lower_when_atom(v: &JsonValue) -> V2WhenAtom {
    let op = v
        .get("op")
        .and_then(JsonValue::as_str)
        .unwrap_or("contains");
    match op {
        "exact" | "contains" | "prefix" | "suffix" | "absentExact" | "absentContains"
        | "absentPrefix" | "notPrefix" | "notContains" | "token" | "tokenGuarded" => {
            let text_op = match op {
                "exact" => V2TextPredOp::Exact,
                "contains" => V2TextPredOp::Contains,
                "prefix" => V2TextPredOp::Prefix,
                "suffix" => V2TextPredOp::Suffix,
                "absentExact" => V2TextPredOp::AbsentExact,
                "absentContains" => V2TextPredOp::AbsentContains,
                "absentPrefix" => V2TextPredOp::AbsentPrefix,
                "notPrefix" => V2TextPredOp::NotPrefix,
                "notContains" => V2TextPredOp::NotContains,
                "token" => V2TextPredOp::Token,
                _ => V2TextPredOp::TokenGuarded,
            };
            V2WhenAtom::Text {
                source: v.get("source").map(lower_source),
                op: text_op,
                text: v
                    .get("text")
                    .and_then(JsonValue::as_str)
                    .unwrap_or("")
                    .to_string(),
                ascii_case_insensitive: v
                    .get("asciiCaseInsensitive")
                    .and_then(JsonValue::as_bool)
                    .unwrap_or(false),
                ocr_negation_guard: op == "tokenGuarded"
                    || v.get("guard").and_then(JsonValue::as_str) == Some("ocrNegation"),
            }
        }
        "in" | "notIn" => V2WhenAtom::InList {
            source: v
                .get("source")
                .map(lower_source)
                .unwrap_or(V2SourceSpec::A11yActivity),
            negated: op == "notIn",
            values: v
                .get("values")
                .map(lower_in_values)
                .unwrap_or_else(|| V2InValues::Static(Vec::new())),
        },
        "count" => V2WhenAtom::Count {
            source: v
                .get("source")
                .map(lower_source)
                .unwrap_or(V2SourceSpec::A11yTexts),
            filter: v.get("where").map(|w| Box::new(lower_when_atom(w))),
            cmp: lower_cmp(v.get("cmp")),
            value: v.get("value").and_then(JsonValue::as_i64).unwrap_or(0),
        },
        "first" => V2WhenAtom::First {
            source: v
                .get("source")
                .map(lower_source)
                .unwrap_or(V2SourceSpec::A11yTexts),
            cond: Box::new(v.get("cond").map(lower_when).unwrap_or(V2When::AlwaysTrue)),
        },
        "nth" => V2WhenAtom::Nth {
            source: v
                .get("source")
                .map(lower_source)
                .unwrap_or(V2SourceSpec::A11yTexts),
            index: v
                .get("index")
                .and_then(JsonValue::as_i64)
                .and_then(|n| usize::try_from(n).ok())
                .unwrap_or(0),
            cond: Box::new(v.get("cond").map(lower_when).unwrap_or(V2When::AlwaysTrue)),
        },
        "unique" => V2WhenAtom::Unique {
            source: v
                .get("source")
                .map(lower_source)
                .unwrap_or(V2SourceSpec::A11yTexts),
            filter: Box::new(
                v.get("where")
                    .map(lower_when_atom)
                    .unwrap_or(V2WhenAtom::Text {
                        source: None,
                        op: V2TextPredOp::Contains,
                        text: String::new(),
                        ascii_case_insensitive: false,
                        ocr_negation_guard: false,
                    }),
            ),
        },
        "intCmp" => V2WhenAtom::IntCmp {
            left: v
                .get("left")
                .map(lower_var_path_from_value)
                .unwrap_or(VarPath {
                    root: String::new(),
                    segments: Vec::new(),
                }),
            cmp: lower_cmp(v.get("cmp")),
            right: v
                .get("right")
                .map(lower_operand_value_or_lit)
                .unwrap_or(V2Operand::IntLit(0)),
        },
        _ => V2WhenAtom::ValueEq {
            left: v
                .get("left")
                .map(lower_var_path_from_value)
                .unwrap_or(VarPath {
                    root: String::new(),
                    segments: Vec::new(),
                }),
            right: v
                .get("right")
                .map(lower_operand_value_or_lit)
                .unwrap_or(V2Operand::StrLit(String::new())),
        },
    }
}

fn lower_on_missing(v: Option<&JsonValue>, required: bool) -> V2OnMissing {
    if required {
        return V2OnMissing::Reject;
    }
    match v.and_then(JsonValue::as_str) {
        Some("keep") => V2OnMissing::Keep,
        Some("reject") => V2OnMissing::Reject,
        _ => V2OnMissing::Empty,
    }
}

fn lower_trim(v: Option<&JsonValue>) -> V2TrimMode {
    match v.and_then(JsonValue::as_str) {
        Some("ascii") => V2TrimMode::Ascii,
        Some("unicode") => V2TrimMode::Unicode,
        _ => V2TrimMode::None,
    }
}

fn lower_index_or_var(v: &JsonValue) -> V2IndexOrVar {
    if let Some(n) = v.as_i64() {
        return V2IndexOrVar::Lit(n);
    }
    V2IndexOrVar::Var(lower_var_path_from_value(v))
}

fn lower_i32_opt(v: Option<&JsonValue>) -> Option<i32> {
    v.and_then(JsonValue::as_i64)
        .and_then(|n| i32::try_from(n).ok())
}

fn lower_anchor(v: &JsonValue) -> V2Anchor {
    if let Some(at_v) = v.get("at") {
        let at = if at_v.as_str() == Some("last") {
            V2AnchorAt::Last
        } else if let Some(p) = at_v.as_str().and_then(|s| s.strip_prefix("value:")) {
            V2AnchorAt::Var(parse_var_path(p).unwrap_or(VarPath {
                root: String::new(),
                segments: Vec::new(),
            }))
        } else {
            V2AnchorAt::Index(
                at_v.as_i64()
                    .and_then(|n| usize::try_from(n).ok())
                    .unwrap_or(0),
            )
        };
        return V2Anchor::Index { at };
    }
    if let Some(ocr_s) = v.get("ocr").and_then(JsonValue::as_str) {
        let ocr = match ocr_s {
            "sameRowRight" => V2OcrAnchorKind::SameRowRight,
            "nextLineBelow" => V2OcrAnchorKind::NextLineBelow,
            _ => V2OcrAnchorKind::Continuation,
        };
        return V2Anchor::Ocr {
            ocr,
            reference: v
                .get("ref")
                .map(lower_index_or_var)
                .unwrap_or(V2IndexOrVar::Lit(0)),
            terminal: v.get("terminal").map(|t| Box::new(lower_when(t))),
        };
    }
    let dir = match v.get("dir").and_then(JsonValue::as_str) {
        Some("prev") => V2AnchorDir::Prev,
        Some("nextNonEmpty") => V2AnchorDir::NextNonEmpty,
        _ => V2AnchorDir::Next,
    };
    V2Anchor::Label {
        label: v
            .get("label")
            .and_then(JsonValue::as_str)
            .unwrap_or("")
            .to_string(),
        dir,
        offset: lower_i32_opt(v.get("offset")),
    }
}

/// 按 §6.11 ④ 展开 `defs.selectors` 链到调用点 `select` 的有效字段集合。
fn collect_selector_def_fields<'a>(
    key: &str,
    defs: &'a DefsEnv<'a>,
    depth: usize,
) -> BTreeMap<&'a str, &'a JsonValue> {
    let mut out = BTreeMap::new();
    if depth > MAX_DEFS_DAG_DEPTH {
        return out;
    }
    let Some(def_obj) = defs.selectors.get(key) else {
        return out;
    };
    // 先取子 def（若 where 为 {def}）
    if let Some(child_key) = def_obj
        .get("where")
        .and_then(|w| w.get("def"))
        .and_then(JsonValue::as_str)
    {
        out = collect_selector_def_fields(child_key, defs, depth + 1);
    }
    if let Some(entries) = def_obj.as_object() {
        for (k, v) in entries {
            if k == "where" && v.get("def").is_some() {
                continue;
            }
            out.insert(k.as_str(), v);
        }
    }
    out
}

fn lower_select_where(v: &JsonValue) -> V2Where {
    if let Some(kind_s) = v.get("kind").and_then(JsonValue::as_str) {
        let k = match kind_s {
            "dotTwo" => V2WhereKind::DotTwo,
            "bareCents" => V2WhereKind::BareCents,
            _ => V2WhereKind::UnionpayMixedNode,
        };
        return V2Where::Kind(k);
    }
    V2Where::Atom(Box::new(lower_when_atom(v)))
}

fn lower_steps(v: &JsonValue, mode: RuleMode, defs: &DefsEnv<'_>) -> Vec<V2Step> {
    let Some(arr) = v.as_array() else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|step| lower_step(step, mode, defs))
        .collect()
}

fn lower_step(step: &JsonValue, mode: RuleMode, defs: &DefsEnv<'_>) -> Option<V2Step> {
    let op = step.get("op").and_then(JsonValue::as_str)?;
    match op {
        "select" => {
            let mut merged = match step
                .get("where")
                .and_then(|w| w.get("def"))
                .and_then(JsonValue::as_str)
            {
                Some(dk) => collect_selector_def_fields(dk, defs, 0),
                None => BTreeMap::new(),
            };
            if let Some(entries) = step.as_object() {
                for (k, v) in entries {
                    if k == "where" && v.get("def").is_some() {
                        continue;
                    }
                    merged.insert(k.as_str(), v);
                }
            }
            let required = step
                .get("required")
                .and_then(JsonValue::as_bool)
                .unwrap_or(false);
            let source = merged
                .get("source")
                .copied()
                .map(lower_source)
                .unwrap_or(V2SourceSpec::A11yTexts);
            let where_clause = merged.get("where").copied().map(lower_select_where);
            let anchor = merged.get("anchor").copied().map(lower_anchor);
            let offset = lower_i32_opt(merged.get("offset").copied());
            let after_index = merged.get("afterIndex").copied().map(|av| {
                if let Some(n) = av.as_i64() {
                    V2AfterIndex::Lit(n)
                } else {
                    V2AfterIndex::Var(lower_var_path_from_value(av))
                }
            });
            let after_index_missing = match merged.get("afterIndexMissing").and_then(|v| v.as_str())
            {
                Some("reject") => V2AfterIndexMissing::Reject,
                _ => V2AfterIndexMissing::Start,
            };
            let take = merged
                .get("take")
                .and_then(|v| v.as_str())
                .map(|s| match s {
                    "last" => V2SelectTake::Last,
                    "all" => V2SelectTake::All,
                    _ => V2SelectTake::First,
                });
            let occurrence = merged
                .get("occurrence")
                .and_then(|v| v.as_i64())
                .and_then(|n| usize::try_from(n).ok());
            let require = merged
                .get("require")
                .and_then(|v| v.as_str())
                .map(|s| match s {
                    "one" => V2SelectRequire::One,
                    "some" => V2SelectRequire::Some,
                    _ => {
                        let n = s
                            .strip_prefix("exact:")
                            .and_then(|r| r.parse::<usize>().ok())
                            .unwrap_or(0);
                        V2SelectRequire::Exact(n)
                    }
                });
            let sort = match merged.get("sort").and_then(|v| v.as_str()) {
                Some("ocrRows") => V2SelectSort::OcrRows,
                _ => V2SelectSort::Input,
            };
            Some(V2Step::Select(Box::new(V2SelectSpec {
                as_name: step
                    .get("as")
                    .and_then(JsonValue::as_str)
                    .unwrap_or("")
                    .to_string(),
                source,
                where_clause,
                anchor,
                offset,
                after_index,
                after_index_missing,
                matched_index: step
                    .get("matchedIndex")
                    .and_then(JsonValue::as_str)
                    .map(str::to_string),
                take,
                occurrence,
                require,
                sort,
                on_missing: lower_on_missing(merged.get("onMissing").copied(), required),
                required,
            })))
        }
        "transform" => {
            let required = step
                .get("required")
                .and_then(JsonValue::as_bool)
                .unwrap_or(false);
            let ops = step
                .get("ops")
                .and_then(JsonValue::as_array)
                .map(|arr| arr.iter().filter_map(lower_transform_op).collect())
                .unwrap_or_default();
            Some(V2Step::Transform(V2TransformSpec {
                as_name: step
                    .get("as")
                    .and_then(JsonValue::as_str)
                    .unwrap_or("")
                    .to_string(),
                source: step
                    .get("source")
                    .map(lower_source)
                    .unwrap_or(V2SourceSpec::Literal),
                literal_value: step
                    .get("value")
                    .and_then(JsonValue::as_str)
                    .map(str::to_string),
                ops,
                matched_index: step
                    .get("matchedIndex")
                    .and_then(JsonValue::as_str)
                    .map(str::to_string),
                on_missing: lower_on_missing(step.get("onMissing"), required),
                required,
            }))
        }
        "extract" => Some(V2Step::Extract(Box::new(lower_extract(step)))),
        "map" => Some(V2Step::Map(lower_map(step))),
        "direction" => Some(V2Step::Direction(lower_direction(step))),
        "time" => Some(V2Step::Time(lower_time(step))),
        "ocr" => Some(V2Step::Ocr(Box::new(lower_ocr(step)))),
        "validate" => Some(V2Step::Validate(lower_validate(step))),
        "branch" => Some(V2Step::Branch(V2BranchSpec {
            when: step
                .get("when")
                .map(lower_when)
                .unwrap_or(V2When::AlwaysTrue),
            then_steps: step
                .get("then")
                .map(|t| lower_steps(t, mode, defs))
                .unwrap_or_default(),
            else_steps: step
                .get("else")
                .map(|e| lower_steps(e, mode, defs))
                .unwrap_or_default(),
        })),
        "emit" => {
            let emit_v = step.get("emit")?;
            Some(V2Step::Emit(Box::new(lower_emit(emit_v, mode))))
        }
        _ => None,
    }
}

fn lower_transform_op(v: &JsonValue) -> Option<V2TransformOp> {
    let op = v.get("op").and_then(JsonValue::as_str)?;
    let get_str = |k: &str| {
        v.get(k)
            .and_then(JsonValue::as_str)
            .unwrap_or("")
            .to_string()
    };
    Some(match op {
        "trim" => V2TransformOp::Trim,
        "trimAscii" => V2TransformOp::TrimAscii,
        "stripPrefix" => V2TransformOp::StripPrefix {
            text: get_str("text"),
            require: v
                .get("require")
                .and_then(JsonValue::as_bool)
                .unwrap_or(false),
        },
        "stripSuffix" => V2TransformOp::StripSuffix {
            text: get_str("text"),
            require: v
                .get("require")
                .and_then(JsonValue::as_bool)
                .unwrap_or(false),
        },
        "removeLiteral" => V2TransformOp::RemoveLiteral {
            text: get_str("text"),
        },
        "removeChars" => V2TransformOp::RemoveChars {
            chars: get_str("chars"),
        },
        "replace" => {
            let pairs = match v.get("pairs") {
                Some(pv) if pv.get("valueRef").is_some() => V2ReplacePairsRef::ValueRef(
                    pv.get("valueRef")
                        .and_then(JsonValue::as_str)
                        .unwrap_or("")
                        .to_string(),
                ),
                Some(pv) => {
                    let list = pv
                        .as_array()
                        .map(|a| {
                            a.iter()
                                .filter_map(|item| {
                                    let pa = item.as_array()?;
                                    Some((
                                        pa.first()?.as_str()?.to_string(),
                                        pa.get(1)?.as_str()?.to_string(),
                                    ))
                                })
                                .collect()
                        })
                        .unwrap_or_default();
                    V2ReplacePairsRef::Inline(list)
                }
                None => V2ReplacePairsRef::Inline(Vec::new()),
            };
            V2TransformOp::Replace { pairs }
        }
        "split" => {
            let take = v.get("take").map(|tv| match tv.as_str() {
                Some("first") => V2SplitTake::First,
                Some("last") => V2SplitTake::Last,
                _ => V2SplitTake::Index(
                    tv.as_i64()
                        .and_then(|n| usize::try_from(n).ok())
                        .unwrap_or(0),
                ),
            });
            V2TransformOp::Split {
                sep: get_str("sep"),
                take,
                trim: lower_trim(v.get("trim")),
            }
        }
        "slice" => V2TransformOp::Slice {
            start: v.get("start").and_then(JsonValue::as_i64).unwrap_or(0),
            end: v.get("end").and_then(JsonValue::as_i64),
        },
        "sliceFromNode" => V2TransformOp::SliceFromNode {
            titles: v
                .get("titles")
                .map(lower_string_list_ref)
                .unwrap_or_else(|| V2StringListRef::Inline(Vec::new())),
            min_index: v
                .get("minIndex")
                .and_then(JsonValue::as_i64)
                .and_then(|n| usize::try_from(n).ok())
                .unwrap_or(1),
            fallback: match v.get("fallback").and_then(JsonValue::as_str) {
                Some("empty") => V2SliceFallback::Empty,
                _ => V2SliceFallback::All,
            },
        },
        "afterAnyKey" => V2TransformOp::AfterAnyKey {
            keys: v
                .get("keys")
                .map(lower_string_list_ref)
                .unwrap_or_else(|| V2StringListRef::Inline(Vec::new())),
            strip_colon: v
                .get("stripColon")
                .and_then(JsonValue::as_bool)
                .unwrap_or(true),
        },
        "truncateBefore" => V2TransformOp::TruncateBefore {
            text: get_str("text"),
        },
        "join" => V2TransformOp::Join {
            sep: get_str("sep"),
        },
        "normalizeWidth" => V2TransformOp::NormalizeWidth,
        "dropTrailing" => V2TransformOp::DropTrailing {
            suffixes: v
                .get("suffixes")
                .map(lower_string_list_ref)
                .unwrap_or_else(|| V2StringListRef::Inline(Vec::new())),
        },
        "asciiLower" => V2TransformOp::AsciiLower,
        "asciiUpper" => V2TransformOp::AsciiUpper,
        _ => return None,
    })
}

fn lower_ocr_pair_field(s: &str) -> V2OcrPairField {
    match s {
        "amount" => V2OcrPairField::Amount,
        "merchant" => V2OcrPairField::Merchant,
        "remark" => V2OcrPairField::Remark,
        "status" => V2OcrPairField::Status,
        "account" => V2OcrPairField::Account,
        "time" => V2OcrPairField::Time,
        _ => V2OcrPairField::OrderId,
    }
}

fn lower_ocr_pairs(v: Option<&JsonValue>) -> Vec<V2OcrPairSpec> {
    let Some(arr) = v.and_then(JsonValue::as_array) else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|item| {
            let field = lower_ocr_pair_field(item.get("field").and_then(JsonValue::as_str)?);
            let label_line = lower_index_or_var(item.get("labelLine")?);
            let vlv = item.get("valueLines")?;
            let value_lines = if let Some(varr) = vlv.as_array() {
                V2OcrValueLines::Indices(varr.iter().filter_map(JsonValue::as_i64).collect())
            } else {
                V2OcrValueLines::Var(lower_var_path_from_value(vlv))
            };
            Some(V2OcrPairSpec {
                field,
                label_line,
                value_lines,
            })
        })
        .collect()
}

fn lower_extract(step: &JsonValue) -> V2ExtractSpec {
    let p = step.get("params");
    let kind_s = step.get("kind").and_then(JsonValue::as_str).unwrap_or("");
    let kind = match kind_s {
        "int" => V2ExtractKind::Int {
            min: p.and_then(|o| o.get("min")).and_then(JsonValue::as_i64),
            max: p.and_then(|o| o.get("max")).and_then(JsonValue::as_i64),
            exclude_min: p
                .and_then(|o| o.get("excludeMin"))
                .and_then(JsonValue::as_i64),
            exclude_max: p
                .and_then(|o| o.get("excludeMax"))
                .and_then(JsonValue::as_i64),
        },
        "decimal" => V2ExtractKind::Decimal,
        "digits" => V2ExtractKind::Digits {
            min_len: p.and_then(|o| o.get("minLen")).and_then(JsonValue::as_i64),
            max_len: p.and_then(|o| o.get("maxLen")).and_then(JsonValue::as_i64),
        },
        "between" => V2ExtractKind::Between {
            starts_after: p
                .and_then(|o| o.get("startsAfter"))
                .and_then(JsonValue::as_str)
                .map(str::to_string),
            ends_before: p
                .and_then(|o| o.get("endsBefore"))
                .and_then(JsonValue::as_str)
                .map(str::to_string),
            trim: lower_trim(p.and_then(|o| o.get("trim"))),
        },
        "orderId" => V2ExtractKind::OrderId,
        "ocrOrderId" => V2ExtractKind::OcrOrderId {
            labels: p.and_then(|o| o.get("labels")).map(lower_string_list_ref),
        },
        "ocrContinuation" => V2ExtractKind::OcrContinuation {
            reference: p
                .and_then(|o| o.get("ref"))
                .map(lower_index_or_var)
                .unwrap_or(V2IndexOrVar::Lit(0)),
            terminal: p
                .and_then(|o| o.get("terminal"))
                .map(|t| Box::new(lower_when(t))),
            max_lines: p
                .and_then(|o| o.get("maxLines"))
                .and_then(JsonValue::as_i64)
                .and_then(|n| usize::try_from(n).ok())
                .unwrap_or(MAX_CONTINUATION_LINES as usize),
        },
        "bareCents" => V2ExtractKind::BareCents,
        "dotTwo" => V2ExtractKind::DotTwo {
            signed: p
                .and_then(|o| o.get("signed"))
                .and_then(JsonValue::as_bool)
                .unwrap_or(true),
        },
        "builtinMoney" => V2ExtractKind::BuiltinMoney {
            priority_labels: p
                .and_then(|o| o.get("priorityLabels"))
                .map(lower_string_list_ref),
            amount_labels: p
                .and_then(|o| o.get("amountLabels"))
                .map(lower_string_list_ref),
            order_hints: p
                .and_then(|o| o.get("orderHints"))
                .map(lower_string_list_ref),
            pay_context: p
                .and_then(|o| o.get("payContext"))
                .map(lower_string_list_ref),
            max_abs_cents: p
                .and_then(|o| o.get("maxAbsCents"))
                .and_then(JsonValue::as_i64),
        },
        "notificationAmount" => V2ExtractKind::NotificationAmount,
        "extractNumber" => V2ExtractKind::ExtractNumber,
        "toCents" => V2ExtractKind::ToCents,
        "ocrSignedAmount" => V2ExtractKind::OcrSignedAmount,
        "standaloneAmount" => V2ExtractKind::StandaloneAmount {
            exclude_pairs: lower_ocr_pairs(p.and_then(|o| o.get("excludePairs"))),
            context_anchors: p
                .and_then(|o| o.get("contextAnchors"))
                .map(lower_string_list_ref),
        },
        "groupTotal" => V2ExtractKind::GroupTotal {
            marker: p
                .and_then(|o| o.get("marker"))
                .and_then(JsonValue::as_str)
                .unwrap_or("")
                .to_string(),
        },
        "merchantGuess" => V2ExtractKind::MerchantGuess {
            account_name: p
                .and_then(|o| o.get("accountName"))
                .map(lower_var_path_from_value),
        },
        "packetSender" => V2ExtractKind::PacketSender,
        "unionpaySplitNode" => V2ExtractKind::UnionpaySplitNode {
            state: p
                .and_then(|o| o.get("state"))
                .map(lower_var_path_from_value),
        },
        "pddSplitPay" => V2ExtractKind::PddSplitPay {
            label_index: p
                .and_then(|o| o.get("labelIndex"))
                .map(lower_index_or_var)
                .unwrap_or(V2IndexOrVar::Lit(0)),
        },
        _ => V2ExtractKind::CategoryFor {
            kind: p
                .and_then(|o| o.get("kind"))
                .and_then(JsonValue::as_str)
                .unwrap_or("expense")
                .to_string(),
            hour: p.and_then(|o| o.get("hour")).map(|hv| {
                if hv.as_str() == Some("event.hour") {
                    V2CategoryHour::EventHour
                } else {
                    V2CategoryHour::Var(lower_var_path_from_value(hv))
                }
            }),
            incoming: p
                .and_then(|o| o.get("incoming"))
                .and_then(JsonValue::as_bool)
                .unwrap_or(false),
        },
    };
    let on_multiple = match step.get("onMultiple").and_then(JsonValue::as_str) {
        Some("first") => V2OnMultiple::First,
        Some("last") => V2OnMultiple::Last,
        Some("allSame") => V2OnMultiple::AllSame,
        _ => V2OnMultiple::Reject,
    };
    let required = step
        .get("required")
        .and_then(JsonValue::as_bool)
        .unwrap_or(false);
    V2ExtractSpec {
        as_name: step
            .get("as")
            .and_then(JsonValue::as_str)
            .unwrap_or("")
            .to_string(),
        source: step
            .get("source")
            .map(lower_source)
            .unwrap_or(V2SourceSpec::A11yTexts),
        kind,
        on_multiple,
        on_missing: lower_on_missing(step.get("onMissing"), required),
        required,
    }
}

fn lower_map(step: &JsonValue) -> V2MapSpec {
    let required = step
        .get("required")
        .and_then(JsonValue::as_bool)
        .unwrap_or(false);
    let table = step.get("table").and_then(|tv| {
        if let Some(name) = tv.as_str() {
            Some(V2TableRef::Def(name.to_string()))
        } else {
            lower_table(tv).map(V2TableRef::Inline)
        }
    });
    let by_hour = step
        .get("byHour")
        .and_then(JsonValue::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|item| {
                    Some(V2ByHourRange {
                        from: item.get("from")?.as_i64()?,
                        to: item.get("to")?.as_i64()?,
                        value: item.get("value")?.as_str()?.to_string(),
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    let literal_value = step.get("value").and_then(|vv| {
        if let Some(s) = vv.as_str() {
            Some(V2MapLiteral::Str(s.to_string()))
        } else {
            vv.as_i64().map(V2MapLiteral::Int)
        }
    });
    V2MapSpec {
        as_name: step
            .get("as")
            .and_then(JsonValue::as_str)
            .unwrap_or("")
            .to_string(),
        source: step.get("source").map(lower_source),
        literal_value,
        table,
        by_hour,
        by_hour_mode: match step.get("byHourMode").and_then(JsonValue::as_str) {
            Some("override") => V2ByHourMode::Override,
            _ => V2ByHourMode::Fallback,
        },
        trim: lower_trim(step.get("trim")),
        on_missing: lower_on_missing(step.get("onMissing"), required),
        required,
    }
}

fn lower_direction_target(s: &str) -> V2DirectionTarget {
    match s {
        "income" => V2DirectionTarget::Income,
        "transfer" => V2DirectionTarget::Transfer,
        _ => V2DirectionTarget::Expense,
    }
}

fn lower_token_list_ref(v: &JsonValue) -> V2TokenListRef {
    if let Some(s) = v.as_str() {
        return V2TokenListRef::TableRef(s.to_string());
    }
    let list = v
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(JsonValue::as_str)
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    V2TokenListRef::Inline(list)
}

fn lower_direction(step: &JsonValue) -> V2DirectionSpec {
    let strategy = match step.get("strategy").and_then(JsonValue::as_str) {
        Some("sign") => V2DirectionStrategy::Sign,
        Some("tokenScan") => V2DirectionStrategy::TokenScan,
        Some("page") => V2DirectionStrategy::Page,
        Some("ocr") => V2DirectionStrategy::Ocr,
        _ => V2DirectionStrategy::Fixed,
    };
    let tokens = step.get("tokens").map(|tv| V2DirectionTokens {
        expense: tv.get("expense").map(lower_token_list_ref),
        income: tv.get("income").map(lower_token_list_ref),
        transfer: tv.get("transfer").map(lower_token_list_ref),
    });
    V2DirectionSpec {
        as_name: step
            .get("as")
            .and_then(JsonValue::as_str)
            .unwrap_or("")
            .to_string(),
        strategy,
        target: step
            .get("target")
            .and_then(JsonValue::as_str)
            .map(lower_direction_target),
        source: step.get("source").map(lower_source),
        tokens,
        skip_labels: step.get("skipLabels").map(lower_string_list_ref),
        skip_values_of_labels: step
            .get("skipValuesOfLabels")
            .and_then(JsonValue::as_bool)
            .unwrap_or(true),
        skip_nodes: step.get("skipNodes").map(lower_string_list_ref),
        conflict: match step.get("conflict").and_then(JsonValue::as_str) {
            Some("first") => V2DirectionConflict::First,
            Some("last") => V2DirectionConflict::Last,
            _ => V2DirectionConflict::Reject,
        },
        on_missing: match step.get("onMissing").and_then(JsonValue::as_str) {
            Some("default") => V2DirectionOnMissing::Default,
            _ => V2DirectionOnMissing::Reject,
        },
        default_target: step
            .get("default")
            .and_then(JsonValue::as_str)
            .map(lower_direction_target),
    }
}

fn lower_time(step: &JsonValue) -> V2TimeSpec {
    let required = step
        .get("required")
        .and_then(JsonValue::as_bool)
        .unwrap_or(false);
    let kind = match step.get("kind").and_then(JsonValue::as_str) {
        Some("epochMs") => V2TimeKind::EpochMs,
        Some("v1DateTime") => V2TimeKind::V1DateTime,
        Some("englishOcrTime") => V2TimeKind::EnglishOcrTime,
        Some("now") => V2TimeKind::Now,
        _ => V2TimeKind::BuiltinPage,
    };
    let fallback = match step.get("fallback").and_then(JsonValue::as_str) {
        Some("now") => V2TimeFallback::Now,
        Some("reject") => V2TimeFallback::Reject,
        _ => V2TimeFallback::None,
    };
    let stale = step.get("stale").map(|sv| V2TimeStale {
        max_age_ms: sv.get("maxAgeMs").and_then(JsonValue::as_i64).unwrap_or(0),
        on_stale: match sv.get("onStale").and_then(JsonValue::as_str) {
            Some("clear") => V2StaleAction::Clear,
            _ => V2StaleAction::Reject,
        },
        only_if_time_present: sv
            .get("onlyIfTimePresent")
            .and_then(JsonValue::as_bool)
            .unwrap_or(true),
    });
    V2TimeSpec {
        as_name: step
            .get("as")
            .and_then(JsonValue::as_str)
            .unwrap_or("")
            .to_string(),
        source: step
            .get("source")
            .map(lower_source)
            .unwrap_or(V2SourceSpec::Now),
        kind,
        labels: step.get("labels").map(lower_string_list_ref),
        fallback,
        stale,
        on_missing: lower_on_missing(step.get("onMissing"), required),
        required,
    }
}

fn lower_ocr(step: &JsonValue) -> V2OcrSpec {
    let action_s = step.get("action").and_then(JsonValue::as_str).unwrap_or("");
    let action = match action_s {
        "orderLines" => V2OcrAction::OrderLines {
            lines: step.get("lines").map(lower_source),
        },
        "classifyCurrency" => V2OcrAction::ClassifyCurrency {
            template: step
                .get("template")
                .and_then(JsonValue::as_str)
                .map(str::to_string),
            lines: step.get("lines").map(lower_source),
            pairs: lower_ocr_pairs(step.get("pairs")),
        },
        "sameRowRight" => V2OcrAction::SameRowRight {
            reference: step
                .get("ref")
                .map(lower_index_or_var)
                .unwrap_or(V2IndexOrVar::Lit(0)),
        },
        "nextLineBelow" => V2OcrAction::NextLineBelow {
            reference: step
                .get("ref")
                .map(lower_index_or_var)
                .unwrap_or(V2IndexOrVar::Lit(0)),
        },
        _ => V2OcrAction::Continuation {
            reference: step
                .get("ref")
                .map(lower_index_or_var)
                .unwrap_or(V2IndexOrVar::Lit(0)),
            terminal: step.get("terminal").map(|t| Box::new(lower_when(t))),
        },
    };
    V2OcrSpec {
        as_name: step
            .get("as")
            .and_then(JsonValue::as_str)
            .unwrap_or("")
            .to_string(),
        action,
    }
}

fn lower_validate(step: &JsonValue) -> V2ValidateSpec {
    let checks = step
        .get("checks")
        .and_then(JsonValue::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|chk| {
                    let kind = chk.get("kind").and_then(JsonValue::as_str)?;
                    Some(match kind {
                        "required" => V2Check::Required {
                            reference: lower_var_path_from_value(chk.get("ref")?),
                        },
                        "equals" => {
                            let rv = chk.get("right")?;
                            let right =
                                if let Some(ref_s) = rv.get("ref").and_then(JsonValue::as_str) {
                                    V2Operand::Path(parse_var_path(ref_s).unwrap_or(VarPath {
                                        root: String::new(),
                                        segments: Vec::new(),
                                    }))
                                } else {
                                    lower_literal_operand(rv)
                                };
                            V2Check::Equals {
                                left: lower_var_path_from_value(chk.get("left")?),
                                right,
                            }
                        }
                        "allSame" => V2Check::AllSame {
                            reference: lower_var_path_from_value(chk.get("ref")?),
                            field: chk
                                .get("field")
                                .and_then(JsonValue::as_str)
                                .map(str::to_string),
                            require_non_empty: chk
                                .get("requireNonEmpty")
                                .and_then(JsonValue::as_bool)
                                .unwrap_or(false),
                        },
                        "unique" => V2Check::Unique {
                            reference: lower_var_path_from_value(chk.get("ref")?),
                        },
                        "countEq" => V2Check::CountEq {
                            reference: lower_var_path_from_value(chk.get("ref")?),
                            value: chk.get("value").and_then(JsonValue::as_i64).unwrap_or(0),
                        },
                        "min" => V2Check::Min {
                            reference: lower_var_path_from_value(chk.get("ref")?),
                            value: chk.get("value").and_then(JsonValue::as_i64).unwrap_or(0),
                        },
                        "max" => V2Check::Max {
                            reference: lower_var_path_from_value(chk.get("ref")?),
                            value: chk.get("value").and_then(JsonValue::as_i64).unwrap_or(0),
                        },
                        "present" => V2Check::Present {
                            cond: chk
                                .get("cond")
                                .map(lower_when)
                                .unwrap_or(V2When::AlwaysTrue),
                        },
                        "absent" => V2Check::Absent {
                            cond: chk
                                .get("cond")
                                .map(lower_when)
                                .unwrap_or(V2When::AlwaysTrue),
                        },
                        _ => V2Check::Match {
                            reference: lower_var_path_from_value(chk.get("ref")?),
                            values: chk
                                .get("values")
                                .map(lower_match_values)
                                .unwrap_or_else(|| V2MatchValues::Strings(Vec::new())),
                        },
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    V2ValidateSpec {
        checks,
        on_fail: match step.get("onFail").and_then(JsonValue::as_str) {
            Some("stop") => V2OnFail::Stop,
            _ => V2OnFail::Continue,
        },
        reason: step
            .get("reason")
            .and_then(JsonValue::as_str)
            .map(str::to_string),
    }
}

fn lower_emit(v: &JsonValue, mode: RuleMode) -> V2EmitSpec {
    let target_type = lower_direction_target(
        v.get("type")
            .and_then(JsonValue::as_str)
            .unwrap_or("expense"),
    );
    let page_kind = match v.get("pageKind").and_then(JsonValue::as_str) {
        Some(pk) => lower_page_kind(pk),
        None => match target_type {
            V2DirectionTarget::Expense => PageKind::PaySuccess,
            V2DirectionTarget::Income => PageKind::ReceiveSuccess,
            V2DirectionTarget::Transfer => PageKind::TransferSuccess,
        },
    };
    let time_fallback = match v.get("timeFallback").and_then(JsonValue::as_str) {
        Some("reject") => V2EmitTimeFallback::Reject,
        Some("now") => V2EmitTimeFallback::Now,
        _ if mode == RuleMode::Ocr => V2EmitTimeFallback::Reject,
        _ => V2EmitTimeFallback::Now,
    };
    let source_policy = match v.get("sourcePolicy").and_then(JsonValue::as_str) {
        Some("redPacketIn") => V2SourcePolicy::RedPacketIn,
        Some("redPacketOut") => V2SourcePolicy::RedPacketOut,
        _ => V2SourcePolicy::Default,
    };
    let fb_arr = |k: &str| {
        v.get("fallbacks")
            .and_then(|f| f.get(k))
            .and_then(JsonValue::as_array)
            .map(|a| a.iter().map(lower_var_path_from_value).collect())
            .unwrap_or_default()
    };
    V2EmitSpec {
        target_type,
        amount: v
            .get("amount")
            .and_then(JsonValue::as_str)
            .map(lower_template),
        currency: v
            .get("currency")
            .and_then(JsonValue::as_str)
            .map(lower_template),
        time: v
            .get("time")
            .and_then(JsonValue::as_str)
            .map(lower_template),
        time_fallback,
        merchant: v.get("merchant").and_then(lower_template_ref),
        note: v.get("note").and_then(lower_template_ref),
        account_from: v.get("accountFrom").and_then(lower_template_ref),
        account_to: v.get("accountTo").and_then(lower_template_ref),
        order_id: v.get("orderId").and_then(lower_template_ref),
        category_hint: v.get("categoryHint").and_then(lower_template_ref),
        page_kind,
        source_policy,
        empty: v.get("empty").and_then(JsonValue::as_bool).unwrap_or(false),
        fallbacks: V2EmitFallbacks {
            merchant: fb_arr("merchant"),
            note: fb_arr("note"),
            account_from: fb_arr("accountFrom"),
            account_to: fb_arr("accountTo"),
            order_id: fb_arr("orderId"),
            category_hint: fb_arr("categoryHint"),
        },
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod ir_tests {
    use super::*;

    #[test]
    fn compiles_examples_into_populated_ir() {
        let minimal = include_str!("../../../docs/rules/v2/examples/minimal.json");
        let pack = compile_v2_pack(&crate::v1json::parse(minimal).unwrap()).unwrap();
        assert_eq!(pack.apps.len(), 1);
        let rule = &pack.apps[0].rules[0];
        assert!(!rule.steps.is_empty());
        assert!(!rule.version_group_id.is_empty());

        let full = include_str!("../../../docs/rules/v2/examples/full-features.json");
        let full_pack = compile_v2_pack(&crate::v1json::parse(full).unwrap()).unwrap();
        assert!(!full_pack.defs.tables.is_empty() || !full_pack.defs.values.is_empty());
        assert!(full_pack
            .apps
            .iter()
            .flat_map(|a| a.rules.iter())
            .any(|r| !r.steps.is_empty()));
    }

    #[test]
    fn lowers_standalone_amount_and_extra_activities_and_def_expansion() {
        let ocr_json = r#"{
          "schema": 2, "id": "example.v2.ir", "name": "IR test", "version": 1, "minEngine": 2,
          "defs": {
            "values": { "anchors": ["账单详情", "支付时间"] },
            "selectors": { "base": { "source": "a11y.texts", "where": { "op": "contains", "text": "实付" } } }
          },
          "apps": [
            {
              "packageNames": ["com.tencent.mm"],
              "scenes": [{ "id": "s_ocr", "name": "OCR" }],
              "rules": [{
                "id": "r_ocr", "mode": "ocr", "scene": "s_ocr", "when": {},
                "steps": [
                  { "op": "ocr", "as": "cur", "action": "classifyCurrency", "template": "CNY" },
                  {
                    "op": "extract", "as": "amt", "source": "ocr.lines", "kind": "standaloneAmount",
                    "params": {
                      "excludePairs": [{ "field": "merchant", "labelLine": 0, "valueLines": [1] }],
                      "contextAnchors": { "valueRef": "anchors" }
                    },
                    "onMultiple": "reject"
                  }
                ],
                "emit": { "type": "expense", "empty": true, "timeFallback": "reject" }
              }]
            },
            {
              "packageNames": ["com.eg.android.AlipayGphone"],
              "scenes": [{ "id": "s_a11y", "name": "A11y" }],
              "rules": [{
                "id": "r_a11y", "mode": "a11y", "scene": "s_a11y",
                "when": { "source": "a11y.activity", "op": "in", "values": { "source": "a11y.extraActivities" } },
                "steps": [{ "op": "select", "as": "line", "where": { "def": "base" } }],
                "emit": { "type": "expense", "empty": true }
              }]
            }
          ]
        }"#;
        let pack = compile_v2_pack(&crate::v1json::parse(ocr_json).unwrap()).unwrap();
        let ocr_rule = &pack.apps[0].rules[0];
        assert_eq!(ocr_rule.auto_currency_var.as_deref(), Some("cur"));
        assert!(matches!(
            &ocr_rule.steps[1],
            V2Step::Extract(spec)
                if matches!(
                    &spec.kind,
                    V2ExtractKind::StandaloneAmount {
                        exclude_pairs,
                        context_anchors: Some(V2StringListRef::ValueRef(k)),
                    } if exclude_pairs.len() == 1 && k == "anchors"
                )
        ));
        let a11y_rule = &pack.apps[1].rules[0];
        assert!(matches!(
            &a11y_rule.when,
            V2When::Atom(atom)
                if matches!(
                    atom.as_ref(),
                    V2WhenAtom::InList {
                        negated: false,
                        values: V2InValues::DynamicSource(V2SourceSpec::A11yExtraActivities),
                        ..
                    }
                )
        ));
        assert!(matches!(
            &a11y_rule.steps[0],
            V2Step::Select(sel) if sel.source == V2SourceSpec::A11yTexts && sel.where_clause.is_some()
        ));
    }

    #[test]
    fn lowers_validate_match_ints_equals_literal_branch_emit_mode_and_where_kind() {
        let json = r#"{
          "schema": 2, "id": "example.v2.ir2", "name": "IR2 test", "version": 1, "minEngine": 2,
          "defs": {
            "values": { "codes": [100, 200] },
            "selectors": {
              "child": { "source": "a11y.texts", "where": { "op": "contains", "text": "实付" } },
              "parent": { "where": { "def": "child" }, "anchor": { "at": 0 } }
            }
          },
          "apps": [
            {
              "packageNames": ["com.eg.android.AlipayGphone"],
              "scenes": [{ "id": "s_a11y", "name": "A11y" }],
              "rules": [{
                "id": "r_a11y", "mode": "a11y", "scene": "s_a11y", "when": {},
                "steps": [
                  { "op": "select", "as": "picked", "where": { "def": "parent" } },
                  { "op": "select", "as": "dot", "source": "notice.texts", "where": { "kind": "dotTwo" } },
                  { "op": "extract", "as": "amount", "source": "a11y.texts", "kind": "builtinMoney" },
                  {
                    "op": "validate",
                    "checks": [
                      { "kind": "match", "ref": "amount", "values": [100, 200] },
                      { "kind": "match", "ref": "amount", "values": { "valueRef": "codes" } },
                      { "kind": "match", "ref": "picked", "values": ["实付"] },
                      { "kind": "equals", "left": "picked", "right": "value:amount" },
                      { "kind": "equals", "left": "picked", "right": { "ref": "dot" } }
                    ]
                  }
                ],
                "emit": { "type": "expense", "empty": true }
              }]
            },
            {
              "packageNames": ["com.tencent.mm"],
              "scenes": [{ "id": "s_ocr", "name": "OCR" }],
              "rules": [{
                "id": "r_ocr", "mode": "ocr", "scene": "s_ocr", "when": {},
                "steps": [
                  { "op": "ocr", "as": "cur", "action": "classifyCurrency", "template": "CNY" },
                  {
                    "op": "branch",
                    "when": {},
                    "then": [
                      { "op": "emit", "emit": { "type": "expense", "empty": true, "timeFallback": "reject" } }
                    ]
                  }
                ],
                "emit": { "type": "expense", "empty": true, "timeFallback": "reject" }
              }]
            }
          ]
        }"#;
        let pack = compile_v2_pack(&crate::v1json::parse(json).unwrap()).unwrap();
        let a11y = &pack.apps[0].rules[0];
        // def expansion inherited fields + omitted defaults
        match &a11y.steps[0] {
            V2Step::Select(sel) => {
                assert_eq!(sel.source, V2SourceSpec::A11yTexts);
                assert_eq!(
                    sel.anchor,
                    Some(V2Anchor::Index {
                        at: V2AnchorAt::Index(0)
                    })
                );
                assert_eq!(sel.after_index_missing, V2AfterIndexMissing::Start);
                assert_eq!(sel.sort, V2SelectSort::Input);
                assert_eq!(sel.on_missing, V2OnMissing::Empty);
                assert!(matches!(
                    &sel.where_clause,
                    Some(V2Where::Atom(a))
                        if matches!(
                            a.as_ref(),
                            V2WhenAtom::Text { op: V2TextPredOp::Contains, text, .. } if text == "实付"
                        )
                ));
            }
            other => panic!("expected Select, got {other:?}"),
        }
        // step-explicit source + where.kind
        match &a11y.steps[1] {
            V2Step::Select(sel) => {
                assert_eq!(sel.source, V2SourceSpec::NoticeTexts);
                assert_eq!(sel.where_clause, Some(V2Where::Kind(V2WhereKind::DotTwo)));
            }
            other => panic!("expected Select dotTwo, got {other:?}"),
        }
        // validate match (ints / valueRef / strings) and equals (literal "value:amount" vs {ref})
        match &a11y.steps[3] {
            V2Step::Validate(val) => {
                assert_eq!(val.checks.len(), 5);
                assert!(matches!(
                    &val.checks[0],
                    V2Check::Match { values: V2MatchValues::Ints(nums), .. } if nums == &[100, 200]
                ));
                assert!(matches!(
                    &val.checks[1],
                    V2Check::Match { values: V2MatchValues::ValueRef(k), .. } if k == "codes"
                ));
                assert!(matches!(
                    &val.checks[2],
                    V2Check::Match { values: V2MatchValues::Strings(ss), .. } if ss == &["实付"]
                ));
                assert!(matches!(
                    &val.checks[3],
                    V2Check::Equals { right: V2Operand::StrLit(s), .. } if s == "value:amount"
                ));
                assert!(matches!(
                    &val.checks[4],
                    V2Check::Equals { right: V2Operand::Path(p), .. } if p.root == "dot"
                ));
            }
            other => panic!("expected Validate, got {other:?}"),
        }
        // branch nested emit preserves RuleMode::Ocr timeFallback (explicit reject in validated pack,
        // and default Reject vs Now when lowered directly without timeFallback)
        let ocr = &pack.apps[1].rules[0];
        match &ocr.steps[1] {
            V2Step::Branch(br) => match &br.then_steps[0] {
                V2Step::Emit(em) => assert_eq!(em.time_fallback, V2EmitTimeFallback::Reject),
                other => panic!("expected Emit in branch, got {other:?}"),
            },
            other => panic!("expected Branch, got {other:?}"),
        }
        let branch_no_fb = crate::v1json::parse(
            r#"{ "op": "branch", "when": {}, "then": [ { "op": "emit", "emit": { "type": "expense", "empty": true } } ] }"#,
        )
        .unwrap();
        let empty_defs = DefsEnv::empty();
        match lower_step(&branch_no_fb, RuleMode::Ocr, &empty_defs).unwrap() {
            V2Step::Branch(br) => match &br.then_steps[0] {
                V2Step::Emit(em) => assert_eq!(em.time_fallback, V2EmitTimeFallback::Reject),
                other => panic!("expected Emit in OCR branch, got {other:?}"),
            },
            other => panic!("expected Branch, got {other:?}"),
        }
        match lower_step(&branch_no_fb, RuleMode::A11y, &empty_defs).unwrap() {
            V2Step::Branch(br) => match &br.then_steps[0] {
                V2Step::Emit(em) => assert_eq!(em.time_fallback, V2EmitTimeFallback::Now),
                other => panic!("expected Emit in A11y branch, got {other:?}"),
            },
            other => panic!("expected Branch, got {other:?}"),
        }
    }
}
