//! xtask — 构建流水线：ndk 交叉编译 → aapt2 → javac/d8 → 打包 → zipalign → apksigner。
//!
//! 用法：
//!   cargo run -p xtask -- dist      # 构建出 APK（dist/rstar-rs.apk）
//!   cargo run -p xtask -- install   # dist + adb install 到当前连接的设备
//!   cargo run -p xtask -- logcat    # 过滤查看设备日志
//!   cargo run -p xtask -- import --src <data.mdb 副本目录> --out <sqlite 路径>
//!                                   # ObjectBox → WP-01 schema 全量导入（WP-02），
//!                                   # 输出脱敏汇总（仅计数/合计，不含账单内容）
//! 环境变量（有默认值，一般不用手动设置）：
//!   ANDROID_HOME / NDK_HOME / JAVA_HOME
//!
//! 安全红线（AGENTS.md §1）：本命令对 `--src` 只做**文件级读取复制**，绝不以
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
        "dist" => {
            dist()?;
            Ok(())
        }
        "install" => {
            let apk = dist()?;
            adb(&["install", "-r", apk.to_string_lossy().as_ref()])
        }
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
            println!("rstar-rs xtask\n\n命令: dist | install | logcat | import --src <副本目录> --out <sqlite 路径>");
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

fn ndk() -> Result<PathBuf> {
    if let Ok(p) = env::var("NDK_HOME") {
        return Ok(PathBuf::from(p));
    }
    let base = sdk().join("ndk");
    // 取版本号最高的 NDK
    let mut best: Option<(String, PathBuf)> = None;
    if let Ok(rd) = std::fs::read_dir(&base) {
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            best = match &best {
                Some((bn, _)) if *bn >= name => best,
                _ => Some((name, e.path())),
            };
        }
    }
    best.map(|(_, p)| p)
        .with_context(|| format!("未找到 NDK：{base:?}"))
}

fn java() -> PathBuf {
    if let Ok(p) = env::var("JAVA_HOME") {
        return PathBuf::from(p);
    }
    let home = env::var("USERPROFILE")
        .or_else(|_| env::var("HOME"))
        .unwrap_or_default();
    PathBuf::from(home).join("Tools/jdk-21")
}

fn build_tools() -> Result<PathBuf> {
    let base = sdk().join("build-tools");
    let mut best: Option<(u32, PathBuf)> = None;
    for e in std::fs::read_dir(&base)?.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        let v: u32 = name
            .split('.')
            .next()
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        if e.path().join("aapt2.exe").exists()
            && best.as_ref().map(|(bv, _)| v > *bv).unwrap_or(true)
        {
            best = Some((v, e.path()));
        }
    }
    best.map(|(_, p)| p)
        .with_context(|| format!("未找到含 aapt2 的 build-tools：{base:?}"))
}

fn android_jar() -> Result<PathBuf> {
    let p = sdk().join("platforms");
    for cand in ["android-34", "android-37.0"] {
        let j = p.join(cand).join("android.jar");
        if j.exists() {
            return Ok(j);
        }
    }
    bail!("未找到 android.jar（android-34/android-37.0）")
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

fn windows_bat(bat: &Path) -> Command {
    let mut c = Command::new("cmd");
    c.arg("/C").arg(bat);
    c
}

// ---------- 构建流水线 ----------

fn dist() -> Result<PathBuf> {
    let root = root();
    let bt = build_tools()?;
    let jar = android_jar()?;
    let build = root.join("build");
    std::fs::create_dir_all(&build)?;

    // 1) cargo-ndk 交叉编译两个 ABI（release）
    let mut cargo = Command::new("cargo");
    cargo
        .current_dir(&root)
        .args([
            "ndk",
            "-t",
            "arm64-v8a",
            "-t",
            "x86_64",
            "build",
            "-p",
            "rstar-android",
            "--release",
        ])
        .env("NDK_HOME", ndk()?)
        .env("ANDROID_HOME", sdk());
    run("cargo ndk build (arm64-v8a + x86_64, release)", cargo)?;

    let so_arm = root.join("target/aarch64-linux-android/release/librstar_android.so");
    let so_x86 = root.join("target/x86_64-linux-android/release/librstar_android.so");
    anyhow::ensure!(so_arm.exists() && so_x86.exists(), "交叉编译产物缺失");

    // 2) aapt2 compile 资源
    let mut aapt2 = Command::new(bt.join("aapt2.exe"));
    aapt2
        .current_dir(&root)
        .args(["compile", "--dir", "assets-android/res", "-o"])
        .arg(build.join("res.zip"));
    run("aapt2 compile (res/xml/auto_service_config.xml)", aapt2)?;

    // 3) javac 编译 Java 桩
    let classes = build.join("classes");
    std::fs::create_dir_all(&classes)?;
    let mut javac = Command::new(java().join("bin/javac.exe"));
    javac
        .current_dir(&root)
        .arg("-encoding")
        .arg("UTF-8")
        .arg("-source")
        .arg("11")
        .arg("-target")
        .arg("11")
        .arg("-classpath")
        .arg(&jar)
        .arg("-d")
        .arg(&classes);
    for f in collect_files(&root.join("java"), "java") {
        javac.arg(f);
    }
    run("javac (RstarAccessibilityService)", javac)?;

    // 4) d8 生成 classes.dex
    let dex_dir = build.join("dex");
    std::fs::create_dir_all(&dex_dir)?;
    let mut d8 = windows_bat(&bt.join("d8.bat"));
    d8.current_dir(&root)
        .arg("--release")
        .arg("--min-api")
        .arg("24")
        .arg("--lib")
        .arg(&jar)
        .arg("--output")
        .arg(&dex_dir);
    for f in collect_files(&classes, "class") {
        d8.arg(f);
    }
    d8.env("PATH", java().join("bin").to_string_lossy().as_ref());
    run("d8 → classes.dex", d8)?;
    let classes_dex = dex_dir.join("classes.dex");
    anyhow::ensure!(classes_dex.exists(), "d8 未产出 classes.dex");

    // 5) aapt2 link 生成 base APK
    let unsigned = build.join("rstar-unsigned.apk");
    let mut link = Command::new(bt.join("aapt2.exe"));
    link.current_dir(&root)
        .arg("link")
        .arg("-o")
        .arg(&unsigned)
        .arg("-I")
        .arg(&jar)
        .arg("--manifest")
        .arg(root.join("java/AndroidManifest.xml"))
        .arg("--min-sdk-version")
        .arg("24")
        .arg("--target-sdk-version")
        .arg("34")
        .arg("-A")
        .arg(root.join("assets-android/assets"))
        .arg(build.join("res.zip"));
    run("aapt2 link → base.apk", link)?;

    // 6) 追加 classes.dex 与 .so（STORED，不压缩；extractNativeLibs=false 的前提）
    let unaligned = build.join("rstar-unaligned.apk");
    pack(
        &unsigned,
        &unaligned,
        &[
            ("classes.dex", &classes_dex),
            ("lib/arm64-v8a/librstar_android.so", &so_arm),
            ("lib/x86_64/librstar_android.so", &so_x86),
        ],
    )?;

    // 7) zipalign
    let aligned = build.join("rstar-aligned.apk");
    let mut za = Command::new(bt.join("zipalign.exe"));
    za.current_dir(&root)
        .arg("-f")
        .arg("4")
        .arg(&unaligned)
        .arg(&aligned);
    run("zipalign 4", za)?;

    // 8) apksigner 签名（复用 dsh 的测试 keystore，只读）
    let ks = root.parent().unwrap().join("apk/test.keystore");
    anyhow::ensure!(ks.exists(), "测试 keystore 不存在：{ks:?}");
    let dist_dir = root.join("dist");
    std::fs::create_dir_all(&dist_dir)?;
    let out = dist_dir.join("rstar-rs.apk");
    let mut sign = windows_bat(&bt.join("apksigner.bat"));
    sign.current_dir(&root)
        .arg("sign")
        .arg("--ks")
        .arg(&ks)
        .arg("--ks-pass")
        .arg("pass:android")
        .arg("--key-pass")
        .arg("pass:android")
        .arg("--out")
        .arg(&out)
        .arg(&aligned)
        .env("PATH", java().join("bin").to_string_lossy().as_ref());
    run("apksigner sign", sign)?;

    println!("[OK] APK: {}", out.display());
    Ok(out)
}

fn pack(src: &Path, dst: &Path, extra: &[(&str, &Path)]) -> Result<()> {
    let f = std::fs::File::open(src)?;
    let mut ar = zip::ZipArchive::new(f)?;
    let out = std::fs::File::create(dst)?;
    let mut w = zip::ZipWriter::new(out);
    for i in 0..ar.len() {
        let file = ar.by_index(i)?;
        w.raw_copy_file(file)?;
    }
    let opts =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    for (name, path) in extra {
        w.start_file(*name, opts)?; // SimpleFileOptions 实现 Copy，无需 clone
        std::io::copy(&mut std::fs::File::open(path)?, &mut w)?;
    }
    w.finish()?;
    Ok(())
}

fn collect_files(dir: &Path, ext: &str) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let mut stack = vec![dir.to_path_buf()];
    while let Some(d) = stack.pop() {
        if let Ok(rd) = std::fs::read_dir(&d) {
            for e in rd.flatten() {
                let p = e.path();
                if p.is_dir() {
                    stack.push(p);
                } else if p.extension().map(|x| x == ext).unwrap_or(false) {
                    out.push(p);
                }
            }
        }
    }
    out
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
