//! xtask — 维护工具：设备日志。
//!
//! 用法：
//!   cargo run -p xtask -- logcat    # 过滤查看设备日志
//! 环境变量（有默认值，一般不用手动设置）：
//!   ANDROID_HOME（定位 adb）

use anyhow::{bail, Context, Result};
use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() -> Result<()> {
    let args: Vec<String> = env::args().skip(1).collect();
    let cmd = args.first().map(String::as_str).unwrap_or("help");
    match cmd {
        "logcat" => adb(&["logcat", "-v", "brief", "-T", "1"]),
        _ => {
            println!("rstar-rs xtask\n\n命令: logcat");
            Ok(())
        }
    }
}

fn sdk() -> PathBuf {
    if let Ok(p) = env::var("ANDROID_HOME").or_else(|_| env::var("ANDROID_SDK_ROOT")) {
        return PathBuf::from(p);
    }
    let home = env::var("USERPROFILE")
        .or_else(|_| env::var("HOME"))
        .unwrap_or_default();
    PathBuf::from(home).join("AppData/Local/Android/Sdk")
}

fn run(desc: &str, mut cmd: Command) -> Result<()> {
    println!("[STEP] {desc}");
    let status = cmd.status().with_context(|| format!("启动失败：{desc}"))?;
    if !status.success() {
        bail!("{desc} 失败：exit={status}");
    }
    Ok(())
}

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
