//! 关键词→分类映射表（移植自原 App `com.cxincx.rstar.utils.e`，见 docs/research/app-autoparser.md §5）。
//!
//! 规则顺序敏感：先匹配先得。支出表在收入/转账/借贷分支之后。

/// 餐饮时段分类名（按账单时间的小时数分派）。
/// 原实现：4-10 早餐 / 10-15 午餐 / 15-21 晚餐 / 其余 夜宵。
pub fn meal_category_by_hour(hour: u32) -> &'static str {
    match hour {
        4..=9 => "早餐",
        10..=14 => "午餐",
        15..=20 => "晚餐",
        _ => "夜宵",
    }
}

/// 判断分类名是否为餐饮时段分类（原 utils.e.d）。
pub fn is_meal_category(name: &str) -> bool {
    matches!(name, "早餐" | "午餐" | "晚餐" | "夜宵")
}

/// 账户名清洗（原 utils.e.b）：银行别名归一、截断括号/方括号后的内容。
pub fn clean_account_name(raw: &str) -> String {
    let mut s = raw.replace("中国邮政储蓄银行", "邮政储蓄");
    if s.contains("银联") {
        s = s.replace("银联", "");
    }
    if let Some(i) = s.find('(') {
        return s[..i].to_string();
    }
    if let Some(i) = s.find('[') {
        return s[..i].to_string();
    }
    s
}

/// (关键词子串, 目标分类名) 静态表。顺序与原实现一致。
pub fn transfer_category(text: &str) -> Option<&'static str> {
    if text.contains("还")
        || text.contains("白条")
        || text.contains("花呗")
        || text.contains("月付")
    {
        Some("信用还款")
    } else {
        Some("账户互转")
    }
}

pub fn borrow_category(text: &str, incoming: bool) -> &'static str {
    if text.contains("备用金取出") {
        "借入"
    } else if text.contains("备用金归还") {
        "还款"
    } else if incoming {
        "借入"
    } else {
        "借出"
    }
}

pub fn income_category(text: &str) -> Option<&'static str> {
    if text.contains("退") || text.contains("返") {
        Some("退款返款")
    } else if text.contains("工资") || text.contains("薪") {
        Some("工资薪水")
    } else if text.contains("收款") && !text.contains("群收款") {
        Some("营业收入")
    } else if text.contains("补偿") {
        Some("福利补贴")
    } else if text.contains("收益") {
        Some("利息")
    } else {
        None
    }
}

/// 支出关键词表（原 utils.e.c 支出分支，顺序保留）。
/// `&'static str` 为目标分类；`meal` 表示按时间分派餐饮时段。
pub fn expense_category(text: &str, hour: u32) -> Option<&'static str> {
    // (匹配子串, 分类, 是否餐饮时段)
    const TABLE: &[(&str, &str, bool)] = &[
        ("抽纸", "生活用品", false),
        ("服务费", "手续费", false),
        ("玩具", "文具玩具", false),
        ("大桥", "过路过桥", false),
        ("高速公路", "过路过桥", false),
        ("ETC", "过路过桥", false),
        ("药房", "医疗药品", false),
        ("药店", "医疗药品", false),
        ("药行", "医疗药品", false),
        ("门诊", "挂号门诊", false),
        ("医院", "挂号门诊", false),
        ("骑行", "自行车", false),
        ("青奇", "自行车", false),
        ("单车", "自行车", false),
        ("青桔", "自行车", false),
        ("打车", "打车", false),
        ("出行", "打车", false),
        ("快车", "打车", false),
        ("高德", "打车", false),
        ("花小猪", "打车", false),
        ("出租车", "打车", false),
        ("铁路", "火车", false),
        ("中铁", "火车", false),
        ("供电", "水电燃气", false),
        ("燃气", "水电燃气", false),
        ("电费", "水电燃气", false),
        ("水费", "水电燃气", false),
        ("自来水", "水电燃气", false),
        ("电力", "水电燃气", false),
        ("生活缴费", "水电燃气", false),
        ("红包", "礼金红包", false),
        ("汽车站", "长途汽车", false),
        ("客运", "长途汽车", false),
        ("汽车票", "长途汽车", false),
        ("汽车运输", "长途汽车", false),
        ("途游", "长途汽车", false),
        ("茶", "饮料", false),
        ("饮料", "饮料", false),
        ("星巴克", "饮料", false),
        ("咖啡", "饮料", false),
        ("气泡水", "饮料", false),
        ("可乐", "饮料", false),
        ("雪碧", "饮料", false),
        ("七喜", "饮料", false),
        ("益禾堂", "饮料", false),
        ("蜜雪冰城", "饮料", false),
        ("coffee", "饮料", false),
        ("烧仙草", "饮料", false),
        ("友宝", "饮料", false),
        ("水果", "水果", false),
        ("鲜果", "水果", false),
        ("停车", "停车费", false),
        ("车位", "停车费", false),
        ("爱奇艺", "影视会员", false),
        ("音乐", "影视会员", false),
        ("视频", "影视会员", false),
        ("绿钻", "影视会员", false),
        ("书", "报刊书籍", false),
        ("教材", "报刊书籍", false),
        ("考试", "培训考试", false),
        ("淘票票", "电影", false),
        ("猫眼", "电影", false),
        ("手机充值", "话费", false),
        ("充值面值", "话费", false),
        ("话费", "话费", false),
        ("游戏", "网游电玩", false),
        ("点数", "网游电玩", false),
        ("点卡", "网游电玩", false),
        ("点券", "网游电玩", false),
        ("电竞", "网游电玩", false),
        ("网易BUFF", "网游电玩", false),
        ("miHoYo", "网游电玩", false),
        ("地铁", "地铁", false),
        ("轨道", "地铁", false),
        ("丰巢", "快递邮政", false),
        ("快递", "快递邮政", false),
        ("取件", "快递邮政", false),
        ("速运", "快递邮政", false),
        ("顺丰", "快递邮政", false),
        ("菜鸟", "快递邮政", false),
        ("京邦达", "快递邮政", false),
        ("石化", "加油", false),
        ("充电桩", "加油", false),
        ("石油", "加油", false),
        ("美发", "美发美容", false),
        ("造型", "美发美容", false),
        ("快剪", "美发美容", false),
        ("剪吹", "美发美容", false),
        ("理发", "美发美容", false),
        ("发廊", "美发美容", false),
        ("航空", "飞机", false),
        ("航班", "飞机", false),
        ("小星记账", "软件会员", false),
        ("激活", "软件会员", false),
        ("充值", "虚拟充值", false),
        ("服饰", "服饰鞋包", false),
        ("鞋", "服饰鞋包", false),
        ("帽", "服饰鞋包", false),
        ("衣", "服饰鞋包", false),
        ("裤", "服饰鞋包", false),
        ("袜", "服饰鞋包", false),
        ("男装", "服饰鞋包", false),
        ("女装", "服饰鞋包", false),
        ("童装", "服饰鞋包", false),
        ("HM", "服饰鞋包", false),
        ("UNIQLO", "服饰鞋包", false),
        // 餐饮大表 → 按时段分类
        ("餐", "", true),
        ("早点", "", true),
        ("辣", "", true),
        ("饭", "", true),
        ("饺", "", true),
        ("煎", "", true),
        ("面", "", true),
        ("鸡", "", true),
        ("鸭", "", true),
        ("肉", "", true),
        ("烧", "", true),
        ("粥", "", true),
        ("包子", "", true),
        ("堡", "", true),
        ("汤", "", true),
        ("味", "", true),
        ("炒", "", true),
        ("烤", "", true),
        ("排档", "", true),
        ("粉", "", true),
        ("小吃", "", true),
        ("馒", "", true),
        ("馍", "", true),
        ("饼", "", true),
        ("菜", "", true),
        ("海底捞", "", true),
        ("馄饨", "", true),
        ("火锅", "", true),
        ("周麻婆", "", true),
        ("醉得意", "", true),
        ("肯德基", "", true),
        ("外卖", "", true),
        ("华莱士", "", true),
        ("麦当劳", "", true),
        ("德克士", "", true),
        ("美团", "", true),
        ("拉扎斯", "", true),
        ("食", "", true),
        ("饿了么", "", true),
        ("小厨", "", true),
        ("点心", "", true),
    ];
    for (kw, _cat, meal) in TABLE {
        if text.contains(kw) {
            return if *meal {
                Some(meal_category_by_hour(hour))
            } else {
                Some(_cat)
            };
        }
    }
    // 公交/通卡（含地方通卡名）
    if text.contains("乘车")
        || text.contains("公共交通")
        || text.contains("公交")
        || text.contains("通卡")
        || text.contains("交通卡")
        || text.contains("交通联合")
        || text.contains("城市通")
        || text.contains("交通汽运")
        || text.contains("琴岛通")
        || text.contains("燕赵通")
        || text.contains("武汉通")
        || text.contains("明珠卡")
        || text.contains("盛京通")
        || text.contains("长安通")
        || text.contains("吉林通")
        || text.contains("潇湘卡")
        || text.contains("深圳通")
        || text.contains("赣州通")
        || text.contains("岭南通")
        || text.contains("泉城通")
        || text.contains("绍兴通")
        || text.contains("绿城通")
        || text.contains("天府通")
        || text.contains("甬城通")
        || text.contains("东莞通")
    {
        return Some(if text.contains("充") {
            "公交卡充值"
        } else if (text.contains("地铁") || text.contains("轨道")) && !text.contains("公交") {
            "地铁"
        } else {
            "公交"
        });
    }
    if text.contains("便利")
        || text.contains("超市")
        || text.contains("京东")
        || text.contains("拼多多")
        || text.contains("天猫")
        || text.contains("淘宝")
        || text.contains("闲鱼")
    {
        return Some("购物其它");
    }
    None
}

/// 关键词→分类总入口（原 utils.e.c）。
/// `detail_type`: 0 支出 / 1 收入 / 2 转账 / 3 借贷。
pub fn category_for(
    text: &str,
    detail_type: u8,
    incoming: bool,
    hour: u32,
) -> Option<&'static str> {
    match detail_type {
        2 => transfer_category(text),
        0 => expense_category(text, hour),
        1 => income_category(text),
        3 => Some(borrow_category(text, incoming)),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)] // 测试断言允许 unwrap
    use super::*;

    #[test]
    fn meal_hours() {
        assert_eq!(meal_category_by_hour(5), "早餐");
        assert_eq!(meal_category_by_hour(12), "午餐");
        assert_eq!(meal_category_by_hour(18), "晚餐");
        assert_eq!(meal_category_by_hour(23), "夜宵");
        assert_eq!(meal_category_by_hour(3), "夜宵");
    }

    #[test]
    fn expense_table_order() {
        // 饮料 在 餐饮时段 之前 → 星巴克 应命中饮料
        assert_eq!(expense_category("星巴克咖啡", 12), Some("饮料"));
        assert_eq!(expense_category("顺丰速运", 12), Some("快递邮政"));
        assert_eq!(expense_category("肯德基外卖", 12), Some("午餐"));
        assert_eq!(expense_category("深夜食堂", 23), Some("夜宵"));
        // 注意：原实现「充值→虚拟充值」在公交/通卡分支之前，深圳通充值命中虚拟充值
        assert_eq!(expense_category("深圳通充值", 12), Some("虚拟充值"));
        assert_eq!(expense_category("深圳通", 12), Some("公交"));
        assert_eq!(expense_category("京东超市", 12), Some("购物其它"));
        assert_eq!(expense_category("未知商户xyz", 12), None);
    }

    #[test]
    fn income_and_transfer() {
        assert_eq!(income_category("退款给买家"), Some("退款返款"));
        assert_eq!(income_category("群收款"), None);
        assert_eq!(income_category("工资到账"), Some("工资薪水"));
        assert_eq!(transfer_category("花呗还款"), Some("信用还款"));
        assert_eq!(transfer_category("转账"), Some("账户互转"));
        assert_eq!(borrow_category("备用金取出", false), "借入");
        assert_eq!(category_for("门诊缴费", 0, false, 12), Some("挂号门诊"));
    }

    #[test]
    fn clean_names() {
        assert_eq!(clean_account_name("中国邮政储蓄银行(城南支行)"), "邮政储蓄");
        assert_eq!(clean_account_name("招商银行银联单标卡"), "招商银行单标卡");
        assert_eq!(clean_account_name("余额宝[理财]"), "余额宝");
    }
}
