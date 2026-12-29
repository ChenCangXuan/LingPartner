/// 远控预览侧的语法高亮入口，实现已下沉到 `lib/widgets/common/rich_markdown/`。
///
/// 对话正文的代码块与远控文档预览的代码块必须共用同一套着色，而前者位于
/// `lib/widgets/common/rich_markdown/`。若实现留在 features 层，共享件就要反向
/// 依赖 features，方向不成立。因此这里只做转出，既有 `import` 路径与导出面不变。
library;

export '../../../../widgets/common/rich_markdown/code_syntax_highlighter.dart';
