package com.cxincx.rstar

import android.content.Context
import android.graphics.Typeface

/**
 * 分类图标解析（原生悬浮面板用）。
 *
 * 原生视图不能引用 Flutter 的 `Icons`，只能读取 Flutter 打包进 assets 的
 * MaterialIcons 字体，因此这里**照搬** `app/lib/src/pages/create/category_icon.dart`
 * 的候选下标、种子名精确表与关键词顺序，符号码点取 `material_ui` 的 `Icons` 常量。
 * 只做展示，不写库；表只追加不改序，否则已存数字图标的含义会漂移。
 *
 * 字体在 release 构建会被 Flutter 按 Dart 侧静态引用 tree-shake，只保留这些符号；
 * 新增图标必须先加进 Dart 候选/种子表，否则字体里没有对应字形。
 *
 * 字体缺失时 [typeface] 为 null，调用方回退为首字符圆标，保证不崩、不空白。
 */
internal class CategoryGlyphs(context: Context) {
    /** Flutter `uses-material-design` 打包的 Material 图标字体路径。 */
    private val fontAsset = "flutter_assets/fonts/MaterialIcons-Regular.otf"

    /** MaterialIcons 字体；加载失败为 null（回退首字符）。 */
    val typeface: Typeface? = loadTypeface(context)

    /** 图标标识 → Material 码点（与 Flutter `categoryIconOf` 同序）。 */
    fun codePoint(rawIcon: String, name: String): Int {
        val index = indexFrom(rawIcon)
        if (index != null) return choices[index]
        seedIcons[name]?.let { codePoints[it] }?.let { return it }
        for ((needle, icon) in keywords) {
            if (name.contains(needle)) return codePoints.getValue(icon)
        }
        return codePoints.getValue("label_outline")
    }

    /** 图标标识 → 候选下标；支持本应用下标与导入数据的 `iw7c_123` 资源名。 */
    private fun indexFrom(raw: String): Int? {
        val text = raw.trim()
        if (text.isEmpty()) return null
        val direct = text.toIntOrNull()
        val digits = Regex("(\\d+)$").find(text)?.groupValues?.get(1)?.toIntOrNull()
        val index = direct ?: digits ?: return null
        return kotlin.math.abs(index) % choices.size
    }

    private fun loadTypeface(context: Context): Typeface? = synchronized(lock) {
        if (loaded) return cached
        loaded = true
        cached = try {
            Typeface.createFromAsset(context.applicationContext.assets, fontAsset)
        } catch (_: Throwable) {
            null
        }
        cached
    }

    private companion object {
        val lock = Any()
        var loaded = false
        var cached: Typeface? = null

        /** Flutter `categoryIconChoices`（下标即落库 icon 值）。 */
        val choices: IntArray

        /** 图标名 → Material 码点（`material_ui` Icons 常量）。 */
        val codePoints: Map<String, Int> = mapOf(
            "account_balance_outlined" to 0xee32,
            "account_balance_wallet_outlined" to 0xee33,
            "account_tree_outlined" to 0xee36,
            "airport_shuttle_outlined" to 0xee62,
            "alt_route_outlined" to 0xee71,
            "apartment_outlined" to 0xee7a,
            "apple_outlined" to 0xf05b9,
            "assignment_return_outlined" to 0xee99,
            "assignment_turned_in_outlined" to 0xee9b,
            "auto_stories_outlined" to 0xeeaf,
            "badge_outlined" to 0xeeb8,
            "bakery_dining_outlined" to 0xeeb9,
            "bed_outlined" to 0xeec7,
            "business_center_outlined" to 0xef0a,
            "call_made_outlined" to 0xef16,
            "call_received_outlined" to 0xef1b,
            "camera_alt_outlined" to 0xef1e,
            "campaign_outlined" to 0xef27,
            "candlestick_chart_outlined" to 0xf05c5,
            "car_repair_outlined" to 0xef2c,
            "card_giftcard_outlined" to 0xef2d,
            "casino_outlined" to 0xef32,
            "celebration_outlined" to 0xef38,
            "chair_outlined" to 0xef3d,
            "checkroom_outlined" to 0xef4c,
            "child_care_outlined" to 0xef4f,
            "child_friendly_outlined" to 0xef50,
            "cleaning_services_outlined" to 0xef56,
            "cloud_outlined" to 0xef62,
            "coffee_outlined" to 0xef68,
            "commute_outlined" to 0xef6f,
            "construction_outlined" to 0xef78,
            "content_cut_outlined" to 0xef80,
            "cottage_outlined" to 0xef8a,
            "credit_score_outlined" to 0xef90,
            "currency_bitcoin_outlined" to 0xf054a,
            "currency_exchange_outlined" to 0xf05d6,
            "description_outlined" to 0xefae,
            "devices_other_outlined" to 0xefba,
            "devices_outlined" to 0xefbb,
            "diamond_outlined" to 0xf05e7,
            "dinner_dining_outlined" to 0xefbf,
            "directions_bus_outlined" to 0xefc4,
            "directions_car_outlined" to 0xefc6,
            "domain_outlined" to 0xefe3,
            "elderly_outlined" to 0xf010,
            "emoji_events_outlined" to 0xf01a,
            "ev_station_outlined" to 0xf02b,
            "event_outlined" to 0xf02f,
            "face_outlined" to 0xf040,
            "family_restroom_outlined" to 0xf046,
            "fastfood_outlined" to 0xf049,
            "favorite_outlined" to 0xf04b,
            "fitness_center_outlined" to 0xf07a,
            "flight_outlined" to 0xf085,
            "gavel_outlined" to 0xf0c0,
            "groups_outlined" to 0xf0db,
            "handshake_outlined" to 0xf06a4,
            "handyman_outlined" to 0xf0df,
            "health_and_safety_outlined" to 0xf0f2,
            "home_outlined" to 0xf107,
            "house_outlined" to 0xf114,
            "icecream_outlined" to 0xf11d,
            "interests_outlined" to 0xf061b,
            "inventory_2_outlined" to 0xf134,
            "kitchen_outlined" to 0xf149,
            "label_outline" to 0xe364,
            "label_outlined" to 0xf14d,
            "language_outlined" to 0xf14f,
            "live_tv_outlined" to 0xf16f,
            "local_cafe_outlined" to 0xf175,
            "local_car_wash_outlined" to 0xf176,
            "local_dining_outlined" to 0xf178,
            "local_drink_outlined" to 0xf179,
            "local_gas_station_outlined" to 0xf17c,
            "local_grocery_store_outlined" to 0xf17d,
            "local_hospital_outlined" to 0xf17e,
            "local_parking_outlined" to 0xf185,
            "local_shipping_outlined" to 0xf18e,
            "local_taxi_outlined" to 0xf18f,
            "luggage_outlined" to 0xf1a7,
            "medical_information_outlined" to 0xf06fc,
            "medical_services_outlined" to 0xf1be,
            "medication_outlined" to 0xf1bf,
            "menu_book_outlined" to 0xf1c2,
            "mic_outlined" to 0xf1cb,
            "monitor_heart_outlined" to 0xf0635,
            "movie_outlined" to 0xf1f5,
            "moving_outlined" to 0xf1f6,
            "payments_outlined" to 0xf266,
            "pedal_bike_outlined" to 0xf267,
            "percent_outlined" to 0xf063f,
            "pets_outlined" to 0xf285,
            "phone_iphone_outlined" to 0xf28d,
            "photo_camera_outlined" to 0xf29b,
            "point_of_sale_outlined" to 0xf2bb,
            "policy_outlined" to 0xf2bc,
            "pregnant_woman_outlined" to 0xf2c8,
            "price_check_outlined" to 0xf2cc,
            "psychology_outlined" to 0xf2d2,
            "quiz_outlined" to 0xf2e2,
            "ramen_dining_outlined" to 0xf2e9,
            "real_estate_agent_outlined" to 0xf2ee,
            "receipt_long_outlined" to 0xf2ef,
            "redeem_outlined" to 0xf2f4,
            "report_problem_outlined" to 0xf310,
            "request_quote_outlined" to 0xf312,
            "restaurant_outlined" to 0xf316,
            "rice_bowl_outlined" to 0xf31b,
            "router_outlined" to 0xf325,
            "sailing_outlined" to 0xf330,
            "savings_outlined" to 0xf336,
            "school_outlined" to 0xf33c,
            "self_improvement_outlined" to 0xf352,
            "shield_outlined" to 0xf379,
            "shopping_bag_outlined" to 0xf37d,
            "shopping_basket_outlined" to 0xf37e,
            "show_chart_outlined" to 0xf382,
            "shower_outlined" to 0xf383,
            "smoking_rooms_outlined" to 0xf3ab,
            "spa_outlined" to 0xf3bb,
            "sports_esports_outlined" to 0xf3ca,
            "storefront_outlined" to 0xf3ef,
            "subscriptions_outlined" to 0xf3fb,
            "subway_outlined" to 0xf3fe,
            "sync_alt_outlined" to 0xf412,
            "takeout_dining_outlined" to 0xf425,
            "theater_comedy_outlined" to 0xf437,
            "toll_outlined" to 0xf450,
            "toys_outlined" to 0xf455,
            "train_outlined" to 0xf458,
            "trending_down_outlined" to 0xf460,
            "trending_up_outlined" to 0xf462,
            "vaccines_outlined" to 0xf068b,
            "visibility_outlined" to 0xf4a1,
            "volunteer_activism_outlined" to 0xf4a9,
            "water_drop_outlined" to 0xf0695,
            "wine_bar_outlined" to 0xf4d2,
            "work_history_outlined" to 0xf072b,
            "work_outline" to 0xe6f4,
            "work_outlined" to 0xf4d5,
            "workspace_premium_outlined" to 0xf06a1,
        )

        /** 种子分类名 → 图标名（照搬 Flutter `categorySeedIcons`）。 */
        val seedIcons: Map<String, String> = mapOf(
            "早餐" to "bakery_dining_outlined",
            "午餐" to "rice_bowl_outlined",
            "晚餐" to "dinner_dining_outlined",
            "夜宵" to "ramen_dining_outlined",
            "买菜原料" to "local_grocery_store_outlined",
            "饮料" to "local_drink_outlined",
            "水果" to "apple_outlined",
            "下午茶" to "local_cafe_outlined",
            "零食" to "icecream_outlined",
            "油盐酱醋" to "kitchen_outlined",
            "餐卡充值" to "payments_outlined",
            "伙食费" to "local_dining_outlined",
            "外卖会员" to "takeout_dining_outlined",
            "小吃" to "fastfood_outlined",
            "酒水" to "wine_bar_outlined",
            "餐饮其它" to "restaurant_outlined",
            "公交" to "directions_bus_outlined",
            "打车" to "local_taxi_outlined",
            "加油" to "local_gas_station_outlined",
            "充电" to "ev_station_outlined",
            "停车费" to "local_parking_outlined",
            "地铁" to "subway_outlined",
            "火车" to "train_outlined",
            "长途汽车" to "airport_shuttle_outlined",
            "飞机" to "flight_outlined",
            "自行车" to "pedal_bike_outlined",
            "船舶" to "sailing_outlined",
            "保养维修" to "car_repair_outlined",
            "过路过桥" to "toll_outlined",
            "罚款赔偿" to "gavel_outlined",
            "车款车贷" to "directions_car_outlined",
            "车险" to "shield_outlined",
            "洗车" to "local_car_wash_outlined",
            "公交卡充值" to "commute_outlined",
            "交通其它" to "alt_route_outlined",
            "服饰鞋包" to "checkroom_outlined",
            "家居百货" to "chair_outlined",
            "电器" to "devices_outlined",
            "生活用品" to "shopping_basket_outlined",
            "宝宝用品" to "child_care_outlined",
            "化妆护肤" to "spa_outlined",
            "烟酒" to "smoking_rooms_outlined",
            "电子数码" to "devices_other_outlined",
            "软件会员" to "subscriptions_outlined",
            "虚拟充值" to "cloud_outlined",
            "文具玩具" to "toys_outlined",
            "报刊书籍" to "auto_stories_outlined",
            "珠宝首饰" to "diamond_outlined",
            "家具家纺" to "bed_outlined",
            "保健用品" to "health_and_safety_outlined",
            "摄影文印" to "camera_alt_outlined",
            "配眼镜" to "visibility_outlined",
            "购物其它" to "shopping_bag_outlined",
            "电影" to "movie_outlined",
            "旅游度假" to "luggage_outlined",
            "网游电玩" to "sports_esports_outlined",
            "影视会员" to "live_tv_outlined",
            "麻将棋牌" to "casino_outlined",
            "洗浴足浴" to "shower_outlined",
            "运动健身" to "fitness_center_outlined",
            "花鸟宠物" to "pets_outlined",
            "聚会玩乐" to "celebration_outlined",
            "茶酒咖啡" to "coffee_outlined",
            "KTV" to "mic_outlined",
            "歌舞演出" to "theater_comedy_outlined",
            "亲子活动" to "family_restroom_outlined",
            "娱乐其它" to "interests_outlined",
            "水电燃气" to "water_drop_outlined",
            "住宿房租" to "home_outlined",
            "话费" to "phone_iphone_outlined",
            "美发美容" to "content_cut_outlined",
            "材料建材" to "handyman_outlined",
            "房款房贷" to "real_estate_agent_outlined",
            "快递邮政" to "local_shipping_outlined",
            "电脑宽带" to "router_outlined",
            "家政服务" to "cleaning_services_outlined",
            "物业费" to "apartment_outlined",
            "婚纱摄影" to "photo_camera_outlined",
            "运货搬家" to "moving_outlined",
            "手续费" to "percent_outlined",
            "漏记款" to "report_problem_outlined",
            "居家其它" to "house_outlined",
            "医疗药品" to "medication_outlined",
            "挂号门诊" to "medical_information_outlined",
            "养身保健" to "self_improvement_outlined",
            "疫苗费" to "vaccines_outlined",
            "住院费" to "local_hospital_outlined",
            "体检费" to "monitor_heart_outlined",
            "产检费" to "pregnant_woman_outlined",
            "养老院" to "elderly_outlined",
            "洗牙补牙" to "face_outlined",
            "医疗其它" to "medical_services_outlined",
            "学杂教材" to "menu_book_outlined",
            "学费" to "school_outlined",
            "培训考试" to "quiz_outlined",
            "幼儿教育" to "child_friendly_outlined",
            "家教补习" to "psychology_outlined",
            "出国留学" to "language_outlined",
            "助学贷款" to "request_quote_outlined",
            "教育其它" to "school_outlined",
            "利息支出" to "percent_outlined",
            "保险" to "policy_outlined",
            "出资" to "handshake_outlined",
            "基金" to "candlestick_chart_outlined",
            "股票" to "show_chart_outlined",
            "P2P" to "account_tree_outlined",
            "数字货币" to "currency_bitcoin_outlined",
            "不动产" to "domain_outlined",
            "理财产品" to "workspace_premium_outlined",
            "投资贷款" to "request_quote_outlined",
            "银行存款" to "account_balance_outlined",
            "证券期货" to "candlestick_chart_outlined",
            "外汇" to "currency_exchange_outlined",
            "贵金属" to "workspace_premium_outlined",
            "收藏品" to "inventory_2_outlined",
            "投资其它" to "account_tree_outlined",
            "礼金红包" to "redeem_outlined",
            "物品" to "redeem_outlined",
            "孝敬" to "favorite_outlined",
            "请客" to "restaurant_outlined",
            "给予" to "volunteer_activism_outlined",
            "代付款" to "payments_outlined",
            "慈善捐款" to "groups_outlined",
            "人情其它" to "card_giftcard_outlined",
            "进货采购" to "inventory_2_outlined",
            "人工支出" to "badge_outlined",
            "材料辅助" to "construction_outlined",
            "办公费用" to "business_center_outlined",
            "交通运输" to "local_shipping_outlined",
            "工程付款" to "point_of_sale_outlined",
            "运营费" to "campaign_outlined",
            "会务费" to "event_outlined",
            "营销广告" to "campaign_outlined",
            "店面租金" to "storefront_outlined",
            "注册登记" to "description_outlined",
            "生意其它" to "work_outlined",
            "工资薪水" to "work_outlined",
            "兼职外快" to "work_history_outlined",
            "营业收入" to "point_of_sale_outlined",
            "红包" to "redeem_outlined",
            "利息" to "savings_outlined",
            "销售款" to "storefront_outlined",
            "退款返款" to "assignment_return_outlined",
            "报销款" to "receipt_long_outlined",
            "福利补贴" to "card_giftcard_outlined",
            "应收款" to "call_received_outlined",
            "生活费" to "account_balance_wallet_outlined",
            "奖金" to "emoji_events_outlined",
            "礼金" to "card_giftcard_outlined",
            "租金" to "cottage_outlined",
            "工程款" to "construction_outlined",
            "赔付款" to "handshake_outlined",
            "其它" to "label_outlined",
            "账户互转" to "sync_alt_outlined",
            "信用还款" to "credit_score_outlined",
            "理财买入" to "trending_up_outlined",
            "理财赎回" to "trending_down_outlined",
            "借入" to "call_received_outlined",
            "借出" to "call_made_outlined",
            "还款" to "assignment_turned_in_outlined",
            "收款" to "call_received_outlined",
            "余额变更" to "price_check_outlined",
            "退款" to "assignment_return_outlined",
            "账单分期" to "credit_score_outlined",
        )

        /** 关键词 → 图标名，顺序敏感（照搬 Flutter `categoryIconKeywords`）。 */
        val keywords: List<Pair<String, String>> = listOf(
            "水电燃气" to "water_drop_outlined",
            "住宿房租" to "home_outlined",
            "买菜原料" to "local_grocery_store_outlined",
            "生活用品" to "shopping_basket_outlined",
            "早餐" to "bakery_dining_outlined",
            "午餐" to "rice_bowl_outlined",
            "晚餐" to "dinner_dining_outlined",
            "夜宵" to "ramen_dining_outlined",
            "零食" to "icecream_outlined",
            "下午茶" to "local_cafe_outlined",
            "饮料" to "local_drink_outlined",
            "水果" to "apple_outlined",
            "油盐酱醋" to "kitchen_outlined",
            "餐卡充值" to "payments_outlined",
            "餐饮" to "restaurant_outlined",
            "公交" to "directions_bus_outlined",
            "打车" to "local_taxi_outlined",
            "地铁" to "subway_outlined",
            "加油" to "local_gas_station_outlined",
            "停车" to "local_parking_outlined",
            "火车" to "train_outlined",
            "机票" to "flight_outlined",
            "交通" to "directions_car_outlined",
            "购物" to "shopping_bag_outlined",
            "衣服" to "checkroom_outlined",
            "数码" to "devices_outlined",
            "娱乐" to "movie_outlined",
            "游戏" to "sports_esports_outlined",
            "旅行" to "luggage_outlined",
            "医疗" to "medical_services_outlined",
            "药" to "medication_outlined",
            "教育" to "school_outlined",
            "书" to "menu_book_outlined",
            "学习" to "school_outlined",
            "工资" to "work_outlined",
            "奖金" to "emoji_events_outlined",
            "红包" to "redeem_outlined",
            "利息" to "savings_outlined",
            "退款" to "assignment_return_outlined",
            "报销" to "receipt_long_outlined",
            "投资" to "trending_up_outlined",
            "股票" to "show_chart_outlined",
            "基金" to "candlestick_chart_outlined",
            "保险" to "policy_outlined",
            "房租" to "home_outlined",
            "人情" to "card_giftcard_outlined",
            "借入" to "call_received_outlined",
            "借出" to "call_made_outlined",
            "还款" to "assignment_turned_in_outlined",
            "收款" to "call_received_outlined",
            "转账" to "sync_alt_outlined",
            "账户互转" to "sync_alt_outlined",
            "信用还款" to "credit_score_outlined",
            "理财" to "account_balance_outlined",
        )

        init {
            choices = intArrayOf(
                0xe364, // label_outline
                0xf316, // restaurant_outlined
                0xf175, // local_cafe_outlined
                0xf37d, // shopping_bag_outlined
                0xefc4, // directions_bus_outlined
                0xf107, // home_outlined
                0xf1be, // medical_services_outlined
                0xf33c, // school_outlined
                0xf3ca, // sports_esports_outlined
                0xf2ef, // receipt_long_outlined
                0xe6f4, // work_outline
                0xef2d, // card_giftcard_outlined
                0xf336, // savings_outlined
                0xf285, // pets_outlined
            )
        }
    }
}
