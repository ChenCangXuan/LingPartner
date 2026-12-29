/// 附件分块传输、断点续传、预算闸门与清理。
///
/// 本文件通过 [BlobTransferManager] 对外提供收发入口，鉴权只读
/// [SyncAuthorityPort] 与已鉴别的 [DeviceSyncConnection]；不信任帧内署名。
/// 发送走独立的消息通道接口，可由 [PartnerLinkChannel] 或
/// [DeviceSyncConnection] 兼容适配器承载，不改动既有同步帧定义。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../data/sync/blob_budget.dart';
import '../../data/sync/blob_manifest.dart';
import '../../data/sync/sync_change_models.dart';
import 'device_sync_batch.dart';
import 'partner_link_base.dart';
import 'partner_link_channel.dart';

part 'blob_transfer_protocol.dart';
part 'blob_transfer_storage.dart';
part 'blob_transfer_manager.dart';
part 'blob_transfer_handshake.dart';
part 'blob_transfer_receive.dart';
part 'blob_transfer_finalize.dart';
part 'blob_transfer_cleanup.dart';
part 'blob_transfer_send.dart';
