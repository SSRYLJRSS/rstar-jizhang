// 记一笔页数据源（UI-04）：页面只依赖本接口，生产实现走 bridge，测试注入合成数据。
//
// 目的：把「读账本 / 字典 / 分类树 / 详情」与「统一保存」从页面状态机中分离，
// 让四档切换、常用分类、完整分类搜索、保存失败与再记等纯展示/状态行为可在
// 不启动 Rust 的情况下用合成数据验证（05-test-acceptance.md §2.2）。
library;

import '../../db.dart';
import '../../rust/api.dart';
// 方法名与 bridge 顶层函数同名时用前缀消歧（saveTemplate）。
import '../../rust/api.dart' as bridge_api;

/// 记一笔页依赖的数据访问面（默认实现 [BridgeCreateDataSource]）。
///
/// 方法名与 bridge 函数保持区分，避免实现类里与同名顶层函数递归调用。
abstract class CreateDataSource {
  /// 打开（或创建）账本库，返回当前账本信息。
  Future<AppInfo> openDatabase();

  /// 切换当前账本。
  Future<AppInfo> switchToBook(int bookId);

  /// 读取待编辑明细。
  Future<DetailDto> loadDetail(int id);

  /// 账本列表。
  Future<List<BookDto>> loadBooks();

  /// 币种列表。
  Future<List<CurrencyDto>> loadCurrencies();

  /// 成员列表。
  Future<List<MemberDto>> loadMembers(int bookId);

  /// 明细的成员分摊（编辑回显；空 = 无分摊）。
  Future<List<MemberShareDto>> loadDetailMembers(int detailId);

  /// 标签列表。
  Future<List<TagDto>> loadTags(int bookId);

  /// 商家列表。
  Future<List<ShopDto>> loadShops(int bookId);

  /// 最近常用备注。
  Future<List<String>> loadRecentRemarks(int bookId, {int limit = 10});

  /// 账户列表。
  Future<List<AccountDto>> loadAccounts(int bookId);

  /// 一级分类组。
  Future<List<CategoryGroupDto>> loadGroups(int bookId, int detailType);

  /// 一级组 + 二级分类树。
  Future<List<CategoryGroupTreeDto>> loadCategoryTree(
    int bookId,
    int storageType,
  );

  /// 某个一级组下的二级分类。
  Future<List<CategoryDto>> loadCategoriesByGroup(int groupId);

  /// 新建一级分类（返回新 id；类型随当前记账档）。
  Future<int> insertGroup(int bookId, int detailType, String name);

  /// 新建二级分类（返回新 id；类型随父组）。
  Future<int> insertCategory(int bookId, int groupId, String name);

  /// 分类图标/颜色（F3-04；空 icon/color 表示未设置）。
  Future<List<CategoryStyleDto>> loadCategoryStyles(int bookId);

  /// 外币金额换算（统一走 bridge `convert_currency_amount`；口径只在 Rust）。
  ///
  /// [localDate] 为交易本地日期 `YYYY-MM-DD`；编辑已有明细时 [existingCurrencyId]
  /// 传原行 `currency_id`（新建/非编辑传 0），用于保留原行已停用的合法币种。
  Future<CurrencyConversionDto> convertAmount({
    required int bookId,
    required int selectedCurrencyId,
    required int inputCents,
    required String localDate,
    required int existingCurrencyId,
  });

  /// 读取字符串配置（最近币种等偏好随备份）。
  Future<String> loadConfig(String key);

  /// 写入字符串配置。
  Future<void> saveConfig(String key, String value);

  /// 统一保存明细（返回明细 id）。
  Future<int> saveDetail(DetailSaveInput input);

  /// 账本模板列表（F1-06）。
  Future<List<TemplateDto>> loadTemplates(int bookId);

  /// 新建/编辑模板（返回模板 id）。
  Future<int> saveTemplate(TemplateSaveInput input);

  /// 从明细提取模板（返回模板 id）。
  Future<int> saveTemplateFromDetail(int detailId, String name);

  /// 软删模板。
  Future<void> deleteTemplate(int id);

  /// 父账单的退款子单（F1-02）。
  Future<List<RefundDto>> loadDetailRefunds(int parentId);

  /// 新增/编辑退款子单（返回子单 id）。
  Future<int> saveDetailRefund(RefundSaveInput input);

  /// 删除退款子单。
  Future<void> deleteDetailRefund(int id);

  /// 组合组有效分片（F1-03；非组合明细返回其自身一条）。
  Future<List<DetailDto>> loadComboParts(int detailId);

  /// 组合保存（返回各分片 id；合计校验在 Rust 事务内）。
  Future<List<int>> saveCombo(ComboSaveInput input);

  /// 整组软删组合账单。
  Future<void> deleteCombo(int groupId);
}

/// bridge 实现（生产路径）。
class BridgeCreateDataSource implements CreateDataSource {
  /// 创建 bridge 数据源。
  const BridgeCreateDataSource();

  @override
  Future<AppInfo> openDatabase() => ensureDb();

  @override
  Future<AppInfo> switchToBook(int bookId) => switchBook(bookId: bookId);

  @override
  Future<DetailDto> loadDetail(int id) => getDetail(id: id);

  @override
  Future<List<BookDto>> loadBooks() => listBooks();

  @override
  Future<List<CurrencyDto>> loadCurrencies() => listCurrencies();

  @override
  Future<List<MemberDto>> loadMembers(int bookId) =>
      listMembers(bookId: bookId);

  @override
  Future<List<MemberShareDto>> loadDetailMembers(int detailId) =>
      listDetailMembers(detailId: detailId);

  @override
  Future<List<TagDto>> loadTags(int bookId) => listTags(bookId: bookId);

  @override
  Future<List<ShopDto>> loadShops(int bookId) => listShops(bookId: bookId);

  @override
  Future<List<String>> loadRecentRemarks(int bookId, {int limit = 10}) =>
      recentRemarks(bookId: bookId, limit: limit);

  @override
  Future<List<AccountDto>> loadAccounts(int bookId) =>
      listAccounts(bookId: bookId);

  @override
  Future<List<CategoryGroupDto>> loadGroups(int bookId, int detailType) =>
      listGroups(bookId: bookId, detailType: detailType);

  @override
  Future<List<CategoryGroupTreeDto>> loadCategoryTree(
    int bookId,
    int storageType,
  ) => listCategoryTree(bookId: bookId, storageType: storageType);

  @override
  Future<List<CategoryDto>> loadCategoriesByGroup(int groupId) =>
      listCategoriesByGroup(groupId: groupId);

  @override
  Future<int> insertGroup(int bookId, int detailType, String name) async =>
      (await bridge_api.insertGroup(
        bookId: bookId,
        detailType: detailType,
        name: name,
      )).toInt();

  @override
  Future<int> insertCategory(int bookId, int groupId, String name) async =>
      (await bridge_api.insertCategory(
        bookId: bookId,
        groupId: groupId,
        name: name,
      )).toInt();

  @override
  Future<List<CategoryStyleDto>> loadCategoryStyles(int bookId) =>
      listCategoryStyles(bookId: bookId);

  @override
  Future<CurrencyConversionDto> convertAmount({
    required int bookId,
    required int selectedCurrencyId,
    required int inputCents,
    required String localDate,
    required int existingCurrencyId,
  }) => convertCurrencyAmount(
    input: CurrencyConversionInput(
      bookId: bookId,
      selectedCurrencyId: selectedCurrencyId,
      inputCents: inputCents,
      localDate: localDate,
      existingCurrencyId: existingCurrencyId,
    ),
  );

  @override
  Future<String> loadConfig(String key) => getConfig(key: key);

  @override
  Future<void> saveConfig(String key, String value) =>
      setConfig(key: key, value: value);

  @override
  Future<int> saveDetail(DetailSaveInput input) => saveDetailFull(input: input);

  @override
  Future<List<TemplateDto>> loadTemplates(int bookId) =>
      listTemplates(bookId: bookId);

  @override
  Future<int> saveTemplate(TemplateSaveInput input) =>
      bridge_api.saveTemplate(input: input);

  @override
  Future<int> saveTemplateFromDetail(int detailId, String name) =>
      insertTemplateFromDetail(detailId: detailId, name: name);

  @override
  Future<void> deleteTemplate(int id) => softDeleteTemplate(id: id);

  @override
  Future<List<RefundDto>> loadDetailRefunds(int parentId) =>
      listDetailRefunds(parentId: parentId);

  @override
  Future<int> saveDetailRefund(RefundSaveInput input) =>
      bridge_api.saveDetailRefund(input: input);

  @override
  Future<void> deleteDetailRefund(int id) =>
      bridge_api.deleteDetailRefund(id: id);

  @override
  Future<List<DetailDto>> loadComboParts(int detailId) =>
      listComboParts(id: detailId);

  @override
  Future<List<int>> saveCombo(ComboSaveInput input) async =>
      (await saveDetailCombo(input: input)).map((id) => id.toInt()).toList();

  @override
  Future<void> deleteCombo(int groupId) => softDeleteCombo(groupId: groupId);
}
