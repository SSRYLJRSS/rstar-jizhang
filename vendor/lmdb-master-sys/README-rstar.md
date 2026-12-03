# lmdb-master-sys（Rstar 构建补丁）

本目录是 crates.io `lmdb-master-sys 0.2.6` 的原样副本（含 LMDB C 源码与其
`lmdb/COPYRIGHT`），仅修改 `build.rs` 的一处目标平台判断：

- 原实现用 `#[cfg(target_os = "windows")]`，它判断的是 **build.rs 的宿主平台**。
  在 Windows 上交叉编译 Android 时会把 `-ladvapi32` 注入 Android 链接行，
  导致 `ld.lld: unable to find library -ladvapi32`。
- 改为读取 `CARGO_CFG_TARGET_OS == "windows"`，只在目标为 Windows 时链接。

不改版本、特性、对外 API 或 C 源码；见 ADR-0043。
