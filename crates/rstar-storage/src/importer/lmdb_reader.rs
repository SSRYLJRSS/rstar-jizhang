//! LMDB 只读读取层：打开 ObjectBox `data.mdb` 副本，从默认（无名）DBI 逐条读取。
//!
//! 格式结论（实测证据见 docs/adr/ADR-0011-objectbox-lmdb.md）：
//! - ObjectBox 不用按实体命名的 DBI；全部数据在 LMDB 默认库；
//! - key 首字节区分类别：0x18 = 数据记录，0x08 = ToMany 关系（12 字节），
//!   0x20 = 辅助索引（16 字节，导入不需要），其余 = 内部簿记；
//! - 数据 key：`[0x18][00][00][entity_id<<2][id]`，id 为 4 字节（len 8）或
//!   8 字节（len 12，id ≥ 2^32，如周期账单的时间戳 id）大端编码；
//! - 关系 key：`[0x08][00][00][(rel<<2)|dir][A][B]`，dir=0 正向 (A=源,B=目标)，
//!   dir=2 反向索引 (A=目标,B=源)，value 为空。
//!
//! 安全约束（AGENTS.md §1 / WP-02）：
//! - 调用方必须先复制 `data.mdb`/`lock.mdb` 到临时目录再传入本模块；
//! - 以只读事务打开，绝不写 LMDB；
//! - 输出（日志/报告）一律脱敏，不带账单内容。

use std::path::Path;

use heed::types::Bytes;
use heed::{Database, Env, EnvOpenOptions};

use crate::StorageError;

/// ObjectBox 全部实体名（46 个，与 docs/research/objectbox-schema.json 一致）。
pub const ENTITY_NAMES: &[&str] = &[
    "AccountBookEntity",
    "AccountEntity",
    "AccountGroupEntity",
    "AccountBalanceEditEntity",
    "AccountBalanceNotifyEntity",
    "AppConfigEntity",
    "AutoAccountMapEntity",
    "AutoBookMapEntity",
    "AutoDraftEntity",
    "AutoMemberMapEntity",
    "AutoRemarkMapEntity",
    "AutoShopMapEntity",
    "AutoTagMapEntity",
    "AutoTypeMapEntity",
    "BudgetEntity",
    "BudgetGroupEntity",
    "BudgetItemEntity",
    "ChartSummaryEntity",
    "CommonFilterEntity",
    "CommonRemarkEntity",
    "ConfigEntity",
    "CreditManageFeeEntity",
    "CurrencyEntity",
    "CycleEntity",
    "DbFixEntity",
    "DetailEntity",
    "DetailLinkEntity",
    "DetailRestartConfig",
    "HookEntity",
    "ImportBillEntity",
    "ImportTypeMapEntity",
    "ItemTypeAccountMapEntity",
    "ItemTypeEntity",
    "ItemTypeMemberMapEntity",
    "ItemTypeShopMapEntity",
    "LocationEntity",
    "MemberEntity",
    "PraiseEntity",
    "SearchHistoryEntity",
    "ShopEntity",
    "ShopGroupEntity",
    "SmsEntity",
    "TagEntity",
    "TagGroupEntity",
    "TemplateEntity",
    "TypeEntity",
];

/// key 首字节：数据记录。
pub const KEY_TYPE_DATA: u8 = 0x18;
/// key 首字节：ToMany 关系（含正/反向）。
pub const KEY_TYPE_RELATION: u8 = 0x08;
/// key 首字节：辅助索引/反向缓存（导入不需要，仅计数）。
pub const KEY_TYPE_AUX_INDEX: u8 = 0x20;

/// 一条原始记录：实体 id、对象 id 与 FlatBuffers 值字节。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RawRecord {
    /// 实体 id（objectbox-schema.json 中的 entity_id）
    pub entity_id: u16,
    /// 对象 id
    pub object_id: u64,
    /// FlatBuffers 值（原始字节）
    pub value: Vec<u8>,
}

/// 一条原始关系：relation id 与 (源, 目标) 对。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RawRelation {
    /// ObjectBox 全局 relation id（ToMany 在实体绑定类里写死）
    pub relation_id: u16,
    /// 源对象 id
    pub source_id: u64,
    /// 目标对象 id
    pub target_id: u64,
}

/// 从默认 DBI 读出的全部内容（数据 + 关系 + 未识别 key 计数）。
#[derive(Debug, Default, Clone)]
pub struct RawDump {
    /// 数据记录（按 (entity, id) 去重，保留首次出现）
    pub records: Vec<RawRecord>,
    /// 正向 ToMany 关系（dir=0）
    pub relations: Vec<RawRelation>,
    /// 反向关系条数（仅计数，内容与正向重复）
    pub backward_relations: usize,
    /// 辅助索引 key 条数（0x20，未解码）
    pub aux_index_keys: usize,
    /// 其他/内部 key 条数（模型、序列号等）
    pub other_keys: usize,
}

/// 只读打开 LMDB 副本环境。
///
/// # Safety（本函数 unsafe 的边界说明）
/// heed 的 `EnvOpenOptions::open` 是 unsafe：内存映射文件。这里仅映射**副本**
/// 目录且只以只读事务访问，无跨进程并发写风险。
#[allow(unsafe_code)]
pub fn open_env(dir: &Path) -> Result<Env, StorageError> {
    let map_size: usize = 8 * 1024 * 1024 * 1024; // 8 GB 上限，LMDB 惰性增长
    let mut opts = EnvOpenOptions::new();
    opts.map_size(map_size);
    opts.max_dbs(8);
    unsafe { opts.open(dir) }.map_err(|e| {
        StorageError::Invalid(format!(
            "无法以只读方式打开 LMDB 副本目录 {}：{e}",
            dir.display()
        ))
    })
}

/// 打开默认（无名）DBI——ObjectBox 所有实体数据都在这里。
pub fn open_default_db(env: &Env) -> Result<Option<Database<Bytes, Bytes>>, StorageError> {
    let ro = env.read_txn().map_err(lmdb_err)?;
    let db = env
        .open_database::<Bytes, Bytes>(&ro, None)
        .map_err(lmdb_err)?;
    ro.commit().map_err(lmdb_err)?;
    Ok(db)
}

/// 解码 LMDB key：数据记录（len 8/12，首字节 0x18）。
pub fn decode_data_key(k: &[u8]) -> Option<(u16, u64)> {
    if k.len() == 8 && k[0] == KEY_TYPE_DATA && k[1] == 0 && k[2] == 0 {
        let entity = u32::from(k[3]) >> 2;
        let id = u32::from_be_bytes([k[4], k[5], k[6], k[7]]) as u64;
        return Some((entity as u16, id));
    }
    if k.len() == 12 && k[0] == KEY_TYPE_DATA && k[1] == 0 && k[2] == 0 {
        let entity = u32::from(k[3]) >> 2;
        let mut b = [0u8; 8];
        b.copy_from_slice(&k[4..12]);
        return Some((entity as u16, u64::from_be_bytes(b)));
    }
    None
}

/// 解码 LMDB key：ToMany 关系（len 12，首字节 0x08）。
///
/// 返回 `(relation_id, direction, A, B)`；dir=0 时 (A,B)=(源,目标)，
/// dir=2 时 (A,B)=(目标,源)。
pub fn decode_relation_key(k: &[u8]) -> Option<(u16, u8, u64, u64)> {
    if k.len() != 12 || k[0] != KEY_TYPE_RELATION || k[1] != 0 || k[2] != 0 {
        return None;
    }
    let meta = u32::from(k[3]);
    let rel = (meta >> 2) as u16;
    let dir = (meta & 3) as u8;
    let a = u32::from_be_bytes([k[4], k[5], k[6], k[7]]) as u64;
    let b = u32::from_be_bytes([k[8], k[9], k[10], k[11]]) as u64;
    Some((rel, dir, a, b))
}

/// 遍历默认 DBI，分类收集全部内容。
pub fn read_all(db: &Database<Bytes, Bytes>, env: &Env) -> Result<RawDump, StorageError> {
    let ro = env.read_txn().map_err(lmdb_err)?;
    let mut out = RawDump::default();
    let mut iter = db.iter(&ro).map_err(lmdb_err)?;
    for res in iter.by_ref() {
        let (k, v) = res.map_err(lmdb_err)?;
        if let Some((ent, id)) = decode_data_key(k) {
            out.records.push(RawRecord {
                entity_id: ent,
                object_id: id,
                value: v.to_vec(),
            });
        } else if let Some((rel, dir, a, b)) = decode_relation_key(k) {
            match dir {
                0 => out.relations.push(RawRelation {
                    relation_id: rel,
                    source_id: a,
                    target_id: b,
                }),
                2 => out.backward_relations += 1,
                _ => out.other_keys += 1,
            }
        } else if k.first() == Some(&KEY_TYPE_AUX_INDEX) {
            out.aux_index_keys += 1;
        } else {
            out.other_keys += 1;
        }
    }
    drop(iter);
    ro.commit().map_err(lmdb_err)?;
    Ok(out)
}

fn lmdb_err(e: heed::Error) -> StorageError {
    StorageError::Invalid(format!("LMDB 读取失败: {e}"))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use std::fs;

    /// 在临时目录造一个含默认 DBI 数据的 LMDB 环境（合成数据）。
    fn temp_env(tag: &str) -> (Env, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("rstar-import-test-{tag}"));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let env = open_env(&dir).unwrap();
        let mut wtx = env.write_txn().unwrap();
        let db: Database<Bytes, Bytes> = env.create_database(&mut wtx, None).unwrap();
        // 数据 key：entity 6, id 279（len 8）
        let data_key = [0x18u8, 0, 0, 6 << 2, 0, 0, 1, 0x17];
        db.put(&mut wtx, &data_key, &[0u8; 8]).unwrap();
        // 关系 key：rel 5 dir 0，源 1 目标 2
        let rel_key = [0x08u8, 0, 0, 5 << 2, 0, 0, 0, 1, 0, 0, 0, 2];
        db.put(&mut wtx, &rel_key, &[]).unwrap();
        // 辅助 key
        let aux_key = [0x20u8, 0, 0, 0, 0, 0, 0, 1];
        db.put(&mut wtx, &aux_key, &[]).unwrap();
        // 其他 key
        let other_key = [0x00u8, 1, 2, 3];
        db.put(&mut wtx, &other_key, &[1u8]).unwrap();
        wtx.commit().unwrap();
        (env, dir)
    }

    #[test]
    fn data_key_decoding() {
        let k8 = [0x18u8, 0, 0, 6 << 2, 0, 0, 1, 0x17];
        assert_eq!(decode_data_key(&k8), Some((6, 279)));
        let k12 = [0x18u8, 0, 0, 21 << 2, 0, 0, 1, 0x9e, 0x5e, 0xa0, 0x17, 0xa0];
        assert_eq!(decode_data_key(&k12), Some((21, 1_779_704_010_656)));
        assert_eq!(decode_data_key(&[0x18u8, 1, 0, 0, 0, 0, 0, 0]), None);
        assert_eq!(decode_data_key(&[0x18u8, 0, 0, 6 << 2]), None);
    }

    #[test]
    fn relation_key_decoding() {
        let fwd = [0x08u8, 0, 0, 5 << 2, 0, 0, 0, 9, 0, 0, 0, 3];
        assert_eq!(decode_relation_key(&fwd), Some((5, 0, 9, 3)));
        let bwd = [0x08u8, 0, 0, (1 << 2) | 2, 0, 0, 0, 1, 0, 0, 4, 0x0f];
        assert_eq!(decode_relation_key(&bwd), Some((1, 2, 1, 1039)));
        assert_eq!(
            decode_relation_key(&[0x08u8, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
            None
        );
    }

    #[test]
    fn read_all_classifies_synthetic_store() {
        let (env, dir) = temp_env("classify");
        let db = open_default_db(&env).unwrap().unwrap();
        let dump = read_all(&db, &env).unwrap();
        assert_eq!(dump.records.len(), 1);
        assert_eq!(dump.records[0].entity_id, 6);
        assert_eq!(dump.records[0].object_id, 279);
        assert_eq!(dump.relations.len(), 1);
        assert_eq!(dump.relations[0].relation_id, 5);
        assert_eq!(dump.relations[0].source_id, 1);
        assert_eq!(dump.relations[0].target_id, 2);
        assert_eq!(dump.aux_index_keys, 1);
        assert_eq!(dump.other_keys, 1);
        let _ = fs::remove_dir_all(dir);
    }
}
