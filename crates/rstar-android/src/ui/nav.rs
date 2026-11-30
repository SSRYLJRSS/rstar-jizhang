//! egui 内自实现的简单屏幕导航栈（WP-05 §1：不引第三方 router）。

/// 屏幕标识。M3 阶段为记账三页 + WP-07 三个管理页。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Screen {
    /// 占位首页（今日收支 + 入口）。
    Home,
    /// 记一笔（记账创建页）。
    Create,
    /// 临时明细列表（WP-06 完成前用于验收「记一笔 → 可见」）。
    List,
    /// 账户管理（WP-07）。
    Accounts,
    /// 分类管理（WP-07）。
    Categories,
    /// 账本/币种管理（WP-07）。
    Books,
    /// 统计图表（WP-08）：月/年总览 + 分类占比 + 趋势。
    Charts,
    /// 回收站（WP-10a）：四类软删恢复 + 彻底删除。
    Recycle,
    /// 预算（WP-10b）：月度预算 + 当期已花/剩余对比。
    Budgets,
    /// 周期账单（WP-10b）：周期列表 / 新建 / 编辑 / 启用开关。
    Cycles,
    /// 报销（WP-10c）：待报销支出列表 + 合计 + 状态切换。
    Reimburse,
}

/// 单向屏幕栈：只 push / pop，根屏不可弹出。
#[derive(Debug)]
pub struct Nav {
    stack: Vec<Screen>,
}

impl Nav {
    /// 以首页为根新建。
    pub fn new() -> Self {
        Self {
            stack: vec![Screen::Home],
        }
    }

    /// 当前屏幕。
    pub fn top(&self) -> Screen {
        self.stack.last().copied().unwrap_or(Screen::Home)
    }

    /// 压入新屏（与当前屏相同则忽略，防止重复入栈）。
    pub fn push(&mut self, screen: Screen) {
        if self.top() != screen {
            self.stack.push(screen);
        }
    }

    /// 弹回上一屏；已在根屏时返回 `false`。
    pub fn pop(&mut self) -> bool {
        if self.stack.len() > 1 {
            self.stack.pop();
            true
        } else {
            false
        }
    }
}

impl Default for Nav {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn starts_and_stays_at_root() {
        let mut nav = Nav::new();
        assert_eq!(nav.top(), Screen::Home);
        assert!(!nav.pop(), "根屏不可弹出");
        assert_eq!(nav.top(), Screen::Home);
    }

    #[test]
    fn push_pop_lifo() {
        let mut nav = Nav::new();
        nav.push(Screen::Create);
        assert_eq!(nav.top(), Screen::Create);
        nav.push(Screen::List);
        assert_eq!(nav.top(), Screen::List);
        assert!(nav.pop());
        assert_eq!(nav.top(), Screen::Create);
        assert!(nav.pop());
        assert_eq!(nav.top(), Screen::Home);
    }

    #[test]
    fn duplicate_push_is_ignored() {
        let mut nav = Nav::new();
        nav.push(Screen::Create);
        nav.push(Screen::Create);
        assert_eq!(nav.top(), Screen::Create);
        assert!(nav.pop());
        assert_eq!(nav.top(), Screen::Home);
    }

    #[test]
    fn manage_screens_push_pop() {
        // WP-07 管理页 + WP-08/10 图表回收站预算周期报销同样走导航栈 push/pop
        let mut nav = Nav::new();
        for screen in [
            Screen::Accounts,
            Screen::Categories,
            Screen::Books,
            Screen::Charts,
            Screen::Budgets,
            Screen::Cycles,
            Screen::Reimburse,
        ] {
            nav.push(screen);
            assert_eq!(nav.top(), screen);
            assert!(nav.pop());
        }
        assert_eq!(nav.top(), Screen::Home);
    }
}
