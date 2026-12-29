import '../../router/tools/tool_support.dart';
import 'mail_accounts.dart';
import 'mail_service.dart';
import 'phone_tool_support.dart';

typedef MailAccess = ({MailAccountRecord account, String password});

MailIdParts requireMailId(
  Map<String, Object?> args,
  MailAccountRecord account,
) {
  final String mailId = ToolArgs.needString(args, 'mailId');
  final MailIdParts? parts = MailIdParts.tryParse(mailId);
  if (parts == null) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'mailId 必须是以 mai_ 开头的有效 ID',
    );
  }
  if (parts.accountId != account.accountId) {
    throw const MailToolFailure(
      PhoneToolCodes.mailNotFound,
      'mailId 属于另一个账号，请指定 account',
    );
  }
  return parts;
}

void checkMailLength(String value, String name, int min, int max) {
  if (value.length < min || value.length > max) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      '$name 长度必须在 $min-$max',
    );
  }
}
