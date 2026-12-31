//! Item 74：分类检查（inspect_categories）与批量软删（soft_delete_category_items）回归。
//!
//! 全部使用合成内存/临时库数据，不触碰真实账单或外部文件。

#![allow(clippy::unwrap_used, clippy::expect_used)]

use super::*;

use rstar_storage::repo::budget::{Budget, BudgetRepo};
use rstar_storage::repo::category::{
    CATEGORY_CHECK_NODE_CATEGORY, CATEGORY_CHECK_NODE_GROUP, CATEGORY_ISSUE_BLANK_LIKE,
    CATEGORY_ISSUE_BOOK_MISMATCH, CATEGORY_ISSUE_DUP_CATEGORY, CATEGORY_ISSUE_DUP_GROUP,
    CATEGORY_ISSUE_ORPHAN_DELETED, CATEGORY_ISSUE_ORPHAN_MISSING, CATEGORY_ISSUE_TYPE_MISMATCH,
};
use rstar_storage::repo::Detail;
use rstar_storage::repo::DetailRepo;
use rstar_storage::seed::DEFAULT_BOOK_ID;

const BOOK: i64 = DEFAULT_BOOK_ID;

fn add_book(conn: &Connection, name: &str, deleted: bool) -> i64 {
    conn.execute(
        "INSERT INTO books(name, currency_id, currency_audit, month_start, deleted)
         VALUES (?1, 0, 0, 1, ?2)",
        rusqlite::params![name, deleted as i64],
    )
    .unwrap();
    conn.last_insert_rowid()
}

fn raw_group(conn: &Connection, book_id: i64, detail_type: i64, name: &str, deleted: bool) -> i64 {
    conn.execute(
        "INSERT INTO type_groups(book_id, detail_type, name, deleted) VALUES (?1, ?2, ?3, ?4)",
        rusqlite::params![book_id, detail_type, name, deleted as i64],
    )
    .unwrap();
    conn.last_insert_rowid()
}

fn raw_category(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    group_id: i64,
    name: &str,
    deleted: bool,
) -> i64 {
    conn.execute(
        "INSERT INTO categories(book_id, detail_type, group_id, name, deleted)
         VALUES (?1, ?2, ?3, ?4, ?5)",
        rusqlite::params![book_id, detail_type, group_id, name, deleted as i64],
    )
    .unwrap();
    conn.last_insert_rowid()
}

fn raw_category_without_parent(
    conn: &Connection,
    book_id: i64,
    detail_type: i64,
    group_id: i64,
    name: &str,
) -> i64 {
    conn.execute_batch("PRAGMA foreign_keys = OFF;").unwrap();
    let id = raw_category(conn, book_id, detail_type, group_id, name, false);
    conn.execute_batch("PRAGMA foreign_keys = ON;").unwrap();
    id
}

fn node_of(report: &CategoryCheckReportDto, kind: i64, id: i64) -> Option<&CategoryCheckNodeDto> {
    report
        .nodes
        .iter()
        .find(|n| n.node_kind == kind && n.id == id)
}

fn cleanup(
    conn: &Connection,
    scope_book_id: i64,
    group_ids: Vec<i64>,
    category_ids: Vec<i64>,
) -> Result<CategoryCleanupResultDto, StorageError> {
    soft_delete_category_items_on(
        conn,
        CategoryCleanupRequestDto {
            scope_book_id,
            group_ids,
            category_ids,
        },
    )
}

#[test]
fn inspect_duplicate_groups_categories_keys_and_descendants() {
    let conn = seeded();
    let book = add_book(&conn, "检查本A", false);
    let other_book = add_book(&conn, "检查本B", false);

    // 同类型一级组重名（trim 后相同，名称按 Uri.encodeComponent 编码）。
    let g1 = raw_group(&conn, book, 0, "  重名组 ", false);
    let g2 = raw_group(&conn, book, 0, "重名组", false);
    // 同名一级组在另一类型合法：不应报 dup_group。
    let _cross_type_group = raw_group(&conn, book, 1, "重名组", false);
    // 跨账本同名组也不报。
    let _other_book_group = raw_group(&conn, other_book, 0, "重名组", false);

    // 跨 live 组的同名二级分类（trim 后相同含空格/冒号/斜杠/中文）。
    let cg1 = raw_group(&conn, book, 0, "组一", false);
    let cg2 = raw_group(&conn, book, 0, "组二", false);
    let c1 = raw_category(&conn, book, 0, cg1, " 午餐:A/B ", false);
    let c2 = raw_category(&conn, book, 0, cg2, "午餐:A/B", false);
    // 跨类型同名二级分类合法。
    let cg_type1 = raw_group(&conn, book, 1, "收入组", false);
    let _cross_type_cat = raw_category(&conn, book, 1, cg_type1, "午餐:A/B", false);

    // descendant_live_count：2 live + 1 deleted 子分类，且组本身重名以进入报告。
    let desc_g1 = raw_group(&conn, book, 0, "带子组", false);
    let desc_g2 = raw_group(&conn, book, 0, "带子组", false);
    let _d1 = raw_category(&conn, book, 0, desc_g1, "子一", false);
    let _d2 = raw_category(&conn, book, 0, desc_g1, "子二", false);
    let _d3 = raw_category(&conn, book, 0, desc_g1, "已删子", true);
    let _d4 = raw_category(&conn, book, 0, desc_g2, "组二子", false);

    let report = inspect_categories_on(&conn, book).unwrap();
    assert_eq!(report.scope_book_id, book);
    assert!(report.scope_writable);
    assert!(report.nodes.iter().all(|n| !n.issues.is_empty()));

    let n_g1 = node_of(&report, CATEGORY_CHECK_NODE_GROUP, g1).unwrap();
    let n_g2 = node_of(&report, CATEGORY_CHECK_NODE_GROUP, g2).unwrap();
    assert_eq!(n_g1.issues, vec![CATEGORY_ISSUE_DUP_GROUP]);
    assert_eq!(n_g2.issues, vec![CATEGORY_ISSUE_DUP_GROUP]);
    let expected_group_key = format!("group:{book}:0:%E9%87%8D%E5%90%8D%E7%BB%84");
    assert_eq!(
        n_g1.duplicate_group_key.as_deref(),
        Some(expected_group_key.as_str())
    );
    assert_eq!(
        n_g2.duplicate_group_key.as_deref(),
        Some(expected_group_key.as_str())
    );
    assert_eq!(n_g1.stored_book_id, book);
    assert_eq!(n_g1.scope_book_id, book);
    assert_eq!(n_g1.effective_detail_type, 0);
    assert_eq!(n_g1.parent_group_id, 0);
    assert!(!n_g1.parent_exists && !n_g1.parent_deleted);

    let n_c1 = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, c1).unwrap();
    let n_c2 = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, c2).unwrap();
    assert_eq!(n_c1.issues, vec![CATEGORY_ISSUE_DUP_CATEGORY]);
    assert_eq!(n_c2.issues, vec![CATEGORY_ISSUE_DUP_CATEGORY]);
    let expected_cat_key = format!("cat:{book}:0:%E5%8D%88%E9%A4%90%3AA%2FB");
    assert_eq!(
        n_c1.duplicate_group_key.as_deref(),
        Some(expected_cat_key.as_str())
    );
    assert_eq!(
        n_c2.duplicate_group_key.as_deref(),
        Some(expected_cat_key.as_str())
    );
    assert_eq!(n_c1.parent_group_id, cg1);
    assert_eq!(n_c1.parent_group_name, "组一");
    assert!(n_c1.parent_exists);
    assert!(!n_c1.parent_deleted);
    assert_eq!(n_c1.stored_book_id, book);
    assert_eq!(n_c1.scope_book_id, book);
    assert_eq!(n_c1.effective_detail_type, 0);
    assert_eq!(n_c1.descendant_live_count, 0);
    assert!(n_c1.deletable);

    let n_desc = node_of(&report, CATEGORY_CHECK_NODE_GROUP, desc_g1).unwrap();
    assert_eq!(n_desc.descendant_live_count, 2);
    assert_eq!(n_desc.issues, vec![CATEGORY_ISSUE_DUP_GROUP]);

    // 跨类型同名不报：收入组下的同名分类没有出现在报告里。
    assert!(node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, _cross_type_cat).is_none());
    // 其他账本检查看不到本账本的节点。
    let other_report = inspect_categories_on(&conn, other_book).unwrap();
    assert!(other_report.nodes.is_empty());
}

#[test]
fn inspect_used_detail_count_and_sample_children_fields() {
    let conn = seeded();
    let book = add_book(&conn, "计数本", false);
    let g1 = raw_group(&conn, book, 0, "重复组", false);
    let g2 = raw_group(&conn, book, 0, "重复组", false);
    let c1 = raw_category(&conn, book, 0, g1, "子一", false);
    let c2 = raw_category(&conn, book, 0, g1, "子二", false);
    let _c3 = raw_category(&conn, book, 0, g1, "子三", false);
    let c4 = raw_category(&conn, book, 0, g1, "子四", false);
    let c_deleted = raw_category(&conn, book, 0, g1, "已删子", true);

    let dg1 = raw_group(&conn, book, 0, "分类组甲", false);
    let dg2 = raw_group(&conn, book, 0, "分类组乙", false);
    let dup1 = raw_category(&conn, book, 0, dg1, "重复类", false);
    let _dup2 = raw_category(&conn, book, 0, dg2, "重复类", false);

    let add_detail = |category_id: i64, deleted: bool| {
        DetailRepo::new(&conn)
            .insert(&Detail {
                book_id: book,
                detail_type: 0,
                time_ms: 1_000,
                amount_cents: 100,
                currency_id: 0,
                currency_rate_x1000: 1000,
                category_id: Some(category_id),
                deleted,
                last_update_ms: 1_000,
                ..Default::default()
            })
            .unwrap();
    };
    add_detail(c1, false);
    add_detail(c1, false);
    add_detail(c1, true);
    add_detail(c2, false);
    add_detail(c4, false);
    add_detail(c_deleted, false);
    for _ in 0..5 {
        add_detail(dup1, false);
    }

    let report = inspect_categories_on(&conn, book).unwrap();
    let n_g1 = node_of(&report, CATEGORY_CHECK_NODE_GROUP, g1).unwrap();
    assert_eq!(n_g1.descendant_live_count, 4);
    assert_eq!(n_g1.used_detail_count, 4);
    assert_eq!(n_g1.sample_children, vec!["子一", "子二", "子三"]);
    let n_g2 = node_of(&report, CATEGORY_CHECK_NODE_GROUP, g2).unwrap();
    assert_eq!(n_g2.used_detail_count, 0);
    assert!(n_g2.sample_children.is_empty());
    let n_dup1 = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, dup1).unwrap();
    assert_eq!(n_dup1.used_detail_count, 5);
    assert!(n_dup1.sample_children.is_empty());
}

#[test]
fn inspect_blank_like_only_and_trim_only_rules() {
    let conn = seeded();
    let book = add_book(&conn, "空白本", false);
    let g = raw_group(&conn, book, 0, "正常组", false);

    let blank_names = [
        "   ",
        "\t\n",
        "\u{3000}",
        "\u{00A0}",
        "\u{200B}",
        "\u{200C}\u{200D}\u{FEFF} ",
    ];
    let mut blank_ids = Vec::new();
    for name in blank_names {
        // 全角/NBSP/空白等 trim 后为空，不会互相判重。
        let cid = raw_category(&conn, book, 0, g, name, false);
        blank_ids.push(cid);
    }
    // 仅首尾空白的可读名称：不报、不删、不提示。
    let trimmed = raw_category(&conn, book, 0, g, "  正常名  ", false);
    // 可见文本夹零宽字符：不报。
    let zero_inside = raw_category(&conn, book, 0, g, "午\u{200B}餐", false);

    let report = inspect_categories_on(&conn, book).unwrap();
    for cid in &blank_ids {
        let node = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, *cid)
            .unwrap_or_else(|| panic!("空白名称节点未报告: {cid}"));
        assert!(
            node.issues.contains(&CATEGORY_ISSUE_BLANK_LIKE),
            "{:?}",
            node.issues
        );
        assert_eq!(node.duplicate_group_key, None, "空白节点 key 必须为 null");
    }
    assert!(node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, trimmed).is_none());
    assert!(node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, zero_inside).is_none());

    // 空白一级组同样报 blank_like 且 key=null。
    let blank_group = raw_group(&conn, book, 1, "\u{3000} ", false);
    let report = inspect_categories_on(&conn, book).unwrap();
    let node = node_of(&report, CATEGORY_CHECK_NODE_GROUP, blank_group).unwrap();
    assert_eq!(node.issues, vec![CATEGORY_ISSUE_BLANK_LIKE]);
    assert_eq!(node.duplicate_group_key, None);

    // 两个相同零宽-only 名称可命中重名，但 key 仍因空白为 null。
    let zg1 = raw_group(&conn, book, 2, "\u{200B}", false);
    let zg2 = raw_group(&conn, book, 2, "\u{200B}", false);
    let report = inspect_categories_on(&conn, book).unwrap();
    for gid in [zg1, zg2] {
        let node = node_of(&report, CATEGORY_CHECK_NODE_GROUP, gid).unwrap();
        assert!(node.issues.contains(&CATEGORY_ISSUE_BLANK_LIKE));
        assert_eq!(node.duplicate_group_key, None);
    }
}

#[test]
fn inspect_orphans_parent_flags_and_not_duplicate() {
    let conn = seeded();
    let book = add_book(&conn, "孤儿本", false);
    let live_group = raw_group(&conn, book, 0, "正常父组", false);
    // 同名的 live 兄弟（健康，不报），孤儿即使同名也不参与判重。
    let _sibling = raw_category(&conn, book, 0, live_group, "同名孤儿", false);
    let orphan_missing = raw_category_without_parent(&conn, book, 0, 987_654_321, "同名孤儿");

    let deleted_group = raw_group(&conn, book, 0, "已删父组", false);
    let orphan_deleted = raw_category(&conn, book, 0, deleted_group, "同名孤儿二", false);
    let _sibling2 = raw_category(&conn, book, 0, live_group, "同名孤儿二", false);
    // 只软删父组、不级联子分类，构造父组已删的 live 分类。
    conn.execute(
        "UPDATE type_groups SET deleted = 1 WHERE id = ?1",
        [deleted_group],
    )
    .unwrap();

    let report = inspect_categories_on(&conn, book).unwrap();

    let n_missing = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, orphan_missing).unwrap();
    assert_eq!(n_missing.issues, vec![CATEGORY_ISSUE_ORPHAN_MISSING]);
    assert!(!n_missing.parent_exists);
    assert!(!n_missing.parent_deleted);
    assert_eq!(n_missing.parent_group_id, 987_654_321);
    assert_eq!(n_missing.parent_group_name, "");
    assert_eq!(n_missing.duplicate_group_key, None);
    assert_eq!(n_missing.scope_book_id, book);
    assert_eq!(n_missing.effective_detail_type, 0);
    assert!(n_missing.deletable);

    let n_deleted = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, orphan_deleted).unwrap();
    assert_eq!(n_deleted.issues, vec![CATEGORY_ISSUE_ORPHAN_DELETED]);
    assert!(n_deleted.parent_exists);
    assert!(n_deleted.parent_deleted);
    assert_eq!(n_deleted.parent_group_name, "已删父组");
    assert_eq!(n_deleted.duplicate_group_key, None);
    assert!(n_deleted.deletable);

    // 软删节点本身不报；父组已删也不应作为一级组节点进入报告。
    assert!(node_of(&report, CATEGORY_CHECK_NODE_GROUP, deleted_group).is_none());
}

#[test]
fn inspect_mismatch_fallback_and_multi_issue_single_node() {
    let conn = seeded();
    let book = add_book(&conn, "归属本", false);
    let book_b = add_book(&conn, "归属本B", false);
    let group = raw_group(&conn, book, 0, "父组", false);

    // 分类存储账本与父组不一致：归父组 scope，book_mismatch 不可删。
    let book_mismatch = raw_category(&conn, book_b, 0, group, "跨本分类", false);
    // 分类 detail_type 与父组不一致：type_mismatch 可删。
    let type_mismatch = raw_category(&conn, book, 1, group, "类型不一致", false);
    // 同时命中 book_mismatch + type_mismatch，单节点多 issue 且升序。
    let both = raw_category(&conn, book_b, 1, group, "双异常", false);
    // 与 live 父组下其它分类重名 + book_mismatch：单节点 issues [2,6] 且 key 非空。
    let dup_mismatch_a = raw_category(&conn, book, 0, group, "重名且跨本", false);
    let dup_mismatch_b = raw_category(&conn, book_b, 0, group, "重名且跨本", false);
    // 空白 + 孤儿缺失：单节点 issues [3,4]。
    let blank_orphan = raw_category_without_parent(&conn, book, 2, 777_777_777, "  ");

    // 孤儿回退自身存储值：stored book=book_b type=1，只在 scope=book_b 报出。
    let fallback_orphan = raw_category_without_parent(&conn, book_b, 1, 888_888_888, "回退孤儿");

    let report = inspect_categories_on(&conn, book).unwrap();
    let n_bm = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, book_mismatch).unwrap();
    assert_eq!(n_bm.issues, vec![CATEGORY_ISSUE_BOOK_MISMATCH]);
    assert_eq!(n_bm.stored_book_id, book_b);
    assert_eq!(n_bm.scope_book_id, book);
    assert_eq!(n_bm.effective_detail_type, 0);
    assert!(n_bm.parent_exists);
    assert!(!n_bm.parent_deleted);
    assert!(!n_bm.deletable);

    let n_tm = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, type_mismatch).unwrap();
    assert_eq!(n_tm.issues, vec![CATEGORY_ISSUE_TYPE_MISMATCH]);
    assert_eq!(n_tm.stored_detail_type, 1);
    assert_eq!(n_tm.effective_detail_type, 0);
    assert!(n_tm.deletable);

    let n_both = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, both).unwrap();
    assert_eq!(
        n_both.issues,
        vec![CATEGORY_ISSUE_BOOK_MISMATCH, CATEGORY_ISSUE_TYPE_MISMATCH]
    );
    assert!(!n_both.deletable);

    let n_dma = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, dup_mismatch_a).unwrap();
    let n_dmb = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, dup_mismatch_b).unwrap();
    assert_eq!(n_dma.issues, vec![CATEGORY_ISSUE_DUP_CATEGORY]);
    assert_eq!(
        n_dmb.issues,
        vec![CATEGORY_ISSUE_DUP_CATEGORY, CATEGORY_ISSUE_BOOK_MISMATCH]
    );
    assert!(n_dma.duplicate_group_key.is_some());
    assert!(n_dma.deletable);
    assert!(!n_dmb.deletable);

    let n_bo = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, blank_orphan).unwrap();
    assert_eq!(
        n_bo.issues,
        vec![CATEGORY_ISSUE_BLANK_LIKE, CATEGORY_ISSUE_ORPHAN_MISSING]
    );
    assert_eq!(n_bo.duplicate_group_key, None);

    // 孤儿只在其自身 scope（book_b）出现；book 的检查不含它。
    assert!(node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, fallback_orphan).is_none());
    let report_b = inspect_categories_on(&conn, book_b).unwrap();
    let n_fb = node_of(&report_b, CATEGORY_CHECK_NODE_CATEGORY, fallback_orphan).unwrap();
    assert_eq!(n_fb.issues, vec![CATEGORY_ISSUE_ORPHAN_MISSING]);
    assert_eq!(n_fb.stored_book_id, book_b);
    assert_eq!(n_fb.scope_book_id, book_b);
    assert_eq!(n_fb.stored_detail_type, 1);
    assert_eq!(n_fb.effective_detail_type, 1);
    assert!(n_fb.deletable);
    // 归父组 scope 的 book_mismatch 分类不出现在其存储账本 book_b 的报告里。
    assert!(node_of(&report_b, CATEGORY_CHECK_NODE_CATEGORY, book_mismatch).is_none());
}

#[test]
fn inspect_empty_groups_soft_deleted_and_scope_readonly() {
    let conn = seeded();
    let book = add_book(&conn, "只读本", false);
    let g = raw_group(&conn, book, 0, "唯一空组", false);
    let deleted_group = raw_group(&conn, book, 0, "已删组", true);
    let _deleted_cat = raw_category(&conn, book, 0, g, "已删分类", true);
    let blank_g = raw_group(&conn, book, 0, "  ", false);
    let blank_dup = raw_group(&conn, book, 0, "\u{200B}", false);
    let _blank_dup2 = raw_group(&conn, book, 0, "\u{200B}", false);

    // 空组（唯一非空正常名）不报；软删节点不报；只读账本仍返回报告。
    let read_only_book = add_book(&conn, "已删账本", true);
    let ro_g = raw_group(&conn, read_only_book, 0, "只读组", false);
    let ro_dup_a = raw_category(&conn, read_only_book, 0, ro_g, "重复", false);
    let ro_dup_b = raw_category(&conn, read_only_book, 0, ro_g, "重复", false);

    let report = inspect_categories_on(&conn, read_only_book).unwrap();
    assert!(!report.scope_writable);
    assert_eq!(report.scope_book_id, read_only_book);
    assert_eq!(report.nodes.len(), 2);
    assert!(report.nodes.iter().all(|n| !n.deletable));
    assert!(node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, ro_dup_a).is_some());
    assert!(node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, ro_dup_b).is_some());

    // 旧非 RMB 待审计账本同样只读报告、不报错。
    let (legacy_book, _acc, legacy_gid, _legacy_cid) = make_legacy_audit_book(&conn, "旧外币本");
    let _legacy_blank = raw_category(&conn, legacy_book, 0, legacy_gid, " ", false);
    let legacy_report = inspect_categories_on(&conn, legacy_book).unwrap();
    assert!(!legacy_report.scope_writable);
    assert!(!legacy_report.nodes.is_empty());
    assert!(legacy_report.nodes.iter().all(|n| !n.deletable));

    // 仅 book_not_found 报错。
    let missing = inspect_categories_on(&conn, 9_999_999).unwrap_err();
    assert!(
        missing.to_string().contains("FX_ERR:book_not_found:"),
        "{}",
        missing
    );

    // 空库（只有空组）返回空 nodes。
    let _ = deleted_group;
    let _ = blank_g;
    let _ = blank_dup;
    let empty_book = add_book(&conn, "空库", false);
    let empty = inspect_categories_on(&conn, empty_book).unwrap();
    assert!(empty.scope_writable);
    assert!(empty.nodes.is_empty());
}

#[test]
fn inspect_sorted_only_issue_nodes_and_clean_seed_empty() {
    let conn = seeded();
    // 默认种子库健康：空报告。
    let seeded_report = inspect_categories_on(&conn, BOOK).unwrap();
    assert!(seeded_report.scope_writable);
    assert!(seeded_report.nodes.is_empty());

    let book = add_book(&conn, "排序本", false);
    let g0 = raw_group(&conn, book, 0, "b组", false);
    let g0dup = raw_group(&conn, book, 0, "a组", false);
    let g0dup2 = raw_group(&conn, book, 0, "a组", false);
    let _healthy = raw_category(&conn, book, 0, g0, "健康分类", false);
    let _blank0 = raw_category(&conn, book, 0, g0, " ", false);
    let _blank0b = raw_category(&conn, book, 0, g0dup, " ", false);
    let g1 = raw_group(&conn, book, 1, "收入组", false);
    let _blank1 = raw_category(&conn, book, 1, g1, "\u{3000}", false);
    let _blank1b = raw_category(&conn, book, 1, g1, "\u{00A0}", false);
    // 第二个同类型空白组以保证该类型至少一个空白组节点排序。
    let _blank_group1 = raw_group(&conn, book, 1, "  ", false);

    let report = inspect_categories_on(&conn, book).unwrap();
    assert!(report.nodes.iter().all(|n| !n.issues.is_empty()));
    let keys: Vec<(i64, i64, String, i64)> = report
        .nodes
        .iter()
        .map(|n| {
            (
                n.effective_detail_type,
                n.node_kind,
                n.name.trim().to_string(),
                n.id,
            )
        })
        .collect();
    let mut sorted = keys.clone();
    sorted.sort();
    assert_eq!(
        keys, sorted,
        "报告必须按 (effective_detail_type, node_kind, trim(name), id) 排序"
    );
    assert!(report.nodes.len() >= 2);
    let _ = (g0dup, g0dup2, _blank0, _blank0b, _blank1, _blank1b);
    let _ = _healthy;
}

#[test]
fn inspect_snapshot_consistent_while_second_connection_writes() {
    let dir = unique_temp_dir("item74-snapshot");
    let path = dir.join("ledger.db");
    let conn = rstar_storage::open_new(&path).unwrap();
    seed::seed_default_data(&conn).unwrap();
    let gid = raw_group(&conn, BOOK, 0, "并发组", false);
    let _first = raw_category(&conn, BOOK, 0, gid, "并发重名", false);

    let writer = rstar_storage::open(&path).unwrap();
    let tx =
        rusqlite::Transaction::new_unchecked(&writer, rusqlite::TransactionBehavior::Immediate)
            .unwrap();
    CategoryRepo::new(&tx)
        .insert_category(&Category {
            book_id: BOOK,
            detail_type: 0,
            group_id: gid,
            name: "并发重名".into(),
            ..Default::default()
        })
        .unwrap();
    // 第二连接持未提交写入期间，检查读取固定快照，不出现半态。
    let during = inspect_categories_on(&conn, BOOK).unwrap();
    assert!(during.nodes.is_empty(), "{:?}", during.nodes);
    tx.commit().unwrap();
    let after = inspect_categories_on(&conn, BOOK).unwrap();
    assert_eq!(after.nodes.len(), 2);
    assert!(after
        .nodes
        .iter()
        .all(|n| n.issues == vec![CATEGORY_ISSUE_DUP_CATEGORY]));
    drop(conn);
    drop(writer);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn cleanup_empty_selection_zero_and_dedupe_result() {
    let conn = seeded();
    let book = add_book(&conn, "去重本", false);
    let g = raw_group(&conn, book, 0, "组", false);
    let _g_dup = raw_group(&conn, book, 0, "组", false);
    let other_g = raw_group(&conn, book, 0, "其他组", false);
    let c1 = raw_category(&conn, book, 0, g, "一", false);
    let _c1_dup = raw_category(&conn, book, 0, other_g, "一", false);
    let c2 = raw_category(&conn, book, 0, g, "二", false);

    let empty = cleanup(&conn, book, vec![], vec![]).unwrap();
    assert_eq!(empty.affected_groups, 0);
    assert_eq!(empty.affected_categories, 0);
    assert!(empty.affected_group_ids.is_empty());
    assert!(empty.affected_category_ids.is_empty());
    assert!(!CategoryRepo::new(&conn).get_group(g).unwrap().deleted);

    let result = cleanup(&conn, book, vec![g, g], vec![c1, c1]).unwrap();
    assert_eq!(result.affected_group_ids, vec![g]);
    assert_eq!(
        result.affected_group_ids.len() as i64,
        result.affected_groups
    );
    assert_eq!(result.affected_category_ids, vec![c1, c2]);
    assert_eq!(
        result.affected_category_ids.len() as i64,
        result.affected_categories
    );
    let repo = CategoryRepo::new(&conn);
    assert!(repo.get_group(g).unwrap().deleted);
    assert!(repo.get_category(c1).unwrap().deleted);
    assert!(repo.get_category(c2).unwrap().deleted);
}

#[test]
fn cleanup_rejects_cross_book_readonly_and_cascades_only_live() {
    let conn = seeded();
    let live_book = add_book(&conn, "可写本", false);
    let deleted_book = add_book(&conn, "已删本", true);
    let (legacy_book, _legacy_acc, legacy_gid, legacy_cid) =
        make_legacy_audit_book(&conn, "旧外币本");

    let group = raw_group(&conn, live_book, 0, "父组", false);
    let valid = raw_category(&conn, live_book, 0, group, "可删分类", false);
    // 存储于已删账本的 book_mismatch 分类：归 live_book 检查，但不可删。
    let mismatch = raw_category(&conn, deleted_book, 0, group, "跨本分类", false);
    // 存储于 legacy-audit 账本的 book_mismatch 分类。
    let mismatch_legacy = raw_category(&conn, legacy_book, 0, group, "跨本旧币分类", false);

    let report = inspect_categories_on(&conn, live_book).unwrap();
    let n_mismatch = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, mismatch).unwrap();
    assert_eq!(n_mismatch.issues, vec![CATEGORY_ISSUE_BOOK_MISMATCH]);
    assert!(!n_mismatch.deletable);
    let n_legacy = node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, mismatch_legacy).unwrap();
    assert_eq!(n_legacy.issues, vec![CATEGORY_ISSUE_BOOK_MISMATCH]);
    assert!(!n_legacy.deletable);

    // 强行提交跨账本分类：整批拒绝，连同批另一个合法分类也不得被删。
    let err = cleanup(&conn, live_book, vec![], vec![mismatch, valid]).unwrap_err();
    assert!(
        err.to_string().contains("其它账本") || err.to_string().contains("跨账本"),
        "{err}"
    );
    let repo = CategoryRepo::new(&conn);
    assert!(!repo.get_category(valid).unwrap().deleted, "整批回滚");
    assert!(!repo.get_category(mismatch).unwrap().deleted);
    assert!(!repo.get_category(mismatch_legacy).unwrap().deleted);

    // legacy-audit / 已删除账本 A 中的 book_mismatch 分类不可经 B 删除，
    // 且以 A 为 scope 也经写门整批拒绝并映射对应稳定码。
    let err_legacy = cleanup(&conn, live_book, vec![], vec![mismatch_legacy, valid]).unwrap_err();
    assert!(
        err_legacy.to_string().contains("其它账本") || err_legacy.to_string().contains("跨账本"),
        "{err_legacy}"
    );
    assert!(!repo.get_category(valid).unwrap().deleted);
    let err_deleted_scope = cleanup(&conn, deleted_book, vec![], vec![mismatch]).unwrap_err();
    assert!(
        err_deleted_scope
            .to_string()
            .contains("FX_ERR:book_deleted:"),
        "{err_deleted_scope}"
    );
    let err_legacy_scope = cleanup(&conn, legacy_book, vec![], vec![legacy_cid]).unwrap_err();
    assert!(
        err_legacy_scope
            .to_string()
            .contains("FX_ERR:legacy_audit_pending:"),
        "{err_legacy_scope}"
    );
    assert!(!repo.get_category(legacy_cid).unwrap().deleted);

    // 含跨存储 live 子分类的一级组：组自身重名进入报告但 deletable=false，强删整批拒绝。
    let g_cross_a = raw_group(&conn, live_book, 0, "跨储组", false);
    let _g_cross_b = raw_group(&conn, live_book, 0, "跨储组", false);
    let live_child_same = raw_category(&conn, live_book, 0, g_cross_a, "同本子", false);
    let live_child_other = raw_category(&conn, deleted_book, 0, g_cross_a, "跨本子", false);
    let report = inspect_categories_on(&conn, live_book).unwrap();
    let n_group = node_of(&report, CATEGORY_CHECK_NODE_GROUP, g_cross_a).unwrap();
    assert_eq!(n_group.issues, vec![CATEGORY_ISSUE_DUP_GROUP]);
    assert!(!n_group.deletable, "含跨存储 live 子分类的组不可删");
    assert_eq!(n_group.descendant_live_count, 2);
    let err_group = cleanup(&conn, live_book, vec![g_cross_a], vec![valid]).unwrap_err();
    assert!(
        err_group.to_string().contains("其它存储账本"),
        "{err_group}"
    );
    assert!(!repo.get_group(g_cross_a).unwrap().deleted);
    assert!(!repo.get_category(live_child_same).unwrap().deleted);
    assert!(!repo.get_category(live_child_other).unwrap().deleted);
    assert!(!repo.get_category(valid).unwrap().deleted);

    // 组 B 有 live 子分类在 B + 一个 deleted=1 子分类 stored 在 A：
    // 组级联 SQL 仅 AND deleted=0，A 中已删行不被触碰且不阻塞删除。
    let g_ok = raw_group(&conn, live_book, 1, "可删组", false);
    let _g_ok_dup = raw_group(&conn, live_book, 1, "可删组", false);
    let live_child = raw_category(&conn, live_book, 1, g_ok, "同本活子", false);
    let deleted_child_in_a = raw_category(&conn, deleted_book, 1, g_ok, "他本已删子", true);
    let before_deleted_child: (i64, i64, i64, String, i64) = conn
        .query_row(
            "SELECT book_id, detail_type, group_id, name, deleted FROM categories WHERE id = ?1",
            [deleted_child_in_a],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .unwrap();
    let result = cleanup(&conn, live_book, vec![g_ok], vec![]).unwrap();
    assert_eq!(result.affected_group_ids, vec![g_ok]);
    assert_eq!(result.affected_category_ids, vec![live_child]);
    assert!(repo.get_group(g_ok).unwrap().deleted);
    assert!(repo.get_category(live_child).unwrap().deleted);
    let after_deleted_child: (i64, i64, i64, String, i64) = conn
        .query_row(
            "SELECT book_id, detail_type, group_id, name, deleted FROM categories WHERE id = ?1",
            [deleted_child_in_a],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .unwrap();
    assert_eq!(before_deleted_child, after_deleted_child);
    assert_eq!(after_deleted_child.4, 1);
    let _ = legacy_gid;
}

#[test]
fn cleanup_validation_errors_and_stale_selection_rollback() {
    let conn = seeded();
    let book = add_book(&conn, "校校本", false);
    let other_book = add_book(&conn, "校校另本", false);
    let group = raw_group(&conn, book, 0, "组", false);
    let c1 = raw_category(&conn, book, 0, group, "一", false);
    let c2 = raw_category(&conn, book, 0, group, "二", false);
    let deleted_group = raw_group(&conn, book, 0, "已删组", true);
    let deleted_cat = raw_category(&conn, book, 0, group, "已删类", true);
    let other_group = raw_group(&conn, other_book, 0, "他本组", false);
    let other_cat = raw_category(&conn, other_book, 0, other_group, "他本类", false);
    let repo = CategoryRepo::new(&conn);

    // 放错列表 / 不存在 / 已删 / 跨账本：全部整批拒绝且无写入。
    for (groups, cats) in [
        (vec![c1], vec![]),
        (vec![], vec![group]),
        (vec![999_999], vec![]),
        (vec![], vec![999_999]),
        (vec![deleted_group], vec![c1]),
        (vec![], vec![deleted_cat, c1]),
        (vec![other_group], vec![c1]),
        (vec![], vec![other_cat, c1]),
    ] {
        let err = cleanup(&conn, book, groups, cats).unwrap_err();
        assert!(
            err.to_string().contains("分类检查结果已变更"),
            "应返回可重检错误: {err}"
        );
        assert!(
            err.to_string().contains("CATEGORY_CHECK_ERR:stale:"),
            "应带稳定可重检错误码: {err}"
        );
        assert!(!repo.get_group(group).unwrap().deleted);
        assert!(!repo.get_category(c1).unwrap().deleted);
        assert!(!repo.get_category(c2).unwrap().deleted);
    }

    // 不存在的 scope 账本：门禁报 book_not_found。
    let err = cleanup(&conn, 9_999_999, vec![], vec![c1]).unwrap_err();
    assert!(err.to_string().contains("FX_ERR:book_not_found:"), "{err}");

    // 检查后并发软删选中项：再次提交整批失败，另一个合法项也不动。
    let _report = inspect_categories_on(&conn, book).unwrap();
    conn.execute("UPDATE categories SET deleted = 1 WHERE id = ?1", [c1])
        .unwrap();
    let err = cleanup(&conn, book, vec![], vec![c1, c2]).unwrap_err();
    assert!(err.to_string().contains("分类检查结果已变更"), "{err}");
    assert!(
        err.to_string().contains("CATEGORY_CHECK_ERR:stale:"),
        "{err}"
    );
    assert!(!repo.get_category(c2).unwrap().deleted);

    // 检查后并发修改存储账本：整批失败回滚。
    let c3 = raw_category(&conn, book, 0, group, "三", false);
    let c4 = raw_category(&conn, book, 0, group, "四", false);
    let _ = inspect_categories_on(&conn, book).unwrap();
    conn.execute(
        "UPDATE categories SET book_id = ?1 WHERE id = ?2",
        [other_book, c3],
    )
    .unwrap();
    let err = cleanup(&conn, book, vec![], vec![c3, c4]).unwrap_err();
    assert!(err.to_string().contains("分类检查结果已变更"), "{err}");
    assert!(
        err.to_string().contains("CATEGORY_CHECK_ERR:stale:"),
        "{err}"
    );
    assert!(!repo.get_category(c4).unwrap().deleted);

    // 检查后并发换父组到其它账本组：解析 scope 改变，整批失败回滚。
    let c5 = raw_category(&conn, book, 0, group, "五", false);
    let c6 = raw_category(&conn, book, 0, group, "六", false);
    conn.execute(
        "UPDATE categories SET group_id = ?1 WHERE id = ?2",
        [other_group, c5],
    )
    .unwrap();
    let err = cleanup(&conn, book, vec![], vec![c5, c6]).unwrap_err();
    assert!(err.to_string().contains("分类检查结果已变更"), "{err}");
    assert!(
        err.to_string().contains("CATEGORY_CHECK_ERR:stale:"),
        "{err}"
    );
    assert!(!repo.get_category(c6).unwrap().deleted);
}

#[test]
fn cleanup_deletes_type_mismatch_and_orphans_within_scope() {
    let conn = seeded();
    let book = add_book(&conn, "可删异常本", false);
    let group = raw_group(&conn, book, 0, "组", false);
    let type_mismatch = raw_category(&conn, book, 1, group, "类型不一致", false);
    let orphan_missing = raw_category_without_parent(&conn, book, 0, 555_555, "缺父组");
    let deleted_parent = raw_group(&conn, book, 0, "已删父组", false);
    let orphan_deleted = raw_category(&conn, book, 0, deleted_parent, "父组已删", false);
    conn.execute(
        "UPDATE type_groups SET deleted = 1 WHERE id = ?1",
        [deleted_parent],
    )
    .unwrap();

    let result = cleanup(
        &conn,
        book,
        vec![],
        vec![type_mismatch, orphan_missing, orphan_deleted],
    )
    .unwrap();
    assert_eq!(result.affected_groups, 0);
    assert_eq!(result.affected_categories, 3);
    assert_eq!(
        result.affected_category_ids,
        vec![type_mismatch, orphan_missing, orphan_deleted]
    );
    let repo = CategoryRepo::new(&conn);
    for id in [type_mismatch, orphan_missing, orphan_deleted] {
        assert!(repo.get_category(id).unwrap().deleted);
    }
}

#[test]
fn cleanup_group_and_children_dedupe_preserves_details_budgets_and_restore() {
    let conn = seeded();
    let book = add_book(&conn, "级联本", false);
    let group = raw_group(&conn, book, 0, "级联组", false);
    let _group_dup = raw_group(&conn, book, 0, "级联组", false);
    let other_group = raw_group(&conn, book, 0, "其他组", false);
    let c1 = raw_category(&conn, book, 0, group, "子一", false);
    let _c1_dup = raw_category(&conn, book, 0, other_group, "子一", false);
    let c2 = raw_category(&conn, book, 0, group, "子二", false);
    let c3_deleted = raw_category(&conn, book, 0, group, "已删子", true);
    let c4 = raw_category(&conn, book, 0, other_group, "其他类", false);
    let _c4_dup = raw_category(&conn, book, 0, other_group, "其他类", false);

    // 引用明细与预算：清理只软删，不得解绑/删除/改统计。
    let detail_id = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: book,
            detail_type: 0,
            time_ms: 1_000,
            amount_cents: 888,
            currency_id: 0,
            currency_rate_x1000: 1000,
            group_id: Some(group),
            category_id: Some(c1),
            remark: Some("合成备注".into()),
            last_update_ms: 1_000,
            ..Default::default()
        })
        .unwrap();
    let budget_repo = BudgetRepo::new(&conn);
    let group_budget = budget_repo
        .insert_budget(&Budget {
            book_id: book,
            month: "2026-01".into(),
            kind: 1,
            limit_cents: 1_000,
            class_group_id: Some(group),
            ..Default::default()
        })
        .unwrap();
    let cat_budget = budget_repo
        .insert_budget(&Budget {
            book_id: book,
            month: "2026-01".into(),
            kind: 2,
            limit_cents: 2_000,
            class_category_id: Some(c1),
            ..Default::default()
        })
        .unwrap();

    let before_detail: (i64, Option<i64>, Option<i64>, String, i64) = conn
        .query_row(
            "SELECT amount_cents, group_id, category_id, remark, deleted FROM details WHERE id = ?1",
            [detail_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .unwrap();
    let before_budgets: i64 = conn
        .query_row("SELECT COUNT(*) FROM budgets", [], |r| r.get(0))
        .unwrap();

    // 组与子分类同选：去重计数，组级联覆盖的显式子分类不重复更新。
    let result = cleanup(&conn, book, vec![group, group], vec![c1, c1, c4]).unwrap();
    assert_eq!(result.affected_group_ids, vec![group]);
    assert_eq!(result.affected_category_ids, vec![c1, c2, c4]);
    assert_eq!(result.affected_groups, 1);
    assert_eq!(result.affected_categories, 3);

    let repo = CategoryRepo::new(&conn);
    // 只软删、不 purge（行仍可取到且 deleted=1）。
    assert!(repo.get_group(group).unwrap().deleted);
    for id in [c1, c2, c3_deleted, c4] {
        assert!(repo.get_category(id).unwrap().deleted);
    }
    assert!(!repo.get_group(other_group).unwrap().deleted);

    // 明细内容不变、不删预算、不触发 purge。
    let after_detail: (i64, Option<i64>, Option<i64>, String, i64) = conn
        .query_row(
            "SELECT amount_cents, group_id, category_id, remark, deleted FROM details WHERE id = ?1",
            [detail_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .unwrap();
    assert_eq!(before_detail, after_detail);
    let after_budgets: i64 = conn
        .query_row("SELECT COUNT(*) FROM budgets", [], |r| r.get(0))
        .unwrap();
    assert_eq!(before_budgets, after_budgets);
    assert!(
        conn.query_row(
            "SELECT COUNT(*) FROM budgets WHERE id IN (?1, ?2)",
            rusqlite::params![group_budget, cat_budget],
            |r| r.get::<_, i64>(0),
        )
        .unwrap()
            == 2
    );

    // 所有被删行均存储于当前账本，当前账本回收站可见。
    let deleted_groups = repo.list_deleted_groups(book).unwrap();
    assert!(deleted_groups.iter().any(|g| g.id == group));
    let deleted_cats = repo.list_deleted_categories(book).unwrap();
    for id in [c1, c2, c4] {
        assert!(deleted_cats.iter().any(|c| c.id == id));
    }

    // restore_group 不级联恢复子分类（既有语义不变）。
    repo.restore_group(group).unwrap();
    assert!(!repo.get_group(group).unwrap().deleted);
    for id in [c1, c2] {
        assert!(repo.get_category(id).unwrap().deleted);
    }
}

#[test]
fn cleanup_rolls_back_on_mid_write_error() {
    let conn = seeded();
    let book = add_book(&conn, "回滚本", false);
    let group = raw_group(&conn, book, 0, "组", false);
    let _group_dup = raw_group(&conn, book, 0, "组", false);
    let child = raw_category(&conn, book, 0, group, "子", false);
    conn.execute_batch(&format!(
        "CREATE TRIGGER item74_block_group_update
         BEFORE UPDATE ON type_groups
         WHEN NEW.id = {group}
         BEGIN SELECT RAISE(ABORT, 'item74 injected'); END;"
    ))
    .unwrap();
    let err = cleanup(&conn, book, vec![group], vec![]).unwrap_err();
    assert!(err.to_string().contains("injected"), "{err}");
    let repo = CategoryRepo::new(&conn);
    assert!(!repo.get_group(group).unwrap().deleted);
    assert!(
        !repo.get_category(child).unwrap().deleted,
        "级联更新随事务回滚"
    );
    conn.execute_batch("DROP TRIGGER item74_block_group_update")
        .unwrap();
}

#[test]
fn cleanup_rechecks_same_scope_rename_move_and_rolls_back_whole_batch() {
    let conn = seeded();
    let book = add_book(&conn, "并发重检本", false);
    let repo = CategoryRepo::new(&conn);

    // 一级组：同作用域改名后仍与另一组重名，仍可删除。
    let g_a = raw_group(&conn, book, 0, "原重名组", false);
    let g_b = raw_group(&conn, book, 0, "原重名组", false);
    let g_c = raw_group(&conn, book, 0, "新重名组", false);
    conn.execute(
        "UPDATE type_groups SET name = ?1 WHERE id = ?2",
        rusqlite::params!["新重名组", g_a],
    )
    .unwrap();
    let report = inspect_categories_on(&conn, book).unwrap();
    assert_eq!(
        node_of(&report, CATEGORY_CHECK_NODE_GROUP, g_a)
            .unwrap()
            .issues,
        vec![CATEGORY_ISSUE_DUP_GROUP]
    );
    let stale_b = node_of(&report, CATEGORY_CHECK_NODE_GROUP, g_b);
    assert!(stale_b.is_none(), "改名后 g_b 变健康，不再是问题节点");
    let result = cleanup(&conn, book, vec![g_a], vec![]).unwrap();
    assert_eq!(result.affected_group_ids, vec![g_a]);
    assert!(repo.get_group(g_a).unwrap().deleted);
    assert!(!repo.get_group(g_c).unwrap().deleted);

    // 一级组：改名后变健康，与另一个仍合法的组同批提交也必须整批回滚。
    let g_d = raw_group(&conn, book, 0, "将变健康组", false);
    let g_e = raw_group(&conn, book, 0, "将变健康组", false);
    let g_valid = raw_group(&conn, book, 0, "仍重名组", false);
    let g_valid2 = raw_group(&conn, book, 0, "仍重名组", false);
    conn.execute(
        "UPDATE type_groups SET name = '唯一名组' WHERE id = ?1",
        [g_d],
    )
    .unwrap();
    let err = cleanup(&conn, book, vec![g_d, g_valid], vec![]).unwrap_err();
    assert!(
        err.to_string().contains("CATEGORY_CHECK_ERR:stale:"),
        "{err}"
    );
    assert!(!repo.get_group(g_d).unwrap().deleted);
    assert!(!repo.get_group(g_e).unwrap().deleted);
    assert!(!repo.get_group(g_valid).unwrap().deleted);
    assert_eq!(repo.get_group(g_d).unwrap().name, "唯一名组");
    assert!(!repo.get_group(g_valid2).unwrap().deleted);

    // 二级分类：同作用域改名后仍重名，可删除。
    let cg = raw_group(&conn, book, 1, "分类组", false);
    let c_a = raw_category(&conn, book, 1, cg, "旧重名类", false);
    let _c_b = raw_category(&conn, book, 1, cg, "旧重名类", false);
    let _c_c = raw_category(&conn, book, 1, cg, "新重名类", false);
    conn.execute(
        "UPDATE categories SET name = '新重名类' WHERE id = ?1",
        [c_a],
    )
    .unwrap();
    let result = cleanup(&conn, book, vec![], vec![c_a]).unwrap();
    assert_eq!(result.affected_category_ids, vec![c_a]);
    assert!(repo.get_category(c_a).unwrap().deleted);

    // 二级分类：改名后变健康，与仍合法的重复分类同批提交整批回滚。
    let c_d = raw_category(&conn, book, 1, cg, "将变唯一", false);
    let _c_e = raw_category(&conn, book, 1, cg, "将变唯一", false);
    let c_valid = raw_category(&conn, book, 1, cg, "仍重复类", false);
    let _c_valid2 = raw_category(&conn, book, 1, cg, "仍重复类", false);
    conn.execute(
        "UPDATE categories SET name = '唯一类别' WHERE id = ?1",
        [c_d],
    )
    .unwrap();
    let err = cleanup(&conn, book, vec![], vec![c_d, c_valid]).unwrap_err();
    assert!(
        err.to_string().contains("CATEGORY_CHECK_ERR:stale:"),
        "{err}"
    );
    assert!(!repo.get_category(c_d).unwrap().deleted);
    assert!(!repo.get_category(c_valid).unwrap().deleted);
    assert_eq!(repo.get_category(c_d).unwrap().name, "唯一类别");

    // 二级分类：移到同作用域另一个非重复父组后变健康，整批回滚零写入。
    let parent_src = raw_group(&conn, book, 2, "源父组", false);
    let parent_dst = raw_group(&conn, book, 3, "目标父组", false);
    let c_move = raw_category(&conn, book, 2, parent_src, "搬重名", false);
    let _c_move2 = raw_category(&conn, book, 2, parent_src, "搬重名", false);
    let c_batch = raw_category(&conn, book, 2, parent_src, "同批合法重复", false);
    let _c_batch2 = raw_category(&conn, book, 2, parent_src, "同批合法重复", false);
    conn.execute(
        "UPDATE categories SET group_id = ?1, detail_type = 3 WHERE id = ?2",
        rusqlite::params![parent_dst, c_move],
    )
    .unwrap();
    let report = inspect_categories_on(&conn, book).unwrap();
    assert!(
        node_of(&report, CATEGORY_CHECK_NODE_CATEGORY, c_move).is_none(),
        "换到非重复父组后不再命中重复"
    );
    let err = cleanup(&conn, book, vec![], vec![c_move, c_batch]).unwrap_err();
    assert!(
        err.to_string().contains("CATEGORY_CHECK_ERR:stale:"),
        "{err}"
    );
    let moved = repo.get_category(c_move).unwrap();
    assert_eq!(moved.group_id, parent_dst);
    assert_eq!(moved.book_id, book, "同作用域换父组不改存储账本");
    assert!(!moved.deleted);
    assert_eq!(moved.name, "搬重名");
    assert!(!repo.get_category(c_batch).unwrap().deleted);
}

#[test]
fn cleanup_preserves_templates_cycles_automaps_and_stats() {
    use rstar_storage::repo::{AutoMapRepo, BudgetScope, Cycle, CycleRepo, Template, TemplateRepo};

    let conn = seeded();
    let book = add_book(&conn, "引用不变量本", false);
    let group = raw_group(&conn, book, 0, "重复组", false);
    let _group_dup = raw_group(&conn, book, 0, "重复组", false);
    let c1 = raw_category(&conn, book, 0, group, "重复类", false);
    let c2 = raw_category(&conn, book, 0, group, "重复类", false);
    let _detail = DetailRepo::new(&conn)
        .insert(&Detail {
            book_id: book,
            detail_type: 0,
            time_ms: 1_000,
            amount_cents: 1_200,
            currency_id: 0,
            currency_rate_x1000: 1000,
            group_id: Some(group),
            category_id: Some(c1),
            remark: Some("合成".into()),
            last_update_ms: 1_000,
            ..Default::default()
        })
        .unwrap();

    let template_repo = TemplateRepo::new(&conn);
    let template_id = template_repo
        .insert(&Template {
            book_id: book,
            name: "合成模板".into(),
            detail_json: format!("{{\"groupId\":{group},\"categoryId\":{c1},\"remark\":\"合成\"}}"),
            sort: 1,
            deleted: false,
            ..Default::default()
        })
        .unwrap();
    let cycle_repo = CycleRepo::new(&conn);
    let cycle_id = cycle_repo
        .insert(&Cycle {
            book_id: book,
            amount_cents: 2_300,
            data_json: Some(format!("{{\"groupId\":{group},\"categoryId\":{c1}}}")),
            detail_type: 0,
            next_create_ms: Some(86_400_000),
            ..Default::default()
        })
        .unwrap();
    let automap_repo = AutoMapRepo::new(&conn);
    let automap_id = automap_repo
        .upsert("category", "com.example.synthetic", "合成文本", c1, 1_000)
        .unwrap();

    let before_template = template_repo.get(template_id).unwrap();
    let before_cycle = cycle_repo.get(cycle_id).unwrap();
    let before_automap = automap_repo.get(automap_id).unwrap();
    let scope = BudgetScope {
        groups: vec![group],
        ..Default::default()
    };
    let budget_repo = BudgetRepo::new(&conn);
    let before_stats = budget_repo.stats(book, &scope, 0, 10_000).unwrap();

    let result = cleanup(&conn, book, vec![group], vec![]).unwrap();
    assert_eq!(result.affected_group_ids, vec![group]);
    assert_eq!(result.affected_category_ids, vec![c1, c2]);

    // 软删分类不物理删除、不改引用：模板/周期/自动映射/统计接口读数不变。
    assert_eq!(template_repo.get(template_id).unwrap(), before_template);
    assert_eq!(cycle_repo.get(cycle_id).unwrap(), before_cycle);
    assert_eq!(automap_repo.get(automap_id).unwrap(), before_automap);
    assert_eq!(
        budget_repo.stats(book, &scope, 0, 10_000).unwrap(),
        before_stats
    );
    assert_eq!(before_stats.expense_cents, 1_200);
    assert_eq!(before_stats.detail_count, 1);
}

#[test]
fn cleanup_uses_immediate_transaction() {
    let dir = unique_temp_dir("item74-immediate");
    let path = dir.join("ledger.db");
    let conn = rstar_storage::open_new(&path).unwrap();
    seed::seed_default_data(&conn).unwrap();
    let book = add_book(&conn, "事务本", false);
    let group = raw_group(&conn, book, 0, "重复组", false);
    let c1 = raw_category(&conn, book, 0, group, "重复类", false);
    let _c2 = raw_category(&conn, book, 0, group, "重复类", false);

    let other = rstar_storage::open(&path).unwrap();
    other
        .busy_timeout(std::time::Duration::from_millis(0))
        .unwrap();

    let request = CategoryCleanupRequestDto {
        scope_book_id: book,
        group_ids: Vec::new(),
        category_ids: vec![c1],
    };
    let (entered_tx, entered_rx) = std::sync::mpsc::channel::<()>();
    let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
    let handle = std::thread::spawn(move || {
        crate::api_impl::category::CATEGORY_CLEANUP_AFTER_BEGIN_HOOK.with(|slot| {
            *slot.borrow_mut() = Some(Box::new(move || {
                let _ = entered_tx.send(());
                let _ = release_rx.recv();
            }));
        });
        soft_delete_category_items_on(&conn, request)
    });

    entered_rx
        .recv_timeout(std::time::Duration::from_secs(5))
        .expect("清理流程应进入已开启的事务");
    // 第一连接此刻尚未执行任何写入 SQL；若使用 DEFERRED，第二连接仍可
    // 取得 IMMEDIATE 写锁。只有已取得写锁的 IMMEDIATE 才会立即 BUSY。
    let lock_result = other.execute_batch("BEGIN IMMEDIATE");
    let busy = matches!(
        lock_result,
        Err(rusqlite::Error::SqliteFailure(ref e, _))
            if e.code == rusqlite::ErrorCode::DatabaseBusy
    );
    if lock_result.is_ok() {
        let _ = other.execute_batch("ROLLBACK");
    }
    release_tx.send(()).unwrap();
    let result = handle.join().unwrap().unwrap();
    assert!(busy, "清理事务必须为 IMMEDIATE 并已持有写锁");
    assert_eq!(result.affected_category_ids, vec![c1]);
    drop(other);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn cleanup_rechecks_full_write_gate_inside_immediate_transaction() {
    let dir = unique_temp_dir("item74-gate-race");
    let path = dir.join("ledger.db");
    let conn = rstar_storage::open_new(&path).unwrap();
    seed::seed_default_data(&conn).unwrap();
    conn.execute(
        "INSERT INTO currencies(id, code, name, rate_x1000) VALUES (9, 'USD', '美元', 7000)",
        [],
    )
    .unwrap();
    let book = add_book(&conn, "写门竞态本", false);
    let group = raw_group(&conn, book, 0, "重复组", false);
    let c1 = raw_category(&conn, book, 0, group, "重复类", false);
    let c2 = raw_category(&conn, book, 0, group, "重复类", false);

    let other = rstar_storage::open(&path).unwrap();
    let request = CategoryCleanupRequestDto {
        scope_book_id: book,
        group_ids: vec![group],
        category_ids: vec![c1],
    };
    let (reached_gate_tx, reached_gate_rx) = std::sync::mpsc::channel::<()>();
    let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
    let handle = std::thread::spawn(move || {
        crate::api_impl::category::CATEGORY_CLEANUP_BEFORE_IMMEDIATE_HOOK.with(|slot| {
            *slot.borrow_mut() = Some(Box::new(move || {
                let _ = reached_gate_tx.send(());
                let _ = release_rx.recv();
            }));
        });
        soft_delete_category_items_on(&conn, request)
    });

    reached_gate_rx
        .recv_timeout(std::time::Duration::from_secs(5))
        .expect("清理流程应先通过事务外写门并到达取得写锁前的窗口");
    // 第二连接在事务外写门通过后、第一连接取得 IMMEDIATE 前提交只读态变更。
    other
        .execute(
            "UPDATE books SET currency_id = 9, currency_audit = 1 WHERE id = ?1",
            [book],
        )
        .unwrap();
    release_tx.send(()).unwrap();
    let err = handle.join().unwrap().unwrap_err();
    let message = err.to_string();
    assert!(
        message.contains("FX_ERR:legacy_audit_pending:"),
        "应返回写门稳定错误码: {message}"
    );
    assert!(!CategoryRepo::new(&other).get_group(group).unwrap().deleted);
    assert!(!CategoryRepo::new(&other).get_category(c1).unwrap().deleted);
    assert!(!CategoryRepo::new(&other).get_category(c2).unwrap().deleted);
    let deleted_groups: i64 = other
        .query_row(
            "SELECT COUNT(*) FROM type_groups WHERE book_id = ?1 AND deleted = 1",
            [book],
            |row| row.get(0),
        )
        .unwrap();
    let deleted_categories: i64 = other
        .query_row(
            "SELECT COUNT(*) FROM categories WHERE book_id = ?1 AND deleted = 1",
            [book],
            |row| row.get(0),
        )
        .unwrap();
    assert_eq!(deleted_groups, 0, "写门竞态失败必须零写入");
    assert_eq!(deleted_categories, 0, "写门竞态失败必须零写入");
    drop(other);
    let _ = std::fs::remove_dir_all(&dir);
}
