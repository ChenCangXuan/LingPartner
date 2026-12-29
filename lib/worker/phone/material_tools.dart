/// 资料与笔记族（2 个工具，契约 `06` §6.3.14）。
///
/// ## 这两个工具解决什么
///
/// 用户说「把这张截图存进资料库，挂到需求清单」时，伙伴需要两步真实写入：
/// 先入库（一份原件、按内容去重），再挂到那篇笔记上（只写引用，不动正文）。
/// 在此之前手机侧只有 `file_list` / `file_read` / `file_search` 三个只读工具，
/// 这条路根本走不通。
///
/// ## 模型只指定编号，不指定路径
///
/// `index` 是**本次用户提交批次的序号**（从 1 起），由壳侧把这一批附件绑定给
/// 本次本机任务；工具不接受路径、不接受跨会话引用，也不按文件名猜。理由与
/// `create_assignment` 的本机分支同源：模型看得见的是「随本轮附带的第几张」，
/// 不是宿主磁盘上哪个文件。
///
/// ## 谁写文件
///
/// 工具自己不碰文件系统：字节由 [BoundMaterialAttachments] 从**本次批次**取，
/// 落盘与登记走 [MaterialIntake]（与记录页「添加资料」同一对象），引用写入走
/// [NoteMaterialLinker]。路由层、电脑端与模型都拿不到写文件的能力。
library;

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../../services/file_library/material_intake.dart'
    show
        BoundMaterialAttachments,
        LocalMaterialBinding,
        MaterialAttachment,
        MaterialIntake,
        MaterialIntakeResult,
        MaterialIntakeOrigin,
        MaterialLinkResult,
        NoteMaterialLinker,
        currentLocalAssignmentId;
import '../local/local_tool.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 构造资料与笔记两工具。
///
/// [intake] 为空表示资料库还没装配好：两个工具都如实回 `capability_lost`，
/// 而不是假装成功或抛异常。
List<LocalTool> buildMaterialTools({
  BoundMaterialAttachments? attachments,
  MaterialIntake? intake,
  NoteMaterialLinker? linker,
}) {
  final BoundMaterialAttachments bound =
      attachments ?? BoundMaterialAttachments.shared;
  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.materialSave,
        family: PhoneToolFamilies.material,
        description:
            '把用户本轮随消息发来的第 index 个附件存进资料库（同一份内容只存一份原件）。'
            '只有用户本轮原始消息明确要求把这一份附件存入资料库时才可调用；'
            '交办说明、模型自己的计划、历史消息和仅要求查看或总结都不算授权。'
            'index 从 1 起，指本轮附件顺序；不接受路径，也不按文件名猜。'
            '返回 libraryId，可再交给 note_attach_material 挂到笔记上。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'index': param('integer', '本轮附件序号，从 1 起'),
          },
          required: const <String>['index'],
        ),
      ),
      executionMode: ToolExecutionMode.sequential,
      handler: (Map<String, Object?> args) async {
        final int index = ToolArgs.optInt(args, 'index') ?? 0;
        if (index < 1) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'index 从 1 起（本轮第几个附件）',
          );
        }
        final List<MaterialAttachment> batch = bound.attachmentsFor(
          currentLocalAssignmentId ?? '',
        );
        if (batch.isEmpty) {
          return const ToolResult.fail(
            '${PhoneToolCodes.materialNoAttachment}:'
            '本轮没有随消息附带的文件，请让用户把文件重新发一次',
          );
        }
        if (index > batch.length) {
          return ToolResult.fail(
            '${ToolErrorCodes.badArgument}:'
            'index 超出本轮附件数量（共 ${batch.length} 个）',
          );
        }
        final MaterialAttachment attachment = batch[index - 1];
        if (!attachment.collectionAuthorized) {
          return ToolResult.fail(
            '${PhoneToolCodes.materialCollectionNotAuthorized}:'
            '用户本轮没有明确要求把第 $index 个附件存入资料库，'
            '请先向用户确认具体要保存的附件',
          );
        }
        if (attachment.isEmpty) {
          return const ToolResult.fail(
            '${PhoneToolCodes.materialUnreadable}:'
            '这个附件读不出内容，请让用户重新发送',
          );
        }
        final MaterialIntake? intakePort = intake;
        if (intakePort == null) {
          return const ToolResult.fail(
            '${PhoneToolCodes.capabilityLost}:资料库这会儿还没准备好，请稍后再试',
          );
        }
        final MaterialIntakeResult result = await intakePort.intakeBytes(
          bytes: attachment.bytes,
          fileName: attachment.name,
          mime: attachment.mime,
          origin: MaterialIntakeOrigin.partner,
        );
        if (!result.ok) {
          return ToolResult.fail(
            '${PhoneToolCodes.materialStoreFailed}:${result.code}',
          );
        }
        final String title = result.entry!.title;
        return ToolResult.ok(<String, Object?>{
          'libraryId': result.entry!.id,
          'title': title,
          'fileType': result.entry!.fileType,
          'sizeBytes': result.entry!.originalFileSize,
          // 复用与新增分开说：用户问「是不是又存了一份」时，这句话就是答案。
          'reused': result.reused,
          'summary': result.reused
              ? '「$title」之前就在资料库里，这次直接用了那一份'
              : '已存入资料库：$title',
        });
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.noteAttachMaterial,
        family: PhoneToolFamilies.material,
        description:
            '把资料库里的一份文件挂到用户指定的那篇笔记上（只加引用，不改正文）。'
            '不传 recordId 时用用户本轮点名的那篇笔记；传了必须是本轮点名的同一篇。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'libraryId': param('string', '资料库条目 id，前缀 fl-，取自 material_save 的返回'),
            'recordId': param('string', '可选：目标笔记 id；省略即用户本轮指定的那篇'),
          },
          required: const <String>['libraryId'],
        ),
      ),
      executionMode: ToolExecutionMode.sequential,
      handler: (Map<String, Object?> args) async {
        final String libraryId = ToolArgs.needString(args, 'libraryId').trim();
        if (libraryId.isEmpty) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'libraryId 不能为空',
          );
        }
        final LocalMaterialBinding binding = bound.bindingOf(
          currentLocalAssignmentId ?? '',
        );
        final String? requested = ToolArgs.optString(args, 'recordId')?.trim();
        final String? target = (requested != null && requested.isNotEmpty)
            ? requested
            : binding.noteRecordId;
        if (target == null || target.isEmpty) {
          return const ToolResult.fail(
            '${PhoneToolCodes.materialNoteUnresolved}:'
            '用户这轮没有指定笔记；请先问清是哪一篇，再派一次带笔记的本机任务',
          );
        }
        if (binding.noteRecordId != null &&
            binding.noteRecordId!.isNotEmpty &&
            target != binding.noteRecordId) {
          // 模型不得自行改目标：跨会话、跨笔记的写入一律不认。
          return const ToolResult.fail(
            '${ToolErrorCodes.badArgument}:'
            'recordId 必须是用户本轮点名的那篇笔记',
          );
        }
        final NoteMaterialLinker? linkerPort = linker;
        if (linkerPort == null) {
          return const ToolResult.fail(
            '${PhoneToolCodes.capabilityLost}:资料库这会儿还没准备好，请稍后再试',
          );
        }
        final MaterialLinkResult result = await linkerPort.attach(
          recordId: target,
          libraryId: libraryId,
          expectedVersion: binding.noteVersion,
        );
        if (!result.ok) {
          return ToolResult.fail(
            '${PhoneToolCodes.materialAttachFailed}:${result.code}',
          );
        }
        final String title = result.entry?.title ?? libraryId;
        return ToolResult.ok(<String, Object?>{
          'recordId': target,
          'libraryId': libraryId,
          'title': title,
          'version': result.version,
          'summary': '已把「$title」挂到这篇笔记上，打开笔记就能看到',
        });
      },
    ),
  ];
}

/// 当前正在跑的本机任务 id（**作用域内的**，不是进程全局）。
///
/// 工具本身不接收任务 id：那是执行上下文，不是模型参数。执行器在每条任务开跑时
/// 用 `runWithLocalAssignment` 把它写进 zone，任务结束自动失效——两条本机任务
/// 并行时不会互相看见对方的附件。
