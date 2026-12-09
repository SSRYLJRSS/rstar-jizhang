# Rust JNI 反射调用的 Java 回调：方法名由 Rust 侧按字符串查找，
# R8 默认会改名/裁掉，release 下表现为：
#   java.lang.NoSuchMethodError: no non-static method "...SelectToSpeakService;.showPanel(J)V"
# 然后未捕获 Error 直接杀掉服务进程。这里只保留“native 会按名字找”的两个方法，
# 其它 Java 方法继续参与混淆/裁剪。
-keepclassmembers class com.cxincx.rstar.RstarAccessibilityService {
    public void showPanel(long);
    public void notifyAdded(java.lang.String, java.lang.String);
}

# 通知监听：系统按 manifest 完全限定名 instantiate，Rust 按名字回调
# showPanel/notifyAdded。两个回调是**包级可见**——规则里不要写 public，
# 否则匹配不上；同时钉住类名、默认构造器与 native 方法（JNI 符号含类名）。
-keep class com.cxincx.rstar.RstarNotificationListener {
    <init>();
    void showPanel(long);
    void notifyAdded(java.lang.String, java.lang.String);
    native <methods>;
}
