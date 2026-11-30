//! FlatBuffers 解码层：按 property id（vtable 槽位）从 ObjectBox 实体值中提取标量/字符串。
//!
//! ObjectBox 值编码（实测见 ADR-0011）：标准 FlatBuffers 小端布局，
//! **vtable 槽位 = property id − 1**（pid 1 = id 列占槽 0）；字段等于默认值
//! （0/false/空）时被省略，读取返回 `None`，语义同默认值。
//!
//! 自研最小解码器（约百行）而非 flatbuffers crate 的 schema-less API：
//! crate 只提供由生成代码驱动的强类型访问，无公开的按槽位通用读接口
//! （见 ADR-0010 回填说明）；本解码器有与 crate 构造器互验的单测。

/// 极简 FlatBuffers 表读取器。
///
/// 布局：`[u32 root_offset][table: i32 vtable_soffset + 字段数据]`
/// vtable：`[u16 vt_size][u16 table_size][u16 slot0_off][u16 slot1_off]…`
/// 槽位偏移相对表起点；offset=0 表示字段缺省。
#[derive(Debug, Clone, Copy)]
pub struct FbTable<'a> {
    buf: &'a [u8],
    table_pos: usize,
}

impl<'a> FbTable<'a> {
    /// 从缓冲区根解析表（校验基本边界）。
    pub fn root(buf: &'a [u8]) -> Result<Self, crate::StorageError> {
        if buf.len() < 8 {
            return Err(crate::StorageError::Invalid(
                "FlatBuffers 缓冲区过短".into(),
            ));
        }
        let root = u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
        let table_pos = root;
        if table_pos + 4 > buf.len() {
            return Err(crate::StorageError::Invalid("FlatBuffers root 越界".into()));
        }
        Ok(Self { buf, table_pos })
    }

    fn soffset(&self) -> i32 {
        let b = &self.buf[self.table_pos..self.table_pos + 4];
        i32::from_le_bytes([b[0], b[1], b[2], b[3]])
    }

    fn vtable_pos(&self) -> usize {
        (self.table_pos as i64 - self.soffset() as i64) as usize
    }

    /// vtable 槽数（≈ 最大 property id）。
    pub fn slots(&self) -> Result<usize, crate::StorageError> {
        let vt = self.vtable_pos();
        if vt + 4 > self.buf.len() {
            return Err(crate::StorageError::Invalid("vtable 越界".into()));
        }
        let vt_size = u16::from_le_bytes([self.buf[vt], self.buf[vt + 1]]) as usize;
        Ok(vt_size.saturating_sub(4) / 2)
    }

    /// 槽位在缓冲区内的绝对偏移（字段缺省 → None）。
    fn slot_pos(&self, slot: usize) -> Result<Option<usize>, crate::StorageError> {
        let vt = self.vtable_pos();
        let vt_size = u16::from_le_bytes([self.buf[vt], self.buf[vt + 1]]) as usize;
        let idx = 4 + slot * 2;
        if idx + 2 > vt_size {
            return Ok(None); // 槽超出 vtable → 字段缺省
        }
        let off = u16::from_le_bytes([self.buf[vt + idx], self.buf[vt + idx + 1]]) as usize;
        if off == 0 {
            return Ok(None);
        }
        let p = self.table_pos + off;
        if p >= self.buf.len() {
            return Err(crate::StorageError::Invalid(format!("槽 {slot} 偏移越界")));
        }
        Ok(Some(p))
    }

    fn read_n<const N: usize>(&self, slot: usize) -> Result<Option<[u8; N]>, crate::StorageError> {
        match self.slot_pos(slot)? {
            None => Ok(None),
            Some(p) => {
                if p + N > self.buf.len() {
                    return Err(crate::StorageError::Invalid(format!("槽 {slot} 数据越界")));
                }
                let mut out = [0u8; N];
                out.copy_from_slice(&self.buf[p..p + N]);
                Ok(Some(out))
            }
        }
    }

    /// 读 long 槽。
    pub fn get_i64(&self, slot: usize) -> Result<Option<i64>, crate::StorageError> {
        Ok(self.read_n::<8>(slot)?.map(i64::from_le_bytes))
    }

    /// 读 int 槽。
    pub fn get_i32(&self, slot: usize) -> Result<Option<i32>, crate::StorageError> {
        Ok(self.read_n::<4>(slot)?.map(i32::from_le_bytes))
    }

    /// 读 short 槽。
    pub fn get_i16(&self, slot: usize) -> Result<Option<i16>, crate::StorageError> {
        Ok(self.read_n::<2>(slot)?.map(i16::from_le_bytes))
    }

    /// 读 byte/bool 槽（ObjectBox boolean 按 byte 存储）。
    pub fn get_u8(&self, slot: usize) -> Result<Option<u8>, crate::StorageError> {
        match self.slot_pos(slot)? {
            None => Ok(None),
            Some(p) => Ok(Some(self.buf[p])),
        }
    }

    /// 读 boolean 槽。
    pub fn get_bool(&self, slot: usize) -> Result<Option<bool>, crate::StorageError> {
        Ok(self.get_u8(slot)?.map(|b| b != 0))
    }

    /// 读 double 槽（返回位模式；换算成_amount 在调用侧做）。
    pub fn get_f64_bits(&self, slot: usize) -> Result<Option<u64>, crate::StorageError> {
        Ok(self.read_n::<8>(slot)?.map(u64::from_le_bytes))
    }

    /// 读 float 槽（返回位模式）。
    pub fn get_f32_bits(&self, slot: usize) -> Result<Option<u32>, crate::StorageError> {
        Ok(self.read_n::<4>(slot)?.map(u32::from_le_bytes))
    }

    /// 读字符串槽：字段位置存 u32 偏移（**相对字段位置**），指向字符串对象
    /// `[u32 len][UTF-8 bytes][结尾 NUL]`（实测证据见 ADR-0011）。
    pub fn get_string(&self, slot: usize) -> Result<Option<String>, crate::StorageError> {
        let Some(p) = self.slot_pos(slot)? else {
            return Ok(None);
        };
        if p + 4 > self.buf.len() {
            return Err(crate::StorageError::Invalid("字符串偏移越界".into()));
        }
        let off = u32::from_le_bytes([
            self.buf[p],
            self.buf[p + 1],
            self.buf[p + 2],
            self.buf[p + 3],
        ]) as usize;
        let sp = p
            .checked_add(off)
            .ok_or_else(|| crate::StorageError::Invalid("字符串偏移非法".into()))?;
        if sp + 4 > self.buf.len() {
            return Err(crate::StorageError::Invalid(format!(
                "字符串对象越界: 槽 {slot} 字段位 {p} 偏移 {off} 目标 {sp} 缓冲长 {}",
                self.buf.len()
            )));
        }
        let len = u32::from_le_bytes([
            self.buf[sp],
            self.buf[sp + 1],
            self.buf[sp + 2],
            self.buf[sp + 3],
        ]) as usize;
        let start = sp + 4;
        let end = (start + len).min(self.buf.len());
        let raw = &self.buf[start..end];
        // ObjectBox 字符串按 C 风格写入（含结尾 \0），以第一个 NUL 截断
        let raw = match raw.iter().position(|&b| b == 0) {
            Some(z) => &raw[..z],
            None => raw,
        };
        String::from_utf8(raw.to_vec())
            .map(Some)
            .map_err(|_| crate::StorageError::Invalid("字符串非 UTF-8".into()))
    }
}

/// double 金额 → i64 分（四舍五入）。
///
/// 原始存储即 f64（原 App 事实），换算必须经过浮点；round 后与原 App
/// 显示值一致（调研报告 §3 的导入对账规则）。
#[allow(clippy::float_arithmetic)]
pub fn double_to_cents(d: f64) -> i64 {
    (d * 100.0).round() as i64
}

/// float 汇率 → ×1000 整数（四舍五入）。
#[allow(clippy::float_arithmetic)]
pub fn float_rate_to_x1000(f: f32) -> i64 {
    (f * 1000.0).round() as i64
}

/// 原 App tint（ARGB int）→ 颜色文本 `#RRGGBB`（alpha 全 1 时省略）。
pub fn tint_to_color_text(v: i32) -> String {
    let argb = v as u32;
    if argb & 0xFF00_0000 == 0xFF00_0000 {
        format!("#{:06X}", argb & 0x00FF_FFFF)
    } else {
        format!("#{:08X}", argb)
    }
}

/// 解析 IdListConvert 存储串（`[1]#[2]#[3]`）→ id 列表。
pub fn parse_id_list(s: &str) -> Vec<i64> {
    s.split('#')
        .filter_map(|part| {
            let t = part.trim().trim_start_matches('[').trim_end_matches(']');
            t.parse::<i64>().ok()
        })
        .collect()
}

/// 把 id 列表写成我们 schema 用的 JSON 数组文本（`[1,2]`）。
pub fn id_list_to_json(ids: &[i64]) -> String {
    let inner: Vec<String> = ids.iter().map(|id| id.to_string()).collect();
    format!("[{}]", inner.join(","))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;
    use flatbuffers::FlatBufferBuilder;

    /// 用 flatbuffers crate 的底层 builder API 构造一个合成「实体值」：
    /// 槽 0 = i64(42)、槽 2 = double(12.5)、槽 3 = "你好"、槽 1 缺省。
    ///
    /// 注意 `push_slot` 第一个参数是 **vtable 字节偏移**（4 + 2×槽号），
    /// 不是槽号——这是与真实 ObjectBox 布局互验时的关键点（ADR-0011）。
    fn build_synthetic_value() -> Vec<u8> {
        let mut b = FlatBufferBuilder::new();
        let s = b.create_string("你好");
        let start = b.start_table();
        b.push_slot(4, 42i64, 0i64); // 字节偏移 4 = 槽 0
        b.push_slot(8, 12.5f64, 0.0f64); // 字节偏移 8 = 槽 2
        b.push_slot_always(10, s); // 字节偏移 10 = 槽 3
        let end = b.end_table(start);
        b.finish_minimal(end);
        b.finished_data().to_vec()
    }

    /// 构造含全部字符串/标量类型的合成实体（模拟真实实体：pid 1=id、
    /// pid 2=字符串、pid 3=double、pid 4=bool、pid 5=float、pid 6=short）。
    fn build_mixed_value() -> Vec<u8> {
        let mut b = FlatBufferBuilder::new();
        let s = b.create_string("备注A");
        let start = b.start_table();
        b.push_slot_always(4, s); // 槽 0 = 字符串（id 列位置仅占位）
        b.push_slot(6, 12.34f64, 0.0f64); // 槽 1 = double
        b.push_slot(8, 1u8, 0u8); // 槽 2 = bool
        b.push_slot(10, 1.0f32, 0.0f32); // 槽 3 = float
        b.push_slot(12, 7i16, 0i16); // 槽 4 = short
        let end = b.end_table(start);
        b.finish_minimal(end);
        b.finished_data().to_vec()
    }

    #[test]
    fn decodes_scalars_and_absent_slots() {
        let buf = build_synthetic_value();
        let t = FbTable::root(&buf).unwrap();
        assert_eq!(t.get_i64(0).unwrap(), Some(42));
        assert_eq!(t.get_f64_bits(2).unwrap(), Some(12.5f64.to_bits()));
        assert_eq!(t.get_i64(1).unwrap(), None, "缺省槽返回 None");
        assert_eq!(t.slots().unwrap(), 4);
    }

    #[test]
    fn decodes_string_via_field_relative_offset() {
        let buf = build_synthetic_value();
        let t = FbTable::root(&buf).unwrap();
        assert_eq!(t.get_string(3).unwrap().as_deref(), Some("你好"));
    }

    #[test]
    fn decodes_mixed_types() {
        let buf = build_mixed_value();
        let t = FbTable::root(&buf).unwrap();
        assert_eq!(t.get_string(0).unwrap().as_deref(), Some("备注A"));
        assert_eq!(t.get_f64_bits(1).unwrap(), Some(12.34f64.to_bits()));
        assert_eq!(t.get_bool(2).unwrap(), Some(true));
        assert_eq!(t.get_f32_bits(3).unwrap(), Some(1.0f32.to_bits()));
        assert_eq!(t.get_i16(4).unwrap(), Some(7));
        assert_eq!(t.get_u8(2).unwrap(), Some(1));
    }

    #[test]
    fn double_to_cents_rounds_half_away() {
        assert_eq!(double_to_cents(0.16), 16);
        assert_eq!(double_to_cents(12.345), 1235); // 银行家外四舍五入
        assert_eq!(double_to_cents(-3.2), -320);
        assert_eq!(double_to_cents(0.0), 0);
    }

    #[test]
    fn float_rate_converts_to_x1000() {
        assert_eq!(float_rate_to_x1000(1.0), 1000);
        assert_eq!(float_rate_to_x1000(0.7297), 730);
    }

    #[test]
    fn tint_to_color_text_variants() {
        assert_eq!(tint_to_color_text(0xFF3F_51B5u32 as i32), "#3F51B5");
        assert_eq!(tint_to_color_text(0x80FF_0000u32 as i32), "#80FF0000");
    }

    #[test]
    fn id_list_round_trip() {
        assert_eq!(parse_id_list("[1]#[2]#[3]"), vec![1, 2, 3]);
        assert_eq!(parse_id_list(""), Vec::<i64>::new());
        assert_eq!(id_list_to_json(&[1, 2, 3]), "[1,2,3]");
    }
}
