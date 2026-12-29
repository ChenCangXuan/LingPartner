/// L2 通用控件文案池
///
/// 跨模块通用动作与状态词，替代散落各处的硬编码字符串。
class CommonCopy {
  CommonCopy._();

  // -- 通用按钮 --
  static const confirm = '确认';
  static const cancel = '取消';
  static const close = '关闭';
  static const back = '返回';
  static const save = '保存';
  static const reset = '重置';
  static const apply = '应用';
  static const delete = '删除';
  static const clear = '清除';
  static const edit = '编辑';
  static const retry = '重试';
  static const skip = '跳过';
  static const more = '更多';
  static const done = '完成';
  static const ok = '好的';
  static const continueLabel = '继续';
  static const giveUp = '放弃';

  // -- 通用按钮（扩充）--
  static const create = '创建';
  static const discard = '放弃'; // 与 giveUp 同义，discard 为主常量，giveUp 保留为 deprecated 别名
  static const undo = '撤回';
  static const custom = '自定义';
  static const sort = '排序';
  static const defaultLabel = '默认';
  static const longPressToRemove = '长按移除';
  static const viewAll = '查看全部';
  static const undoHistory = '撤回历史';
  static const editHistory = '编辑历史';
  static const continueEdit = '继续编辑'; // 专门用于编辑场景；continueLabel='继续' 保留不变

  // -- 通用占位/提示 --
  // 搜索框的提示词只留「搜什么」，不加省略号：省略号是「还在等」的语气，
  // 而输入框里的灰字是**请用户动手**的提示，两者语气用不着混。
  static const searchHint = '搜索';
  static const noResults = '暂无结果';
  static const emptyGeneric = '这里还空着';
  static const emptyGenericDesc = '点下方按钮开始记录';

  // -- 输入提示模板 --
  static const inputHintGeneric = '请输入内容';
  static const inputHintName = '输入名称';
  static const inputHintNote = '添加备注';
  static const inputHintAmount = '输入金额';

  static const List<String> defaultInputHints = [
    searchHint,
    inputHintGeneric,
    inputHintName,
    inputHintNote,
    inputHintAmount,
  ];

  // -- 通用日期/时间占位 --
  static const pickDate = '选择日期';
  static const pickDateTime = '选择日期时间';
  static const pickTime = '选择时间';
  static const pickReminder = '选择提醒';

  // -- 通用错误态（人格化版本）--
  static const errorTitle = '踩坑了';
  static const errorDescGeneric = '要不要再来一次？';
  static const networkErrorTitle = '网络似乎不给力';
  static const networkErrorDesc = '连不上云端，检查一下网络？';
  static const timeoutErrorDesc = '等得有点久，要不要重试？';
  static const permissionDeniedDesc = '需要这个权限，去系统设置开一下？';

  // -- 通用 Loading（人格变体，不点称呼）--
  // 等待文案与头像下方那一行状态位用同一套口语（契约 08 §8.4.4）：
  // 短、说具体动作、不带省略号、不带「正在」——「正在处理…」既没说在
  // 处理什么，读起来也像系统提示而不是人说话。
  static const loadingText = '想一下';
  static const loadingTextPersona1 = '翻翻抽屉';
  static const loadingTextPersona2 = '琢磨中';
  static const loadingTextPersona3 = '写字中';

  static const List<String> loadingPersonaVariants = [
    loadingTextPersona1,
    loadingTextPersona2,
    loadingTextPersona3,
  ];

  /// 随机返回一条人格化 loading 文案
  static String randomLoadingPersona() {
    final index = DateTime.now().millisecondsSinceEpoch % loadingPersonaVariants.length;
    return loadingPersonaVariants[index];
  }

  // -- 通用空操作文案 --
  static const allCancelled = '全部取消';
  static const allConfirmed = '全部确认';
  static const batchDeleteTitle = '批量删除';
  static const irreversible = '此操作不可撤销';

  // -- 智能录入引导 --
  static const trySmartInputHint = '或试试智能录入';
}
