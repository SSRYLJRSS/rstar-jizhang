# WP-03 自动记账规则引擎

## 目标
把 `docs/research/app-autoparser.md` 的规格完整移植为纯 Rust 引擎 `xxjz-autoparse`，合成测试向量全绿。

## 要做的事
1. `rules/` 按源码逐方法移植页面识别规则：
   - `alipay.rs` ← a4/a.java（A/B/C/D/w/u/v/x/y/z 全部，含 AutoParserConfig.ali 扩展名单参数化）
   - `wechat.rs` ← a4/i.java（A~z、E 支付方式抽取、u 转入方式；AutoConfig.pkgWx 参数化）
   - `others.rs` ← a4/f.java 静态方法 A~L + N/O/P/Q 解析体（拼多多/数币/云闪付/美团/抖音/京东/淘宝）
   - `common.rs` ← a4/e.java（e.i 噪声过滤、e.t 金额正则、e.m 金额解析、e.f 时间解析、e.g 自我保护、e.h 忽略页清单、j 去重查询接口留 trait）
2. `mapping.rs` ← utils/e.java（~100 条关键词→分类表，做成静态数组 `(&str 子串, &str 分类名)`，顺序敏感；餐饮时段函数按时钟小时分派）
3. `resolve.rs`：账户/分类解析管线（映射表 → 关键词表 → contains 兜底 → 默认分类），数据源经 trait `MappingStore` 注入（由 storage 实现传入），引擎本体零 IO。
4. 引擎入口 `parse(PageInput) -> ParseOutcome`（骨架已有签名，扩展）。
5. **未展开细节的确认义务**：`q2/d.java`（A 舍入/C 转数）、`o1/h.java`（l 时间解析）、a4 各解析体中被 jadx 报 decompile 不完整的段落，对照 `F:\vibecode\jizhang\apk\patch-src\smali_classes2\a4\*.smali`（只读）确认语义，把结论补进调研报告。
6. 测试：调研报告 §9 向量 + 每个规则函数至少 2 例（正/负）+ 关键词表抽样 20 条。

## 验收
三件套全绿；`cargo test -p xxjz-autoparse` 覆盖 ≥60 个用例；报告注明哪些规则因源码反编译不完整做了语义推断（列出推断依据）。
