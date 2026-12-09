//! xtask — 维护工具：ObjectBox 导入、LMDB 探针、设备日志。
//!
//! 用法：
//!   cargo run -p xtask -- logcat    # 过滤查看设备日志
//!   cargo run -p xtask -- import --src <data.mdb 副本目录> --out <sqlite 路径>
//!                                   # ObjectBox → WP-01 schema 全量导入（WP-02），
//!                                   # 输出脱敏汇总（仅计数/合计，不含账单内容）
//!   cargo run -p xtask -- probe-db <data.mdb 副本目录>
//!                                   # 遍历默认 DBI，按实体计数（输出不含账单内容）
//! 环境变量（有默认值，一般不用手动设置）：
//!   ANDROID_HOME（定位 adb）
//!
//! 安全红线（AGENTS.md『红线』）：本命令对 `--src` 只做**文件级读取复制**，绝不以
//! LMDB 方式打开原库（只读打开也可能写 lock.mdb 读槽）；先复制到 build/ 下
//! 的临时目录并校验字节数一致，再对副本做全部操作。输出报告脱敏。

use anyhow::{bail, Context, Result};
use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

fn main() -> Result<()> {
    let args: Vec<String> = env::args().skip(1).collect();
    let cmd = args.first().map(String::as_str).unwrap_or("help");
    let result: Result<()> = match cmd {
        "logcat" => adb(&["logcat", "-v", "brief", "-T", "1"]),
        "import" => {
            use clap::Parser as _;
            let a = ImportArgs::parse_from(&args);
            cmd_import(a)
        }
        "probe-db" => {
            // 开发期探针：遍历 LMDB 副本默认 DBI，分类计数（输出不含账单内容）
            let dir = PathBuf::from(
                args.get(1)
                    .with_context(|| "用法: xtask probe-db <mdb副本目录>")?,
            );
            let env = rstar_storage::importer::lmdb_reader::open_env(&dir)?;
            let db = rstar_storage::importer::lmdb_reader::open_default_db(&env)?
                .context("默认 DBI 不存在")?;
            use rstar_storage::importer::lmdb_reader::read_all;
            let dump = read_all(&db, &env)?;
            let mut by_entity: std::collections::BTreeMap<u16, usize> = Default::default();
            for r in &dump.records {
                *by_entity.entry(r.entity_id).or_default() += 1;
            }
            println!("records total: {}", dump.records.len());
            for (ent, n) in &by_entity {
                println!("  entity {ent}: {n}");
            }
            println!(
                "relations fwd={} bwd={} aux={} other={}",
                dump.relations.len(),
                dump.backward_relations,
                dump.aux_index_keys,
                dump.other_keys
            );
            Ok(())
        }
        _ => {
            println!("rstar-rs xtask\n\n命令: import --src <副本目录> --out <sqlite 路径> | probe-db <副本目录> | logcat");
            Ok(())
        }
    };
    result
}

// ---------- WP-02 ObjectBox 导入 ----------

/// DetailEntity 的 entity id（objectbox-schema.json）。
const ENT_DETAIL: u16 = 6;

#[derive(clap::Parser)]
#[command(
    name = "xtask import",
    about = "ObjectBox data.mdb 副本 → WP-01 SQLite 全量导入"
)]
struct ImportArgs {
    /// ObjectBox data.mdb 所在目录（建议为副本目录；本命令只做文件级读取，
    /// 全部 LMDB 操作在 build/ 下的复制副本上进行）
    #[arg(long)]
    src: PathBuf,
    /// 目标 SQLite 数据库路径（候选构建只读它；`--publish` 才整库替换）
    #[arg(long)]
    out: PathBuf,
    /// 导入后活动本；缺省 = id=1（否则最小存活本）
    #[arg(long)]
    active_book: Option<i64>,
    /// 幂等回执/预检状态目录（缺省 `<out 父目录>/rstar-import`）
    #[arg(long)]
    state: Option<PathBuf>,
    /// 安全副本目录（缺省同 state）
    #[arg(long)]
    safety_dir: Option<PathBuf>,
    /// 显式发布：复核预检/候选后原子替换目标（缺省只构建候选，不碰目标）
    #[arg(long)]
    publish: bool,
    /// 目标非空时二次确认整库替换（不合并）；必须与 --publish 同用
    #[arg(long, requires = "publish")]
    replace_existing: bool,
}

fn cmd_import(a: ImportArgs) -> anyhow::Result<()> {
    use rstar_storage::importer::{lmdb_reader, pipeline};

    let root = root();
    let src = a
        .src
        .canonicalize()
        .with_context(|| format!("源目录不存在：{}", a.src.display()))?;
    let src_data = src.join("data.mdb");
    anyhow::ensure!(src_data.is_file(), "源目录缺少 data.mdb：{}", src.display());

    // 原库防写红线：输出不得指向源目录内；对源只做文件级读取复制
    let out = if a.out.is_absolute() {
        a.out.clone()
    } else {
        std::env::current_dir()?.join(&a.out)
    };
    anyhow::ensure!(
        !out.starts_with(&src),
        "输出路径不得位于源库目录内：{}",
        out.display()
    );
    let out_parent = out
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| std::env::current_dir().unwrap_or_default());
    std::fs::create_dir_all(&out_parent)?;
    let state = a
        .state
        .clone()
        .unwrap_or_else(|| out_parent.join("rstar-import"));
    let safety = a.safety_dir.clone().unwrap_or_else(|| state.clone());

    // 1) 复制 data.mdb/lock.mdb 到 build/import-work（LMDB 即使只读打开也可能
    //    写 lock.mdb 的读槽，因此必须先复制；复制后校验字节数一致）
    let work = root.join("build/import-work");
    let _ = std::fs::remove_dir_all(&work);
    std::fs::create_dir_all(&work)?;
    for name in ["data.mdb", "lock.mdb"] {
        let s = src.join(name);
        if !s.is_file() {
            anyhow::ensure!(name == "lock.mdb", "源目录缺少 {name}");
            continue; // lock.mdb 缺失可容忍（空库或已归档）
        }
        let d = work.join(name);
        std::fs::copy(&s, &d)
            .with_context(|| format!("复制 {name} 失败（原文件未改动，仅读取）"))?;
        let (n_src, n_dst) = (std::fs::metadata(&s)?.len(), std::fs::metadata(&d)?.len());
        anyhow::ensure!(
            n_src == n_dst,
            "副本 {name} 大小不一致：源 {n_src} / 副本 {n_dst}"
        );
    }

    // 2) 只读遍历副本
    let env = lmdb_reader::open_env(&work)?;
    let db = lmdb_reader::open_default_db(&env)?
        .context("默认 DBI 不存在（不是 ObjectBox data.mdb？）")?;
    let dump = lmdb_reader::read_all(&db, &env)?;

    // 3) 目标只读预览副本：预检/候选构建都不写在用库（连 WAL 一起复制，
    //    保证预览与真实提交点一致；真正发布前还会再校验修订号）。
    let preview = if out.exists() {
        let p = work.join("target-preview.db");
        std::fs::copy(&out, &p)?;
        for suffix in ["-wal", "-shm"] {
            let mut from = out.clone().into_os_string();
            from.push(suffix);
            let from = PathBuf::from(from);
            if from.is_file() {
                let mut to = p.clone().into_os_string();
                to.push(suffix);
                std::fs::copy(&from, PathBuf::from(to))?;
            }
        }
        Some(rstar_storage::open(&p)?)
    } else {
        None
    };

    // 4) 冻结预检（账本/日期/软删/缺失/修复/冲突；只显示通过与否）
    let pf = pipeline::preflight(
        &dump,
        preview.as_ref(),
        &state,
        &pipeline::PreflightOptions {
            active_book_id: a.active_book,
        },
    )?;
    println!("== 小星导入预检（脱敏：仅计数/合计） ==");
    println!(
        "源记录 {}；明细 {} 条 / 合计 {} 分；软删 {} / 修复 {} / 无效 {}",
        dump.records.len(),
        pf.total_details,
        pf.amount_sum_cents,
        pf.deleted_details,
        pf.repaired_mask_rows,
        pf.unsupported_detail_rows
    );
    for b in &pf.books {
        println!(
            "  本 {:<6} {:<20} 隐藏={} 软删={} 明细={} 合计={} 分",
            b.id, b.name, b.hidden, b.deleted, b.detail_count, b.amount_sum_cents
        );
    }
    println!("活动本: {:?}", pf.selected_book_id);
    for w in &pf.warnings {
        println!("提示: {w}");
    }
    for b in &pf.blockers {
        println!("阻断: {b}");
    }
    if pf.already_imported {
        println!("[OK] 该来源已导入且目标未变化，无需重复导入");
        return Ok(());
    }
    anyhow::ensure!(pf.blockers.is_empty(), "预检存在阻断项，未写入任何库");
    anyhow::ensure!(!pf.empty_source, "空来源：不覆盖目标");
    let target_non_empty = pf.target_summary.books > 0
        || pf.target_summary.details > 0
        || pf.target_summary.configs > 0;
    if a.publish && target_non_empty && !a.replace_existing {
        bail!(
            "目标非空（{} 本 / {} 条明细）：整库替换不会合并，需同时加 --replace-existing 确认",
            pf.target_summary.books,
            pf.target_summary.details
        );
    }

    // 5) 候选库（同盘唯一临时文件，单事务 + 硬对账）
    let cand = pipeline::build_candidate(&out, &dump, preview.as_ref(), &pf, now_ms())?;
    println!(
        "候选库: {}（sha256 {}…；对账 {} 项 / 账户重放 {} / 明细 {}）",
        cand.path.display(),
        &cand.digest[..16.min(cand.digest.len())],
        cand.reconciliation.checks,
        cand.reconciliation.accounts_replayed,
        cand.reconciliation.details_checked
    );
    for e in &cand.report.entities {
        println!(
            "  {:<26} 总 {:<6} 导入 {:<6} 跳过 {}",
            e.name, e.total, e.imported, e.skipped
        );
    }
    for n in &cand.report.notes {
        println!("备注: {n}");
    }
    if let Err(e) = sample_check(&cand.path, &dump) {
        pipeline::discard_candidate(&cand);
        return Err(e);
    }

    if !a.publish {
        pipeline::discard_candidate(&cand);
        println!("[OK] 候选已通过预检与硬对账并清理，未改动目标；确认后用 --publish 重新执行");
        return Ok(());
    }

    // 6) 显式发布：打开真实目标（存在时）→ 安全副本/原子替换/重开复验
    let mut slot = if out.exists() {
        Some(rstar_storage::open(&out)?)
    } else {
        None
    };
    let result =
        match pipeline::publish_candidate(&mut slot, &out, &cand, &safety, &state, &pf, now_ms()) {
            Ok(r) => r,
            Err(e) => {
                pipeline::discard_candidate(&cand);
                return Err(e.into());
            }
        };
    if result.already_imported {
        println!("[OK] 该来源已导入且目标未变化，未重复写入");
        return Ok(());
    }
    if let Some(copy) = &result.safety_copy {
        println!("安全副本: {}", copy.display());
    }
    println!(
        "发布完成：{}（替换={}，回执={}）",
        out.display(),
        result.replaced,
        if result.receipt_written {
            "已写"
        } else {
            "未写（下次需重新预检）"
        }
    );
    Ok(())
}

/// 抽检 10 条明细：源 FlatBuffers 与候选库逐条对账（金额脱敏为 ***）。
fn sample_check(
    candidate: &Path,
    dump: &rstar_storage::importer::lmdb_reader::RawDump,
) -> Result<()> {
    use rstar_storage::importer::migrate as imp;
    let conn = rstar_storage::open(candidate)?;
    let mut details: Vec<&rstar_storage::importer::lmdb_reader::RawRecord> = dump
        .records
        .iter()
        .filter(|r| r.entity_id == ENT_DETAIL)
        .collect();
    details.sort_by_key(|r| r.object_id);
    let n = 10.min(details.len());
    let mut matched = 0usize;
    if n == 0 {
        return Ok(());
    }
    let step = details.len() / n.max(1);
    println!("抽检 {n} 条明细金额（源 ↔ 候选库，数值脱敏）：");
    for i in 0..n {
        let r = details[i * step];
        let src_amt = imp::decode_detail_amount(&r.value)?;
        let db_amt: Option<i64> = conn
            .query_row(
                "SELECT amount_cents FROM details WHERE id = ?1",
                [r.object_id as i64],
                |row| row.get(0),
            )
            .ok();
        match (src_amt, db_amt) {
            (Some(s), Some(d)) if s == d => {
                matched += 1;
                println!("  id={:<6} 一致（金额 ***）", r.object_id);
            }
            (Some(_), Some(_)) => println!("  id={:<6} 不一致（金额 ***）", r.object_id),
            (Some(_), None) => println!("  id={:<6} 候选库缺失该行", r.object_id),
            (None, _) => println!("  id={:<6} 源金额不可解码", r.object_id),
        }
    }
    println!("抽检结果: {matched}/{n} 一致（仅判定输出）");
    anyhow::ensure!(matched == n, "抽检存在不一致行，候选不可信");
    Ok(())
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

// ---------- 环境探测 ----------

fn sdk() -> PathBuf {
    if let Ok(p) = env::var("ANDROID_HOME").or_else(|_| env::var("ANDROID_SDK_ROOT")) {
        return PathBuf::from(p);
    }
    let home = env::var("USERPROFILE")
        .or_else(|_| env::var("HOME"))
        .unwrap_or_default();
    PathBuf::from(home).join("AppData/Local/Android/Sdk")
}

fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf()
}

fn run(desc: &str, mut cmd: Command) -> Result<()> {
    println!("[STEP] {desc}");
    let status = cmd.status().with_context(|| format!("启动失败：{desc}"))?;
    if !status.success() {
        bail!("{desc} 失败：exit={status}");
    }
    Ok(())
}

// ---------- adb ----------

fn adb_path() -> PathBuf {
    let p = sdk().join("platform-tools/adb.exe");
    if p.exists() {
        p
    } else {
        PathBuf::from(r"C:\platform-tools\platform-tools\adb.exe")
    }
}

fn adb(args: &[&str]) -> Result<()> {
    run(&format!("adb {}", args.join(" ")), {
        let mut c = Command::new(adb_path());
        c.args(args);
        c
    })
}
