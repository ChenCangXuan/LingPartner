import 'package:flutter/material.dart';

import '../../../core/partner/partner_copy.dart';
import 'common_copy.dart';

/// L3 模块文案池
///
/// 按模块 key 提供人格化空态/错误态文案，替代各模块散落的硬编码字符串。
///
/// 称呼一律走 [PartnerCopy.name]（唯一显示名真源），且**每次取文案时现拼**：
/// 人格可以在运行时切换（[PartnerCopy.setName]），若把拼好的句子缓存进静态
/// 映射表，切换后仍会吐旧名字。中性表述（不含称呼）的条目保持 const，既不随
/// 人格变，也不多一次分配。
class ModuleCopy {
  ModuleCopy._();

  /// 把「称呼 + 后缀」拼成一句话（名字取当前活跃人格的显示名）。
  static String _named(String suffix) => '${PartnerCopy.name}$suffix';

  /// 错误态统一句式：「<名字>翻不到<对象>」。
  static String _notFound(String what) => '${PartnerCopy.name}翻不到$what';

  /// 空态文案。
  static ModuleCopySet emptyFor(String moduleKey) {
    switch (moduleKey) {
      case 'bill':
        return ModuleCopySet(
          title: '还没有账单',
          description: _named('帮你记一笔'),
          actionLabel: '记一笔',
        );
      case 'task':
        return ModuleCopySet(
          title: '还没有任务',
          description: '添加第一项任务，${PartnerCopy.name}帮你安排',
          actionLabel: '添加任务',
        );
      case 'food':
        return const ModuleCopySet(
          title: '美食收藏还没开始',
          description: '收藏感兴趣的美食',
          actionLabel: '记一笔',
        );
      case 'price':
        return const ModuleCopySet(
          title: '价格追踪还没开始',
          description: '看到想买的，记下价格',
          actionLabel: '记一笔',
        );
      case 'review':
        return const ModuleCopySet(
          title: '还没有复盘',
          description: '回顾周期与总结反思',
          actionLabel: '写复盘',
        );
      case 'knowledge':
        return const ModuleCopySet(
          title: '知识库还空着',
          description: '整理笔记与标签',
          actionLabel: '添加笔记',
        );
      case 'other':
        return const ModuleCopySet(
          title: '杂项记录空着',
          description: '随手记临时信息',
          actionLabel: '记一笔',
        );
      case 'dynamic':
        return const ModuleCopySet(
          title: '还没有记录',
          description: '等你记第一条',
          actionLabel: '添加',
        );
      case 'moli_session':
        return const ModuleCopySet(
          title: '对话记录空着',
          description: '开口聊第一句',
        );
      case 'my_modules':
        return const ModuleCopySet(
          title: '还没创建自定义板块',
          description: '用自然语言描述你想要什么',
          actionLabel: '创建板块',
        );
      case 'file_library':
        return ModuleCopySet(
          title: '资料库还空着',
          description: _named('帮你存第一份文件'),
          actionLabel: '添加资料',
        );
      default:
        return const ModuleCopySet(
          title: CommonCopy.emptyGeneric,
          description: CommonCopy.emptyGenericDesc,
        );
    }
  }

  /// 错误态文案。
  static ModuleCopySet errorFor(String moduleKey) {
    switch (moduleKey) {
      case 'bill':
        return ModuleCopySet(
          title: '账单加载失败',
          description: _notFound('账本'),
          actionLabel: CommonCopy.retry,
        );
      case 'task':
        return ModuleCopySet(
          title: '任务加载失败',
          description: _notFound('任务'),
          actionLabel: CommonCopy.retry,
        );
      case 'food':
        return ModuleCopySet(
          title: '美食加载失败',
          description: _notFound('收藏'),
          actionLabel: CommonCopy.retry,
        );
      case 'price':
        return ModuleCopySet(
          title: '价格加载失败',
          description: _notFound('价格表'),
          actionLabel: CommonCopy.retry,
        );
      case 'review':
        return ModuleCopySet(
          title: '复盘加载失败',
          description: _notFound('复盘'),
          actionLabel: CommonCopy.retry,
        );
      case 'knowledge':
        return ModuleCopySet(
          title: '知识库加载失败',
          description: _notFound('笔记'),
          actionLabel: CommonCopy.retry,
        );
      case 'other':
        return ModuleCopySet(
          title: '杂项加载失败',
          description: _notFound('记录'),
          actionLabel: CommonCopy.retry,
        );
      case 'dynamic':
        return ModuleCopySet(
          title: '加载失败',
          description: _notFound('记录'),
          actionLabel: CommonCopy.retry,
        );
      case 'moli_session':
        return ModuleCopySet(
          title: '对话记录读取失败',
          description: _notFound('历史'),
          actionLabel: CommonCopy.retry,
        );
      case 'my_modules':
        return ModuleCopySet(
          title: '模块列表加载失败',
          description: _notFound('你创建的板块'),
          actionLabel: CommonCopy.retry,
        );
      case 'file_library':
        return ModuleCopySet(
          title: '资料库加载失败',
          description: _notFound('文件'),
          actionLabel: CommonCopy.retry,
        );
      default:
        return const ModuleCopySet(
          title: CommonCopy.errorTitle,
          description: CommonCopy.errorDescGeneric,
          actionLabel: CommonCopy.retry,
        );
    }
  }

  static String placeholderFor(String moduleKey, String fieldKey) {
    return '请输入$fieldKey';
  }

  // -- 筛选态空文案（全部中性，不含称呼）--
  static ModuleCopySet filteredEmptyFor(String moduleKey) {
    switch (moduleKey) {
      case 'bill':
        return const ModuleCopySet(
          title: '当前筛选下没有账单',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'task':
        return const ModuleCopySet(
          title: '当前筛选下没有任务',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'food':
        return const ModuleCopySet(
          title: '当前筛选下没有美食',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'price':
        return const ModuleCopySet(
          title: '当前筛选下没有价格',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'review':
        return const ModuleCopySet(
          title: '当前筛选下没有复盘',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'knowledge':
        return const ModuleCopySet(
          title: '当前筛选下没有知识记录',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'other':
        return const ModuleCopySet(
          title: '当前筛选下没有杂项',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'dynamic':
        return const ModuleCopySet(
          title: '当前筛选下没有记录',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'moli_session':
        return const ModuleCopySet(
          title: '当前筛选下没有对话',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'my_modules':
        return const ModuleCopySet(
          title: '当前筛选下没有板块',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      case 'file_library':
        return const ModuleCopySet(
          title: '当前筛选下没有资料',
          description: '换个条件，再翻一遍',
          actionLabel: '清除筛选',
        );
      default:
        return const ModuleCopySet(
          title: '当前筛选下没有结果',
          description: '换个条件试试',
          actionLabel: '清除筛选',
        );
    }
  }

  // -- Toast 成功文案（人格化，每条都带称呼）--
  // moduleKey 当前未使用，预留按模块定制扩展
  static String toastSuccessFor(String moduleKey, String actionKey) {
    switch (actionKey) {
      case 'save':
        return _named('记下了');
      case 'delete':
        return _named('帮你清掉了');
      case 'update':
        return _named('改好了');
      case 'create':
        return _named('建好了');
      case 'copy':
        return _named('抄好了');
      case 'clean':
        return _named('收拾干净了');
      case 'import':
        return _named('搬进来了');
      case 'export':
        return _named('打包好了');
      default:
        // 未知 action 走通用
        return _named('搞定了');
    }
  }

  // -- Toast 警告文案（半人格化）--
  static String toastWarningFor(String warningKey) {
    switch (warningKey) {
      case 'require_config':
        return _named('找不到配置，先填一下？');
      case 'require_selection':
        return _named('不知道选哪个，先挑一个？');
      case 'require_input':
        return _named('等你说点什么');
      case 'frequent_check':
        return _named('刚查过，等会儿再来？');
      case 'network_error':
        return _named('连不上网，检查一下？');
      case 'permission_denied':
        return _named('需要这个权限，去系统设置开一下？');
      case 'low_opacity':
        return '按钮太淡了，${PartnerCopy.name}怕你看不清';
      default:
        return _named('觉得这里需要注意一下');
    }
  }
}

/// 单个模块的文案集合
class ModuleCopySet {
  final String title;
  final String description;
  final String? actionLabel;
  final IconData? icon;

  const ModuleCopySet({
    required this.title,
    required this.description,
    this.actionLabel,
    this.icon,
  });
}
