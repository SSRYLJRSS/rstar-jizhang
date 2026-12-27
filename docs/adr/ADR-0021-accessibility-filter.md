# ADR-0021：无障碍事件白名单 + 包级节流

- 状态：接受（2026-11-29）
- 相关：WP-23a / ADR-0020

## 背景

自动记账服务 `XxjzAccessibilityService.onAccessibilityEvent` 早期对**所有**应用事件都
用 `AccessibilityNodeInfo.getChild` 递归整棵树（深度 40 / 200 条文本），再交给 Rust 解析。
在自身 Flutter 页面输入文字时，Flutter 语义树节点极多，遍历发生在**应用主线程**（无障碍
服务与 App 同进程），实测一度让输入事件阻塞 >5s，系统判定 ANR 并杀掉进程。

## 决策

1. **先过滤再遍历**：事件包名为空/本应用/输入法/`com.android.systemui` 直接返回；
   其余包名调用新增的 JNI `nativeIsWatchedPackage(pkg)`（复用 Rust `AUTO_APPS` 映射，
   不在 Java 侧另抄一份应用清单）——非支付/购物应用零遍历。
2. **包级节流**：同一包 300ms 内只处理一次（`WINDOW_CONTENT_CHANGED` 高频）。
3. **限制遍历规模**：`MAX_TEXTS` 200→80、`MAX_DEPTH` 40→12（支付页关键文本都在前几层）。
4. Java 桩仍保持精简（AGENTS.md『架构边界』），新增逻辑均为入口处守卫，不改变 Rust 解析语义。

## 影响

- 自动记账识别范围与解析行为不变（`AUTO_APPS` 仍是唯一事实源）。
- 自身页面/输入法/系统 UI 不再触发解析与入库判断，输入流畅度恢复。
- 极端情况下支付页文本超过 80 条会截断（原版 200 条）；若后续发现漏识别，优先调深度
  而不是放开全应用遍历。
