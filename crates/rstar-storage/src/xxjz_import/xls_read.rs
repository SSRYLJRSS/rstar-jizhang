//! 最小只读 BIFF8（Excel 97-2003 `.xls`）解析器。
//!
//! 目标：吃下小星记账导出的六表 `.xls`，输出 [`Sheet`]（表名 + 行列单元格）。
//! 只做解析层：不写数据库、不碰 bridge、不引入任何第三方依赖。
//!
//! 容错策略：只有加密（`FILEPASS`）、非 BIFF8、结构损坏或单元格数据本身非法
//! 才拒绝；其余未知/未支持的记录（合并单元格、定义名、批注、绘图等）跳过并
//! 记一条 [`XlsWarning`]，继续解析其余表，绝不因为一处无害记录丢掉整本账。
//! 真正承载单元格值的记录仍严格校验，避免错行。
//!
//! 数值以 `f64` 原样带出（Excel 单元格的存储类型）；金额的定点换算留给导入层，
//! 解析层不做舍入。

use std::collections::HashSet;
use std::path::Path;

/// OLE2/CFB 文件签名。
const OLE_SIGNATURE: [u8; 8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];

/// FAT 链结束标记。
const ENDOFCHAIN: u32 = 0xFFFF_FFFE;
/// 空闲扇区标记。
const FREESECT: u32 = 0xFFFF_FFFF;
/// FAT 扇区标记（仅测试构造器写入）。
#[cfg(test)]
const FATSECT: u32 = 0xFFFF_FFFD;

/// 目录项无兄弟/子节点（仅测试构造器写入）。
#[cfg(test)]
const NOSTREAM: u32 = 0xFFFF_FFFF;

/// BIFF8 单元格最大列数（列号 0..=255）。
const MAX_COLS: usize = 256;
/// 单表单元格总数上限，防止恶意稀疏坐标把内存撑爆。
const MAX_CELLS: usize = 4_000_000;
/// 单个流/目录读取上限。
const MAX_STREAM_BYTES: usize = 256 * 1024 * 1024;

// ---------- BIFF 记录号 ----------

const REC_BOF: u16 = 0x0809;
const REC_EOF: u16 = 0x000A;
const REC_FILEPASS: u16 = 0x002F;
const REC_BOUNDSHEET: u16 = 0x0085;
const REC_SST: u16 = 0x00FC;
const REC_CONTINUE: u16 = 0x003C;
const REC_LABELSST: u16 = 0x00FD;
const REC_LABEL: u16 = 0x0204;
const REC_NUMBER: u16 = 0x0203;
const REC_RK: u16 = 0x027E;
const REC_MULRK: u16 = 0x00BD;
const REC_BLANK: u16 = 0x0201;
const REC_MULBLANK: u16 = 0x00BE;
const REC_FORMULA: u16 = 0x0006;
const REC_STRING: u16 = 0x0207;
const REC_BOOLERR: u16 = 0x0205;

const BOF_GLOBALS: u16 = 0x0005;
const BOF_WORKSHEET: u16 = 0x0010;

/// 工作簿全局区可以安全忽略的元数据记录（不承载单元格值/布局）。
///
/// 这些是已知、无需告警的元数据；未列出的记录一律跳过并记入 [`XlsWarning`]。
const GLOBAL_METADATA: &[u16] = &[
    0x000C, // CALCMODE
    0x000D, // CALCCOUNT
    0x000E, // PRECISION
    0x000F, // REFMODE
    0x0010, // DELTA
    0x0011, // ITERATION
    0x0012, // PROTECT
    0x0013, // PASSWORD
    0x0019, // WINDOWPROTECT
    0x0022, // DATEMODE
    0x0031, // FONT
    0x003D, // WINDOW1
    0x0040, // BACKUP
    0x0042, // CODEPAGE
    0x005C, // WRITEACCESS
    0x008C, // COUNTRY
    0x008D, // HIDEOBJ
    0x0092, // PALETTE
    0x009C, // FNGROUPCOUNT
    0x00C1, // MMS
    0x00DA, // BOOKBOOL
    0x00E0, // XF
    0x00E1, // INTERFACEHDR
    0x00E2, // INTERFACEEND
    0x00FF, // EXTSST
    0x013D, // TABID
    0x0160, // USESELFS
    0x0161, // DSF
    0x01AF, // PROT4REV
    0x01B7, // REFRESHALL
    0x01BC, // PROT4REVPASS
    0x0293, // STYLE
    0x041E, // FORMAT
];

/// 工作表内可以安全忽略的布局/外观元数据记录（不承载单元格值）。
///
/// 这些是已知、无需告警的元数据；未列出的记录（合并单元格、条件格式、数据
/// 校验、超链接等）跳过并记入 [`XlsWarning`]，不影响已读出的单元格值。
const SHEET_METADATA: &[u16] = &[
    0x000C, // CALCMODE
    0x000D, // CALCCOUNT
    0x000E, // PRECISION
    0x000F, // REFMODE
    0x0010, // DELTA
    0x0011, // ITERATION
    0x0014, // HEADER
    0x0015, // FOOTER
    0x001D, // SELECTION
    0x002A, // PRINTHEADERS
    0x002B, // PRINTGRIDLINES
    0x0055, // DEFCOLWIDTH
    0x005F, // SAVERECALC
    0x007D, // COLINFO
    0x0080, // GUTS
    0x0081, // WSBOOL
    0x0082, // GRIDSET
    0x0083, // HCENTER
    0x0084, // VCENTER
    0x0092, // PALETTE
    0x0099, // STANDARDWIDTH
    0x00A1, // SETUP
    0x00D7, // DBCELL
    0x0200, // DIMENSIONS
    0x0208, // ROW
    0x020B, // INDEX
    0x0225, // DEFAULTROWHEIGHT
    0x023E, // WINDOW2
];

/// 解析错误。错误信息带记录号、偏移与（适用时的）行列，便于定位源文件结构。
#[derive(Debug, thiserror::Error)]
pub enum XlsError {
    /// 文件系统 IO 错误。
    #[error("文件 IO 错误: {0}")]
    Io(#[from] std::io::Error),
    /// 不是 OLE2/CFB 复合文档。
    #[error("不是 OLE2/CFB 复合文档: {0}")]
    NotOle2(String),
    /// OLE2/CFB 结构损坏。
    #[error("OLE2/CFB 结构损坏: {0}")]
    Cfb(String),
    /// BIFF 结构损坏。
    #[error("BIFF 结构损坏（偏移 {offset}）: {reason}")]
    Biff {
        /// 工作簿流内字节偏移。
        offset: usize,
        /// 具体原因。
        reason: String,
    },
    /// 不支持的 BIFF 版本（只支持 BIFF8）。
    #[error("不支持的 BIFF 版本 0x{version:04X}：只支持 BIFF8（Excel 97-2003 .xls）")]
    UnsupportedBiffVersion {
        /// BOF 中声明的版本号。
        version: u16,
    },
    /// 工作簿已加密（FILEPASS）。
    #[error("文件已加密（FILEPASS）：不支持读取加密工作簿")]
    Encrypted,
    /// 不支持的记录。
    #[error("不支持的记录 0x{id:04X}（{sheet}，偏移 {offset}）: {reason}")]
    UnsupportedRecord {
        /// BIFF 记录号。
        id: u16,
        /// 所在区域（工作簿全局区或工作表名）。
        sheet: String,
        /// 记录起始偏移。
        offset: usize,
        /// 具体原因。
        reason: String,
    },
    /// 单元格级错误。
    #[error("单元格错误（工作表「{sheet}」，记录 0x{id:04X}，偏移 {offset}，行 {row}，列 {col}）: {reason}")]
    Cell {
        /// 工作表名。
        sheet: String,
        /// 触发错误的记录号。
        id: u16,
        /// 记录起始偏移。
        offset: usize,
        /// 行号（0 起）。
        row: usize,
        /// 列号（0 起）。
        col: usize,
        /// 具体原因。
        reason: String,
    },
    /// 不支持的工作表类型（图表/宏表/VB 模块等）。
    #[error("不支持的工作表「{sheet}」类型 {kind}（偏移 {offset}）：只支持普通工作表")]
    UnsupportedSheet {
        /// 工作表名。
        sheet: String,
        /// BOUNDSHEET 中的类型字节。
        kind: u8,
        /// 记录起始偏移。
        offset: usize,
    },
}

/// 一个单元格的解析结果。
#[derive(Clone, Debug, PartialEq)]
pub enum Cell {
    /// 文本（含共享字符串、标签、公式缓存字符串、空字符串）。
    Text(String),
    /// 数值（NUMBER/RK/MULRK/公式数值/布尔值 0 或 1）。
    Number(f64),
    /// 空白单元格（BLANK/MULBLANK 或稀疏坐标补齐）。
    Empty,
}

/// 一张工作表：表名与按行对齐的单元格矩阵。
#[derive(Clone, Debug, PartialEq)]
pub struct Sheet {
    /// 工作表名。
    pub name: String,
    /// 行优先单元格；每行等宽，缺失列以 [`Cell::Empty`] 补齐。
    pub rows: Vec<Vec<Cell>>,
}

/// 解析时被跳过的一条无害记录（按工作表和记录号聚合）。
///
/// 用于预检详情：告诉用户文件里有哪些结构被忽略，而不是整批失败。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct XlsWarning {
    /// BIFF 记录号。
    pub record_id: u16,
    /// 所在区域（工作簿全局区或工作表名）。
    pub sheet: String,
    /// 该表内同号记录出现次数。
    pub count: usize,
    /// 第一条记录的字节偏移。
    pub first_offset: usize,
}

impl XlsWarning {
    /// 人读说明，供预检警告列表展示。
    pub fn describe(&self) -> String {
        format!(
            "已跳过无害记录 0x{:04X} ×{}（{}，首条偏移 0x{:X}）",
            self.record_id, self.count, self.sheet, self.first_offset
        )
    }
}

/// 一次解析的完整结果：工作表与跳过的无害记录。
#[derive(Clone, Debug, PartialEq)]
pub struct ParsedWorkbook {
    /// 解析出的工作表。
    pub sheets: Vec<Sheet>,
    /// 解析过程中跳过的无害记录（按表/记录号聚合）。
    pub warnings: Vec<XlsWarning>,
}

/// 解析 `.xls` 文件（只读），同时返回跳过的无害记录。
pub fn parse_xls_file_report(path: &Path) -> Result<ParsedWorkbook, XlsError> {
    let bytes = std::fs::read(path)?;
    parse_xls_bytes_report(&bytes)
}

/// 解析 `.xls` 字节内容（只读，不信任扩展名），同时返回跳过的无害记录。
pub fn parse_xls_bytes_report(bytes: &[u8]) -> Result<ParsedWorkbook, XlsError> {
    let stream = cfb_workbook_stream(bytes)?;
    parse_workbook_stream(&stream)
}

/// 解析 `.xls` 文件（只读），忽略跳过的无害记录。
pub fn parse_xls_file(path: &Path) -> Result<Vec<Sheet>, XlsError> {
    Ok(parse_xls_file_report(path)?.sheets)
}

/// 解析 `.xls` 字节内容（只读，不信任扩展名），忽略跳过的无害记录。
pub fn parse_xls_bytes(bytes: &[u8]) -> Result<Vec<Sheet>, XlsError> {
    Ok(parse_xls_bytes_report(bytes)?.sheets)
}

fn cfb(msg: impl Into<String>) -> XlsError {
    XlsError::Cfb(msg.into())
}

fn biff(offset: usize, msg: impl Into<String>) -> XlsError {
    XlsError::Biff {
        offset,
        reason: msg.into(),
    }
}

fn cell_error(
    sheet: &str,
    rec: &Record<'_>,
    row: usize,
    col: usize,
    reason: impl Into<String>,
) -> XlsError {
    XlsError::Cell {
        sheet: sheet.to_string(),
        id: rec.id,
        offset: rec.offset,
        row,
        col,
        reason: reason.into(),
    }
}

impl XlsError {
    /// 给缺少表名的结构错误补上「第几张表、表名」，便于用户回报问题。
    fn in_sheet(self, index: usize, name: &str) -> Self {
        match self {
            XlsError::Biff { offset, reason } => XlsError::Biff {
                offset,
                reason: format!("第 {index} 张表「{name}」: {reason}"),
            },
            other => other,
        }
    }

    /// 给全局区错误补上区域名。
    fn in_region(self, region: &str) -> Self {
        match self {
            XlsError::Biff { offset, reason } => XlsError::Biff {
                offset,
                reason: format!("{region}: {reason}"),
            },
            other => other,
        }
    }
}

/// 聚合一条被跳过的记录：同一张表、同一记录号只保留一行警告。
fn note_skipped(warnings: &mut Vec<XlsWarning>, id: u16, sheet: &str, offset: usize) {
    if let Some(existing) = warnings
        .iter_mut()
        .find(|w| w.record_id == id && w.sheet == sheet)
    {
        existing.count += 1;
        return;
    }
    warnings.push(XlsWarning {
        record_id: id,
        sheet: sheet.to_string(),
        count: 1,
        first_offset: offset,
    });
}

// ---------- 基础读取 ----------

fn bytes_at(data: &[u8], off: usize, len: usize) -> Option<&[u8]> {
    let end = off.checked_add(len)?;
    data.get(off..end)
}

fn u16_at(data: &[u8], off: usize) -> Option<u16> {
    let b = bytes_at(data, off, 2)?;
    Some(u16::from_le_bytes([b[0], b[1]]))
}

fn u32_at(data: &[u8], off: usize) -> Option<u32> {
    let b = bytes_at(data, off, 4)?;
    Some(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
}

fn u64_at(data: &[u8], off: usize) -> Option<u64> {
    let b = bytes_at(data, off, 8)?;
    Some(u64::from_le_bytes([
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
    ]))
}

// ---------- OLE2/CFB 读取 ----------

struct CfbHeader {
    major: u16,
    sector_size: usize,
    mini_sector_size: usize,
    mini_cutoff: u32,
    num_fat: usize,
    first_dir: u32,
    first_minifat: u32,
    num_minifat: usize,
    first_difat: u32,
    num_difat: usize,
}

struct DirEntry {
    name: String,
    kind: u8,
    start: u32,
    size: u64,
}

fn parse_cfb_header(data: &[u8]) -> Result<CfbHeader, XlsError> {
    if data.len() < 512 {
        return Err(XlsError::NotOle2(format!(
            "文件只有 {} 字节，不足 CFB 头部",
            data.len()
        )));
    }
    let sig = bytes_at(data, 0, 8).ok_or_else(|| XlsError::NotOle2("头部截断".into()))?;
    if sig != OLE_SIGNATURE.as_slice() {
        return Err(XlsError::NotOle2("文件签名不是 OLE2/CFB".into()));
    }
    let byte_order = u16_at(data, 0x1C).ok_or_else(|| cfb("CFB 头部截断"))?;
    if byte_order != 0xFFFE {
        return Err(XlsError::NotOle2(format!(
            "CFB 字节序标记 0x{byte_order:04X} 不支持"
        )));
    }
    let major = u16_at(data, 0x1A).ok_or_else(|| cfb("CFB 头部截断"))?;
    if major != 3 && major != 4 {
        return Err(cfb(format!("CFB 主版本 {major} 不支持")));
    }
    let sector_shift = u16_at(data, 0x1E).ok_or_else(|| cfb("CFB 头部截断"))?;
    if sector_shift != 9 && sector_shift != 12 {
        return Err(cfb(format!("CFB 扇区位移 {sector_shift} 不支持")));
    }
    let mini_shift = u16_at(data, 0x20).ok_or_else(|| cfb("CFB 头部截断"))?;
    if mini_shift != 6 {
        return Err(cfb(format!("CFB mini 扇区位移 {mini_shift} 不支持")));
    }
    let sector_size = 1usize << sector_shift;
    let mini_sector_size = 1usize << mini_shift;
    let num_fat = u32_at(data, 0x2C).ok_or_else(|| cfb("CFB 头部截断"))? as usize;
    let first_dir = u32_at(data, 0x30).ok_or_else(|| cfb("CFB 头部截断"))?;
    let mini_cutoff = u32_at(data, 0x38).ok_or_else(|| cfb("CFB 头部截断"))?;
    let first_minifat = u32_at(data, 0x3C).ok_or_else(|| cfb("CFB 头部截断"))?;
    let num_minifat = u32_at(data, 0x40).ok_or_else(|| cfb("CFB 头部截断"))? as usize;
    let first_difat = u32_at(data, 0x44).ok_or_else(|| cfb("CFB 头部截断"))?;
    let num_difat = u32_at(data, 0x48).ok_or_else(|| cfb("CFB 头部截断"))? as usize;
    let max_sectors = data.len() / sector_size + 1;
    if num_fat > max_sectors {
        return Err(cfb(format!("FAT 扇区数 {num_fat} 超过文件可能值")));
    }
    if num_difat > max_sectors {
        return Err(cfb(format!("DIFAT 扇区数 {num_difat} 超过文件可能值")));
    }
    if num_minifat > max_sectors {
        return Err(cfb(format!("mini FAT 扇区数 {num_minifat} 超过文件可能值")));
    }
    Ok(CfbHeader {
        major,
        sector_size,
        mini_sector_size,
        mini_cutoff,
        num_fat,
        first_dir,
        first_minifat,
        num_minifat,
        first_difat,
        num_difat,
    })
}

fn sector_slice(data: &[u8], sector_size: usize, sector: u32) -> Result<&[u8], XlsError> {
    let index = sector as usize;
    let off = index
        .checked_add(1)
        .and_then(|n| n.checked_mul(sector_size))
        .ok_or_else(|| cfb("扇区偏移溢出"))?;
    bytes_at(data, off, sector_size).ok_or_else(|| cfb(format!("扇区 {sector} 超出文件")))
}

fn read_fat(data: &[u8], h: &CfbHeader) -> Result<Vec<u32>, XlsError> {
    let mut fat_sectors = Vec::new();
    for i in 0..109 {
        let s = u32_at(data, 0x4C + i * 4).ok_or_else(|| cfb("DIFAT 头部截断"))?;
        if s != FREESECT && s != ENDOFCHAIN {
            fat_sectors.push(s);
        }
    }
    let mut difat = h.first_difat;
    let mut seen = HashSet::new();
    let mut count = 0usize;
    while difat != ENDOFCHAIN && difat != FREESECT && count < h.num_difat {
        if !seen.insert(difat) {
            return Err(cfb("DIFAT 链循环"));
        }
        let sec = sector_slice(data, h.sector_size, difat)?;
        let entries = h.sector_size / 4;
        for i in 0..entries.saturating_sub(1) {
            let s = u32_at(sec, i * 4).ok_or_else(|| cfb("DIFAT 扇区截断"))?;
            if s != FREESECT && s != ENDOFCHAIN {
                fat_sectors.push(s);
            }
        }
        difat = u32_at(sec, (entries - 1) * 4).ok_or_else(|| cfb("DIFAT 扇区截断"))?;
        count += 1;
    }
    if fat_sectors.len() < h.num_fat {
        return Err(cfb(format!(
            "FAT 扇区数不足：找到 {}，头部声明 {}",
            fat_sectors.len(),
            h.num_fat
        )));
    }
    fat_sectors.truncate(h.num_fat);
    let mut fat = Vec::with_capacity(h.num_fat * (h.sector_size / 4));
    for s in fat_sectors {
        let sec = sector_slice(data, h.sector_size, s)?;
        for chunk in sec.chunks_exact(4) {
            fat.push(u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
        }
    }
    Ok(fat)
}

fn read_fat_chain(
    data: &[u8],
    sector_size: usize,
    fat: &[u32],
    start: u32,
    size: usize,
) -> Result<Vec<u8>, XlsError> {
    if size > MAX_STREAM_BYTES {
        return Err(cfb(format!("流大小 {size} 超过读取上限")));
    }
    let mut out = Vec::with_capacity(size.min(1 << 20));
    let mut sector = start;
    let mut visited = HashSet::new();
    while out.len() < size {
        if sector == ENDOFCHAIN || sector == FREESECT {
            break;
        }
        if !visited.insert(sector) {
            return Err(cfb("FAT 链循环"));
        }
        let sec = sector_slice(data, sector_size, sector)?;
        let take = (size - out.len()).min(sec.len());
        out.extend_from_slice(&sec[..take]);
        sector = *fat
            .get(sector as usize)
            .ok_or_else(|| cfb("FAT 索引越界"))?;
    }
    if out.len() < size {
        return Err(cfb(format!(
            "流数据不足：需要 {size} 字节，链上只有 {} 字节",
            out.len()
        )));
    }
    Ok(out)
}

fn read_fat_chain_until_end(
    data: &[u8],
    sector_size: usize,
    fat: &[u32],
    start: u32,
) -> Result<Vec<u8>, XlsError> {
    let mut out = Vec::new();
    let mut sector = start;
    let mut visited = HashSet::new();
    while sector != ENDOFCHAIN && sector != FREESECT {
        if !visited.insert(sector) {
            return Err(cfb("FAT 链循环"));
        }
        let sec = sector_slice(data, sector_size, sector)?;
        out.extend_from_slice(sec);
        if out.len() > MAX_STREAM_BYTES {
            return Err(cfb("目录流超过读取上限"));
        }
        sector = *fat
            .get(sector as usize)
            .ok_or_else(|| cfb("FAT 索引越界"))?;
    }
    Ok(out)
}

fn read_mini_chain(
    mini_stream: &[u8],
    mini_sector_size: usize,
    mini_fat: &[u32],
    start: u32,
    size: usize,
) -> Result<Vec<u8>, XlsError> {
    if size > MAX_STREAM_BYTES {
        return Err(cfb(format!("mini 流大小 {size} 超过读取上限")));
    }
    let mut out = Vec::with_capacity(size.min(1 << 20));
    let mut sid = start;
    let mut visited = HashSet::new();
    while out.len() < size {
        if sid == ENDOFCHAIN || sid == FREESECT {
            break;
        }
        if !visited.insert(sid) {
            return Err(cfb("mini FAT 链循环"));
        }
        let off = (sid as usize)
            .checked_mul(mini_sector_size)
            .ok_or_else(|| cfb("mini 扇区偏移溢出"))?;
        let sec = bytes_at(mini_stream, off, mini_sector_size)
            .ok_or_else(|| cfb(format!("mini 扇区 {sid} 超出根流")))?;
        let take = (size - out.len()).min(mini_sector_size);
        out.extend_from_slice(&sec[..take]);
        sid = *mini_fat
            .get(sid as usize)
            .ok_or_else(|| cfb("mini FAT 索引越界"))?;
    }
    if out.len() < size {
        return Err(cfb(format!(
            "mini 流数据不足：需要 {size} 字节，链上只有 {} 字节",
            out.len()
        )));
    }
    Ok(out)
}

fn read_mini_fat(data: &[u8], h: &CfbHeader, fat: &[u32]) -> Result<Vec<u32>, XlsError> {
    if h.num_minifat == 0 {
        return Ok(Vec::new());
    }
    if h.first_minifat == ENDOFCHAIN || h.first_minifat == FREESECT {
        return Err(cfb("mini FAT 起始扇区为空"));
    }
    let size = h
        .num_minifat
        .checked_mul(h.sector_size)
        .ok_or_else(|| cfb("mini FAT 大小溢出"))?;
    let bytes = read_fat_chain(data, h.sector_size, fat, h.first_minifat, size)?;
    Ok(bytes
        .chunks_exact(4)
        .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
        .collect())
}

fn decode_dir_name(chunk: &[u8], name_len: usize) -> Result<String, XlsError> {
    if !(2..=64).contains(&name_len) || name_len % 2 != 0 {
        return Err(cfb(format!("目录项名称长度 {name_len} 非法")));
    }
    let bytes = bytes_at(chunk, 0, name_len - 2).ok_or_else(|| cfb("目录项名称截断"))?;
    let units: Vec<u16> = bytes
        .chunks_exact(2)
        .map(|c| u16::from_le_bytes([c[0], c[1]]))
        .collect();
    String::from_utf16(&units).map_err(|_| cfb("目录项名称不是合法 UTF-16"))
}

fn read_directory(data: &[u8], h: &CfbHeader, fat: &[u32]) -> Result<Vec<DirEntry>, XlsError> {
    let bytes = read_fat_chain_until_end(data, h.sector_size, fat, h.first_dir)?;
    if bytes.is_empty() {
        return Err(cfb("目录流为空"));
    }
    let mut entries = Vec::new();
    for chunk in bytes.chunks_exact(128) {
        let kind = chunk[0x42];
        if kind == 0 {
            continue;
        }
        let name_len = u16_at(chunk, 0x40).ok_or_else(|| cfb("目录项截断"))? as usize;
        let name = decode_dir_name(chunk, name_len)?;
        let start = u32_at(chunk, 0x74).ok_or_else(|| cfb("目录项截断"))?;
        let mut size = u64_at(chunk, 0x78).ok_or_else(|| cfb("目录项截断"))?;
        if h.major == 3 {
            // v3 的流大小只用低 32 位，高位在规范里应为 0。
            size &= u64::from(u32::MAX);
        }
        entries.push(DirEntry {
            name,
            kind,
            start,
            size,
        });
    }
    Ok(entries)
}

fn cfb_workbook_stream(data: &[u8]) -> Result<Vec<u8>, XlsError> {
    let h = parse_cfb_header(data)?;
    let fat = read_fat(data, &h)?;
    let entries = read_directory(data, &h, &fat)?;
    let root = entries
        .iter()
        .find(|e| e.kind == 5)
        .ok_or_else(|| cfb("缺少根目录项"))?;
    let workbook = entries
        .iter()
        .find(|e| e.kind == 2 && e.name.eq_ignore_ascii_case("Workbook"))
        .or_else(|| {
            entries
                .iter()
                .find(|e| e.kind == 2 && e.name.eq_ignore_ascii_case("Book"))
        })
        .ok_or_else(|| cfb("缺少 Workbook/Book 流"))?;
    let size = usize::try_from(workbook.size).map_err(|_| cfb("工作簿流大小超出平台地址空间"))?;
    if size > MAX_STREAM_BYTES {
        return Err(cfb(format!("工作簿流大小 {size} 超过读取上限")));
    }
    if size == 0 {
        return Ok(Vec::new());
    }
    let mini_fat = read_mini_fat(data, &h, &fat)?;
    let mini_stream = if root.size > 0 {
        let root_size = usize::try_from(root.size).map_err(|_| cfb("根流大小超出平台地址空间"))?;
        read_fat_chain(data, h.sector_size, &fat, root.start, root_size)?
    } else {
        Vec::new()
    };
    if size < h.mini_cutoff as usize {
        if mini_stream.is_empty() {
            return Err(cfb("工作簿流位于 mini-stream，但根流为空"));
        }
        read_mini_chain(
            &mini_stream,
            h.mini_sector_size,
            &mini_fat,
            workbook.start,
            size,
        )
    } else {
        read_fat_chain(data, h.sector_size, &fat, workbook.start, size)
    }
}

// ---------- BIFF 记录遍历 ----------

#[derive(Clone, Copy)]
struct Record<'a> {
    id: u16,
    payload: &'a [u8],
    offset: usize,
}

struct RecordCursor<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> RecordCursor<'a> {
    fn new(data: &'a [u8], pos: usize) -> Self {
        Self { data, pos }
    }

    fn next(&mut self) -> Result<Option<Record<'a>>, XlsError> {
        if self.pos >= self.data.len() {
            return Ok(None);
        }
        let id = u16_at(self.data, self.pos).ok_or_else(|| biff(self.pos, "记录头截断"))?;
        let len =
            u16_at(self.data, self.pos + 2).ok_or_else(|| biff(self.pos, "记录头截断"))? as usize;
        let start = self.pos + 4;
        let end = start
            .checked_add(len)
            .ok_or_else(|| biff(self.pos, "记录长度溢出"))?;
        let payload = self
            .data
            .get(start..end)
            .ok_or_else(|| biff(self.pos, format!("记录 0x{id:04X} 长度 {len} 超出工作簿流")))?;
        let offset = self.pos;
        self.pos = end;
        Ok(Some(Record {
            id,
            payload,
            offset,
        }))
    }
}

fn parse_bof_kind(rec: &Record<'_>) -> Result<u16, XlsError> {
    if rec.payload.len() < 4 {
        return Err(biff(rec.offset, "BOF 记录长度不足"));
    }
    let version = u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "BOF 截断"))?;
    let kind = u16_at(rec.payload, 2).ok_or_else(|| biff(rec.offset, "BOF 截断"))?;
    if version != 0x0600 {
        return Err(XlsError::UnsupportedBiffVersion { version });
    }
    Ok(kind)
}

struct SheetMeta {
    name: String,
    offset: usize,
    /// BOUNDSHEET 中的类型字节；0 = 普通工作表。
    kind: u8,
}

fn parse_boundsheet(rec: &Record<'_>) -> Result<SheetMeta, XlsError> {
    let p = rec.payload;
    if p.len() < 8 {
        return Err(biff(rec.offset, "BOUNDSHEET 记录长度不足"));
    }
    let offset = u32_at(p, 0).ok_or_else(|| biff(rec.offset, "BOUNDSHEET 偏移截断"))? as usize;
    let kind = p[5];
    let cch = p[6] as usize;
    let grbit = p[7];
    if grbit & !0x01 != 0 {
        return Err(biff(
            rec.offset,
            format!("BOUNDSHEET 名称选项含未知位 0x{grbit:02X}"),
        ));
    }
    let high = grbit & 0x01 != 0;
    let width = if high { 2 } else { 1 };
    let bytes = cch
        .checked_mul(width)
        .ok_or_else(|| biff(rec.offset, "BOUNDSHEET 名称长度溢出"))?;
    let name_bytes =
        bytes_at(p, 8, bytes).ok_or_else(|| biff(rec.offset, "BOUNDSHEET 名称截断"))?;
    if p.len() != 8 + bytes {
        return Err(biff(rec.offset, "BOUNDSHEET 记录含多余字节"));
    }
    let name = if high {
        decode_utf16(name_bytes).map_err(|_| biff(rec.offset, "BOUNDSHEET 名称不是合法 UTF-16"))?
    } else {
        decode_compressed(name_bytes)
    };
    if name.is_empty() {
        return Err(biff(rec.offset, "BOUNDSHEET 名称为空"));
    }
    Ok(SheetMeta { name, offset, kind })
}

fn parse_workbook_stream(stream: &[u8]) -> Result<ParsedWorkbook, XlsError> {
    let mut cur = RecordCursor::new(stream, 0);
    let first = cur.next()?.ok_or_else(|| biff(0, "工作簿流为空"))?;
    if first.id != REC_BOF {
        return Err(biff(
            first.offset,
            format!("首记录不是 BOF（0x{:04X}）", first.id),
        ));
    }
    let kind = parse_bof_kind(&first)?;
    if kind != BOF_GLOBALS {
        return Err(biff(first.offset, "工作簿流首记录不是全局 BOF"));
    }

    let mut metas: Vec<SheetMeta> = Vec::new();
    let mut warnings: Vec<XlsWarning> = Vec::new();
    let mut sst: Vec<String> = Vec::new();
    let mut have_sst = false;
    loop {
        let rec = cur
            .next()?
            .ok_or_else(|| biff(cur.pos, "工作簿全局区缺少 EOF"))?;
        match rec.id {
            REC_EOF => break,
            REC_BOF => return Err(biff(rec.offset, "工作簿全局区出现嵌套 BOF")),
            REC_FILEPASS => return Err(XlsError::Encrypted),
            REC_BOUNDSHEET => {
                let meta = parse_boundsheet(&rec)?;
                if meta.kind == 0 {
                    metas.push(meta);
                } else {
                    warnings.push(XlsWarning {
                        record_id: rec.id,
                        sheet: format!("工作表「{}」", meta.name),
                        count: 1,
                        first_offset: rec.offset,
                    });
                }
            }
            REC_SST => {
                if have_sst {
                    return Err(biff(rec.offset, "重复的 SST 记录"));
                }
                sst = parse_sst(rec.payload, &mut cur)
                    .map_err(|error| error.in_region("工作簿全局区 SST"))?;
                have_sst = true;
            }
            REC_CONTINUE => note_skipped(&mut warnings, rec.id, "工作簿全局区", rec.offset),
            id if GLOBAL_METADATA.contains(&id) => {}
            id => note_skipped(&mut warnings, id, "工作簿全局区", rec.offset),
        }
    }
    let globals_end = cur.pos;

    let mut seen_names = HashSet::new();
    for meta in &metas {
        if !seen_names.insert(meta.name.clone()) {
            return Err(biff(meta.offset, format!("工作表名重复: {}", meta.name)));
        }
    }

    let mut sheets = Vec::with_capacity(metas.len());
    for (index, meta) in metas.iter().enumerate() {
        let sheet = parse_sheet(meta, stream, globals_end, &sst, &mut warnings)
            .map_err(|error| error.in_sheet(index + 1, &meta.name))?;
        sheets.push(sheet);
    }
    Ok(ParsedWorkbook { sheets, warnings })
}

// ---------- SST ----------

struct SegmentReader<'a> {
    segs: Vec<&'a [u8]>,
    si: usize,
    off: usize,
}

impl<'a> SegmentReader<'a> {
    fn new(segs: Vec<&'a [u8]>) -> Self {
        Self {
            segs,
            si: 0,
            off: 0,
        }
    }

    /// 跳过已读完的段（不消费 CONTINUE 的选项字节）。
    fn normalize(&mut self) {
        while self.si < self.segs.len() && self.off == self.segs[self.si].len() {
            self.si += 1;
            self.off = 0;
        }
    }

    fn read_local(&mut self, n: usize, what: &str) -> Result<&'a [u8], XlsError> {
        self.normalize();
        let seg = self
            .segs
            .get(self.si)
            .copied()
            .ok_or_else(|| biff(0, format!("SST 数据不足: {what}")))?;
        let end = self
            .off
            .checked_add(n)
            .ok_or_else(|| biff(0, "SST 偏移溢出"))?;
        let out = seg
            .get(self.off..end)
            .ok_or_else(|| biff(0, format!("SST 字段跨 CONTINUE 或截断: {what}")))?;
        self.off = end;
        Ok(out)
    }

    fn read_u8_local(&mut self, what: &str) -> Result<u8, XlsError> {
        let b = self.read_local(1, what)?;
        Ok(b[0])
    }

    fn read_u16_local(&mut self, what: &str) -> Result<u16, XlsError> {
        let b = self.read_local(2, what)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    fn read_u32_local(&mut self, what: &str) -> Result<u32, XlsError> {
        let b = self.read_local(4, what)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    /// 读字符数据；跨 CONTINUE 时，下一段首字节是新的 fHighByte 选项。
    fn read_chars(&mut self, cch: usize, mut high: bool) -> Result<String, XlsError> {
        let mut units: Vec<u16> = Vec::with_capacity(cch);
        let mut got = 0usize;
        while got < cch {
            let seg = self
                .segs
                .get(self.si)
                .copied()
                .ok_or_else(|| biff(0, "SST 字符串字符数据提前结束"))?;
            if self.off == seg.len() {
                self.si += 1;
                self.off = 0;
                let cont = self
                    .segs
                    .get(self.si)
                    .copied()
                    .ok_or_else(|| biff(0, "SST 字符串字符数据提前结束"))?;
                let opt = *cont
                    .first()
                    .ok_or_else(|| biff(0, "SST CONTINUE 记录为空"))?;
                if opt & !0x01 != 0 {
                    return Err(biff(
                        0,
                        format!("SST CONTINUE 选项字节含未知位 0x{opt:02X}"),
                    ));
                }
                high = opt & 0x01 != 0;
                self.off = 1;
                continue;
            }
            let width = if high { 2 } else { 1 };
            let avail = (seg.len() - self.off) / width;
            if avail == 0 {
                // UTF-16 字符被拆到记录边界；CONTINUE 首字节是选项，无法拼接。
                return Err(biff(0, "SST 字符跨 CONTINUE 记录拆分"));
            }
            let take = avail.min(cch - got);
            let bytes = &seg[self.off..self.off + take * width];
            if high {
                for pair in bytes.chunks_exact(2) {
                    units.push(u16::from_le_bytes([pair[0], pair[1]]));
                }
            } else {
                for &b in bytes {
                    units.push(u16::from(b));
                }
            }
            self.off += take * width;
            got += take;
        }
        String::from_utf16(&units).map_err(|_| biff(0, "SST 字符串不是合法 UTF-16"))
    }

    /// 跳过富文本段/扩展数据；跨 CONTINUE 时不消费选项字节。
    fn skip_raw(&mut self, mut n: usize) -> Result<(), XlsError> {
        while n > 0 {
            self.normalize();
            let seg = self
                .segs
                .get(self.si)
                .copied()
                .ok_or_else(|| biff(0, "SST 富文本/扩展数据提前结束"))?;
            let avail = seg.len() - self.off;
            if avail == 0 {
                return Err(biff(0, "SST 富文本/扩展数据提前结束"));
            }
            let take = avail.min(n);
            self.off += take;
            n -= take;
        }
        Ok(())
    }

    fn at_end(&mut self) -> bool {
        self.normalize();
        self.si >= self.segs.len()
    }

    fn read_sst_string(&mut self) -> Result<String, XlsError> {
        let cch = self.read_u16_local("字符串字符数")? as usize;
        let grbit = self.read_u8_local("字符串选项")?;
        if grbit & !0x0D != 0 {
            return Err(biff(0, format!("SST 字符串选项含未知位 0x{grbit:02X}")));
        }
        let rich = grbit & 0x08 != 0;
        let ext = grbit & 0x04 != 0;
        let high = grbit & 0x01 != 0;
        let c_run = if rich {
            self.read_u16_local("富文本段数")? as usize
        } else {
            0
        };
        let cb_ext = if ext {
            self.read_u32_local("扩展数据长度")? as usize
        } else {
            0
        };
        let text = self.read_chars(cch, high)?;
        let run_bytes = c_run
            .checked_mul(4)
            .ok_or_else(|| biff(0, "富文本段数溢出"))?;
        self.skip_raw(run_bytes)?;
        self.skip_raw(cb_ext)?;
        Ok(text)
    }
}

fn parse_sst<'a>(first: &'a [u8], cur: &mut RecordCursor<'a>) -> Result<Vec<String>, XlsError> {
    if first.len() < 8 {
        return Err(biff(0, "SST 记录长度不足"));
    }
    let unique = u32_at(first, 4).ok_or_else(|| biff(0, "SST 记录头截断"))? as usize;
    if unique > 10_000_000 {
        return Err(biff(0, format!("SST 字符串数异常: {unique}")));
    }
    let mut segs = vec![first];
    loop {
        let saved = cur.pos;
        let Some(rec) = cur.next()? else { break };
        if rec.id == REC_CONTINUE {
            segs.push(rec.payload);
        } else {
            cur.pos = saved;
            break;
        }
    }
    let mut reader = SegmentReader::new(segs);
    reader.off = 8;
    let mut strings = Vec::with_capacity(unique.min(65_536));
    for _ in 0..unique {
        strings.push(reader.read_sst_string()?);
    }
    if !reader.at_end() {
        return Err(biff(0, "SST 解析后仍有残留字节（记录结构未对齐）"));
    }
    Ok(strings)
}

// ---------- 字符串解码 ----------

fn decode_compressed(bytes: &[u8]) -> String {
    bytes.iter().copied().map(char::from).collect()
}

fn decode_utf16(bytes: &[u8]) -> Result<String, ()> {
    let units: Vec<u16> = bytes
        .chunks_exact(2)
        .map(|c| u16::from_le_bytes([c[0], c[1]]))
        .collect();
    String::from_utf16(&units).map_err(|_| ())
}

fn parse_unicode_string16(p: &[u8], offset: usize) -> Result<String, XlsError> {
    if p.len() < 3 {
        return Err(biff(offset, "字符串记录长度不足"));
    }
    let cch = u16_at(p, 0).ok_or_else(|| biff(offset, "字符串长度截断"))? as usize;
    let grbit = p[2];
    if grbit & !0x01 != 0 {
        return Err(biff(offset, format!("字符串选项含未知位 0x{grbit:02X}")));
    }
    let high = grbit & 0x01 != 0;
    let width = if high { 2 } else { 1 };
    let need = cch
        .checked_mul(width)
        .and_then(|n| n.checked_add(3))
        .ok_or_else(|| biff(offset, "字符串长度溢出"))?;
    if p.len() != need {
        return Err(biff(
            offset,
            format!("字符串记录长度不符：声明 {cch} 字符，记录 {} 字节", p.len()),
        ));
    }
    let bytes = &p[3..];
    if high {
        decode_utf16(bytes).map_err(|_| biff(offset, "字符串不是合法 UTF-16"))
    } else {
        Ok(decode_compressed(bytes))
    }
}

// ---------- 数值 ----------

/// 还原 RK 编码。
///
/// `/100` 是 Excel 文件格式的定点表示还原（fX100 标志），不是业务金额运算；
/// 金额仍由导入层按十进制规则转分。
#[allow(clippy::float_arithmetic)]
fn decode_rk(rk: u32) -> f64 {
    let hundred = rk & 0x01 != 0;
    let value = if rk & 0x02 != 0 {
        // 30 位有符号整数（bit1=fInt）。
        let int = (rk as i32) >> 2;
        int as f64
    } else {
        // 高 30 位是 IEEE-754 double 的高位，低 34 位为 0。
        f64::from_bits(((rk & 0xFFFF_FFFC) as u64) << 32)
    };
    if hundred {
        value / 100.0
    } else {
        value
    }
}

enum FormulaValue {
    Number(f64),
    Bool(bool),
    /// 字符串结果，值在紧随其后的 STRING 记录里。
    TextPending,
    /// 空字符串结果（不是空单元格）。
    EmptyText,
}

fn parse_formula(p: &[u8], sheet: &str, rec: &Record<'_>) -> Result<FormulaValue, XlsError> {
    if p.len() < 20 {
        return Err(biff(rec.offset, "FORMULA 记录长度不足"));
    }
    let row = u16_at(p, 0).ok_or_else(|| biff(rec.offset, "FORMULA 截断"))? as usize;
    let col = u16_at(p, 2).ok_or_else(|| biff(rec.offset, "FORMULA 截断"))? as usize;
    let raw = bytes_at(p, 6, 8).ok_or_else(|| biff(rec.offset, "FORMULA 结果截断"))?;
    if raw[6] == 0xFF && raw[7] == 0xFF {
        match raw[0] {
            0 => Ok(FormulaValue::TextPending),
            1 => {
                let value = raw[2];
                if value > 1 {
                    return Err(cell_error(
                        sheet,
                        rec,
                        row,
                        col,
                        format!("公式布尔结果值 {value} 非法"),
                    ));
                }
                Ok(FormulaValue::Bool(value == 1))
            }
            2 => Err(cell_error(
                sheet,
                rec,
                row,
                col,
                format!("公式结果为错误值 0x{:02X}", raw[2]),
            )),
            3 => Ok(FormulaValue::EmptyText),
            other => Err(cell_error(
                sheet,
                rec,
                row,
                col,
                format!("未知的公式结果类型 {other}"),
            )),
        }
    } else {
        let mut bytes = [0u8; 8];
        bytes.copy_from_slice(raw);
        let value = f64::from_le_bytes(bytes);
        if !value.is_finite() {
            return Err(cell_error(sheet, rec, row, col, "公式结果不是有限数值"));
        }
        Ok(FormulaValue::Number(value))
    }
}

// ---------- 工作表 ----------

struct SheetBuilder {
    rows: Vec<Vec<Cell>>,
    occupied: Vec<Vec<bool>>,
    cell_count: usize,
}

impl SheetBuilder {
    fn new() -> Self {
        Self {
            rows: Vec::new(),
            occupied: Vec::new(),
            cell_count: 0,
        }
    }

    fn set_cell(
        &mut self,
        row: usize,
        col: usize,
        cell: Cell,
        sheet: &str,
        rec: &Record<'_>,
    ) -> Result<(), XlsError> {
        if col >= MAX_COLS {
            return Err(cell_error(
                sheet,
                rec,
                row,
                col,
                format!("列号 {col} 超出 BIFF8 上限 {MAX_COLS}"),
            ));
        }
        self.cell_count += 1;
        if self.cell_count > MAX_CELLS {
            return Err(cell_error(
                sheet,
                rec,
                row,
                col,
                "工作表单元格总数超过解析上限",
            ));
        }
        while self.rows.len() <= row {
            self.rows.push(Vec::new());
            self.occupied.push(Vec::new());
        }
        let cells = &mut self.rows[row];
        let occ = &mut self.occupied[row];
        while cells.len() <= col {
            cells.push(Cell::Empty);
            occ.push(false);
        }
        if occ[col] {
            return Err(cell_error(sheet, rec, row, col, "同一单元格出现重复记录"));
        }
        occ[col] = true;
        cells[col] = cell;
        Ok(())
    }

    fn finish(self, name: String) -> Sheet {
        let width = self.rows.iter().map(Vec::len).max().unwrap_or(0);
        let mut rows = self.rows;
        for row in &mut rows {
            row.resize(width, Cell::Empty);
        }
        Sheet { name, rows }
    }
}

fn parse_sheet(
    meta: &SheetMeta,
    stream: &[u8],
    globals_end: usize,
    sst: &[String],
    warnings: &mut Vec<XlsWarning>,
) -> Result<Sheet, XlsError> {
    if meta.offset < globals_end || meta.offset >= stream.len() {
        return Err(biff(
            meta.offset,
            format!("工作表「{}」偏移不在工作表区", meta.name),
        ));
    }
    let mut cur = RecordCursor::new(stream, meta.offset);
    let bof = cur
        .next()?
        .ok_or_else(|| biff(meta.offset, "工作表流为空"))?;
    if bof.id != REC_BOF {
        return Err(biff(bof.offset, "工作表起始记录不是 BOF"));
    }
    let kind = parse_bof_kind(&bof)?;
    if kind != BOF_WORKSHEET {
        return Err(biff(
            bof.offset,
            format!(
                "工作表「{}」BOF 类型 0x{kind:04X} 不是普通工作表",
                meta.name
            ),
        ));
    }

    let mut builder = SheetBuilder::new();
    let mut pending_formula: Option<(usize, usize)> = None;
    loop {
        let rec = cur
            .next()?
            .ok_or_else(|| biff(cur.pos, format!("工作表「{}」缺少 EOF", meta.name)))?;
        if let Some((row, col)) = pending_formula {
            if rec.id != REC_STRING {
                return Err(biff(
                    rec.offset,
                    format!(
                        "工作表「{}」公式字符串结果后缺少 STRING 记录（遇到 0x{:04X}）",
                        meta.name, rec.id
                    ),
                ));
            }
            let text = parse_unicode_string16(rec.payload, rec.offset)?;
            builder.set_cell(row, col, Cell::Text(text), &meta.name, &rec)?;
            pending_formula = None;
            continue;
        }
        match rec.id {
            REC_EOF => break,
            REC_BOF => return Err(biff(rec.offset, "工作表内出现嵌套 BOF")),
            REC_CONTINUE => note_skipped(warnings, rec.id, &meta.name, rec.offset),
            REC_LABELSST => {
                if rec.payload.len() != 10 {
                    return Err(biff(rec.offset, "LABELSST 记录长度不为 10"));
                }
                let row = u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "LABELSST 截断"))?
                    as usize;
                let col = u16_at(rec.payload, 2).ok_or_else(|| biff(rec.offset, "LABELSST 截断"))?
                    as usize;
                let isst = u32_at(rec.payload, 6)
                    .ok_or_else(|| biff(rec.offset, "LABELSST 截断"))?
                    as usize;
                let text = sst.get(isst).ok_or_else(|| {
                    cell_error(
                        &meta.name,
                        &rec,
                        row,
                        col,
                        format!("SST 索引 {isst} 越界（共 {} 条）", sst.len()),
                    )
                })?;
                builder.set_cell(row, col, Cell::Text(text.clone()), &meta.name, &rec)?;
            }
            REC_LABEL => {
                if rec.payload.len() < 9 {
                    return Err(biff(rec.offset, "LABEL 记录长度不足"));
                }
                let row =
                    u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "LABEL 截断"))? as usize;
                let col =
                    u16_at(rec.payload, 2).ok_or_else(|| biff(rec.offset, "LABEL 截断"))? as usize;
                let text = parse_unicode_string16(&rec.payload[6..], rec.offset)?;
                builder.set_cell(row, col, Cell::Text(text), &meta.name, &rec)?;
            }
            REC_NUMBER => {
                if rec.payload.len() != 14 {
                    return Err(biff(rec.offset, "NUMBER 记录长度不为 14"));
                }
                let row =
                    u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "NUMBER 截断"))? as usize;
                let col =
                    u16_at(rec.payload, 2).ok_or_else(|| biff(rec.offset, "NUMBER 截断"))? as usize;
                let raw = bytes_at(rec.payload, 6, 8)
                    .ok_or_else(|| biff(rec.offset, "NUMBER 数值截断"))?;
                let mut bytes = [0u8; 8];
                bytes.copy_from_slice(raw);
                let value = f64::from_le_bytes(bytes);
                if !value.is_finite() {
                    return Err(cell_error(
                        &meta.name,
                        &rec,
                        row,
                        col,
                        "NUMBER 不是有限数值",
                    ));
                }
                builder.set_cell(row, col, Cell::Number(value), &meta.name, &rec)?;
            }
            REC_RK => {
                if rec.payload.len() != 10 {
                    return Err(biff(rec.offset, "RK 记录长度不为 10"));
                }
                let row =
                    u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "RK 截断"))? as usize;
                let col =
                    u16_at(rec.payload, 2).ok_or_else(|| biff(rec.offset, "RK 截断"))? as usize;
                let rk = u32_at(rec.payload, 6).ok_or_else(|| biff(rec.offset, "RK 截断"))?;
                let value = decode_rk(rk);
                if !value.is_finite() {
                    return Err(cell_error(&meta.name, &rec, row, col, "RK 不是有限数值"));
                }
                builder.set_cell(row, col, Cell::Number(value), &meta.name, &rec)?;
            }
            REC_MULRK => {
                if rec.payload.len() < 12 || (rec.payload.len() - 6) % 6 != 0 {
                    return Err(biff(rec.offset, "MULRK 记录长度非法"));
                }
                let row =
                    u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "MULRK 截断"))? as usize;
                let col_first =
                    u16_at(rec.payload, 2).ok_or_else(|| biff(rec.offset, "MULRK 截断"))? as usize;
                let count = (rec.payload.len() - 6) / 6;
                let col_last = u16_at(rec.payload, rec.payload.len() - 2)
                    .ok_or_else(|| biff(rec.offset, "MULRK 截断"))?
                    as usize;
                if col_last != col_first + count - 1 {
                    return Err(biff(
                        rec.offset,
                        format!("MULRK 列范围不一致：{col_first}..{col_last}，共 {count} 个"),
                    ));
                }
                for i in 0..count {
                    let rk = u32_at(rec.payload, 4 + i * 6 + 2)
                        .ok_or_else(|| biff(rec.offset, "MULRK 数值截断"))?;
                    let value = decode_rk(rk);
                    if !value.is_finite() {
                        return Err(cell_error(
                            &meta.name,
                            &rec,
                            row,
                            col_first + i,
                            "MULRK 含非有限数值",
                        ));
                    }
                    builder.set_cell(row, col_first + i, Cell::Number(value), &meta.name, &rec)?;
                }
            }
            REC_BLANK => {
                if rec.payload.len() != 6 {
                    return Err(biff(rec.offset, "BLANK 记录长度不为 6"));
                }
                let row =
                    u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "BLANK 截断"))? as usize;
                let col =
                    u16_at(rec.payload, 2).ok_or_else(|| biff(rec.offset, "BLANK 截断"))? as usize;
                builder.set_cell(row, col, Cell::Empty, &meta.name, &rec)?;
            }
            REC_MULBLANK => {
                if rec.payload.len() < 8 || (rec.payload.len() - 6) % 2 != 0 {
                    return Err(biff(rec.offset, "MULBLANK 记录长度非法"));
                }
                let row = u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "MULBLANK 截断"))?
                    as usize;
                let col_first = u16_at(rec.payload, 2)
                    .ok_or_else(|| biff(rec.offset, "MULBLANK 截断"))?
                    as usize;
                let count = (rec.payload.len() - 6) / 2;
                let col_last = u16_at(rec.payload, rec.payload.len() - 2)
                    .ok_or_else(|| biff(rec.offset, "MULBLANK 截断"))?
                    as usize;
                if col_last != col_first + count - 1 {
                    return Err(biff(
                        rec.offset,
                        format!("MULBLANK 列范围不一致：{col_first}..{col_last}，共 {count} 个"),
                    ));
                }
                for i in 0..count {
                    builder.set_cell(row, col_first + i, Cell::Empty, &meta.name, &rec)?;
                }
            }
            REC_FORMULA => {
                let row = u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "FORMULA 截断"))?
                    as usize;
                let col = u16_at(rec.payload, 2).ok_or_else(|| biff(rec.offset, "FORMULA 截断"))?
                    as usize;
                match parse_formula(rec.payload, &meta.name, &rec)? {
                    FormulaValue::Number(value) => {
                        builder.set_cell(row, col, Cell::Number(value), &meta.name, &rec)?;
                    }
                    FormulaValue::Bool(value) => {
                        let number = if value { 1.0 } else { 0.0 };
                        builder.set_cell(row, col, Cell::Number(number), &meta.name, &rec)?;
                    }
                    FormulaValue::EmptyText => {
                        builder.set_cell(row, col, Cell::Text(String::new()), &meta.name, &rec)?;
                    }
                    FormulaValue::TextPending => pending_formula = Some((row, col)),
                }
            }
            REC_STRING => note_skipped(warnings, rec.id, &meta.name, rec.offset),
            REC_BOOLERR => {
                if rec.payload.len() != 8 && rec.payload.len() != 9 {
                    return Err(biff(rec.offset, "BOOLERR 记录长度非法"));
                }
                let row = u16_at(rec.payload, 0).ok_or_else(|| biff(rec.offset, "BOOLERR 截断"))?
                    as usize;
                let col = u16_at(rec.payload, 2).ok_or_else(|| biff(rec.offset, "BOOLERR 截断"))?
                    as usize;
                let value = rec.payload[6];
                let is_error = rec.payload[7];
                if is_error != 0 {
                    return Err(cell_error(
                        &meta.name,
                        &rec,
                        row,
                        col,
                        format!("单元格错误值 0x{value:02X}"),
                    ));
                }
                if value > 1 {
                    return Err(cell_error(
                        &meta.name,
                        &rec,
                        row,
                        col,
                        format!("布尔值 {value} 非法"),
                    ));
                }
                let number = if value == 1 { 1.0 } else { 0.0 };
                builder.set_cell(row, col, Cell::Number(number), &meta.name, &rec)?;
            }
            id if SHEET_METADATA.contains(&id) => {}
            id => note_skipped(warnings, id, &meta.name, rec.offset),
        }
    }
    if pending_formula.is_some() {
        return Err(biff(cur.pos, "工作表在公式字符串结果前结束"));
    }
    Ok(builder.finish(meta.name.clone()))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    // ---------- 合成 CFB ----------

    const SECTOR: usize = 512;

    fn put_u16(buf: &mut [u8], off: usize, v: u16) {
        buf[off..off + 2].copy_from_slice(&v.to_le_bytes());
    }

    fn put_u32(buf: &mut [u8], off: usize, v: u32) {
        buf[off..off + 4].copy_from_slice(&v.to_le_bytes());
    }

    fn put_u64(buf: &mut [u8], off: usize, v: u64) {
        buf[off..off + 8].copy_from_slice(&v.to_le_bytes());
    }

    fn dir_entry(name: &str, kind: u8, start: u32, size: u64) -> Vec<u8> {
        let mut e = vec![0u8; 128];
        let units: Vec<u16> = name.encode_utf16().chain(std::iter::once(0)).collect();
        for (i, unit) in units.iter().enumerate() {
            put_u16(&mut e, i * 2, *unit);
        }
        put_u16(&mut e, 0x40, (units.len() * 2) as u16);
        e[0x42] = kind;
        e[0x43] = 1;
        put_u32(&mut e, 0x44, NOSTREAM);
        put_u32(&mut e, 0x48, NOSTREAM);
        put_u32(&mut e, 0x4C, NOSTREAM);
        put_u32(&mut e, 0x74, start);
        put_u64(&mut e, 0x78, size);
        e
    }

    fn cfb_header(num_fat: u32, first_minifat: u32, num_minifat: u32) -> Vec<u8> {
        let mut header = vec![0u8; SECTOR];
        header[..8].copy_from_slice(&OLE_SIGNATURE);
        put_u16(&mut header, 0x18, 0x003E);
        put_u16(&mut header, 0x1A, 3);
        put_u16(&mut header, 0x1C, 0xFFFE);
        put_u16(&mut header, 0x1E, 9);
        put_u16(&mut header, 0x20, 6);
        put_u32(&mut header, 0x2C, num_fat);
        put_u32(&mut header, 0x30, 1);
        put_u32(&mut header, 0x38, 4096);
        put_u32(&mut header, 0x3C, first_minifat);
        put_u32(&mut header, 0x40, num_minifat);
        put_u32(&mut header, 0x44, ENDOFCHAIN);
        put_u32(&mut header, 0x48, 0);
        for i in 0..109 {
            put_u32(&mut header, 0x4C + i * 4, FREESECT);
        }
        put_u32(&mut header, 0x4C, 0);
        header
    }

    fn fat_sector(entries: &[u32]) -> Vec<u8> {
        let mut fat = vec![0u8; SECTOR];
        for (i, entry) in entries.iter().enumerate() {
            put_u32(&mut fat, i * 4, *entry);
        }
        fat
    }

    /// 标准 FAT 流（声明大小 >= 4096）。
    fn build_cfb_standard(stream: &[u8]) -> Vec<u8> {
        let mut data = stream.to_vec();
        while data.len() < 4096 || data.len() % SECTOR != 0 {
            data.push(0);
        }
        let stream_sectors = data.len() / SECTOR;
        let mut fat_entries = vec![FREESECT; 128];
        fat_entries[0] = FATSECT;
        fat_entries[1] = ENDOFCHAIN;
        for i in 0..stream_sectors {
            fat_entries[2 + i] = if i + 1 < stream_sectors {
                (3 + i) as u32
            } else {
                ENDOFCHAIN
            };
        }
        let mut dir = vec![0u8; SECTOR];
        dir[..128].copy_from_slice(&dir_entry("Root Entry", 5, ENDOFCHAIN, 0));
        dir[128..256].copy_from_slice(&dir_entry("Workbook", 2, 2, data.len() as u64));

        let mut out = cfb_header(1, ENDOFCHAIN, 0);
        out.extend_from_slice(&fat_sector(&fat_entries));
        out.extend_from_slice(&dir);
        out.extend_from_slice(&data);
        out
    }

    /// mini-stream 流（声明大小 < 4096）。
    fn build_cfb_mini(stream: &[u8]) -> Vec<u8> {
        assert!(stream.len() < 4096);
        let mini_sectors = stream.len().div_ceil(64);
        let container_len = mini_sectors * 64;
        let container_sectors = container_len.div_ceil(SECTOR);
        let mini_fat_sector = 2 + container_sectors;
        let mut fat_entries = vec![FREESECT; 128];
        fat_entries[0] = FATSECT;
        fat_entries[1] = ENDOFCHAIN;
        for i in 0..container_sectors {
            fat_entries[2 + i] = if i + 1 < container_sectors {
                (3 + i) as u32
            } else {
                ENDOFCHAIN
            };
        }
        fat_entries[mini_fat_sector] = ENDOFCHAIN;

        let mut mini_fat_entries = vec![FREESECT; 128];
        for (i, entry) in mini_fat_entries[..mini_sectors].iter_mut().enumerate() {
            *entry = if i + 1 < mini_sectors {
                (i + 1) as u32
            } else {
                ENDOFCHAIN
            };
        }

        let mut dir = vec![0u8; SECTOR];
        dir[..128].copy_from_slice(&dir_entry("Root Entry", 5, 2, container_len as u64));
        dir[128..256].copy_from_slice(&dir_entry("Workbook", 2, 0, stream.len() as u64));

        let mut container = stream.to_vec();
        container.resize(container_sectors * SECTOR, 0);

        let mut out = cfb_header(1, mini_fat_sector as u32, 1);
        out.extend_from_slice(&fat_sector(&fat_entries));
        out.extend_from_slice(&dir);
        out.extend_from_slice(&container);
        out.extend_from_slice(&fat_sector(&mini_fat_entries));
        out
    }

    // ---------- 合成 BIFF ----------

    fn rec(id: u16, payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(4 + payload.len());
        out.extend_from_slice(&id.to_le_bytes());
        out.extend_from_slice(&(payload.len() as u16).to_le_bytes());
        out.extend_from_slice(payload);
        out
    }

    fn bof(kind: u16) -> Vec<u8> {
        let mut p = vec![0u8; 16];
        put_u16(&mut p, 0, 0x0600);
        put_u16(&mut p, 2, kind);
        put_u16(&mut p, 4, 0x0DBB);
        put_u16(&mut p, 6, 0x07CC);
        rec(REC_BOF, &p)
    }

    fn eof() -> Vec<u8> {
        rec(REC_EOF, &[])
    }

    fn boundsheet_len(name: &str) -> usize {
        4 + 8 + name.encode_utf16().count() * 2
    }

    fn boundsheet(name: &str, offset: usize) -> Vec<u8> {
        let units: Vec<u16> = name.encode_utf16().collect();
        let mut p = Vec::new();
        p.extend_from_slice(&(offset as u32).to_le_bytes());
        p.push(0); // 可见
        p.push(0); // 普通工作表
        p.push(units.len() as u8);
        p.push(1); // UTF-16
        for unit in units {
            p.extend_from_slice(&unit.to_le_bytes());
        }
        rec(REC_BOUNDSHEET, &p)
    }

    fn build_workbook(sheet_defs: &[(&str, Vec<u8>)], globals_extra: &[Vec<u8>]) -> Vec<u8> {
        let extra_len: usize = globals_extra.iter().map(Vec::len).sum();
        let bounds_len: usize = sheet_defs.iter().map(|(n, _)| boundsheet_len(n)).sum();
        let mut offset = 20 + extra_len + bounds_len + 4;
        let mut out = bof(BOF_GLOBALS);
        for r in globals_extra {
            out.extend_from_slice(r);
        }
        for (name, sheet) in sheet_defs {
            out.extend_from_slice(&boundsheet(name, offset));
            offset += sheet.len();
        }
        out.extend_from_slice(&eof());
        for (_, sheet) in sheet_defs {
            out.extend_from_slice(sheet);
        }
        out
    }

    fn sheet_stream(records: &[Vec<u8>]) -> Vec<u8> {
        let mut out = bof(BOF_WORKSHEET);
        for r in records {
            out.extend_from_slice(r);
        }
        out.extend_from_slice(&eof());
        out
    }

    fn sst_header(total: u32, unique: u32) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&total.to_le_bytes());
        p.extend_from_slice(&unique.to_le_bytes());
        p
    }

    fn utf16_string(text: &str) -> Vec<u8> {
        let units: Vec<u16> = text.encode_utf16().collect();
        let mut p = Vec::new();
        p.extend_from_slice(&(units.len() as u16).to_le_bytes());
        p.push(1);
        for unit in units {
            p.extend_from_slice(&unit.to_le_bytes());
        }
        p
    }

    fn labelsst(row: u16, col: u16, isst: u32) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&row.to_le_bytes());
        p.extend_from_slice(&col.to_le_bytes());
        p.extend_from_slice(&0u16.to_le_bytes());
        p.extend_from_slice(&isst.to_le_bytes());
        rec(REC_LABELSST, &p)
    }

    fn label(row: u16, col: u16, text: &str) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&row.to_le_bytes());
        p.extend_from_slice(&col.to_le_bytes());
        p.extend_from_slice(&0u16.to_le_bytes());
        p.extend_from_slice(&utf16_string(text));
        rec(REC_LABEL, &p)
    }

    fn number(row: u16, col: u16, value: f64) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&row.to_le_bytes());
        p.extend_from_slice(&col.to_le_bytes());
        p.extend_from_slice(&0u16.to_le_bytes());
        p.extend_from_slice(&value.to_le_bytes());
        rec(REC_NUMBER, &p)
    }

    fn rk(row: u16, col: u16, value: u32) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&row.to_le_bytes());
        p.extend_from_slice(&col.to_le_bytes());
        p.extend_from_slice(&0u16.to_le_bytes());
        p.extend_from_slice(&value.to_le_bytes());
        rec(REC_RK, &p)
    }

    fn mulrk(row: u16, col_first: u16, values: &[u32]) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&row.to_le_bytes());
        p.extend_from_slice(&col_first.to_le_bytes());
        for value in values {
            p.extend_from_slice(&0u16.to_le_bytes());
            p.extend_from_slice(&value.to_le_bytes());
        }
        let col_last = col_first + values.len() as u16 - 1;
        p.extend_from_slice(&col_last.to_le_bytes());
        rec(REC_MULRK, &p)
    }

    fn blank(row: u16, col: u16) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&row.to_le_bytes());
        p.extend_from_slice(&col.to_le_bytes());
        p.extend_from_slice(&0u16.to_le_bytes());
        rec(REC_BLANK, &p)
    }

    fn mulblank(row: u16, col_first: u16, count: u16) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&row.to_le_bytes());
        p.extend_from_slice(&col_first.to_le_bytes());
        for _ in 0..count {
            p.extend_from_slice(&0u16.to_le_bytes());
        }
        p.extend_from_slice(&(col_first + count - 1).to_le_bytes());
        rec(REC_MULBLANK, &p)
    }

    fn formula_payload(row: u16, col: u16, result: [u8; 8]) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&row.to_le_bytes());
        p.extend_from_slice(&col.to_le_bytes());
        p.extend_from_slice(&0u16.to_le_bytes());
        p.extend_from_slice(&result);
        p.extend_from_slice(&0u16.to_le_bytes());
        p.extend_from_slice(&0u32.to_le_bytes());
        p
    }

    fn formula_number(row: u16, col: u16, value: f64) -> Vec<u8> {
        rec(REC_FORMULA, &formula_payload(row, col, value.to_le_bytes()))
    }

    fn formula_string(row: u16, col: u16) -> Vec<u8> {
        let mut result = [0u8; 8];
        result[6] = 0xFF;
        result[7] = 0xFF;
        rec(REC_FORMULA, &formula_payload(row, col, result))
    }

    fn formula_empty_string(row: u16, col: u16) -> Vec<u8> {
        let mut result = [0u8; 8];
        result[0] = 3;
        result[6] = 0xFF;
        result[7] = 0xFF;
        rec(REC_FORMULA, &formula_payload(row, col, result))
    }

    fn boolerr(row: u16, col: u16, value: u8, is_error: u8) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&row.to_le_bytes());
        p.extend_from_slice(&col.to_le_bytes());
        p.extend_from_slice(&0u16.to_le_bytes());
        p.push(value);
        p.push(is_error);
        rec(REC_BOOLERR, &p)
    }

    fn int_rk(value: i32) -> u32 {
        ((value as u32) << 2) | 0b10
    }

    fn float_rk(value: f64) -> u32 {
        ((value.to_bits() >> 32) as u32) & 0xFFFF_FFFC
    }

    // ---------- 测试 ----------

    #[test]
    fn parses_ole_standard_stream() {
        let mut sst = sst_header(1, 1);
        sst.extend_from_slice(&utf16_string("ok"));
        let sheet = sheet_stream(&[labelsst(0, 0, 0)]);
        let wb = build_workbook(&[("S", sheet)], &[rec(REC_SST, &sst)]);
        let sheets = parse_xls_bytes(&build_cfb_standard(&wb)).unwrap();
        assert_eq!(sheets.len(), 1);
        assert_eq!(sheets[0].name, "S");
        assert_eq!(sheets[0].rows, vec![vec![Cell::Text("ok".to_string())]]);
    }

    #[test]
    fn parses_ole_mini_stream() {
        let mut sst = sst_header(1, 1);
        sst.extend_from_slice(&utf16_string("mini"));
        let sheet = sheet_stream(&[labelsst(0, 0, 0)]);
        let wb = build_workbook(&[("S", sheet)], &[rec(REC_SST, &sst)]);
        let sheets = parse_xls_bytes(&build_cfb_mini(&wb)).unwrap();
        assert_eq!(sheets[0].rows, vec![vec![Cell::Text("mini".to_string())]]);
    }

    #[test]
    fn rejects_non_ole_input() {
        assert!(matches!(
            parse_xls_bytes(b"not an ole file"),
            Err(XlsError::NotOle2(_))
        ));
    }

    #[test]
    fn sst_across_continue_switches_encoding() {
        let mut first = sst_header(2, 2);
        first.extend_from_slice(&2u16.to_le_bytes());
        first.push(0); // 压缩字符串
        first.push(b'A');
        let mut cont = vec![0x01u8]; // 续接段改用 UTF-16
        cont.extend_from_slice(&0x6C49u16.to_le_bytes()); // 汉
        cont.extend_from_slice(&1u16.to_le_bytes()); // 下一个字符串
        cont.push(0);
        cont.push(b'Z');
        let sheet = sheet_stream(&[labelsst(0, 0, 0), labelsst(0, 1, 1)]);
        let wb = build_workbook(
            &[("S", sheet)],
            &[rec(REC_SST, &first), rec(REC_CONTINUE, &cont)],
        );
        let sheets = parse_workbook_stream(&wb).unwrap().sheets;
        assert_eq!(
            sheets[0].rows,
            vec![vec![
                Cell::Text("A汉".to_string()),
                Cell::Text("Z".to_string())
            ]]
        );
    }

    #[test]
    fn sst_rich_text_and_ext_split_across_continue() {
        let mut first = sst_header(1, 1);
        first.extend_from_slice(&2u16.to_le_bytes());
        first.push(0x0D); // fHighByte | fExtSt | fRichSt
        first.extend_from_slice(&1u16.to_le_bytes()); // cRun
        first.extend_from_slice(&4u32.to_le_bytes()); // cbExtRst
        first.extend_from_slice(&0x0041u16.to_le_bytes());
        first.extend_from_slice(&0x0042u16.to_le_bytes());
        let mut cont = Vec::new();
        cont.extend_from_slice(&0u16.to_le_bytes()); // 富文本段起始
        cont.extend_from_slice(&1u16.to_le_bytes()); // 段长
        cont.extend_from_slice(&[0u8; 4]); // 扩展数据
        let sheet = sheet_stream(&[labelsst(0, 0, 0)]);
        let wb = build_workbook(
            &[("S", sheet)],
            &[rec(REC_SST, &first), rec(REC_CONTINUE, &cont)],
        );
        let sheets = parse_workbook_stream(&wb).unwrap().sheets;
        assert_eq!(sheets[0].rows[0][0], Cell::Text("AB".to_string()));
    }

    #[test]
    fn decodes_all_rk_variants() {
        let sheet = sheet_stream(&[
            rk(0, 0, int_rk(1234)),
            rk(0, 1, float_rk(1.5)),
            rk(0, 2, int_rk(1234) | 0b01),
            rk(0, 3, float_rk(1.5) | 0b01),
            rk(0, 4, int_rk(-5)),
        ]);
        let wb = build_workbook(&[("S", sheet)], &[]);
        let sheets = parse_workbook_stream(&wb).unwrap().sheets;
        assert_eq!(sheets[0].rows[0][0], Cell::Number(1234.0));
        assert_eq!(sheets[0].rows[0][1], Cell::Number(1.5));
        assert_eq!(sheets[0].rows[0][2], Cell::Number(12.34));
        assert_eq!(sheets[0].rows[0][3], Cell::Number(0.015));
        assert_eq!(sheets[0].rows[0][4], Cell::Number(-5.0));
    }

    #[test]
    fn mulrk_pads_missing_columns() {
        let sheet = sheet_stream(&[
            mulrk(0, 1, &[int_rk(10), int_rk(20), int_rk(30)]),
            number(0, 5, 9.0),
        ]);
        let wb = build_workbook(&[("S", sheet)], &[]);
        let sheets = parse_workbook_stream(&wb).unwrap().sheets;
        let row = &sheets[0].rows[0];
        assert_eq!(row.len(), 6);
        assert_eq!(row[0], Cell::Empty);
        assert_eq!(row[1], Cell::Number(10.0));
        assert_eq!(row[2], Cell::Number(20.0));
        assert_eq!(row[3], Cell::Number(30.0));
        assert_eq!(row[4], Cell::Empty);
        assert_eq!(row[5], Cell::Number(9.0));
    }

    #[test]
    fn mulblank_keeps_alignment() {
        let sheet = sheet_stream(&[mulblank(0, 0, 3), label(0, 4, "x"), blank(1, 4)]);
        let wb = build_workbook(&[("S", sheet)], &[]);
        let sheets = parse_workbook_stream(&wb).unwrap().sheets;
        let rows = &sheets[0].rows;
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].len(), 5);
        assert_eq!(rows[0][0], Cell::Empty);
        assert_eq!(rows[0][1], Cell::Empty);
        assert_eq!(rows[0][2], Cell::Empty);
        assert_eq!(rows[0][3], Cell::Empty);
        assert_eq!(rows[0][4], Cell::Text("x".to_string()));
        assert_eq!(rows[1], vec![Cell::Empty; 5]);
    }

    #[test]
    fn reads_formula_cached_values() {
        let sheet = sheet_stream(&[
            formula_number(0, 0, 42.5),
            formula_string(1, 0),
            rec(REC_STRING, &utf16_string("cached")),
            formula_empty_string(2, 0),
            boolerr(3, 0, 1, 0),
        ]);
        let wb = build_workbook(&[("S", sheet)], &[]);
        let sheets = parse_workbook_stream(&wb).unwrap().sheets;
        let rows = &sheets[0].rows;
        assert_eq!(rows[0][0], Cell::Number(42.5));
        assert_eq!(rows[1][0], Cell::Text("cached".to_string()));
        assert_eq!(rows[2][0], Cell::Text(String::new()));
        assert_eq!(rows[3][0], Cell::Number(1.0));
    }

    #[test]
    fn rejects_error_cell_values() {
        let sheet = sheet_stream(&[boolerr(0, 0, 0x07, 1)]);
        let wb = build_workbook(&[("S", sheet)], &[]);
        assert!(matches!(
            parse_workbook_stream(&wb),
            Err(XlsError::Cell { .. })
        ));
    }

    #[test]
    fn rejects_invalid_bof_version() {
        let mut p = vec![0u8; 16];
        put_u16(&mut p, 0, 0x0500);
        put_u16(&mut p, 2, BOF_GLOBALS);
        let stream = [rec(REC_BOF, &p), eof()].concat();
        assert!(matches!(
            parse_workbook_stream(&stream),
            Err(XlsError::UnsupportedBiffVersion { version: 0x0500 })
        ));
    }

    #[test]
    fn rejects_encrypted_workbook() {
        let stream = [bof(BOF_GLOBALS), rec(REC_FILEPASS, &[0u8; 6]), eof()].concat();
        assert!(matches!(
            parse_workbook_stream(&stream),
            Err(XlsError::Encrypted)
        ));
    }

    #[test]
    fn skips_unknown_global_record_with_warning() {
        let stream = [bof(BOF_GLOBALS), rec(0x1234, &[]), eof()].concat();
        let parsed = parse_workbook_stream(&stream).unwrap();
        assert!(parsed.sheets.is_empty());
        assert_eq!(parsed.warnings.len(), 1);
        assert_eq!(parsed.warnings[0].record_id, 0x1234);
        assert_eq!(parsed.warnings[0].sheet, "工作簿全局区");
        assert_eq!(parsed.warnings[0].count, 1);
    }

    #[test]
    fn skips_merged_cells_with_warning_and_keeps_cells() {
        let sheet = sheet_stream(&[
            number(0, 0, 1.0),
            rec(0x00E5, &[0u8; 8]),
            number(0, 1, 2.0),
            rec(0x00E5, &[0u8; 8]),
        ]);
        let wb = build_workbook(&[("S", sheet)], &[]);
        let parsed = parse_workbook_stream(&wb).unwrap();
        assert_eq!(parsed.sheets[0].rows[0][0], Cell::Number(1.0));
        assert_eq!(parsed.sheets[0].rows[0][1], Cell::Number(2.0));
        assert_eq!(parsed.warnings.len(), 1);
        assert_eq!(parsed.warnings[0].record_id, 0x00E5);
        assert_eq!(parsed.warnings[0].sheet, "S");
        assert_eq!(parsed.warnings[0].count, 2);
    }

    #[test]
    fn skips_non_worksheet_boundsheet_with_warning() {
        let mut chart = Vec::new();
        chart.extend_from_slice(&0u32.to_le_bytes());
        chart.push(0);
        chart.push(2); // 图表工作表
        chart.push(1);
        chart.push(0);
        chart.push(b'C');
        let worksheet = sheet_stream(&[number(0, 0, 7.0)]);
        let sheet_offset = 20 + boundsheet_len("S") + 4 + chart.len() + 4;
        let wb = [
            bof(BOF_GLOBALS),
            boundsheet("S", sheet_offset),
            rec(REC_BOUNDSHEET, &chart),
            eof(),
            worksheet,
        ]
        .concat();
        let parsed = parse_workbook_stream(&wb).unwrap();
        assert_eq!(parsed.sheets.len(), 1);
        assert_eq!(parsed.sheets[0].rows[0][0], Cell::Number(7.0));
        assert_eq!(parsed.warnings.len(), 1);
        assert_eq!(parsed.warnings[0].record_id, REC_BOUNDSHEET);
        assert!(parsed.warnings[0].sheet.contains('C'));
    }

    #[test]
    fn rejects_duplicate_cell_records() {
        let sheet = sheet_stream(&[number(0, 0, 1.0), number(0, 0, 2.0)]);
        let wb = build_workbook(&[("S", sheet)], &[]);
        assert!(matches!(
            parse_workbook_stream(&wb),
            Err(XlsError::Cell { .. })
        ));
    }

    fn mixed_row(row: u16, cells: &[Cell]) -> Vec<Vec<u8>> {
        cells
            .iter()
            .enumerate()
            .filter_map(|(col, cell)| match cell {
                Cell::Text(text) if !text.is_empty() => Some(label(row, col as u16, text)),
                Cell::Number(value) => Some(number(row, col as u16, *value)),
                _ => None,
            })
            .collect()
    }

    fn header_cells(names: &[&str]) -> Vec<Cell> {
        names
            .iter()
            .map(|name| Cell::Text((*name).to_string()))
            .collect()
    }

    /// 合成六表 BIFF8：含 MERGEDCELLS、DEFINEDNAME、带样式的空表、借贷 2 行、
    /// 无图片 ZIP。断言预检仍能通过并给出正确计数。
    #[test]
    fn tolerant_preflight_skips_harmless_records_and_imports_known_sheets() {
        let expense_header = [
            "账本",
            "支出日期",
            "支出大类",
            "支出小类",
            "支出金额",
            "支出账户",
            "币种",
            "角色",
            "图片名（测试）",
        ];
        let income_header = [
            "账本",
            "收入日期",
            "收入大类",
            "收入小类",
            "收入金额",
            "收入账户",
            "币种",
        ];
        let transfer_header = ["账本", "转账日期", "金额", "币种", "转出账户", "转入账户"];
        let borrow_header = [
            "账本",
            "借贷日期",
            "借贷类别",
            "金额",
            "币种",
            "借贷对象",
            "账户",
        ];

        let mut expense_records = mixed_row(0, &header_cells(&expense_header));
        expense_records.push(rec(0x00E5, &[0u8; 8])); // MERGEDCELLS
        expense_records.extend(mixed_row(
            1,
            &[
                Cell::Text("测试账本".into()),
                Cell::Text("2026-12-11 11:26:33".into()),
                Cell::Text("餐饮".into()),
                Cell::Text("午餐".into()),
                Cell::Number(8.46),
                Cell::Text("现金".into()),
                Cell::Text("人民币".into()),
                Cell::Text("自己：8.46".into()),
                Cell::Text("a.jpg".into()),
            ],
        ));
        let expense = sheet_stream(&expense_records);
        let income = sheet_stream(&mixed_row(0, &header_cells(&income_header)));
        let transfer = sheet_stream(&mixed_row(0, &header_cells(&transfer_header)));

        let mut borrow_records = mixed_row(0, &header_cells(&borrow_header));
        for row in 1..=2u16 {
            borrow_records.extend(mixed_row(
                row,
                &[
                    Cell::Text("测试账本".into()),
                    Cell::Text("2026-12-11 12:00:00".into()),
                    Cell::Text("借入".into()),
                    Cell::Number(100.0),
                    Cell::Text("人民币".into()),
                    Cell::Text("朋友".into()),
                    Cell::Text("现金".into()),
                ],
            ));
        }
        let borrow = sheet_stream(&borrow_records);

        // 只有表头 + 带样式的空白单元格：不应被计为数据行。
        // 应付款与支出口径同表头，应收款与收入口径同表头。
        let mut payable_records = mixed_row(0, &header_cells(&expense_header));
        payable_records.push(blank(1, 0));
        let payable = sheet_stream(&payable_records);
        let receivable = sheet_stream(&mixed_row(0, &header_cells(&income_header)));

        let wb = build_workbook(
            &[
                ("支出", expense),
                ("收入", income),
                ("转账", transfer),
                ("借贷", borrow),
                ("应付款", payable),
                ("应收款", receivable),
            ],
            &[rec(0x0018, &[0u8; 4])], // DEFINEDNAME：无害记录
        );
        let bytes = build_cfb_standard(&wb);

        let parsed = parse_xls_bytes_report(&bytes).unwrap();
        assert_eq!(parsed.sheets.len(), 6);
        assert!(parsed
            .warnings
            .iter()
            .any(|warning| warning.record_id == 0x00E5));
        assert!(parsed
            .warnings
            .iter()
            .any(|warning| warning.record_id == 0x0018));

        let plan = crate::xxjz_import::preflight::inspect_xls_with_options(
            &bytes,
            None,
            crate::xxjz_import::preflight::PreflightOptions {
                allow_missing_images: true,
            },
        )
        .unwrap();
        assert_eq!(plan.book_name, "测试账本");
        // 支出 1 + 借贷 2；六表已知表全部导入，不再跳过借贷。
        assert_eq!(plan.rows.len(), 3);
        assert_eq!(plan.summary.expense_count, 1);
        assert_eq!(plan.summary.expense_total_cents, 846);
        assert_eq!(plan.summary.borrow_count, 2);
        assert_eq!(plan.summary.borrow_in_total_cents, 20_000);
        assert_eq!(plan.summary.images.refs, 1);
        assert_eq!(plan.summary.images.entries, 0);
        assert_eq!(plan.summary.images.missing, 1);
        assert!(
            plan.skipped_sheets.is_empty(),
            "跳过表: {:?}",
            plan.skipped_sheets
        );
    }
}
