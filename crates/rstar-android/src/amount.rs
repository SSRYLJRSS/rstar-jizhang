//! 金额输入状态机与金额展示（纯逻辑，无 UI/平台依赖，WP-05 §5）。
//!
//! 内部一律 i64 分（ADR-8）；本模块只负责「按键序列 → 金额分值」的规范化，
//! 显示层把分值换算成 `xx.yz 元` 文案。

/// 键盘按键。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Key {
    /// 数字 0-9
    Digit(u8),
    /// 小数点
    Dot,
    /// 退格
    Backspace,
}

/// 缓冲区总长上限（整数最多 10 位 + 小数点 + 2 位小数），保证分值不溢出 i64。
const MAX_LEN: usize = 13;

/// 金额输入状态。
///
/// 内部保存规范化十进制文本：至多一个小数点、小数至多两位、整数部分无前导零。
/// 空状态显示为 `0`、分值为 0（保存前由 UI 校验 `> 0`）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AmountInput {
    buf: String,
}

impl AmountInput {
    /// 新建空输入。
    pub fn new() -> Self {
        Self::default()
    }

    /// 清空。
    pub fn clear(&mut self) {
        self.buf.clear();
    }

    /// 是否为空（未输入任何有效数字）。
    pub fn is_empty(&self) -> bool {
        self.buf.is_empty()
    }

    /// 按下一个键，返回是否改变了状态。
    pub fn push(&mut self, key: Key) -> bool {
        match key {
            Key::Digit(d) if d <= 9 => self.push_digit(d),
            Key::Dot => self.push_dot(),
            Key::Backspace => self.push_backspace(),
            Key::Digit(_) => false,
        }
    }

    fn push_digit(&mut self, d: u8) -> bool {
        let c = char::from(b'0' + d);
        if self.buf.is_empty() {
            // 首个数字：0 只作占位，非 0 直接进入
            if d == 0 {
                self.buf.push('0');
            } else {
                self.buf.push(c);
            }
            return true;
        }
        if self.buf == "0" {
            if d == 0 {
                return false; // "0" 上再按 0 保持占位
            }
            self.buf.clear();
            self.buf.push(c);
            return true;
        }
        if self.buf.len() >= MAX_LEN {
            return false;
        }
        if let Some(frac) = self.fraction_len() {
            if frac >= 2 {
                return false; // 小数最多两位
            }
        }
        self.buf.push(c);
        true
    }

    fn push_dot(&mut self) -> bool {
        if self.buf.contains('.') {
            return false;
        }
        if self.buf.is_empty() {
            self.buf.push('0');
        }
        self.buf.push('.');
        true
    }

    fn push_backspace(&mut self) -> bool {
        if self.buf.is_empty() {
            return false;
        }
        self.buf.pop();
        true
    }

    /// 小数部分已输入的位数（无小数点时返回 None）。
    fn fraction_len(&self) -> Option<usize> {
        let idx = self.buf.find('.')?;
        Some(self.buf.len() - idx - 1)
    }

    /// 当前金额（分）。空状态返回 0。
    pub fn cents(&self) -> i64 {
        if self.buf.is_empty() {
            return 0;
        }
        let (int_part, frac_part) = match self.buf.split_once('.') {
            Some((i, f)) => (i, f),
            None => (self.buf.as_str(), ""),
        };
        let int_cents: i64 = if int_part.is_empty() {
            0
        } else {
            int_part.parse().unwrap_or(i64::MAX / 100) // 长度已上限，理论不可达；防御性饱和
        };
        let mut frac_cents: i64 = 0;
        for (i, c) in frac_part.bytes().take(2).enumerate() {
            let d = i64::from(c - b'0');
            frac_cents += d * if i == 0 { 10 } else { 1 };
        }
        int_cents.saturating_mul(100).saturating_add(frac_cents)
    }

    /// 输入框回显文本（原样回显用户输入；空时显示 `0`）。
    pub fn display(&self) -> String {
        if self.buf.is_empty() {
            "0".to_string()
        } else {
            self.buf.clone()
        }
    }
}

/// 分 → 元文案（固定两位小数）：`12345` → `"123.45"`，`-7` → `"-0.07"`。
pub fn format_cents(cents: i64) -> String {
    let neg = cents < 0;
    let abs = cents.unsigned_abs();
    let int_part = abs / 100;
    let frac = abs % 100;
    if neg {
        format!("-{int_part}.{frac:02}")
    } else {
        format!("{int_part}.{frac:02}")
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    /// 依次按键后的分值快捷断言。
    fn cents_of(keys: &[Key]) -> i64 {
        let mut a = AmountInput::new();
        for k in keys {
            a.push(*k);
        }
        a.cents()
    }

    fn d(n: u8) -> Key {
        Key::Digit(n)
    }

    #[test]
    fn integer_sequence() {
        assert_eq!(cents_of(&[d(1), d(2), d(3)]), 12_300);
        assert_eq!(cents_of(&[d(0)]), 0);
    }

    #[test]
    fn decimal_sequence() {
        assert_eq!(cents_of(&[d(1), d(2), Key::Dot, d(3)]), 1_230);
        assert_eq!(cents_of(&[d(1), d(2), Key::Dot, d(3), d(4)]), 1_234);
        // 第三位小数被忽略
        assert_eq!(cents_of(&[d(1), Key::Dot, d(0), d(0), d(5)]), 100);
    }

    #[test]
    fn dot_first_becomes_zero_dot() {
        assert_eq!(cents_of(&[Key::Dot, d(0), d(7)]), 7);
        // 第二个小数点被忽略
        assert_eq!(cents_of(&[Key::Dot, Key::Dot]), 0);
    }

    #[test]
    fn leading_zeros_collapse() {
        assert_eq!(cents_of(&[d(0), d(0)]), 0);
        assert_eq!(cents_of(&[d(0), d(0), d(7)]), 700);
        assert_eq!(cents_of(&[d(0), d(5), Key::Dot, d(1)]), 510);
    }

    #[test]
    fn backspace_walks_back() {
        let mut a = AmountInput::new();
        for k in [d(1), d(2), Key::Dot, d(3), d(4)] {
            a.push(k);
        }
        assert_eq!(a.display(), "12.34");
        assert!(a.push(Key::Backspace));
        assert_eq!(a.display(), "12.3");
        assert!(a.push(Key::Backspace));
        assert_eq!(a.display(), "12.");
        assert!(a.push(Key::Backspace));
        assert_eq!(a.display(), "12");
        assert!(a.push(Key::Backspace));
        assert_eq!(a.display(), "1");
        assert!(a.push(Key::Backspace));
        assert!(a.is_empty());
        assert_eq!(a.display(), "0");
        // 空态退格是无操作
        assert!(!a.push(Key::Backspace));
    }

    #[test]
    fn clear_resets() {
        let mut a = AmountInput::new();
        for k in [d(9), d(9)] {
            a.push(k);
        }
        a.clear();
        assert!(a.is_empty());
        assert_eq!(a.cents(), 0);
    }

    #[test]
    fn fraction_rules() {
        let mut a = AmountInput::new();
        for k in [d(1), Key::Dot, d(2)] {
            a.push(k);
        }
        assert!(!a.push(Key::Dot), "已含小数点，再按无效");
        assert!(a.push(d(5)));
        assert!(!a.push(d(6)), "第三位小数被拒绝");
        assert_eq!(a.cents(), 125);
    }

    #[test]
    fn format_cents_basic() {
        assert_eq!(format_cents(0), "0.00");
        assert_eq!(format_cents(5), "0.05");
        assert_eq!(format_cents(1_234_567), "12345.67");
        assert_eq!(format_cents(-7), "-0.07");
    }
}
