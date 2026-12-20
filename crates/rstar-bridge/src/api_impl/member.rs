//! `api_impl::member` — 由 `api.rs` 薄转发调用；公开 DTO/签名见 [`crate::api`]。

use super::core::{with_writable_book_on, with_writable_book_resolved};
use crate::api::*;
use crate::fx;
use rstar_storage::repo::AccountRepo;
use rstar_storage::repo::BookRepo;
use rstar_storage::repo::CategoryRepo;
use rstar_storage::repo::CurrencyRepo;
use rstar_storage::repo::DetailRepo;
use rstar_storage::repo::Member;
use rstar_storage::repo::MemberRepo;
use rstar_storage::repo::Template;
use rstar_storage::repo::TemplateRepo;
use rstar_storage::StorageError;
use rusqlite::Connection;

/// 把来源账本的模板复制到目标账本（按「同类型 + 存活 + 名称唯一」映射账户/分类组/二级分类，
/// 缺失或重名置 0，不自动建项，保留 `budget_exclude`；A06），返回复制条数。
pub(crate) fn copy_templates_to_book(
    source_book_id: i64,
    target_book_id: i64,
) -> Result<i64, BridgeError> {
    with_conn(|conn| copy_templates_to_book_on(conn, source_book_id, target_book_id))
}

/// 连接级 [`copy_templates_to_book`]。
pub(crate) fn copy_templates_to_book_on(
    conn: &Connection,
    source_book_id: i64,
    target_book_id: i64,
) -> Result<i64, StorageError> {
    if source_book_id == target_book_id {
        return Ok(0);
    }
    let src = BookRepo::new(conn).get(source_book_id)?;
    if src.deleted {
        return Err(fx::fx_err(
            "book_deleted",
            format!("book id={source_book_id} is deleted"),
        ));
    }
    with_writable_book_on(conn, target_book_id, |conn| {
        let repo = TemplateRepo::new(conn);
        let source = repo.list_by_book(source_book_id)?;
        let start_sort = repo
            .list_by_book(target_book_id)?
            .last()
            .map_or(0, |t| t.sort + 1);
        // A06: 跨账本复制模板时按「同类型 + 存活 + 名称唯一」映射账户/一级组/二级分类；
        // 缺失或重名一律置 0，绝不自动新建目标账本维度。
        let src_accounts = AccountRepo::new(conn).list_by_book(source_book_id)?;
        let dst_accounts = AccountRepo::new(conn).list_by_book(target_book_id)?;
        let src_acc_map: std::collections::HashMap<i64, (i32, String)> = src_accounts
            .into_iter()
            .map(|a| (a.id, (a.kind, a.name)))
            .collect();
        let mut dst_acc_by_key: std::collections::HashMap<(i32, String), Vec<i64>> =
            std::collections::HashMap::new();
        for a in dst_accounts {
            dst_acc_by_key
                .entry((a.kind, a.name.trim().to_string()))
                .or_default()
                .push(a.id);
        }
        let map_account = |src_id: i64| -> i64 {
            if src_id <= 0 {
                return 0;
            }
            let Some((kind, name)) = src_acc_map.get(&src_id) else {
                return 0;
            };
            let key = (*kind, name.trim().to_string());
            match dst_acc_by_key.get(&key).map(Vec::as_slice) {
                Some([only]) => *only,
                _ => 0,
            }
        };

        let c_repo = CategoryRepo::new(conn);
        let mut src_group_map: std::collections::HashMap<i64, (i32, String)> =
            std::collections::HashMap::new();
        let mut dst_group_by_key: std::collections::HashMap<(i32, String), Vec<i64>> =
            std::collections::HashMap::new();
        let mut src_cat_map: std::collections::HashMap<i64, (i32, i64, String)> =
            std::collections::HashMap::new();
        let mut dst_cat_by_key: std::collections::HashMap<(i32, i64, String), Vec<i64>> =
            std::collections::HashMap::new();
        for dt in 0..=3 {
            for g in c_repo.list_groups(source_book_id, dt)? {
                src_group_map.insert(g.id, (dt, g.name.clone()));
                for c in c_repo.list_categories_by_group(g.id)? {
                    src_cat_map.insert(c.id, (dt, g.id, c.name));
                }
            }
            for g in c_repo.list_groups(target_book_id, dt)? {
                dst_group_by_key
                    .entry((dt, g.name.trim().to_string()))
                    .or_default()
                    .push(g.id);
                for c in c_repo.list_categories_by_group(g.id)? {
                    dst_cat_by_key
                        .entry((dt, g.id, c.name.trim().to_string()))
                        .or_default()
                        .push(c.id);
                }
            }
        }
        let map_group = |src_gid: i64, expected_dt: i32| -> i64 {
            if src_gid <= 0 {
                return 0;
            }
            let Some((dt, name)) = src_group_map.get(&src_gid) else {
                return 0;
            };
            if *dt != expected_dt {
                return 0;
            }
            match dst_group_by_key
                .get(&(*dt, name.trim().to_string()))
                .map(Vec::as_slice)
            {
                Some([only]) => *only,
                _ => 0,
            }
        };
        let map_category = |src_cid: i64, mapped_gid: i64, expected_dt: i32| -> i64 {
            if src_cid <= 0 || mapped_gid <= 0 {
                return 0;
            }
            let Some((dt, _orig_gid, name)) = src_cat_map.get(&src_cid) else {
                return 0;
            };
            if *dt != expected_dt {
                return 0;
            }
            match dst_cat_by_key
                .get(&(*dt, mapped_gid, name.trim().to_string()))
                .map(Vec::as_slice)
            {
                Some([only]) => *only,
                _ => 0,
            }
        };

        let mut copied = 0;
        for (offset, t) in source.into_iter().enumerate() {
            let mut f = rstar_storage::repo::fields_from_json(&t.detail_json);
            let mapped_gid = if f.group_id > 0 {
                map_group(f.group_id, f.detail_type)
            } else if f.category_id > 0 {
                src_cat_map
                    .get(&f.category_id)
                    .map(|(_, gid, _)| map_group(*gid, f.detail_type))
                    .unwrap_or(0)
            } else {
                0
            };
            let mapped_cid = map_category(f.category_id, mapped_gid, f.detail_type);
            f.group_id = mapped_gid;
            f.category_id = mapped_cid;
            f.account_id = map_account(f.account_id);
            f.target_account_id = map_account(f.target_account_id);
            repo.insert(&Template {
                book_id: target_book_id,
                name: t.name,
                detail_json: rstar_storage::repo::fields_to_json(&f),
                sort: start_sort + i64::try_from(offset).unwrap_or(0),
                deleted: false,
                ..Default::default()
            })?;
            copied += 1;
        }
        Ok(copied)
    })
}

/// 列出账本下未删成员（按 id；含 `is_default`）。
pub(crate) fn list_members(book_id: i64) -> Result<Vec<MemberDto>, BridgeError> {
    with_conn(|conn| list_members_on(conn, book_id))
}

/// 连接级 [`list_members`]。
pub(crate) fn list_members_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<MemberDto>, StorageError> {
    Ok(MemberRepo::new(conn)
        .list_by_book(book_id)?
        .into_iter()
        .map(|m| MemberDto {
            id: m.id,
            book_id: m.book_id,
            name: m.name,
            is_default: m.is_default,
            avatar_path: m.avatar_path.unwrap_or_default(),
            deleted: m.deleted,
        })
        .collect())
}

/// 新建成员，返回新 id（`is_default=true` 时自动取消同账本其他默认成员）。
pub(crate) fn insert_member(
    book_id: i64,
    name: String,
    is_default: bool,
) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_member_on(conn, book_id, name, is_default))
}

/// 连接级 [`insert_member`]。
pub(crate) fn insert_member_on(
    conn: &Connection,
    book_id: i64,
    name: String,
    is_default: bool,
) -> Result<i64, StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("成员名不能为空".into()));
    }
    with_writable_book_on(conn, book_id, |conn| {
        MemberRepo::new(conn).insert(&Member {
            book_id,
            name,
            is_default,
            deleted: false,
            ..Default::default()
        })
    })
}

/// 成员改名 / 改默认标记（`is_default=true` 时取消同账本其他默认成员）。
pub(crate) fn update_member(id: i64, name: String, is_default: bool) -> Result<(), BridgeError> {
    with_conn(|conn| update_member_on(conn, id, name, is_default))
}

/// 连接级 [`update_member`]。
pub(crate) fn update_member_on(
    conn: &Connection,
    id: i64,
    name: String,
    is_default: bool,
) -> Result<(), StorageError> {
    let name = name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("成员名不能为空".into()));
    }
    let mut m = MemberRepo::new(conn).get(id)?;
    with_writable_book_on(conn, m.book_id, |tx| {
        m.name = name;
        m.is_default = is_default;
        MemberRepo::new(tx).update(&m)
    })
}

/// 设置或清除成员头像（空串 = 清除）。
pub(crate) fn set_member_avatar(id: i64, avatar_path: String) -> Result<(), BridgeError> {
    with_conn(|conn| set_member_avatar_on(conn, id, avatar_path))
}

/// 连接级 [`set_member_avatar`]。
pub(crate) fn set_member_avatar_on(
    conn: &Connection,
    id: i64,
    avatar_path: String,
) -> Result<(), StorageError> {
    let mut m = MemberRepo::new(conn).get(id)?;
    with_writable_book_on(conn, m.book_id, |tx| {
        let trimmed = avatar_path.trim();
        if trimmed.chars().count() > 300 {
            return Err(StorageError::Invalid("头像路径过长".into()));
        }
        m.avatar_path = (!trimmed.is_empty()).then(|| trimmed.to_string());
        MemberRepo::new(tx).update(&m)
    })
}

/// 软删成员。
pub(crate) fn soft_delete_member(id: i64) -> Result<(), BridgeError> {
    with_conn(|conn| soft_delete_member_on(conn, id))
}

/// 连接级 [`soft_delete_member`]。
pub(crate) fn soft_delete_member_on(conn: &Connection, id: i64) -> Result<(), StorageError> {
    let book_id = MemberRepo::new(conn).get(id)?.book_id;
    with_writable_book_on(conn, book_id, |conn| MemberRepo::new(conn).soft_delete(id))
}

/// 模板行 → DTO（解析快照 JSON；未知字段忽略）。
pub(crate) fn template_dto_of(t: &Template) -> TemplateDto {
    let f = rstar_storage::repo::fields_from_json(&t.detail_json);
    TemplateDto {
        id: t.id,
        book_id: t.book_id,
        name: t.name.clone(),
        sort: t.sort,
        detail_type: i64::from(f.detail_type),
        amount_cents: f.amount_cents,
        currency_amount_cents: f.currency_amount_cents.unwrap_or(0),
        currency_id: f.currency_id,
        currency_rate_x1000: f.currency_rate_x1000,
        group_id: f.group_id,
        category_id: f.category_id,
        account_id: f.account_id,
        target_account_id: f.target_account_id,
        remark: f.remark,
    }
}

/// 列出账本下未删模板（按 sort、id）。
pub(crate) fn list_templates(book_id: i64) -> Result<Vec<TemplateDto>, BridgeError> {
    with_conn(|conn| list_templates_on(conn, book_id))
}

/// 连接级 [`list_templates`]。
pub(crate) fn list_templates_on(
    conn: &Connection,
    book_id: i64,
) -> Result<Vec<TemplateDto>, StorageError> {
    Ok(TemplateRepo::new(conn)
        .list_by_book(book_id)?
        .iter()
        .map(template_dto_of)
        .collect())
}

/// 新建或编辑模板（单行写入；返回模板 id）。
pub(crate) fn save_template(input: TemplateSaveInput) -> Result<i64, BridgeError> {
    with_conn(|conn| save_template_on(conn, input))
}

/// 连接级 [`save_template`]。
pub(crate) fn save_template_on(
    conn: &Connection,
    input: TemplateSaveInput,
) -> Result<i64, StorageError> {
    let name = input.name.trim().to_string();
    if name.is_empty() {
        return Err(StorageError::Invalid("模板名不能为空".into()));
    }
    if !(0..=3).contains(&input.detail_type) {
        return Err(StorageError::Invalid(format!(
            "非法模板账单类型: {}",
            input.detail_type
        )));
    }
    if input.amount_cents < 0 {
        return Err(StorageError::Invalid("模板金额不能为负".into()));
    }
    let repo = TemplateRepo::new(conn);
    let existing = if input.edit_id > 0 {
        Some(repo.get(input.edit_id)?)
    } else {
        None
    };
    let effective_book_id = existing.as_ref().map_or(input.book_id, |t| t.book_id);
    with_writable_book_on(conn, effective_book_id, |conn| {
        if input.currency_id != 0 {
            let currency = CurrencyRepo::new(conn)
                .get(input.currency_id)
                .map_err(|e| match e {
                    StorageError::NotFound(..) => fx::fx_err(
                        "currency_not_found",
                        format!("currency id={}", input.currency_id),
                    ),
                    other => other,
                })?;
            if currency.deleted {
                return Err(fx::fx_err(
                    "currency_not_found",
                    format!("currency id={}", input.currency_id),
                ));
            }
            if currency.decimals_unknown || (currency.decimals != 0 && currency.decimals != 2) {
                return Err(fx::fx_err(
                    "decimals_unsupported",
                    format!("currency {} decimals unsupported", currency.code),
                ));
            }
            if !currency.enabled {
                return Err(fx::fx_err(
                    "currency_disabled",
                    format!("currency {} is disabled", currency.code),
                ));
            }
        }
        let preserved_budget_exclude = existing
            .as_ref()
            .map(|t| rstar_storage::repo::fields_from_json(&t.detail_json).budget_exclude)
            .unwrap_or(false);
        let fields = rstar_storage::repo::TemplateFields {
            detail_type: input.detail_type as i32,
            // 外部旧调用保存外币模板时保留所选币种原币金额；UI 新模板与提取模板固定
            // 主币 identity。汇率由明细保存时按交易日重算。
            amount_cents: input.amount_cents,
            currency_amount_cents: (input.currency_id != 0).then_some(input.amount_cents),
            currency_id: input.currency_id,
            currency_rate_x1000: 1000,
            group_id: input.group_id,
            category_id: input.category_id,
            account_id: input.account_id,
            target_account_id: input.target_account_id,
            remark: input.remark,
            budget_exclude: preserved_budget_exclude,
        };
        if let Some(mut t) = existing {
            // 模板不跨账本移动：编辑只改内容。
            t.name = name;
            t.detail_json = rstar_storage::repo::fields_to_json(&fields);
            repo.update(&t)?;
            Ok(t.id)
        } else {
            repo.insert(&Template {
                book_id: input.book_id,
                name,
                detail_json: rstar_storage::repo::fields_to_json(&fields),
                ..Default::default()
            })
        }
    })
}

/// 从一笔明细提取模板（只复制白名单字段）。
///
/// 旧外币明细的币种与原币快照不复制，固定按当前账本主币 identity 保存；
/// 明确不复制：退款、实际支付/还款日、报销状态、预付/对账状态、来源主键、
/// 成员分摊（成员是历史归属，不是记账表单的默认值）。
pub(crate) fn insert_template_from_detail(
    detail_id: i64,
    name: String,
) -> Result<i64, BridgeError> {
    with_conn(|conn| insert_template_from_detail_on(conn, detail_id, name))
}

/// 连接级 [`insert_template_from_detail`]。
pub(crate) fn insert_template_from_detail_on(
    conn: &Connection,
    detail_id: i64,
    name: String,
) -> Result<i64, StorageError> {
    let d = DetailRepo::new(conn).get(detail_id)?;
    if d.deleted {
        return Err(StorageError::Invalid("已删除的明细不能存为模板".into()));
    }
    with_writable_book_on(conn, d.book_id, |conn| {
        let fields = rstar_storage::repo::fields_from_detail(&d);
        TemplateRepo::new(conn).insert(&Template {
            book_id: d.book_id,
            name,
            detail_json: rstar_storage::repo::fields_to_json(&fields),
            ..Default::default()
        })
    })
}

/// 软删模板。
pub(crate) fn soft_delete_template(id: i64) -> Result<(), BridgeError> {
    with_writable_book_resolved(
        |conn| {
            conn.query_row("SELECT book_id FROM templates WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .map_err(|e| match e {
                rusqlite::Error::QueryReturnedNoRows => StorageError::NotFound(id, "templates"),
                other => other.into(),
            })
        },
        |tx| TemplateRepo::new(tx).soft_delete(id),
    )
}
