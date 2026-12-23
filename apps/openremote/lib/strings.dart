// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart'
    show ORAccent, ORDevicePlatform;

import 'file_transfer/file_transfer_service.dart' show FileSessionUnavailable;
import 'file_transfer/files_process.dart' show FileHelperUnavailable;
import 'virtual_keys.dart' show VKTrigger, VKType;

/// App strings. The design system itself has no strings; apps own them.
class S {
  const S._(this._zh);
  final bool _zh;

  static S of(BuildContext context) =>
      S._(Localizations.localeOf(context).languageCode == 'zh');

  /// From the system locale, for places without a localized context.
  static S get ofSystem => S._(
    WidgetsBinding.instance.platformDispatcher.locale.languageCode == 'zh',
  );

  String _t(String zh, String en) => _zh ? zh : en;

  String get appName => _t('开源远控', 'Open Remote');
  String lanShareApps(String name) => _t(
    '允许「$name」读取本机的应用名称列表？',
    'Share the names of installed apps with $name?',
  );
  String get lanTerminalHint => _t(
    '接受后，对方可以使用当前用户身份执行命令，并查看这台配对设备的终端历史。',
    'This device can run commands as the current user and view its own terminal history.',
  );
  String get lanReplaceHint => _t(
    '接受后，这台电脑将断开当前的局域网会话，再交给新设备。拒绝会保留原连接。',
    'Accepting ends the current LAN session before connecting this device. Denying keeps the current session.',
  );
  String get lanInUse => _t('局域网会话', 'LAN session');
  String get lanReplace =>
      _t('连接后将断开当前局域网会话。', 'Connecting will end the current LAN session.');
  String get lanOccupied => _t(
    '这台电脑正在局域网中使用。请先在被控电脑上断开当前连接。',
    'This computer is in a LAN session. End it on the computer first.',
  );
  String get accountOccupied => _t(
    '这台电脑正在通过账号连接。请先结束当前会话。',
    'This computer is in an account session. End that session first.',
  );
  String get lanOnly => _t('仅局域网', 'LAN only');
  String get lanNearby => _t('附近的设备', 'Nearby devices');
  String get lanPair => _t('配对', 'Pair');
  String get lanPairing => _t('配对中', 'Pairing');
  String get lanVisible =>
      _t('允许附近的设备发现我', 'Discoverable on the local network');
  String get lanVisibleHint =>
      _t('关闭后仅允许已配对设备连接', 'Turn off to allow only paired devices to connect');
  String get lanWelcome => _t(
    '登录后可跨网访问，局域网内可直接配对',
    'Sign in for remote access or pair locally',
  );
  String get lanSignInHint => _t(
    '登录后可跨网访问设备',
    'Sign in for remote access',
  );
  String get lanChoose => _t(
    '局域网内可直接配对，无需登录',
    'Pair locally without signing in',
  );
  String get lanSearchAgain => _t('重新搜索', 'Search again');
  String get lanSearchProgress => _t('正在搜索', 'Searching…');
  String get lanEnterAddress => _t('输入被控端地址', 'Enter host address');
  String get lanPairOptions => _t('本机配对码与地址', 'Pairing code and address');
  String get lanOtherMethods => _t('其他配对方式', 'Other ways to pair');
  String get lanShowCodeHint => _t(
    '用手机扫码，或在其他设备上输入本机地址',
    'Scan or enter this address on another device',
  );
  String get lanScanHint => _t(
    '扫描局域网配对码或登录码',
    'Scan a LAN pairing or sign-in code',
  );
  String get lanEmptyAccountHint => _t(
    '在其他电脑登录同一账号，或直接配对',
    'Sign in on another PC or pair locally',
  );
  String get lanEmpty => _t('暂未发现新设备', 'No new devices nearby');
  String get serverSetupHint => _t('未配置 · 去配置', 'Not set · Set up');
  String get lanCompare => _t('核对配对码', 'Compare codes');
  String get lanSearching => _t('正在搜索附近的设备…', 'Searching for nearby devices…');
  String get lanSearchHint => _t(
    '请在同一局域网的被控端打开开源远控',
    'Open OpenRemote on the host',
  );
  String get lanNoAddress => _t('本机暂无可用的局域网地址', 'No local address available');
  String get lanDiscoveryFailure => _t(
    '无法搜索，请检查本地网络权限',
    'Check local network permissions',
  );
  String get lanKeyUnavailable => _t(
    '无法读取配对密钥，请检查存储权限',
    'Check secure storage permissions',
  );
  String get lanFailure => _t(
    '连接失败，请确认两端在同一局域网',
    'Connect both devices to the same LAN',
  );
  String get lanAddressHint => _t(
    '填写被控端显示的局域网地址和端口',
    'Enter the host IP and port',
  );
  String get lanInvalidAddress =>
      _t('请输入有效的局域网地址和端口', 'Enter a valid LAN address and port');
  String get lanPairTitle => _t('局域网配对', 'LAN pairing');
  String get lanNotPaired =>
      _t('配对后无需登录即可在局域网连接', 'Pair to connect locally without signing in');
  String get lanPairedHere => _t('已配对，同一局域网内可连接', 'Paired on this network');
  String get lanPairRevoked => _t(
    '对方已取消配对，请先移除后重新配对',
    'The other device unpaired. Remove it here and pair again.',
  );
  String get lanPaired =>
      _t('已配对，退出账号后仍可连接', 'Paired. Available after signing out.');
  String get lanUnpair => _t('取消局域网配对', 'Unpair on LAN');
  String get lanRemoveRevoked => _t('移除失效配对', 'Remove expired pairing');
  String get lanForget => _t('取消配对', 'Unpair');
  String get lanMatch => _t('一致，配对', 'Codes match');
  String get lanVerify =>
      _t('请核对两端的配对码是否一致', 'Check that both codes match');
  String get lanPairHint => _t(
    '配对即授权远控、读写文件和使用终端',
    'Grants control, file & terminal access',
  );
  String get lanSharingHint => _t(
    '同时共享设备信息和壁纸预览',
    'Shares device info & wallpaper preview',
  );
  String get lanHint => _t(
    '登录可跨网访问，局域网可直接配对',
    'Sign in remotely or pair locally',
  );
  String lanForgetText(String name) => _t(
    '将断开与「$name」的局域网连接。账号中的设备不受影响。',
    'Disconnect local sessions with $name? Account devices are unaffected.',
  );
  String lanExit(String names) => _t(
    '退出后，已配对的设备仍可通过局域网连接。$names',
    'Paired devices will remain available on this network. $names',
  );

  String get myDevices => _t('我的设备', 'My devices');
  String get allDevices => _t('全部设备', 'All devices');
  String get assist => _t('远程协助', 'Remote assist');
  String get startAssist => _t('开始协助', 'Start assist');
  String get favorites => _t('收藏设备', 'Favorites');
  String get session => _t('远控会话', 'Remote session');
  String get streamStallDetected =>
      _t('检测到串流卡顿', 'Streaming issue detected');
  String get streamBandwidthDropped =>
      _t('串流码率持续偏低', 'Streaming bitrate stayed low');
  String get streamStallDetails => _t(
    '已记录异常指标，可保存诊断文件发给我们',
    'Stream metrics for this issue are ready. Save the report to share it with us.',
  );
  String get saveStreamDiagnostics => _t('保存诊断', 'Save diagnostics');
  String get savingStreamDiagnostics => _t('正在保存…', 'Saving…');
  String get streamDiagnosticsFailed =>
      _t('诊断文件保存失败，可以重试。', 'Couldn’t save the report. You can try again.');
  String streamDiagnosticsSaved(String location) =>
      _t('诊断已保存\n$location', 'Diagnostics saved\n$location');
  String streamDiagnosticsInFiles(String name) => _t(
    '文件 → 我的 iPhone 或 iPad → Open Remote → Diagnostics\n$name',
    'Files → On My iPhone or iPad → Open Remote → Diagnostics\n$name',
  );
  String get settings => _t('设置', 'Settings');
  String get me => _t('我的', 'Me');
  String get online => _t('在线', 'Online');
  String get offline => _t('离线', 'Offline');
  String get busy => _t('使用中', 'In use');
  String get thisDevice => _t('本机', 'This device');
  String get enterDesktop => _t('进入桌面', 'Enter desktop');
  String get fileTransfer => _t('文件传输', 'Files');
  String incomingTerminal(String name) => _t(
    '$name 请求访问本机终端', '$name wants to use the terminal on this device');
  String get incomingTerminalHint => _t(
    '接受后，对方可以使用当前用户身份执行命令，并查看本账号的终端历史。',
    'This device can run commands as the current user and view terminal history for this account.',
  );
  String incomingFiles(String name) => _t('$name 请求连接文件传输', '$name wants to transfer files');
  String get incomingFilesHint => _t(
    '允许后，对方可以浏览、传输、重命名和删除本机账户有权访问的文件。请确认发起设备。',
    'Allowing this request lets the other device browse, transfer, rename and delete files accessible to this account.',
  );
  String get fileLocal => _t('本机', 'Local');
  String get fileRemote => _t('远端', 'Remote');
  String get fileComputer => _t('此电脑', 'This computer');
  String get fileReveal => defaultTargetPlatform == TargetPlatform.windows
      ? _t('在资源管理器中显示', 'Show in Explorer')
      : _t('在 Finder 中显示', 'Show in Finder');
  String get fileSelectAll => _t('全选', 'Select all');
  String get fileNewFolder => _t('新建文件夹', 'New folder');
  String get fileGoToPath => _t('前往路径', 'Go to path');
  String get fileRefresh => _t('刷新', 'Refresh');
  String get fileUp => _t('上一级', 'Parent folder');
  String get fileRemove => _t('删除', 'Delete');
  String get fileEmpty => _t('此文件夹为空', 'This folder is empty');
  String get fileName => _t('名称', 'Name');
  String get fileModified => _t('修改日期', 'Modified');
  String get fileSize => _t('大小', 'Size');
  String get fileQueueEmpty => _t('暂无传输任务', 'No transfers');
  String get fileResume => _t('继续', 'Resume');
  String get fileRetry => _t('重试', 'Retry');
  String get filePauseAll => _t('全部暂停', 'Pause all');
  String get fileReconnect => _t('重新连接', 'Reconnect');
  String get fileDirect => _t('P2P 直连', 'P2P direct');
  String get fileRelay => _t('TURN 中继', 'TURN relay');
  String get fileHide => _t('返回并继续传输', 'Back and keep transferring');
  String get fileEnd => _t('关闭文件传输', 'Close file transfer');
  String fileDragCount(int count) => _t('拖动 $count 个项目', '$count items');
  String fileError(Object error) => switch (error) {
    FileHelperUnavailable() => _t('当前安装缺少文件传输组件。', 'The file transfer helper is missing.'),
    FileSessionUnavailable() => _t('文件传输服务已断开。', 'The file transfer service has disconnected.'),
    _ => error.toString(),
  };
  String fileDeleteWarning(int count, bool remote) => remote
      ? _t('永久删除远端的 $count 个项目？', 'Permanently delete $count items on the remote device?')
      : _t('永久删除本机的 $count 个项目？', 'Permanently delete $count items on this device?');
  String fileShortcut(String type, String name) => switch (type) {
    'computer' => fileComputer,
    'videos' => _t('视频', 'Videos'),
    'pictures' => _t('图片', 'Pictures'),
    'documents' => _t('文档', 'Documents'),
    'downloads' => _t('下载', 'Downloads'),
    'music' => _t('音乐', 'Music'),
    'desktop' => _t('桌面', 'Desktop'),
    _ => name,
  };
  String fileConnection(String state) => switch (state) {
    'waiting' => _t('等待远端确认', 'Waiting for remote approval'),
    'negotiating' => _t('正在建立文件连接', 'Establishing file connection'),
    'recovering' => _t('正在恢复连接', 'Recovering connection'),
    'failed' => _t('连接失败', 'Connection failed'),
    'ended' => _t('文件传输会话已结束', 'File transfer session ended'),
    _ => _t('正在连接', 'Connecting'),
  };
  String fileConnectionLoading(String state) => switch (state) {
    'waiting' => _t('等待远端确认…', 'Waiting for remote approval…'),
    'negotiating' => _t('正在建立文件连接…', 'Establishing file connection…'),
    'recovering' => _t('正在恢复文件连接…', 'Recovering file connection…'),
    _ => _t('正在连接文件传输…', 'Connecting to file transfer…'),
  };
  String get loadingFiles => _t('正在读取文件…', 'Loading files…');
  String get loadingDevices => _t('正在获取设备列表…', 'Loading devices…');
  String get loadingFavorites => _t('正在获取收藏列表…', 'Loading favorites…');
  String get loadingQuickLaunch => _t('正在获取应用列表…', 'Loading apps…');
  String get loadingSavingApps => _t('正在保存应用列表…', 'Saving apps…');
  String get loadingPortMappings => _t('正在读取映射规则…', 'Loading port mappings…');
  String get loadingQrCode => _t('正在生成二维码…', 'Generating QR code…');
  String get loadingQrLogin => _t('正在验证扫码登录…', 'Verifying QR sign-in…');
  String get loadingCheckingUpdate => _t('正在检查更新…', 'Checking for updates…');
  String get loadingPreparingUpdate => _t('正在准备更新…', 'Preparing update…');
  String get loadingSwitchingDisplay => _t('正在切换画面…', 'Switching display…');
  String get downloadsOpenFailed =>
      _t('无法打开系统文件管理器', 'Could not open the system Files app');
  String fileTaskState(String state) => switch (state) {
    'running' => _t('传输中', 'Transferring'),
    'paused' => _t('已暂停', 'Paused'),
    'completed' => _t('已完成', 'Completed'),
    'failed' => _t('失败', 'Failed'),
    'cancelled' => _t('已取消', 'Cancelled'),
    'interrupted' => _t('已中断', 'Interrupted'),
    _ => _t('等待中', 'Queued'),
  };
  String fileTransferWith(String name) => _t('与 $name 传输文件', 'Transfer files with $name');
  String get fileSearch => _t('搜索', 'Search');
  String get fileSearchHint => _t('在当前文件夹中搜索', 'Search this folder');
  String get fileNoMatches => _t('没有匹配的文件', 'No matching files');
  String get fileMore => _t('更多', 'More');
  String get fileDisks => _t('磁盘', 'Drives');
  String get fileEditPath => _t('输入路径', 'Enter a path');
  String get fileSend => _t('发送', 'Send');
  String get fileRetrieve => _t('取回', 'Get');
  String fileSendCount(int count) => count == 0 ? fileSend : _t('发送 $count 项', 'Send $count');
  String fileRetrieveCount(int count) => count == 0 ? fileRetrieve : _t('取回 $count 项', 'Get $count');
  String fileSendHint(String device, String folder) => _t('发送到 $device 的「$folder」', 'Send to “$folder” on $device');
  String fileRetrieveHint(String folder) => _t('取回到本机的「$folder」', 'Get into “$folder” on this computer');
  String get fileSelectLocalFirst => _t('先在左侧选择要发送的文件', 'Select files on the left to send them');
  String get fileSelectRemoteFirst => _t('先在右侧选择要取回的文件', 'Select files on the right to get them');
  String get fileCannotReceive => _t('这个位置不能接收文件，请先打开一个文件夹', "This location can't receive files. Open a folder first.");
  String fileDropInto(String folder) => _t('发送到「$folder」', 'Send to “$folder”');
  String fileSending(int count) => _t('正在发送 $count 项', 'Sending $count items');
  String fileReceiving(int count) => _t('正在取回 $count 项', 'Getting $count items');
  String fileTransferring(int count) => _t('正在传输 $count 项', 'Transferring $count items');
  String fileTransfersPaused(int count) => _t('$count 项已暂停', '$count paused');
  String fileTransfersDone(int count) => _t('$count 项传输完成', '$count transfers finished');
  String fileTransfersFailed(int count) => _t('$count 项传输失败', '$count transfers failed');
  String fileRemaining(int seconds) => seconds < 60
      ? _t('剩余 $seconds 秒', '${seconds}s left')
      : seconds < 3600
      ? _t('剩余 ${(seconds / 60).ceil()} 分钟', '${(seconds / 60).ceil()} min left')
      : _t('剩余 ${(seconds / 3600).toStringAsFixed(1)} 小时', '${(seconds / 3600).toStringAsFixed(1)} h left');
  String get fileResumeAll => _t('全部继续', 'Resume all');
  String get fileShowTransfers => _t('展开传输记录', 'Show transfers');
  String get fileHideTransfers => _t('收起传输记录', 'Hide transfers');
  String get fileClearDone => _t('清除已完成', 'Clear finished');
  String get fileOpenFolder => _t('打开所在文件夹', 'Show in folder');
  String get fileTransferRecords => _t('传输记录', 'Transfers');
  String fileConflictTitle(String folder, String name) => _t('「$folder」里已有 $name', '“$folder” already contains $name');
  String get fileConflictIncoming => _t('要传输的', 'Incoming');
  String get fileConflictExisting => _t('已有的', 'Existing');
  String get fileConflictFolderHint => _t('替换会把两个文件夹合并，同名文件被覆盖。', 'Replacing merges the folders and overwrites files with the same name.');
  String get fileSkip => _t('跳过', 'Skip');
  String get fileKeepBoth => _t('保留两者', 'Keep both');
  String get fileReplace => _t('替换', 'Replace');
  String fileApplyToRest(int count) => _t('其余 $count 个同名文件也这样处理', 'Do the same for the other $count conflicts');
  String get fileNothingToSend => _t('已全部跳过', 'Everything was skipped');
  String fileUploadTo(String folder) => _t('上传到「$folder」', 'Upload to “$folder”');
  String get filePickPhotos => _t('照片', 'Photos');
  String get filePickPhotosHint => _t('从相册选择照片或视频', 'Choose photos or videos');
  String get filePickFiles => _t('文件', 'Files');
  String get filePickFilesHint => _t('从「文件」中选择', 'Choose from your files');
  String fileSelectedCount(int count) => _t('已选 $count 项', '$count selected');
  String get fileDownload => _t('下载', 'Download');
  String fileDownloadStarted(int count) => _t('已开始下载 $count 项', 'Downloading $count items');
  String fileUploadStarted(int count) => _t('已开始上传 $count 项', 'Uploading $count items');
  String fileMobileProgress(bool upload, bool download, int count, int percent) => upload && download
      ? _t('传输 $count 项 · $percent%', 'Transferring $count · $percent%')
      : upload
      ? _t('上传 $count 项 · $percent%', 'Uploading $count · $percent%')
      : _t('下载 $count 项 · $percent%', 'Downloading $count · $percent%');
  String get fileInProgress => _t('进行中', 'In progress');
  String get fileFinished => _t('已完成', 'Finished');
  String get fileOpen => _t('打开', 'Open');
  String get fileShare => _t('分享', 'Share');
  String get fileSaveToAlbum => _t('存到相册', 'Save to Photos');
  String get fileSavedToAlbum => _t('已存到相册', 'Saved to Photos');
  String get downloadedFiles => _t('下载的文件', 'Downloads');
  String get downloadsLocation => _t('保存位置', 'Saved to');
  String get downloadsInFilesApp => _t('在「文件」App 中查看', 'View in Files');
  String get downloadsEmpty => _t('还没有下载的文件', 'No downloads yet');
  String get downloadsEmptyHint => _t('在电脑的文件夹里点下载按钮，文件会保存在这里', 'Tap download on a computer file and it will be saved here');
  String downloadFrom(String device) => _t('来自 $device', 'From $device');
  String get downloadMissing => _t('文件已被移动或删除', 'The file was moved or deleted');
  String downloadDeleteConfirm(String name) => _t('从手机上删除「$name」？', 'Delete “$name” from this phone?');
  String get downloadsDefaultFolder => defaultTargetPlatform == TargetPlatform.iOS
      ? _t('文件 › 我的 iPhone › Open Remote', 'Files › On My iPhone › Open Remote')
      : _t('下载/OpenRemote', 'Download/OpenRemote');
  String get downloadsUseDefault => _t('恢复默认位置', 'Use default folder');
  String get receiveFolderUnavailable => _t('该文件夹不可写，请选择其他接收位置。', 'Choose a writable download folder.');
  String get savePathPick => _t('选择文件接收位置', 'Choose the download folder');
  String get viewMode => _t('观看模式', 'View only');
  String get terminal => _t('终端', 'Terminal');
  String get portMapping => _t('端口映射', 'Port mapping');
  String get moreTools => _t('更多工具', 'More tools');
  String get reorderTools => _t('调整顺序', 'Reorder tools');
  String get toolOrderSaveFailed => _t('无法保存工具顺序', 'Could not save the tool order.');
  String get wakeDevice => _t('远程开机', 'Wake device');
  String get restartDevice => _t('重启', 'Restart');
  String get shutdownDevice => _t('关机', 'Shut down');
  String get deviceToolUnavailable => _t('此设备暂不可用', 'Unavailable for this device');
  String incomingPortMapping(String from, int port) =>
      _t('$from 请求访问本机的 TCP 端口 $port。', '$from requests access to TCP port $port on this computer.');
  String incomingPowerTool(String from, String action) =>
      _t('$from 请求在本机执行「$action」。请先保存工作。', '$from requests “$action” on this computer. Save your work first.');
  String requestPowerTool(String device, String action) =>
      _t('向 $device 发送「$action」请求，目标设备确认后执行。', 'Request “$action” on $device. The target device must approve.');
  String get waitingDeviceTool => _t('等待目标设备确认…', 'Waiting for the target device to approve…');
  String get sendingWake => _t('正在发送唤醒请求…', 'Sending the wake request…');
  String get wakePacketSent => _t('唤醒包已发出，等待设备上线', 'Wake packet sent. Waiting for the device to come online.');
  String get deviceToolSent => _t('目标设备已提交电源操作', 'The target submitted the power operation.');
  String get deviceToolFailed => _t('设备操作失败，请重试', 'Device operation failed. Try again.');
  String get targetPort => _t('目标 TCP 端口', 'Target TCP port');
  String get localPort => _t('本地端口', 'Local port');
  String get targetAddress => _t('目标地址', 'Target address');
  String get localPortAutomatic => _t('留空或填 0 自动分配', 'Blank or 0 for automatic');
  String get localPortInUse => _t('无法监听本地端口，请检查端口是否已被占用', 'Could not listen on the local port. Check whether it is in use.');
  String get portMappingRules => _t('映射规则', 'Mapping rules');
  String get portMappingEmpty => _t('暂无映射规则', 'No mapping rules');
  String get portMappingAdd => _t('添加映射规则', 'Add mapping rule');
  String get portMappingEdit => _t('编辑映射规则', 'Edit mapping rule');
  String get portMappingCopy => _t('创建副本', 'Duplicate');
  String portMappingCopyName(String name) => _t('$name（副本）', '$name (copy)');
  String get portMappingName => _t('规则名称', 'Rule name');
  String get portMappingAuto => _t('自动分配', 'Automatic');
  String get portMappingEnabled => _t('已启用', 'Enabled');
  String get portMappingDisabled => _t('已停用', 'Disabled');
  String get portMappingStarting => _t('等待确认', 'Awaiting approval');
  String get portMappingStopping => _t('正在停止', 'Stopping');
  String get portMappingFailed => _t('启用失败', 'Could not enable');
  String get portMappingEnable => _t('启用映射', 'Enable mapping');
  String get portMappingDisable => _t('停用映射', 'Disable mapping');
  String get portMappingSaveEnable => _t('保存后立即启用', 'Save and enable');
  String get portMappingEnded => _t('映射已结束，可以重新启用。', 'The mapping ended. You can enable it again.');
  String get portMappingReadFailed => _t('无法读取映射规则', 'Could not load the mapping rules.');
  String get portMappingWriteFailed => _t('无法保存映射规则', 'Could not save the mapping rules.');
  String get portMappingLifetime => _t('启用时需要目标设备确认。关闭窗口或满 30 分钟后停止，规则会保留。', 'The target device must approve each activation. Mappings stop when you close this window or after 30 minutes. Rules are saved.');
  String get more => _t('更多', 'More');
  String get quickLaunch => _t('快速启动', 'Quick launch');
  String get quickLaunchAddTitle => _t('选择要添加的快速启动应用', 'Choose apps to add');
  String get quickLaunchSearch => _t('搜索应用', 'Search apps');
  String quickLaunchAvailable(int count) => _t('共有 $count 个应用可添加', '$count apps available');
  String get quickLaunchEmpty => _t('暂无固定应用', 'No pinned apps');
  String get quickLaunchNoMatches => _t('没有匹配的应用', 'No matching apps');
  String get quickLaunchLimit => _t('最多固定 32 个应用', 'Pin up to 32 apps');
  String get quickLaunchRetry => _t('重试', 'Retry');
  String get quickLaunchMoveEarlier => _t('前移', 'Move earlier');
  String get quickLaunchMoveLater => _t('后移', 'Move later');
  String launchStatus(String name, String status) => switch (status) {
    'launched' || 'activated' => _t('已打开 $name', 'Opened $name'),
    'launched_locked' => _t('已启动 $name，解锁远端后可查看', 'Started $name. Unlock the remote computer to see it.'),
    'app_not_found' => _t('找不到 $name，应用可能已卸载', '$name could not be found. It may have been uninstalled.'),
    'view_only' => _t('会话仅允许观看，未启动 $name', 'This session is view-only. $name was not opened.'),
    'unavailable' => _t('当前会话无法启动 $name', 'This session could not open $name.'),
    'timeout' => _t('未收到 $name 的启动结果', 'No launch result received for $name.'),
    _ => _t('无法启动 $name', 'Could not open $name.'),
  };

  String get add => _t('添加', 'Add');
  String get manage => _t('管理', 'Manage');
  String get computers => _t('电脑', 'Computers');
  String get phones => _t('手机 / 平板', 'Phones & tablets');
  String get deviceInfo => _t('设备信息', 'Device info');
  String get system => _t('系统', 'System');
  String get lastSeen => _t('最近在线', 'Last seen');
  String get route => _t('线路', 'Route');
  String get notifications => _t('通知', 'Notifications');
  String get messageCenter => _t('消息中心', 'Message center');
  String get markAllRead => _t('一键已读', 'Mark all read');
  String get notificationsEmpty => _t('暂无系统通知', 'No notifications yet');
  String get notificationsSignInHint =>
      _t('登录后可接收服务器推送通知', 'Sign in to receive server notifications');
  String get openLink => _t('查看详情', 'Open link');
  String get copyLink => _t('复制链接', 'Copy link');
  String get linkCopied => _t('已复制链接', 'Link copied');
  String notificationCategory(String category) => switch (category) {
    'maintenance' => _t('维护通知', 'Maintenance'),
    'update' => _t('版本更新', 'Release update'),
    'event' => _t('活动消息', 'Event'),
    _ => _t('公告消息', 'Announcement'),
  };
  String get account => _t('账号', 'Account');
  String get windows => _t('窗口', 'Windows');
  String get menu => _t('菜单', 'Menu');
  String get back => _t('返回', 'Back');
  String get search => _t('搜索设备', 'Search devices');
  String get appearance => _t('外观', 'Appearance');
  String get themeMode => _t('外观模式', 'Theme');
  String get followSystem => _t('跟随系统', 'System');
  String get light => _t('浅色', 'Light');
  String get dark => _t('深色', 'Dark');
  String get accentColor => _t('主题色', 'Accent colour');
  String accentName(ORAccent accent) => switch (accent) {
    ORAccent.blue => _t('蓝色', 'Blue'),
    ORAccent.indigo => _t('靛蓝', 'Indigo'),
    ORAccent.purple => _t('紫色', 'Purple'),
    ORAccent.pink => _t('粉色', 'Pink'),
    ORAccent.red => _t('红色', 'Red'),
    ORAccent.orange => _t('橙色', 'Orange'),
    ORAccent.green => _t('绿色', 'Green'),
    ORAccent.teal => _t('青色', 'Teal'),
  };
  String get language => _t('语言', 'Language');
  String get general => _t('通用', 'General');
  String get launchAtLogin => _t('开机自启动', 'Launch at login');
  String get allowControl => _t('允许被远程控制', 'Allow remote control');
  String get server => _t('服务器', 'Server');
  String get signOut => _t('退出登录', 'Sign out');
  String get controlCenter => _t('控制中心', 'Control centre');
  String get sessionDisplays => _t('显示器', 'Displays');
  String get multiScreen => _t('显示布局', 'Display layout');
  String get openDisplayWindow => _t('在新窗口打开', 'Open in new window');
  String get singleScreen => _t('单屏', 'Single display');
  String get switchDesktopTabs => _t('标签切换', 'Switch tabs');
  String get splitScreens => _t('每屏一个窗口', 'One window per display');
  String get mergeScreens => _t('合并画面', 'Combined displays');
  String get combineDesktop => _t('拼成一张', 'Combine displays');
  String get splitScreenActive => _t('远程显示器已在独立窗口打开', 'Remote displays are open in separate windows');
  String get multiScreenUnavailable => _t('多屏暂不可用，请稍后重试', 'Multiple displays are temporarily unavailable');
  String get display1 => _t('显示器 1', 'Display 1');
  String get nextScreen => _t('切换下一个屏幕', 'Next screen');
  String get primaryDisplay => _t('主显示器', 'Primary display');
  String get setPrimaryDisplay => _t('设为主显示器', 'Set as primary display');
  String get primaryDisplayShort => _t('主屏', 'Primary');
  String get setPrimaryDisplayShort => _t('设为主屏', 'Make primary');
  String get primaryDisplaySessionHint =>
      _t('仅本次远控会话生效', 'Applies to this remote session');
  String virtualDisplayNumber(int n) => _t('虚拟屏 $n', 'Virtual display $n');
  String physicalDisplayNumber(int n) => _t('显示器 $n', 'Display $n');
  String get addVirtualDisplay => _t('开启虚拟屏', 'Add virtual display');
  String get closeVirtualDisplay => _t('关闭虚拟屏', 'Close virtual display');
  String virtualScale(int scale, {bool recommended = false}) => recommended
      ? _t('缩放 $scale%（推荐）', 'Scale $scale% (Recommended)')
      : _t('缩放 $scale%', 'Scale $scale%');
  String virtualScaleUnavailable(int percent) => _t(
    '此分辨率不支持 $percent% 缩放，已保留主机缩放。',
    'This resolution does not support $percent% scaling. Host scaling was kept.',
  );
  String get virtualOtherScales => _t('其他缩放', 'Other scaling');
  String get virtualCustomResolution => _t('自定义分辨率', 'Custom resolution');
  String get virtualCustomMode => _t('自定义显示模式', 'Custom display mode');
  String get virtualRefreshRate => _t('刷新率（Hz）', 'Refresh rate (Hz)');
  String get virtualWidth => _t('宽度（像素）', 'Width (px)');
  String get virtualHeight => _t('高度（像素）', 'Height (px)');
  String get virtualDisplayDriver => _t('虚拟显示器', 'Virtual display');
  String get virtualDisplayDriverHint => _t(
    '安装虚拟显示驱动后，显示器关闭或拔掉时也能远控（Windows 会确认一次驱动发布者）',
    'With the driver, sessions work while the monitor is off or unplugged (Windows asks once to trust its publisher)',
  );
  String get quality => _t('画质', 'Quality');
  String get window => _t('窗口', 'Window');
  String get openSingleWindow => _t('打开单个窗口', 'Open single window');
  String get remoteWindowList => _t('选择远端窗口', 'Select remote window');
  String get noRemoteWindows => _t('远端没有可打开的软件窗口', 'No open application windows on the remote device');
  String get windowRemoteUnsupported => _t('被控端版本暂不支持按窗口远控', 'Remote host does not support single-window control');
  String get windowOpenAction => _t('打开', 'Open');
  String get windowCloseAction => _t('关闭', 'Close');
  String get windowMinimized => _t('已最小化', 'Minimized');
  String get refreshWindows => _t('刷新列表', 'Refresh');
  String openWindowsCount(int open, int max) => _t('已打开 $open / $max 个独立窗口', '$open / $max windows open');
  String windowClosedNotice(String name) => _t('$name 窗口已关闭', '$name window closed');
  String get returnToFullscreen => _t('回整屏', 'Back to desktop');
  String get returnToFullscreenAction => _t('切回整屏画面', 'Return to desktop');
  String get mainPausedTitle => _t('独立窗口模式 · 整屏画面已暂停', 'Window mode · Desktop paused');
  String get mainPausedHint => _t('带宽和编码资源优先分配给独立窗口，关闭最后一个窗口后自动恢复整屏', 'Bandwidth & encoder prioritized for open windows; desktop resumes when last window closes');
  String get windowSecureDesktopNotice => _t('远端处于锁屏或 UAC 安全桌面，请切回整屏操作', 'Remote is on lock screen or UAC secure desktop; switch back to desktop');
  String get windowMinimizedTapHint => _t('远端窗口已最小化，点击恢复', 'Remote window is minimized; tap to restore');
  String get sound => _t('声音', 'Sound');
  String get volume => _t('音量', 'Volume');
  String get security => _t('安全', 'Security');
  String get peripherals => _t('外设', 'Peripherals');
  String get tools => _t('工具', 'Tools');
  String get fullScreen => _t('进入全屏幕', 'Enter full screen');
  String get exitFullScreen => _t('退出全屏幕', 'Exit full screen');
  String get exitRemote => _t('退出远控', 'End session');
  String get auto => _t('自动', 'Auto');
  String get original => _t('原画 30M', 'Original 30M');
  String get ultra => _t('超清 14M', 'Ultra 14M');
  String get high => _t('高清 8M', 'HD 8M');
  String get custom => _t('自定义', 'Custom');
  String fps(int n) => _t('$n 帧', '$n fps');
  String get trueColor => _t('真彩', 'True colour');
  String get normalColor => _t('常规色彩', 'Standard colour');
  String get relay => _t('使用安全中转连接', 'Use secure relay');
  String get smoothPlayback => _t('流畅优先', 'Smooth playback');
  String get smoothPlaybackHint => _t('按顺序显示每一帧，画面更顺，延迟可能多几毫秒。关闭则延迟优先。',
      'Shows every frame in order: smoother, a few ms more latency. Off favours latency.');
  String get buttons => _t('按钮', 'Buttons');
  String get primary => _t('主要按钮', 'Primary');
  String get secondary => _t('次要按钮', 'Secondary');
  String get ghost => _t('文字按钮', 'Ghost');
  String get danger => _t('危险操作', 'Danger');
  String get badges => _t('状态与标识', 'Status & badges');
  String get controls => _t('表单控件', 'Controls');
  String get lists => _t('列表', 'Lists');
  String get menus => _t('菜单', 'Menus');
  String get empty => _t('空状态', 'Empty state');
  String get noServer => _t('请先设置服务器', 'Set up a server first');
  String get placeholder => _t('https://example.com', 'https://example.com');
  String get assistTitle => _t('远程协助', 'Remote assist');
  String get connect => _t('连接', 'Connect');
  String get copy => _t('复制', 'Copy');

  // Account & app chrome
  String get login => _t('登录', 'Sign in');
  String get loginNow => _t('立即登录', 'Sign in');
  String get scanHint => _t(
    '用手机相机或手机端开源远控扫一扫',
    'Scan with your phone camera or the Open Remote app',
  );
  String get qrExpired => _t('二维码已过期，点击刷新', 'Expired — tap to refresh');
  String get password => _t('密码', 'Password');
  String get phone => _t('手机号', 'Phone number');
  String get verifyCode => _t('验证码', 'Code');
  String get getCode => _t('获取验证码', 'Get code');
  String get register => _t('注册账号', 'Create account');
  String get forgot => _t('忘记密码', 'Forgot password');
  String get agree =>
      _t('我已阅读并同意《用户协议》和《隐私政策》', 'I agree to the Terms and Privacy Policy');
  String get serverAddr => _t('服务器', 'Server');
  String get assistLoginTitle =>
      _t('登录后使用远程协助', 'Sign in to use remote assist');
  String get assistLoginHint => _t(
    '登录后可以生成协助码让别人协助你，或输入对方的协助码去协助对方。',
    'Sign in to share a code so others can help you, or enter a partner\'s code to help them.',
  );
  String get landingTitle => _t('随时连接你的设备', 'Reach your devices anywhere');
  String get landingHint => _t(
    '登录后即可访问你的电脑和手机，办公、游戏、文件传输都可以。',
    'Sign in to reach your computers and phones for work, play and files.',
  );
  String get guest => _t('未登录', 'Not signed in');
  String get guestHint => _t('登录后同步设备列表', 'Sign in to sync your devices');
  String get accountId => _t('账号 ID', 'Account ID');
  String get devicesUsed => _t('已绑定设备', 'Linked devices');
  String get lock => _t('安全锁定', 'Lock app');
  String get help => _t('帮助与反馈', 'Help & feedback');
  String get helpIntro => _t(
    '到 GitHub 告诉我们，提交需要登录 GitHub。内容会公开，请不要写账号、设备码和 IP 地址。',
    'Tell us on GitHub (sign-in required). Posts are public, so leave out accounts, device codes and IP addresses.',
  );
  String get helpKnownIssues => _t('查看已有问题', 'Browse existing issues');
  String get helpKnownIssuesHint =>
      _t('先搜一下，可能已经有解决办法', 'Search first; there may already be a fix');
  String get helpReportBug => _t('报告问题', 'Report a problem');
  String get helpReportBugHint =>
      _t('会自动填好版本号和系统', 'Your app version and platform are filled in');
  String get helpSuggest => _t('功能建议', 'Suggest a feature');
  String get helpSuggestHint => _t('说说你想怎么用', 'Tell us how you would use it');
  String get helpAsk => _t('使用提问', 'Ask a question');
  String get helpAskHint => _t('不知道怎么设置或使用', 'Get help with setup or usage');
  String get licenses => _t('开源许可与署名', 'Licenses and credits');
  String get fontNotice => kIsWeb
      ? _t('本软件使用 Noto Sans SC 字体', 'Uses Noto Sans SC fonts')
      : _t('本软件使用 HarmonyOS Sans 字体', 'Uses HarmonyOS Sans fonts');
  String get about => _t('关于', 'About');
  String get updateWithdrawn =>
      _t('当前版本已撤回，请升级。', 'This version was withdrawn. Please update.');
  String updateMinimum(String version) => _t(
    '请升级到 $version 或更高版本后继续使用。',
    'Update to $version or later to continue.',
  );
  String get checkUpdate => _t('检查更新', 'Check for updates');
  String get updateChecking => _t('正在检查版本…', 'Checking for updates…');
  String get updateCurrent => _t('当前没有可用更新。', 'No updates are available.');
  String get updateUnavailable => _t('暂时无法访问更新源。', 'The update source is unavailable.');
  String get updateDownload => _t('下载更新', 'Download update');
  String get updateContinue => _t('继续安装', 'Continue installation');
  String get updatePreparing =>
      _t('正在验证并准备安装…', 'Verifying and preparing the update…');
  String get updateReady => _t(
    '更新已准备好。重启时会安装新版，当前连接会断开。',
    'The update is ready. Restarting installs it and ends current connections.',
  );
  String get updateInstalling => _t('正在安装更新…', 'Installing the update…');
  String get updatePermission => _t(
    '允许开源远控安装应用后，返回并点击「继续安装」。',
    'Allow OpenRemote to install apps, then return and select Continue installation.',
  );
  String get updateConfirmation => _t(
    '请在系统安装界面确认。安装完成后点击「打开」。',
    'Confirm in the system installer, then select Open.',
  );
  String get updateLinuxAuthCanceled => _t(
    '已取消系统授权。已打开安装包所在文件夹，可手动安装，或点击下方按钮重试。',
    'Authorization was canceled. Opened the package folder for manual installation, or try again below.',
  );
  String updateLinuxAuthCanceledManual(String path) => _t(
    '已取消系统授权。请手动安装已下载的安装包（$path），或点击下方按钮重试。',
    'Authorization was canceled. Install the downloaded package manually ($path), or try again below.',
  );
  String get updateLinuxPkexecMissing => _t(
    '系统未安装图形授权工具（pkexec）。已打开安装包所在文件夹，请手动安装下载好的 .deb 包。',
    'Graphical elevation (pkexec) is not installed. Opened the package folder so you can install the .deb manually.',
  );
  String updateLinuxPkexecMissingManual(String path) => _t(
    '系统未安装图形授权工具（pkexec）。请手动安装已下载的 .deb 包：$path',
    'Graphical elevation (pkexec) is not installed. Install the downloaded .deb manually: $path',
  );
  String get openDownloadFolder => _t('打开安装包位置', 'Open package folder');
  String get openReleasePage => _t('前往发布页', 'Open release page');
  String get updateDownloadFailed =>
      _t('下载或校验失败，请重试。', 'The download could not be verified. Try again.');
  String get updateInstallFailed =>
      _t('安装更新失败，请重试。', 'The update could not be installed. Try again.');
  String get updateAdministrator => _t(
    '请使用新版 Windows 安装程序升级或修复系统助手。',
    'Run the latest Windows installer to upgrade or repair the system helper.',
  );
  String get updateNormalUser => _t(
    '请以普通用户身份打开应用后更新。需要时，Windows 会请求管理员授权。',
    'Open the app as a normal user. Windows will request approval if needed.',
  );
  String get updateIncompatible => _t(
    '安装包与当前应用标识或版本不兼容。',
    'The package is incompatible with this app identity or version.',
  );
  String get platformUpdate => _t('此平台由原安装渠道提供更新。', 'Updates come from your installation source.');
  String get newBadge => 'NEW';
  String get updateTitle => _t('有新版本发布！', 'A new version is available');
  String updateVersion(String v) => _t('建议更新到新版本 $v', 'Update to $v');
  String updateAvailableVersion(String v) =>
      _t('发现新版本 $v', 'New version $v available');
  String get viewOnGitHub => _t('前往 GitHub 查看', 'View on GitHub');
  String get updateNotes => _t(
    '· 新增手机端被控能力\n· 优化弱网下的画面流畅度\n· 控制中心支持自定义快捷键\n· 修复若干已知问题',
    '· Phones can now be controlled\n· Smoother video on weak networks\n· Custom shortcuts in control centre\n· Bug fixes',
  );
  String get later => _t('稍后再说', 'Later');
  String get updateNow => _t('立即更新', 'Update now');
  String get downloading => _t('正在下载更新…', 'Downloading…');
  String get aboutVersion => _t('版本', 'Version');
  String get remoteUpdateUnavailable => _t('暂时无法向被控端发送更新请求。', 'The update request could not be sent to the host.');
  String get remoteUpdateRequested => _t(
    '正在启动被控端更新…',
    'Starting the host update…',
  );
  String localUpdateRestart(int seconds) => _t(
    '更新已准备好，开源远控将在 $seconds 秒后重启。',
    'The update is ready. OpenRemote will restart in $seconds seconds.',
  );
  String remoteUpdateDownloading(int? percent) {
    final progress = percent == null ? '…' : ' $percent%';
    return _t('被控端正在准备更新$progress', 'The host is preparing the update$progress');
  }
  String remoteUpdateRestart(int seconds) => _t(
    '被控端将在 $seconds 秒后重启更新。',
    'The host will restart to update in $seconds seconds.',
  );
  String remoteUpdateWaiting(int seconds) => seconds > 0
      ? _t('被控端正在更新，预计还需 $seconds 秒。', 'The host is updating. About $seconds seconds remaining.')
      : _t('等待被控端上线，更新完成后自动重连。', 'Waiting for the host to return. Reconnecting automatically after the update.');
  String remoteUpdateFailure(String? code) => switch (code) {
    'denied' => _t('被控端拒绝了更新请求。', 'The host declined the update.'),
    'unavailable' => _t('被控端暂时找不到符合要求的安装包。', 'No compatible update package is available for the host.'),
    'timeout' => _t('等待被控端更新超时，请检查设备状态。', 'The host update timed out. Check the device status.'),
    'canceled' => _t('被控端更新已取消。', 'The host canceled the update.'),
    _ => _t('被控端更新失败，可以重试。', 'The host update failed. Try again.'),
  };
  String controllerTooOld(String? minimum) => _t(
    '主控端版本过低，请在主窗口更新至 $minimum 或更新版本。',
    'The controller is too old. Update it to $minimum or later from its main window.',
  );
  String hostTooOld(String? version, String? minimum) => _t(
    '被控端版本过低\n当前 $version，需要 $minimum 或更高版本',
    'Host version $version is too old.\nUpdate it to $minimum or later.',
  );
  String serverProtocolMismatch(String? version) {
    final suffix = version == null ? '' : ' $version';
    return _t('服务端$suffix 的协议与当前客户端不兼容，请联系服务器管理员。',
        'Server$suffix uses an incompatible protocol. Contact its administrator.');
  }
  String hostProtocolMismatch(String? version) {
    final suffix = version == null ? '' : ' $version';
    return _t('被控端$suffix 的协议不兼容，请更新被控端。',
        'The host$suffix uses an incompatible protocol. Update the host.');
  }
  String get serverVersion => _t('服务端版本', 'Server version');
  String get terms => _t('用户协议', 'Terms');
  String get privacy => _t('隐私政策', 'Privacy');
  String get openSource => _t('开源许可', 'Open-source licences');
  String get website => _t('官网', 'Website');
  // Settings window
  String get security2 => _t('安全', 'Security');
  String get shortcuts => _t('快捷键', 'Shortcuts');
  String reducedVideo(int height, int fps) =>
      _t('网络较慢，已降至 ${height}p $fps 帧', 'Slow network · ${height}p at $fps fps');
  String reducedFrameRate(int fps) => _t('网络较慢，已降至 $fps 帧', 'Slow network · $fps fps');
  String get tryAutomaticResolution =>
      _t('改用自动分辨率可能更流畅', 'Automatic resolution may be smoother');

  String get network => _t('网络', 'Network');
  String get closeWindow => _t('关闭主窗口时', 'When closing the window');
  String get minimizeToTray => _t('最小化到托盘', 'Minimise to tray');
  String get closeToTrayHint => _t(
    '关闭后在后台运行，本机保持在线，现有会话继续。',
    'The app keeps running in the background and this computer stays online.',
  );
  String get closeToTrayHintLinux => _t(
    '关闭后在后台运行，本机保持在线。桌面没有托盘时会直接退出。',
    'The app keeps running in the background. Without a system tray it quits.',
  );
  String get closeQuitsHint => _t(
    '退出后本机下线，正在进行的会话会断开。',
    'This computer goes offline and active sessions end.',
  );
  String get trayHintTitle => _t('开源远控还在运行', 'Open Remote is still running');
  String get trayHintBody => _t(
    '点托盘图标可重新打开。要完全退出，请右键图标选择“退出”。',
    'Click the tray icon to reopen it. To quit, right-click the icon and choose Quit.',
  );
  String get macHideWindow => _t('隐藏到菜单栏', 'Hide to menu bar');
  String get macQuitWindow => _t('退出应用', 'Quit Open Remote');
  String get macHideWindowHint => _t(
    '主窗口隐藏后，本机保持在线，现有会话继续。',
    'This Mac stays online and active sessions continue.',
  );
  String get macQuitWindowHint => _t(
    '退出后本机下线，正在进行的会话会断开。',
    'This Mac goes offline and active sessions end.',
  );
  String get macLoginHint =>
      _t('登录 macOS 后打开开源远控。', 'Open Remote starts after you sign in to macOS.');
  String get macLoginApproval => _t(
    '请在系统设置的「登录项」中允许开源远控。',
    'Allow Open Remote in Login Items in System Settings.',
  );
  String get macLoginUnsupported => _t('需要 macOS 13 或更新版本。', 'Requires macOS 13 or later.');
  String get macLoginUnavailable => _t('系统无法找到开源远控登录项。', 'macOS could not find the Open Remote login item.');
  String get macKeepAwake => _t('让这台 Mac 保持唤醒', 'Keep this Mac awake');
  String get macKeepAwakeHint => _t(
    '空闲时保持本机可远程访问，屏幕仍可按系统设置熄灭。',
    'Keep this Mac reachable while idle. The display can still turn off.',
  );
  String get macPauseAWDL => _t('远控时暂停隔空投送', 'Pause AirDrop during remote sessions');
  String get macPauseAWDLHint => _t(
    '缓解 Wi-Fi 远控的周期性卡顿。使用随航时会跳过暂停。',
    'Reduces periodic stutter during remote sessions over Wi-Fi. Pausing is skipped while Sidecar is in use.',
  );
  String get macAWDLAuthorization => _t(
    '需要输入一次管理员密码以设置助手。',
    'Enter an administrator password once to set up the helper.',
  );
  String get macAWDLEffects => _t(
    '暂停期间，这台 Mac 无法使用隔空投送、隔空播放到本机、随航、通用控制、连续互通相机和 iPhone 镜像。远控结束后会恢复。',
    'While paused, AirDrop, AirPlay to this Mac, Sidecar, Universal Control, Continuity Camera and iPhone Mirroring are unavailable. They resume after remote sessions end.',
  );
  String get macAWDLNeedsSetup => _t('需要设置助手', 'Helper setup required');
  String get macAWDLSetup => _t('设置助手', 'Set up helper');
  String get macAWDLLocalRisk => _t(
    '本机的隔空投送可能导致 Wi-Fi 远控卡顿。要在远控时暂停隔空投送吗？',
    'AirDrop on this Mac may cause stutter over Wi-Fi. Pause AirDrop during remote sessions?',
  );
  String get macAWDLNotNow => _t('暂不', 'Not now');
  String get macAWDLFirstHint => _t(
    '选择“暂不”或取消授权后，首次发起远控时会再提醒一次。',
    'If you choose “Not now” or cancel authorization, we’ll ask once more when you start your first remote session.',
  );
  String get macAWDLGuideHint => _t(
    '选择“暂不”或取消授权后，不会再自动提示。你可以随时在“设置 → 通用”中开启。',
    'If you choose “Not now” or cancel authorization, you won’t be asked again. You can enable this later in Settings → General.',
  );
  String get macEnableAWDL => _t('开启', 'Enable');
  String get macRemoveAWDLHelper => _t('移除助手', 'Remove helper');
  String get macRemoveAWDLHint => _t(
    '移除后将无法暂停隔空投送。需要管理员密码。',
    'Removing this helper disables pausing AirDrop and requires an administrator password.',
  );
  String awdlRisk({required bool local}) => local
      ? _t('本机的隔空投送可能导致远控卡顿', 'AirDrop on this Mac may cause stutter')
      : _t('对方的隔空投送可能导致远控卡顿', 'AirDrop on the other Mac may cause stutter');
  String awdlFix({required bool local}) => local
      ? _t(
          '可在「设置 → 通用」开启远控时暂停',
          'Pause it during sessions in Settings → General',
        )
      : _t(
          '可在对方「设置 → 通用」开启远控时暂停',
          'Pause it during sessions in its Settings → General',
        );
  String get macWakePluggedIn => _t('仅接电时', 'Only on power adapter');
  String get macWakeAlways => _t('应用运行时', 'While Open Remote is running');
  String get macLoadingSettings => _t('正在读取 Mac 设置…', 'Reading Mac settings…');
  String get macSettingsFailed => _t('无法完成 Mac 设置操作', 'Could not complete the Mac settings operation');
  String get macRetrySettings => _t('重试', 'Retry');
  String get savePath => _t('文件接收位置', 'Download folder');
  String get change => _t('更改', 'Change');
  String get accessPassword => _t('固定访问密码', 'Fixed access password');
  String get privacyScreen =>
      _t('被控时启用防窥模式', 'Privacy screen while controlled');
  String get lockOnEnd => _t('远控结束后自动锁屏', 'Lock when session ends');
  String get sendCad => _t('发送 Ctrl+Alt+Del', 'Send Ctrl+Alt+Del');
  String get proxy => _t('代理', 'Proxy');
  String get noProxy => _t('不使用代理', 'No proxy');
  String get systemProxy => _t('跟随系统代理', 'System proxy');
  String get customProxy => _t('自定义 HTTP 代理', 'Custom HTTP proxy');
  String get proxyAddress => _t('代理地址', 'Proxy address');
  String get proxyAddressHint => _t('例如 127.0.0.1:7890', 'e.g. 127.0.0.1:7890');
  String get proxyInvalid => _t('请输入有效的 host:port 代理地址', 'Enter a valid host:port proxy address');
  String get saveFailed => _t('保存设置失败，请重试', 'Could not save settings, try again');
  String get preferRelay => _t('优先使用中转线路', 'Prefer relay');
  String get done => _t('完成', 'Done');
  // Devices
  String get addOtherDevices => _t('添加你的其他设备', 'Add your other devices');
  String get addOtherHint => _t(
    '在其他设备上安装开源远控并登录同一账号，即可远程访问。',
    'Install Open Remote on another device and sign in with the same account.',
  );
  String get learnHow => _t('了解如何添加', 'Learn how');
  String get deviceName => _t('名称', 'Name');
  String get cpu => _t('处理器', 'Processor');
  String get memory => _t('内存', 'Memory');
  String get osVersion => _t('系统版本', 'OS version');
  String get gpu => _t('显卡', 'Graphics');
  String get deviceId => _t('设备 ID', 'Device ID');
  String get rename => _t('重命名', 'Rename');
  String get renameDevice => _t('重命名设备', 'Rename device');
  String get deviceNameHint => _t(
    '1–48 个字符，仅修改此账号下显示的名称。',
    '1–48 characters. Changes the name shown on this account.',
  );
  String get deleteDeviceConfirm => _t('删除设备？', 'Delete device?');
  String get deleteDeviceHint => _t(
    '设备会从此账号移除，它上面的登录随即失效，正在进行的连接也会断开。之后在该设备上重新登录，会再次绑定到此账号。',
    'The device is removed from this account and signed out there; any connection through it ends. Signing in on it again binds it again.',
  );
  String get delete => _t('删除', 'Delete');
  String get operationFailed =>
      _t('操作失败，请重试', 'Something went wrong, try again');
  String get connectingStatus => _t('连接中', 'Connecting');
  String get disconnectedStatus => _t('未连接', 'Disconnected');
  String get waitingForReconnect => _t('已断开，等待重连', 'Disconnected, waiting for reconnection');
  String get reconnectingSession => _t('正在重新连接…', 'Reconnecting…');
  String get reconnectingTip =>
      _t('网络恢复后会自动继续', 'Continues when the network is back');
  String connectingTo(String device) => _t('正在连接 $device…', 'Connecting to $device…');
  String get waitingApproval =>
      _t('等待对方接受', 'Waiting for the other side to accept');
  String get remoteFailed => _t('连接失败', 'Connection failed');
  String get remoteEnded => _t('远程连接已结束', 'The remote session has ended');
  String get close => _t('关闭', 'Close');
  // Incoming requests
  String incomingControl(String name) =>
      _t('“$name”请求远程控制本机', '"$name" wants to control this computer');
  String incomingView(String name) =>
      _t('“$name”请求查看本机屏幕', '"$name" wants to view this screen');
  String get incomingHint => _t(
    '接受后，对方可以看到你的屏幕；远程控制时还能操作键盘和鼠标。',
    'Once accepted they see your screen, and with control they can use your keyboard and mouse.',
  );
  String get accept => _t('接受', 'Accept');
  String get acceptViewOnly => _t('仅允许查看', 'View only');
  String get deny => _t('拒绝', 'Decline');
  String get unknownDevice => _t('本账号的设备', 'A device on your account');
  String get needScreenPermission => _t(
    '需要“屏幕录制”权限才能被远程查看。可在 设置 › 安全 › 被控权限 中点“去授权”，开启后重新打开应用。',
    'Screen Recording permission is needed. Allow Open Remote in System Settings › Privacy & Security, then reopen the app.',
  );
  String get needInputPermission => _t(
    '没有“辅助功能”权限，对方只能查看。可在 设置 › 安全 › 被控权限 中点“去授权”。',
    'Without Accessibility permission they can only view. Allow Open Remote in System Settings › Privacy & Security › Accessibility.',
  );
  String get needFullDiskPermission => _t(
    '没有“完全磁盘访问权限”，远程访问桌面、下载或文档目录时可能被系统授权弹窗阻塞。可在 设置 › 安全 › 被控权限 中点“去授权”。',
    'Without Full Disk Access, macOS prompts can block remote access to Desktop, Downloads or Documents. Allow Open Remote in System Settings › Privacy & Security › Full Disk Access.',
  );
  String get permissionTitle => _t('需要系统权限', 'Permission needed');
  String get startupPermissionsTitle => _t('开启被控权限', 'Enable host permissions');
  String hostSetupBody({required bool windows}) => windows
      ? _t(
          '看屏幕和操作普通桌面现在就能用。下面几项按需安装，也可以以后在 设置 › 安全 里装。安装时 Windows 会请你确认。',
          'Viewing and controlling the regular desktop already works. Install what you need below, now or later in Settings › Security. Windows asks you to approve each one.',
        )
      : _t(
          '其他设备要远控这台 Mac，需要开启屏幕录制和辅助功能。其余几项按需开启，也可以以后在设置里处理。',
          'Other devices need Screen Recording and Accessibility to control this Mac. The rest are optional and stay available in Settings.',
        );
  String missingPermissionsBanner(List<String> names) => _t(
    '未开启被控权限（${names.join('、')}），远控或文件访问可能受限',
    'Missing host permissions (${names.join(', ')}); remote control or file access may be blocked',
  );
  String get enablePermissions => _t('去开启', 'Enable');
  String get hostPermissions => _t('被控权限', 'Permissions for being controlled');
  String get repair => _t('修复', 'Repair');
  String get helperReady => _t('已就绪', 'Ready');
  String get secureDesktop => _t('锁屏和系统弹窗', 'Lock screen and system prompts');
  String get secureDesktopHint => _t(
    '安装系统助手后，远控时也能看到并操作锁屏、登录界面和 UAC 弹窗',
    'With the system helper, sessions can see and control the lock screen, sign-in screen and UAC prompts',
  );
  String get install => _t('安装', 'Install');
  String get servicePathChanged => _t(
    '服务指向另一目录。更新后将使用当前目录的程序。',
    'The service uses another folder. Updating switches it to this copy.',
  );

  String hostInstallError(({String code, int? number}) issue) {
    final detail = switch (issue.code) {
      'vdd_conflict' => _t(
        '其他软件已安装 MttVDD，禁用后仍会冲突。原驱动未改动。',
        'Another app owns MttVDD, even if disabled. Its driver was left unchanged.',
      ),
      'cancelled' => _t('已取消 Windows 安装确认。', 'Windows installation prompt cancelled.'),
      'access_denied' => _t('Windows 拒绝访问，请检查权限。', 'Access denied. Check permissions.'),
      'helper_missing' => _t('缺少 open-remote.exe，请完整解压。', 'Missing open-remote.exe. Extract the full package.'),
      'files_missing' => _t('找不到安装文件，请检查解压目录。', 'Installation file missing. Check the extracted folder.'),
      'timeout' => _t('等待超时，安装可能仍在进行。', 'Timed out. Installation may still be running.'),
      'status_failed' => _t('无法获取安装结果。', 'Could not read installer status.'),
      'launch_failed' => _t('Windows 无法启动安装程序。', 'Windows could not start the installer.'),
      'install_failed' => _t('安装程序返回错误。', 'Installer returned an error.'),
      _ => installFailed,
    };
    return issue.number == null ? detail : '$detail (${issue.number})';
  }

  String get installFailed =>
      _t('未安装（已取消或失败）', 'Not installed (cancelled or failed)');
  String get screenRecording => _t('屏幕录制', 'Screen Recording');
  String get screenRecordingHint =>
      _t('允许本账号的其他设备看到这台电脑的屏幕', 'Lets your other devices see this screen');
  String get accessibility => _t('辅助功能', 'Accessibility');
  String get accessibilityHint =>
      _t('允许对方操作这台电脑的键盘和鼠标', 'Lets them use this keyboard and mouse');
  String get fullDiskAccess => _t('完全磁盘访问权限', 'Full Disk Access');
  String get fullDiskAccessHint => _t(
    '允许远程文件传输直接访问桌面、下载与文档目录，避免被系统弹窗阻塞',
    'Lets remote file transfer access Desktop, Downloads and Documents without system prompts',
  );
  String get permissionGranted => _t('已授权', 'Allowed');
  String get grantPermission => _t('去授权', 'Allow');
  String get reopenToApplyHint =>
      _t('已开启，重新打开开源远控后生效', 'Allowed; takes effect when Open Remote reopens');
  String get reopen => _t('重新打开', 'Reopen');
  String get ok => _t('好', 'OK');
  String get serverUnset => _t('未配置', 'Not set');
  String get serverNotSet =>
      _t('未设置，请先填写服务器地址', 'Not set, enter your server address');
  String get serverLabel => _t('服务器', 'Server');
  String get removeDevice => _t('移除设备', 'Remove device');
  // Controlled side
  String get beingControlled => _t('本机被控中', 'Being controlled');
  String get sharingScreen => _t('正在共享屏幕', 'Sharing screen');
  String get viewingOnlyHint => _t(
    '对方只能观看，无法操作此设备',
    'The viewer cannot control this device',
  );
  String controlledByAccount(int n) => _t(
    '当前有 $n 台本账号设备正在控制此电脑',
    '$n of your devices controlling this computer',
  );
  String controlledByPc(int n) =>
      _t('当前有 $n 台设备正在控制此电脑', '$n device(s) controlling this computer');
  String controlledBy(int n) =>
      _t('当前有 $n 台设备正在控制此设备', '$n device(s) controlling this device');
  String get remoteControl => _t('远程控制', 'Remote control');
  String get viewing => _t('观看', 'Viewing');
  String get disconnect => _t('断开', 'Disconnect');
  String get syncClipboard => _t('同步剪贴板', 'Sync clipboard');
  String get clipboardUnavailable => _t('剪贴板同步失败，请检查内容格式或连接', 'Clipboard sync failed. Check the content format or connection.');
  String get controlledPhoneHint => _t(
    '对方可以看到你的屏幕。返回桌面不会结束远控。',
    'They can see your screen. Leaving the app does not end the session.',
  );
  // Session popovers
  String get latency => _t('网络延迟', 'Latency');
  String get decodeAndTexture => _t('解码 / 新纹理', 'Decode / texture');
  String get frameRate => _t('帧率', 'Frame rate');
  String get bandwidth => _t('带宽', 'Bandwidth');
  String get loss => _t('丢包', 'Loss');
  String get channel => _t('加速通道', 'Channel');
  String get lanDirect => _t('UDP 局域网直连', 'UDP LAN direct');
  String get encoder => _t('编码器', 'Encoder');
  String get capture => _t('采集方式', 'Capture');
  String get decoder => _t('本机解码', 'Decoder');
  String get frameLatency => _t('帧延迟', 'Frame latency');
  String get frameLatencySender => _t('发送', 'send ');
  String get frameLatencyReceive => _t('接收处理', 'receive ');
  String compactFrameLatency(String time) => _t('$time 帧延迟', '$time frm.');
  String get securityState => _t('安全状态', 'Security');
  String get protected => _t('受保护', 'Protected');
  String get privacyMode => _t('防窥模式', 'Privacy screen');
  String get muteRemote => _t('被控静音', 'Mute remote');
  String get autoLock => _t('自动锁屏', 'Auto lock');
  String get keyboard => _t('键盘', 'Keyboard');
  String get mouseMode => _t('鼠标模式', 'Mouse mode');
  String get touchMode => _t('触控模式', 'Touch mode');
  String get mouseCursor => _t('鼠标', 'Mouse');
  String get gestures => _t('手势', 'Gestures');
  // Demo
  String get demo => _t('演示状态', 'Demo state');
  String get demoHint =>
      _t('仅用于预览界面的不同状态。', 'Switches screens between states for preview.');
  String get demoLoggedIn => _t('已登录', 'Signed in');
  String get demoControlled => _t('本机被控中', 'Being controlled');
  String get demoUpdate => _t('有新版本', 'Update available');

  // Control centre (detailed)
  String get resolution => _t('分辨率', 'Resolution');
  String get p2pDirect => _t('P2P 直连', 'P2P direct');
  String get relayRoute => _t('安全中转', 'Secure relay');
  String get relayShort => _t('中继', 'Relay');
  String get measuring => _t('测量中…', 'Measuring…');
  String get showNetwork => _t('显示网络状态', 'Show network status');
  String get autoUnlock => _t('自动解锁被控端', 'Auto-unlock remote');
  String get autoUnlockHint => _t('用保存在本机的凭据解锁被控端。', 'Use the credential saved on this device.');
  String get unlockSetupHint => _t(
    '测试时，如果被控端在桌面，会先锁屏。测试通过后才在这台设备上保存凭据。',
    'The test locks the remote computer if it is at the desktop. It saves the credential on this device after a successful unlock.',
  );
  String unlockAuthentication(String name) => _t('验证后解锁 $name', 'Verify to unlock $name');
  String get unlockVerifyLocal => _t('解锁前验证本机身份', 'Verify on this device before unlocking');
  String get unlockWindowsPin => 'Windows Hello PIN';
  String get unlockPassword => _t('系统登录密码', 'System sign-in password');
  String get unlockTest => _t('测试解锁', 'Test unlock');
  String get unlockNow => _t('立即解锁', 'Unlock now');
  String get unlockRetest => _t('修改并重新测试', 'Change and test again');
  String get unlockDelete => _t('关闭并删除凭据', 'Turn off and delete credential');
  String get unlockNeedsSecureServer => _t('自动解锁需要 HTTPS 信令连接。', 'Auto-unlock requires an HTTPS signaling connection.');
  String get unlockWorking => _t('正在处理…', 'Working…');
  String get unlockUnavailable => _t('被控端的自动解锁当前不可用。', 'Remote auto-unlock is currently unavailable.');
  String get unlockComplete => _t('被控端已解锁。', 'The remote computer is unlocked.');
  String get unlockSaved => _t('测试通过，已将凭据保存到本机。', 'Test passed. The credential is saved on this device.');
  String get unlockRemoved => _t('已删除本机凭据。', 'The local credential was deleted.');
  String get unlockManualBeforeTest => _t('请先手动解锁被控端，再开始测试。', 'Unlock the remote computer manually before running the test.');
  String get unlockAlready => _t('被控端已经解锁。', 'The remote computer is already unlocked.');
  String get unlockChanged => _t('会话或被控端登录用户有变，请重新测试。', 'The session or remote user changed. Run the test again.');
  String get unlockManual => _t('无法识别当前登录界面，请手动解锁。', 'The sign-in screen could not be verified. Unlock it manually.');
  String get unlockWindowsSignInHint => _t(
    '无法确认 Windows 登录框。如果仍显示时钟，关闭此窗口，在远控画面按空格显示登录框，再回来测试。',
    'The Windows sign-in field could not be verified. If the lock screen still shows the clock, close this dialog, press Space on the remote screen, and try again.',
  );
  String get unlockTimedOut => _t('未收到系统解锁确认，请手动解锁并重新测试。', 'The system did not confirm unlock. Unlock it manually and test again.');
  String get unlockStoreFailed => _t('本机无法读取或保存凭据。', 'Unable to read or save the credential on this device.');
  String get unlockVerificationIncomplete => _t('本机身份验证未完成。', 'Verification on this device was not completed.');
  String get twoFactor => _t('双重验证', 'Two-step verification');
  String get twoFactorHint => _t(
    '读取本机保存的解锁凭据前，先验证指纹或面容。',
    'Verify your fingerprint or face before accessing the saved unlock credential.',
  );
  String get unlockVerificationNeedsSetup => _t(
    '请先设置并测试自动解锁。',
    'Set up and test auto-unlock first.',
  );
  String get unlockBiometricsUnavailable => _t(
    '本机生物识别当前不可用。',
    'Biometric authentication is unavailable on this device.',
  );
  String get lockAfter => _t('远程结束后，被控端自动锁屏', 'Lock remote when session ends');
  String get muteRunning => _t('被控端静音运行', 'Keep remote muted');
  String get muteRunningHint => _t(
    '被控端已静音。关闭后恢复被控端声音设置。',
    'Remote is muted; turning off restores its sound.',
  );
  String get restoreSound =>
      _t('远程结束后，恢复被控端声音设置', 'Restore remote sound when session ends');
  String get privacyModeMenu => _t('被控端防窥模式', 'Remote privacy screen');
  String get off => _t('不启用', 'Off');
  String get blackScreen => _t('黑屏', 'Black screen');
  String get blurScreen => _t('模糊', 'Blur');
  String get sendShortcuts =>
      _t('发送系统快捷键到被控端', 'Send system shortcuts to remote');
  String get sendShortcutsHint => _t(
    '对方画面获得键盘焦点时，系统快捷键和 Caps Lock 会传给被控端。可在「配置快捷键」中设置例外。',
    'System shortcuts and Caps Lock go to the remote while its picture has keyboard focus. Set exceptions in "Configure shortcuts".',
  );
  String get configShortcuts => _t('配置快捷键', 'Configure shortcuts');
  String get mouse => _t('鼠标', 'Mouse');
  String get microphone => _t('麦克风', 'Microphone');
  String get addMicrophoneToToolbar => _t('添加到工具栏', 'Add to toolbar');
  String get openMic => _t('开启麦克风', 'Turn on microphone');
  String get closeMic => _t('关闭麦克风', 'Turn off microphone');
  String get cancelMic => _t('取消开启麦克风', 'Cancel microphone setup');
  String get micInput => _t('输入设备', 'Input device');
  String get micDefaultInput => _t('系统默认', 'System default');
  String get micControlOnly => _t('麦克风仅在控制模式下可用', 'Microphone forwarding requires control mode.');
  String get micUnsupported => _t('当前会话不支持远程麦克风', 'Microphone forwarding is unavailable in this session.');
  String get micLinuxUnsupported => _t(
    'Linux 被控端暂不支持远程麦克风',
    'Microphone forwarding is not yet supported on Linux hosts.',
  );
  String micInstallOnHost({required bool windows, bool linux = false}) => linux
      ? micLinuxUnsupported
      : windows
      ? _t('请在被控 Windows 上确认安装 VB-CABLE', 'Confirm the VB-CABLE installation on the remote Windows PC.')
      : _t('请在被控 Mac 上确认安装虚拟麦克风', 'Confirm the virtual microphone installation on the remote Mac.');
  String get micInstallButton => _t('在被控端安装', 'Install on remote device');
  String get micVirtualInput => _t('远程麦克风', 'Remote microphone');
  String get micSetupHint => _t(
    '开启远程麦克风时，默认输入自动切到 BlackHole 2ch，接收主控端的麦克风声音。',
    'When the remote microphone is on, this Mac uses BlackHole 2ch as its default input for audio from the controller.',
  );
  String get micWindowsSetupHint => _t(
    '安装 VB-CABLE，让这台电脑接收主控端的麦克风声音。',
    'Install VB-CABLE to receive microphone audio from the controller.',
  );
  String micConfirmLocalInstall({required bool windows}) => windows
      ? _t('请在 VB-CABLE 安装程序中确认安装。', 'Confirm the installation in VB-CABLE Setup.')
      : _t('请在 macOS 安装器中确认安装。', 'Confirm the installation in macOS Installer.');
  String microphoneError(String? code) => switch (code) {
    'no-virtual-device' => _t(
      '被控 Mac 需先安装 BlackHole 2ch 虚拟麦克风',
      'Install BlackHole 2ch on the remote Mac to receive this device’s microphone audio.',
    ),
    'virtual-device-failed' => _t(
      '被控 Mac 无法打开 BlackHole 2ch。若有应用正在请求麦克风权限，请先在被控 Mac 上处理弹窗，再重试。',
      'The remote Mac could not open BlackHole 2ch. Check for pending microphone permission dialogs on that Mac, then try again.',
    ),
    'windows-virtual-device-missing' => _t(
      '被控 Windows 需先安装并启用 VB-CABLE',
      'Install and enable VB-CABLE on the remote Windows PC to receive this device’s microphone audio.',
    ),
    'windows-virtual-device-default-output' => _t(
      '请将被控 Windows 的默认播放和通信输出改为扬声器或耳机，再开启麦克风。',
      'Set the remote PC’s default playback and communications outputs to speakers or headphones, then turn on the microphone again.',
    ),
    'windows-virtual-device-failed' => _t(
      '被控 Windows 无法使用 VB-CABLE，请检查 CABLE Input 和 CABLE Output 是否已启用。',
      'The remote Windows PC could not use VB-CABLE. Check that CABLE Input and CABLE Output are enabled.',
    ),
    'virtual-device-install-failed' => _t('虚拟麦克风安装未完成，请重试。', 'Virtual microphone setup did not complete. Try again.'),
    'virtual-device-install-cancelled' => _t('虚拟麦克风安装未完成，可以再次开启麦克风重试。', 'Virtual microphone setup was not completed. Turn the microphone on again to retry.'),
    'virtual-device-restart-required' => _t('被控 Mac 已安装虚拟麦克风。重启后请重新连接并开启麦克风。', 'The virtual microphone is installed. Restart the remote Mac, reconnect, then turn the microphone on.'),
    'windows-virtual-device-restart-required' => _t(
      'Windows 尚未检测到 VB-CABLE。如果已完成安装，请重启后再试。',
      'Windows has not detected VB-CABLE yet. If you completed setup, restart Windows and try again.',
    ),
    'microphone-permission-denied' => _t(
      '请在本机系统设置中允许开源远控用麦克风',
      'Allow Open Remote to use the microphone in System Settings → Privacy & Security → Microphone.',
    ),
    'microphone-capture-failed' => _t('无法使用主控端的麦克风', 'The local microphone could not be used.'),
    'microphone-input-unavailable' => _t('所选麦克风已不可用，请重新选择输入设备。', 'The selected microphone is unavailable. Choose another input device.'),
    'linux-microphone-unsupported' => micLinuxUnsupported,
    'unsupported' => _t('当前被控端暂不支持远程麦克风。', 'The remote host does not support microphone forwarding yet.'),
    _ => _t('远程麦克风连接失败', 'Could not connect the remote microphone.'),
  };

  String platformName(ORDevicePlatform platform) => switch (platform) {
    ORDevicePlatform.macos => 'macOS',
    ORDevicePlatform.windows => 'Windows',
    ORDevicePlatform.linux => 'Linux',
    ORDevicePlatform.android => 'Android',
    ORDevicePlatform.ios => 'iOS',
    ORDevicePlatform.web => _t('网页端', 'Web'),
    ORDevicePlatform.cloud => _t('云端', 'Cloud'),
  };

  String platformLabel(String platform) => switch (platform) {
    'macos' => 'macOS',
    'windows' => 'Windows',
    'linux' => 'Linux',
    'android' => 'Android',
    'ios' => 'iOS',
    'web' => _t('网页端', 'Web'),
    _ => platform.isEmpty ? _t('未知系统', 'Unknown OS') : platform,
  };
  String get remoteMouse => _t('使用被控端鼠标', 'Use remote cursor');
  String get cursorOnController => _t('主控端绘制', 'Draw on controller');
  String get cursorOnHost => _t('被控端显示', 'Show on host');
  String get cursorStyleSynced => _t('已同步被控端光标样式', 'Host cursor style synced');
  String get remoteMouseHint =>
      _t('有更好的兼容性，但鼠标显示受网络延迟影响。', 'More compatible, but affected by latency.');
  String get localMouse => _t('使用主控端鼠标', 'Use local cursor');
  String get localMouseHint =>
      _t('有更好的跟手性，部分软件或游戏不兼容。', 'More responsive; some apps are incompatible.');
  String get enableViewMode => _t('启用观看模式', 'Enable view-only');
  String get showToolbar => _t('显示工具栏', 'Show toolbar');
  String get hideToolbar => _t('收起', 'Hide');
  String get fitWindow => _t('适应窗口', 'Fit to window');
  String get originalSize => _t('原始大小', 'Actual size');
  String get needsAttention => _t('需关注', 'Attention');
  String get unprotected =>
      _t('被控端屏幕未防护，旁人可见', 'Remote screen visible to people nearby');
  String get mutedState => _t('已静音', 'Muted');
  String get notMuted => _t('未静音', 'Not muted');
  String get autoLockOn => _t('已开启', 'On');
  String get autoLockOff => _t('未开启', 'Off');
  String get remoteVolume => _t('被控端音量', 'Remote volume');
  String get unsupportedOnRemote => _t('被控端不支持', 'Not supported by the remote');
  String codecUnsupported(String codec) =>
      _t('被控端不支持 $codec 编码', 'The remote cannot encode $codec');
  String get privacyBlocksInput =>
      _t('被控端黑屏，本地键鼠失效', 'Remote screen hidden, its keyboard and mouse locked');
  // Device menu & assist
  String get deleteDevice => _t('删除设备', 'Delete device');
  String get restartUpdate => _t('重启更新', 'Restart to update');
  String get thisDeviceCard => _t('本设备', 'This device');
  String get allowAssist => _t('允许他人远程协助', 'Allow remote assistance');
  String get thisDeviceId => _t('本设备 ID', 'Device ID');
  String get verifyMethod => _t('验证方式：', 'Verification: ');
  String get tempCodeOnly => _t('仅使用临时验证码', 'Temporary code only');
  String get refreshAfter => _t('每次远控结束刷新', 'Refreshes after each session');
  String get refreshingDirectory => _t('刷新中', 'Refreshing');
  String get refresh => _t('刷新', 'Refresh');
  String get copyShare => _t('复制并分享', 'Copy & share');
  String get startControl => _t('开始远控', 'Start remote control');
  String get enterAssistId => _t('输入设备码', 'Enter device ID');
  String get recentAssist => _t('最近连接', 'Recent connections');
  String get clearHistory => _t('清空', 'Clear');
  String get noRecentAssist => _t('暂无连接记录', 'No recent connections');
  String get invalidAssistId => _t('请输入 9 位数字设备 ID', 'Enter a 9-digit device ID');
  String get partnerTitle => _t('远控伙伴设备', 'Control a partner device');
  String get partnerHint => _t(
    '通过其他设备的【设备 ID】及【设备验证码】启动远程控制',
    'Use the partner\'s device ID and code to start',
  );
  String get partnerId => _t('伙伴的设备 ID', 'Partner device ID');
  String get enterDeviceId => _t('请输入设备 ID', 'Enter device ID');

  // Controlled window / controlling state / wireless display
  String get accountDevices => _t('本账号设备', 'Devices on this account');
  String get connectionTime => _t('连接时长', 'Connected');
  String get disconnectRemote => _t('断开远控', 'Disconnect');
  String get disconnectAllRemote => _t('断开所有远控', 'Disconnect all');
  String get collapse => _t('收起', 'Collapse');
  String get controlledStatus => _t('被控中', 'Being controlled');
  String get controllingTitle => _t('被控中', 'Connected');
  String get controllingMsg => _t('本机正在控制此电脑', 'This device is controlling it');
  String get connectedLabel => _t('已建立远程连接', 'Remote connection established');
  String get takeOverTitle => _t('接管当前设备', 'Take over this device');
  String get takeOverHint => _t(
    '当前设备正在被控中，接管设备后可进行远控。',
    'This device is being controlled. Take it over to control it.',
  );
  String get takeOver => _t('接管设备', 'Take over');
  String get disconnectConfirm => _t('断开远控', 'Disconnect');
  String disconnectConfirmHint(String name) => _t(
    '将断开与“$name”的远程会话，正在进行的操作会立即结束。',
    'The remote session with "$name" ends now.',
  );
  String get showRemoteWindow => _t('显示远控窗口', 'Show remote window');
  String get wireless => _t('无线副屏', 'Wireless display');
  String get wirelessHint => _t(
    '在手机或平板上打开开源远控并登录同一账号，然后从这里连接。',
    'Launch Open Remote on a phone or tablet signed in to the same account, then connect from here.',
  );
  String get secondDisplayEmpty => _t('没有可连接的手机或平板', 'No phones or tablets available');
  String get secondDisplayConnecting => _t('正在连接…', 'Connecting…');
  String secondDisplayDeviceSettings(String name) => _t('$name 的副屏设置', 'Display settings for $name');
  String get secondDisplayConnected => _t('已连接', 'Connected');
  String get secondDisplayDisconnecting => _t('正在断开…', 'Disconnecting…');
  String get secondDisplaySettingsUnavailable => _t('无法打开系统显示设置。', 'Could not open system display settings.');
  String get secondDisplayDisconnect => _t('断开副屏', 'Disconnect display');
  String get secondDisplayOrientation => _t('方向', 'Orientation');
  String get secondDisplayLandscape => _t('横向', 'Landscape');
  String get secondDisplayPortrait => _t('纵向', 'Portrait');
  String get secondDisplayHigh => _t('清晰', 'Sharp');
  String get secondDisplayBalanced => _t('均衡', 'Balanced');
  String get secondDisplayFailed => _t('无线副屏连接失败。', 'Could not connect the wireless display.');
  String get secondDisplayTimeout => _t('无线副屏连接超时。', 'The wireless display connection timed out.');
  String get secondDisplayScreenPermission => _t('请在系统设置中允许开源远控录制屏幕。', 'Allow screen recording for Open Remote in System Settings.');
  String get secondDisplayInputPermission => _t('请在系统设置中允许开源远控使用辅助功能，以接收触摸。', 'Allow Accessibility access for Open Remote in System Settings to receive touch input.');
  String get secondDisplayDriver => _t('请先在开源远控设置中安装虚拟显示器驱动。', 'Install the virtual display driver in Open Remote settings first.');
  String get secondDisplayCreateFailed => _t('无法创建这个分辨率的扩展屏。', 'Could not create an extended display at this resolution.');
  String get secondDisplayCleanupFailed => _t('无线副屏未完全释放，请在系统显示设置中检查。', 'The wireless display could not be removed. Check your system display settings.');
  String get secondDisplayLost => _t('扩展屏已移除，连接已结束。', 'The extended display was removed and the session ended.');
  String secondDisplayJoining(String name) => _t('正在连接 $name 的副屏…', 'Connecting to $name…');
  String get connectable => _t('可连接设备', 'Available');
  String get otherDevices => _t('其他设备', 'Other devices');
  String get layoutDirection => _t('布局方向', 'Arrangement');
  String get demoControlling => _t('正在远控其他设备', 'Controlling another device');
  String get mainboard => _t('主板', 'Mainboard');
  String get nic => _t('网卡', 'Network adapter');
  String get totalMemory => _t('总内存', 'Memory');
  String get deviceSpecUnavailable => _t('不可用', 'Unavailable');

  // Phone controlling a computer.
  String get showAllWindows => _t('全部窗口', 'All windows');
  String get showDesktop => _t('显示桌面', 'Show desktop');
  String get operations => _t('操作', 'Controls');
  String get securityNeedsAttention =>
      _t('隐私安全状态需关注', 'Privacy & security need attention');
  String get securityOk => _t('隐私安全保护已开启', 'Privacy & security protected');
  String get rotateScreen => _t('旋转屏幕', 'Rotate');
  String get viewOnly => _t('仅观看', 'View only');
  String get screenshot => _t('截屏', 'Screenshot');
  String get vkTitle => _t('虚拟键位', 'Virtual keys');
  String vkOrientation({required bool portrait}) =>
      portrait ? _t('竖屏', 'Portrait') : _t('横屏', 'Landscape');
  String get vkHiddenState => _t('已隐藏', 'Hidden');
  String get vkGuide => _t(
    '画面上的浮动按键来自左上角的键位方案：点它切换方案，长按进入编辑。',
    'The floating keys come from the layout named at the top left. Tap it to switch, or hold it to edit.',
  );
  String get vkShow => _t('显示虚拟键位', 'Show virtual keys');
  String get vkOpacity => _t('透明度', 'Opacity');
  String get vkSwitch => _t('切换方案', 'Switch layout');
  String get vkEditCurrent => _t('编辑当前', 'Edit');
  String get vkAllLayouts => _t('全部方案', 'All layouts');
  String get vkLibrary => _t('键位方案', 'Key layouts');
  String get vkImport => _t('导入', 'Import');
  String get vkNew => _t('新建', 'New');
  String get vkInUse => _t('使用中', 'In use');
  String get vkBuiltInTag => _t('内置', 'Built-in');
  String get vkMineTag => _t('我的', 'Yours');
  String vkLayoutAction(String action) => switch (action) {
    'use' => _t('使用', 'Use'),
    'edit' => _t('编辑', 'Edit'),
    'duplicate' => _t('创建副本', 'Duplicate'),
    'rename' => _t('重命名', 'Rename'),
    'share' => _t('复制分享文本', 'Copy to share'),
    _ => _t('删除', 'Delete'),
  };
  String get vkLayoutName => _t('方案名称', 'Layout name');
  String get vkImportFailed =>
      _t('剪贴板里没有可导入的键位方案', 'The clipboard has no key layout to import');
  String get vkShared =>
      _t('已复制，对方在「导入」里粘贴即可', 'Copied. Paste it with Import on another device.');
  String get vkDeleteTitle => _t('删除方案？', 'Delete layout?');
  String get vkStandard => _t('默认', 'Standard');
  String get vkWasd => _t('WASD 游戏', 'WASD game');
  String get vkArrows => _t('方向键', 'Arrow keys');
  String get vkEmpty => _t('空白', 'Empty');
  String vkCopyName(String name) => _t('$name 副本', '$name copy');
  String get vkNewName => _t('新方案', 'New layout');
  String get vkUnsaved => _t('未保存', 'Unsaved');
  String get vkUndo => _t('撤销', 'Undo');
  String get vkRedo => _t('重做', 'Redo');
  String get vkTry => _t('试用', 'Try');
  String get vkTrying => _t('试用中，按键会发送到远端', 'Trying: keys reach the remote');
  String get vkBackToEdit => _t('返回编辑', 'Back to editing');
  String get vkDiscardTitle => _t('放弃未保存的修改？', 'Discard unsaved changes?');
  String get vkDiscard => _t('放弃', 'Discard');
  String get vkKeepEditing => _t('继续编辑', 'Keep editing');
  String get vkAdd => _t('添加控件', 'Add control');
  String get vkAddHint => _t('点一下，控件会出现在画面中间。', 'Tap one to place it in the middle.');
  String get vkTooMany => _t('控件数量已达上限', 'This layout is full');
  String vkTypeName(VKType type) => switch (type) {
    VKType.key => _t('单键', 'Key'),
    VKType.combo => _t('组合键', 'Combination'),
    VKType.mouse => _t('鼠标键', 'Mouse button'),
    VKType.mousePair => _t('鼠标左右键', 'Left and right buttons'),
    VKType.wheel => _t('滚轮', 'Scroll'),
    VKType.dpad => _t('方向轮盘', 'Direction stick'),
    VKType.cursor => _t('光标球', 'Pointer ball'),
    VKType.handle => _t('工具栏把手', 'Toolbar handle'),
  };
  String vkMouseShort(int button) => switch (button) {
    0 => _t('左', 'L'),
    1 => _t('中', 'M'),
    _ => _t('右', 'R'),
  };
  String vkMouseName(int button) => switch (button) {
    0 => _t('鼠标左键', 'Left button'),
    1 => _t('鼠标中键', 'Middle button'),
    _ => _t('鼠标右键', 'Right button'),
  };
  String get vkBinding => _t('绑定', 'Binding');
  String get vkChange => _t('更换', 'Change');
  String get vkTrigger => _t('触发方式', 'Trigger');
  String vkTriggerName(VKTrigger trigger) => switch (trigger) {
    VKTrigger.hold => _t('按住', 'Hold'),
    VKTrigger.tap => _t('点按', 'Tap'),
    VKTrigger.toggle => _t('切换', 'Toggle'),
  };
  String get vkDpadKeys => _t('方向按键', 'Keys');
  String get vkArrowKeys => _t('方向键', 'Arrows');
  String get vkSize => _t('大小', 'Size');
  String get vkLabel => _t('显示文字', 'Label');
  String get vkLabelHint => _t('留空则显示按键名', 'Leave empty for the key name');
  String get vkHandleHint => _t(
    '工具栏隐藏时，从这里叫出工具栏。只能上下拖动，不能删除。',
    'Brings back the hidden toolbar. It moves up and down and cannot be deleted.',
  );
  String get vkPickKey => _t('选择按键', 'Choose a key');
  String get vkPickCombo => _t('选择 2–4 个键', 'Choose 2–4 keys');
  String get vkClear => _t('清空', 'Clear');
  String get vkMainKeys => _t('主键盘', 'Main');
  String get vkNavKeys => _t('功能与导航', 'Navigation');
  String get vkNumpad => _t('小键盘', 'Numpad');
  String get vkMouseKeys => _t('鼠标', 'Mouse');
  String get screenTouch => _t('屏幕触控', 'Touch screen');
  String get mousePointer => _t('鼠标指针', 'Mouse pointer');
  String get picture => _t('画面', 'Picture');
  String get perfInfo => _t('显示性能信息', 'Show performance info');
  String get smooth => _t('流畅', 'Smooth');
  String get standard => _t('标准', 'Standard');
  String get hd => _t('高清', 'HD');
  String get scrollWheel => _t('滚轮', 'Scroll');
  String get sessionLockOnExit => _t('结束远控后自动锁屏', 'Lock remote on exit');
  String get sessionRestoreSoundOnExit => _t('结束远控后恢复声音', 'Restore sound on exit');
  String get sessionSecurityDisconnected =>
      _t('远控连接已断开。', 'The remote session is disconnected.');
  String get sessionSecurityViewPermission => _t(
    '被控端只授权了观看。请用「远程控制」重新连接。',
    'The remote device granted view-only access. Reconnect using Remote control.',
  );
  String get switchingToControl => _t('正在切换到操控…', 'Switching to control…');
  String waitingControlApproval(String name) =>
      _t('等待 $name 同意操控…', 'Waiting for $name to allow control…');
  String get switchToControlViewOnly => _t(
    '对方仅允许观看，未授权操控',
    'The remote device only allows view-only access',
  );
  String get switchToControlDenied => _t(
    '对方拒绝了操控请求或确认超时',
    'The remote device denied control or timed out',
  );
  String get sessionSecurityViewMode => _t(
    '请关闭「仅观看」后再修改安全设置。',
    'Turn off View only to change security settings.',
  );
  String get sessionSecurityWaitingForControl =>
      _t('正在等待控制授权…', 'Waiting for control permission…');
  String get sessionSecurityWaitingForCapabilities => _t(
    '正在等待被控端报告安全功能…',
    'Waiting for security capabilities from the remote device…',
  );
  String get viewOnlyHint =>
      _t('仅观看中，触控不会发送到对方', 'View only: input is not sent');

  String get currentDisplay => _t('当前显示器', 'Current display');
  String get currentResolution => _t('当前分辨率', 'Current resolution');
  String get desktopResolution => _t('桌面分辨率', 'Desktop resolution');
  String get displayRefreshRate => _t('刷新率', 'Refresh rate');
  String get retry => _t('重试', 'Retry');
  String displayRefreshAdjusted(String from, String to) => _t(
    '此分辨率不支持 $from，刷新率已自动调整为 $to',
    'This resolution doesn’t support $from. Refresh rate adjusted to $to.',
  );
  String get systemScaling => _t('系统缩放', 'System scaling');
  String get streamResolution => _t('分辨率', 'Resolution');
  String automaticResolution(String size) => _t('自动（当前 $size）', 'Auto (current $size)');
  String currentStreamResolution(String setting, String size) =>
      _t('$setting（当前 $size）', '$setting (current $size)');
  String logicalDisplaySize(String size) => _t('看起来像 $size', 'Looks like $size');
  String automaticBitrate(int bitsPerSecond) {
    final mbps = bitsPerSecond % 1000000 == 0
        ? (bitsPerSecond ~/ 1000000).toString()
        : (bitsPerSecond / 1000000).toString();
    return _t('自动（目标上限 $mbps Mbps）', 'Auto (target cap $mbps Mbps)');
  }
  String get virtualByRatio => _t('按比例', 'By ratio');
  String get virtualByDevice => _t('按机型', 'By device');
  String get virtualLocalRatio => _t('本机比例', 'This device');
  String get virtualRecommendedTag => _t('推荐', 'Recommended');
  String get virtualPhonePortrait => _t('手机竖屏', 'Phone portrait');
  String get virtualPhoneLandscape => _t('手机横屏', 'Phone landscape');
  String get virtualCustomRatio => _t('自定义比例', 'Custom ratio');
  String get virtualCustomRatioPlaceholder => _t('输入比例，如 9:20', 'Ratio, e.g. 9:20');
  String get virtualCustomRatioInvalid => _t(
    '请输入如 9:20 或 21:9 的有效比例（1:4 至 4:1）',
    'Enter a valid ratio such as 9:20 or 21:9 (1:4 to 4:1)',
  );
  String get virtualAllDevices => _t('全部', 'All');
  String get virtualPhones => _t('手机', 'Phones');
  String get virtualTablets => _t('平板', 'Tablets');
  String get virtualPortrait => _t('竖屏', 'Portrait');
  String get virtualLandscape => _t('横屏', 'Landscape');
  String get virtualSearchDevice =>
      _t('搜索品牌或型号（iPhone、iPad、Mate…）', 'Search brand or model (iPhone, iPad…)');
  String get virtualNoDeviceMatch => _t('没有匹配的机型', 'No matching models');
  String virtualDetectedDevice(String name) => _t('已识别本机：$name', 'Detected: $name');
  String get virtualScaleTitle => _t('缩放', 'Scale');
  String get virtualScaleMacDetail => _t(
    '1× 原始像素，2× 视网膜缩放，文字更清晰',
    '1× native pixels, 2× Retina scaling for sharper text',
  );
  String get virtualScaleWindowsDetail => _t(
    '仅显示系统支持的缩放档位，断开后恢复原设置',
    'Shows only system-supported scales; restores on disconnect',
  );
  String get virtualSharpestTag => _t('最清晰', 'Sharpest');
  String get virtualClaritySharpest => _t('最清晰 · 1:1 点对点', 'Sharpest · 1:1 pixels');
  String virtualClaritySoft(int percent) =>
      _t('清晰度 $percent% · 文字更大', '$percent% clarity · larger text');
  String get virtualClarityBeyond => _t('高分辨率 · 显示更多内容', 'Extra space · downscaled');
  String virtualPreviewLogical(String logical, String scale) =>
      _t('逻辑 $logical · $scale', 'Logical $logical · $scale');
  String get virtualPreviewHint => _t(
    '拖动滑块仅预览，点「应用」后切换且不断开会话',
    'Slide to preview; tap Apply to switch without disconnecting',
  );
  String get virtualResolutionTier => _t('分辨率档位', 'Resolution tier');
  String get virtualCreateAction => _t('创建虚拟屏', 'Create display');
  String get virtualApplyAction => _t('应用', 'Apply');
  String get virtualCreateReloadAction => _t('创建（可能短暂断开）', 'Create (brief disconnect)');
  String get virtualApplyReloadAction => _t('应用（可能短暂断开）', 'Apply (brief disconnect)');
  String get virtualWindowsReloadWarning => _t(
    '该自定义尺寸未预置，在 Windows 上应用需重载虚拟屏，画面会短暂断开后恢复。',
    'This custom size is not preloaded; applying it on Windows reloads the virtual display and briefly disconnects the stream.',
  );
  String get virtualConfigureTitle => _t('虚拟屏比例与分辨率', 'Virtual display setup');
  String get virtualAdjustDisplay => _t('按比例 / 机型调整…', 'Ratio & device setup…');
  String get virtualPhysicalPreviewHint => _t(
    '拖动滑块仅预览，点「应用」后生效',
    'Slide to preview, then tap Apply',
  );
  String get bitrate => _t('码率', 'Bitrate');
  String bitrateLimit(int mbps) => _t('自定义上限 $mbps Mbps', 'Custom limit $mbps Mbps');
  String get customBitrateLimit => _t('自定义上限', 'Custom limit');
  String get colorMode => _t('色彩模式', 'Colour mode');
  String get physicalDisplays => _t('被控显示器', 'Remote displays');
  String get readingRemoteDisplays =>
      _t('正在读取显示器…', 'Reading remote displays…');
  String get remoteDisplaysUnavailable =>
      _t('无法读取显示器', 'Remote displays unavailable');
  String get remoteDisplayReconnect => _t('重新连接', 'Reconnect');
  String get virtualDisplayScale => _t('虚拟屏缩放', 'Virtual display scaling');
  String get avoidObstructions => _t('避开屏幕遮挡', 'Avoid screen cutouts');
  String get videoCodec => _t('编码方式', 'Video codec');
  String get hardwareEncoderTag => _t('硬编', 'HW');
  String get videoColorError => _t('当前链路无法启用所选色彩模式', 'This connection could not use the selected colour mode');
  String get androidTrueColorUnavailable => _t(
    '这台设备不支持 H.265 4:4:4 硬解',
    'This Android device did not pass the H.265 4:4:4 hardware decoding check',
  );
  String get trueColorUnavailable => _t(
    '当前连接不支持 H.265 4:4:4',
    'This connection could not negotiate H.265 4:4:4 hardware encoding and decoding',
  );
  String get macHostTrueColorUnavailable => _t(
    '被控 Mac 未提供 H.265 4:4:4 硬编，真彩不可用',
    'The host Mac does not provide H.265 4:4:4 hardware encoding',
  );
  String get turnOffHdrForTrueColor => _t(
    '关闭 HDR 后可选择真彩',
    'Turn off HDR to select True colour',
  );
  String get videoColorSwitchTimeout => _t(
    '等待新色彩画面超时',
    'Timed out waiting for video in the selected colour mode',
  );
  String get videoColorSendError => _t(
    '未能发送色彩切换请求，请重试',
    'Could not send the colour mode request. Try again.',
  );
  String get videoColorOutputError => _t(
    '主控端无法继续显示该色彩模式',
    'This device could not continue displaying that colour mode',
  );
  String get hdrUnavailable => _t(
    '当前连接无法启用 HDR',
    'HDR is unavailable for this connection',
  );
  String get videoColorSwitching => _t('正在切换色彩模式…', 'Switching colour mode…');
  String get videoColorBusy => _t(
    '画质或显示正在调整，请稍后重试',
    'A video or display change is in progress. Try again shortly.',
  );
  String get videoCodecError => _t('无法切换编码方式', 'Could not change the video codec');
  String get videoQualityTimeout => _t('被控端未确认画质调整，请稍后重试', 'The remote device did not confirm the video change. Try again.');
  String get customBitrate => _t('自定义码率', 'Custom bitrate');
  String get systemActions => _t('系统操作', 'System actions');
  String get lockDesktop => _t('立即锁定桌面', 'Lock desktop now');
  String get toolbarVisibility => _t('工具栏显示', 'Toolbar visibility');
  String get toolbarAlways => _t('始终显示', 'Always show');
  String get localDownloads => _t('本机已下载文件', 'Local downloads');
  String get switchScreen => _t('切换屏幕', 'Switch screen');
  String get toolbarExternal => _t('连接外接键盘或鼠标时隐藏', 'Hide with external keyboard or mouse');
  String get mouseCaptureHint => _t('鼠标已锁定 · Ctrl+Alt+Enter 释放', 'Mouse locked · Ctrl+Alt+Enter to release');
  String get toolbarWhileMapping =>
      _t('显示虚拟键位时隐藏', 'Hide while virtual keys show');
  String get toolbarHidden => _t('隐藏', 'Hidden');
  String get pictureInPicture => _t('小窗模式', 'Picture-in-picture');
  String get advancedSession => _t('高级选项', 'Advanced options');
  String get controlsGuide => _t('操控指南', 'Controls guide');
  String get touchControlsHelp => _t(
    '单指轻点是左键，按住可拖动。双指点击是右键，平移滚动，捏合缩放。',
    'Tap to click or hold and drag. With two fingers, tap to right-click, swipe to scroll, or pinch to zoom.',
  );
  String get pointerControlsHelp => _t(
    '单指滑动移光标，长按可拖动。双指点击是右键，平移滚动，捏合缩放。',
    'Slide one finger to move the pointer or hold and drag. With two fingers, tap to right-click, swipe to scroll, or pinch to zoom.',
  );
  String get networkStatus => _t('网络状态', 'Network status');
  String get useAutomaticRoute => _t('改用自动线路重连', 'Reconnect on an automatic route');
  String get routeHostUnavailable => _t(
    '被控端远控服务暂未就绪，请重试。',
    'The remote-control service is still unavailable. Try reconnecting.',
  );
  String get relayReconnect => _t('切换线路会重新连接本次会话。', 'Changing the route reconnects this session.');
  String get forwardHardware => _t('转发外接键盘和鼠标', 'Forward hardware keyboard and mouse');
  String get noneConnected => _t('未连接', 'None connected');
  String get operationUnavailable => _t('当前会话不支持此操作', 'Unavailable in this session');
  String get noRemoteFrame => _t('还没有可以截取的远控画面', 'No remote frame is ready to capture');
  String get downloadFiles => _t('下载到手机', 'Download to phone');
  String get fitRemotePicture => _t('重置画面缩放', 'Reset picture zoom');

  // Sign-in (phone + code) and the "我的" page.
  String get and => _t('和', ' and ');
  String get qrLogin => _t('扫码登录', 'Scan to sign in');
  String resendIn(int n) => _t('${n}s 后重新获取', 'Resend in ${n}s');
  String get myAccount => _t('我的账户', 'My account');
  String get phoneAccountSecurity => _t('账户与安全', 'Account & security');
  String get changePassword => _t('修改密码', 'Change password');
  String get resetSignOutHint => _t('修改密码后，所有设备都需要重新登录。', 'Changing your password signs you out on all devices.');
  String get tapToLogin => _t('点击登录', 'Sign in');
  String get loginToSync => _t('登录后同步你的设备', 'Sign in to sync your devices');
  String get scanQr => _t('扫一扫', 'Scan');
  String get helpFeedback => _t('帮助与反馈', 'Help & feedback');

  // Phone device list / detail.
  String get controllableDevices => _t('可控设备', 'Devices');
  String get onlineDevices => _t('在线设备', 'Online');
  String get offlineDevices => _t('离线设备', 'Offline');
  String get deviceDetails => _t('设备详情', 'Device details');
  String get openDeviceHome => _t('进入设备主页', 'Open device home');

  // Self-hosted account sign-in.
  String get accountPasswordLogin => _t('邮箱密码登录', 'Sign in with email');
  String get enterEmail => _t('请输入邮箱', 'Email address');
  String get emailCode => _t('邮箱验证码（6 位）', 'Email code (6 digits)');
  String get newPassword => _t('设置密码（6–18 位）', 'Password (6–18 characters)');
  String get confirmPassword => _t('再次输入密码', 'Confirm password');
  String get passwordMismatch => _t('两次输入的密码不一致', "Passwords don't match");
  String get invalidEmail => _t('请输入有效的邮箱地址', 'Enter a valid email address');
  String get invalidEmailCode =>
      _t('请输入 6 位邮箱验证码', 'Enter the 6-digit email code');
  String get captchaTitle => _t('图形验证', 'Verification');
  String get captchaHint => _t(
    '请输入下图中的字符以获取邮箱验证码',
    'Enter the characters below to get an email code',
  );
  String get captchaPlaceholder => _t('请输入图形验证码', 'Enter captcha');
  String get captchaRefresh => _t('换一张', 'Refresh');
  String get captchaSend => _t('发送验证码', 'Send code');
  String get captchaInvalid =>
      _t('图形验证码错误或已过期', 'Incorrect or expired captcha');
  String emailCodeSentTo(String email) =>
      _t('验证码已发送至 $email', 'Code sent to $email');
  String get passwordResetTitle => _t('找回密码', 'Recover your password');
  String get passwordResetNewPassword =>
      _t('新密码（6–18 位）', 'New password (6–18 characters)');
  String get passwordResetSubmit => _t('重置密码', 'Reset password');
  String get passwordResetBack => _t('返回登录', 'Back to sign-in');
  String get passwordResetDone =>
      _t('密码已重置，请用新密码登录', 'Password reset. Sign in with your new password.');
  String passwordResetCodeRequested(String email) => _t(
    '如果 $email 已注册，该邮箱将收到验证码',
    'If $email is registered, it will receive a code.',
  );
  String get passwordResetUnsupported =>
      _t('当前服务器不支持密码重置', 'This server does not support password reset.');
  String get passwordResetFailed =>
      _t('密码重置失败，请重试', 'Could not reset the password. Try again.');
  String get noAccount => _t('还没有账号？', 'New here? ');
  String get haveAccount => _t('已有账号？', 'Have an account? ');
  String get goLogin => _t('去登录', 'Sign in');
  String get goRegister => _t('注册', 'Sign up');
  String get createAccount => _t('注册账号', 'Create account');
  String get changeServer => _t('更改', 'Change');
  String get serverAddress => _t('服务器地址', 'Server address');
  String get serverHint => _t(
    '填写开源远控服务器地址。公网地址使用 HTTPS，局域网地址可用 HTTP。',
    'Enter your Open Remote server address. Use HTTPS for public servers. Local servers may use HTTP.',
  );
  String get configureServer => _t('配置服务器', 'Configure server');
  String get reconfigureServer => _t('重新配置服务器', 'Reconfigure server');
  String get useDefaultServer => _t('使用默认地址', 'Use default address');
  String get checkServer => _t('检测', 'Test');
  String get checkingServer => _t('检测中…', 'Testing…');
  String get serverReachable => _t('开源远控服务器可用', 'Open Remote server is reachable');
  String get serverUnexpectedResponse => _t(
    '服务器响应异常，请核对开源远控地址。',
    'Unexpected server response. Check your Open Remote address.',
  );
  String get removeServerHint => _t(
    '清空并保存会移除服务器并退出账号，已配对的设备会保留。',
    'Saving an empty address removes the server and signs you out. Paired devices stay on this device.',
  );
  String get serverChangeSignsOut => _t(
    '更换服务器后需要重新登录。',
    'You’ll need to sign in again after switching servers.',
  );
  String get save => _t('保存', 'Save');
  String get accountSecurity => _t('账号与安全', 'Account & security');
  String get cancel => _t('取消', 'Cancel');

  // Two-factor sign-in (account security page and sign-in).
  String get accountTwoFactor => _t('两步验证', 'Two-step verification');
  String get twoFactorOn => _t('已开启', 'On');
  String get twoFactorOff => _t('未开启', 'Off');
  String get twoFactorAbout => _t(
    '开启后，用密码登录时还需输入身份验证器（如 Google Authenticator、Microsoft Authenticator、1Password）生成的 6 位验证码。扫码登录不受影响。',
    'When on, signing in with a password also needs the 6-digit code from an authenticator app (Google Authenticator, Microsoft Authenticator, 1Password…). QR sign-in is unaffected.',
  );
  String get twoFactorEnable => _t('开启两步验证', 'Turn on two-step verification');
  String get twoFactorDisable => _t('关闭两步验证', 'Turn off two-step verification');
  String get twoFactorScan =>
      _t('1. 用身份验证器扫描二维码', '1. Scan the QR code with your authenticator');
  String get twoFactorManual =>
      _t('无法扫码时，手动输入以下密钥：', 'Can’t scan? Enter this key manually:');
  String get twoFactorEnterCode =>
      _t('2. 输入身份验证器显示的 6 位验证码', '2. Enter the 6-digit code it shows');
  String get twoFactorCodePlaceholder => _t('6 位验证码', '6-digit code');
  String get twoFactorRecoveryPlaceholder =>
      _t('恢复码，如 abcde-fghij', 'Recovery code, e.g. abcde-fghij');
  String get twoFactorUseRecovery => _t('改用恢复码', 'Use a recovery code');
  String get twoFactorUseCode => _t('改用验证码', 'Use the authenticator code');
  String get twoFactorConfirm => _t('确认开启', 'Turn on');
  String get twoFactorInvalidCode =>
      _t('请输入 6 位验证码或恢复码', 'Enter the 6-digit code or a recovery code');
  String get twoFactorEnabledNotice => _t(
    '两步验证已开启，其他设备上的登录已失效，需要重新登录。',
    'Two-step verification is on. Other devices were signed out.',
  );
  String get twoFactorDisabledNotice =>
      _t('两步验证已关闭', 'Two-step verification is off');
  String get twoFactorDisableHint => _t(
    '关闭后，只需密码即可登录。请输入密码和当前验证码（或恢复码）确认。',
    'After this, only the password is needed to sign in. Confirm with your password and a current code (or recovery code).',
  );
  String get twoFactorRecoveryTitle => _t('保存恢复码', 'Save your recovery codes');
  String get twoFactorRecoveryHint => _t(
    '手机丢失或无法使用身份验证器时，可用恢复码登录。每个恢复码只能用一次，只显示这一次，请妥善保存。',
    'If you lose your phone or authenticator, sign in with a recovery code. Each works once and is shown only now — keep them somewhere safe.',
  );
  String twoFactorRecoveryRemaining(int n) =>
      _t('剩余 $n 个恢复码', '$n recovery codes left');
  String get twoFactorRegenerate => _t('重新生成恢复码', 'New recovery codes');
  String get twoFactorRegenerateHint => _t(
    '生成新的恢复码后，旧恢复码全部失效。请输入当前验证码确认。',
    'New codes replace all old ones. Enter a current code to confirm.',
  );
  String get twoFactorSaved => _t('我已保存', 'I’ve saved them');
  String get copyAll => _t('全部复制', 'Copy all');
  String get copyKey => _t('复制密钥', 'Copy key');
  String get twoFactorSignInTitle => _t('两步验证', 'Two-step verification');
  String twoFactorSignInHint(String email) => _t(
    '$email 已开启两步验证，请输入身份验证器中的 6 位验证码。',
    '$email uses two-step verification. Enter the 6-digit code from your authenticator.',
  );
  String get twoFactorSignInRecoveryHint => _t(
    '输入一个未使用过的恢复码。用过后请在「账号与安全」中重新生成。',
    'Enter an unused recovery code. Afterwards, make new ones in Account & security.',
  );
  String get twoFactorExpired =>
      _t('验证已超时，请重新输入密码登录', 'This sign-in timed out. Enter your password again.');
  String get twoFactorNeedsServer =>
      _t('连接自建服务器并登录后可设置两步验证', 'Connect to your server and sign in to set this up');
  String get accountEmail => _t('账号', 'Account');
  String get verify => _t('验证', 'Verify');
  String adminConsoleHint(String url) => _t(
    '此账号是管理员，可在浏览器打开 $url 管理服务器。',
    'This account is an administrator. Open $url in a browser to manage the server.',
  );

  String get demoServer => _t('未设置（演示）', 'Not set (demo)');
  String get invalidServer =>
      _t('服务器地址无效。公网地址需使用 https', 'Invalid address. Public servers need https');
  String get networkError => _t(
    '无法连接服务器，请检查地址和网络',
    "Can't reach the server. Check the address and network",
  );
  String get loginFailed => _t('登录失败，请重试', 'Sign-in failed, try again');
  String get noControllableDevices => _t('暂无可被控设备', 'No controllable devices yet');
  String get noControllableDevicesHint => _t(
    '在支持被控的其他电脑上登录同一账号，即可添加到此列表。',
    'Sign in with this account on another computer that supports incoming control to add it here.',
  );
  String get syncFailed => _t('设备列表更新失败', "Couldn't update devices");
  String get qrCheck => _t('核对码', 'Check code');
  String get scanDesktopQr => _t(
    '扫描电脑登录窗口中的二维码',
    'Scan the code in the computer’s sign-in window',
  );
  String get qrCameraDenied => _t(
    '请在系统设置中允许开源远控使用相机。',
    'Allow camera access for Open Remote in system settings.',
  );
  String get qrCameraFailed => _t('无法启动相机', 'Could not start the camera');
  String get qrScanAgain => _t('重新扫码', 'Scan again');
  String get qrInvalid => _t('请扫描开源远控登录二维码。', 'Scan an Open Remote sign-in code.');
  String get qrWrongServer => _t(
    '此二维码来自其他服务器。请在电脑上选择「使用手机的服务器」后重新扫码。',
    'This code belongs to another server. Select “Use phone’s server” on the computer and scan again.',
  );
  String get qrSignInFirst => _t('请先在手机上登录账号。', 'Sign in on your phone first.');
  String get qrRequestExpired => _t('此二维码已失效，请在电脑上刷新。', 'This code has expired. Refresh it on the computer.');
  String get qrAlreadyApproved => _t('此登录请求已确认。', 'This request has already been approved.');
  String get qrApprove => _t('确认登录', 'Approve sign-in');
  String get qrApproved => _t('已授权登录，请返回电脑。', 'Sign-in approved. Return to your computer.');
  String get qrCompareCode => _t('请核对电脑上显示的核对码。', 'Compare the check code with the one on the computer.');
  String get qrUsePhoneServer => _t('使用手机的服务器', 'Use phone’s server');
  String get qrUseCurrentServer => _t('使用当前服务器', 'Use current server');
  String get qrLanHint => _t(
    '电脑和手机连接同一局域网，用手机「我的 → 扫一扫」扫码。',
    'Connect both devices to the same local network, then open Me → Scan on the phone.',
  );
  String get qrLanUnavailable => _t(
    '无法在电脑上开启扫码配对，请确认电脑已连接局域网后刷新。',
    'Could not start pairing. Connect the computer to a local network and refresh.',
  );
  String get qrLanConnectFailed => _t(
    '连接电脑失败。请确认两台设备在同一局域网，且电脑能访问手机配置的服务器。',
    'Could not reach the computer. Check that both devices are on the same local network and that the computer can reach the phone’s server.',
  );
  String get qrLanWaitingApproval => _t('服务器地址已收到，请在手机上确认。', 'Server address received. Approve the request on your phone.');

  // 设置 › 键盘
  String get keyboardTab => _t('键盘', 'Keyboard');
  String get localShortcuts => _t('本机快捷键', 'Shortcuts on this device');
  String get localShortcutsHint => _t(
    '这些组合键始终留在本机，不会发送给被控端。点击按键可修改。',
    'These stay on this device and are never sent to the remote. Click the keys to change them.',
  );
  String get miniWindowShortcut => _t('进入 / 退出小窗', 'Enter / leave mini window');
  String get toggleViewShortcut =>
      _t('切换观看 / 操控模式', 'Switch view only / control');
  String get toolbarShortcut =>
      _t('观看模式下显示 / 隐藏工具栏', 'Show / hide toolbar in view only');
  String get annotateShortcut =>
      _t('观看模式下开启 / 关闭批注', 'Annotations on / off in view only');
  String get fullScreenShortcut => _t('进入 / 退出全屏', 'Enter / leave full screen');
  String get pressNewShortcut => _t('按下新的组合键…', 'Press the new keys…');
  String get shortcutNeedsModifier =>
      _t('需要包含至少一个修饰键', 'Include at least one modifier key');
  String get restoreDefault => _t('还原默认', 'Restore default');
  String get systemShortcutsSection => _t('系统快捷键', 'System shortcuts');
  String get shortcutExceptions => _t('例外的组合键', 'Exceptions');
  String shortcutExceptionsCount(int n) =>
      _t(n == 0 ? '无' : '$n 个', n == 0 ? 'None' : '$n');
  String get configure => _t('配置', 'Configure');
  String get mapToWindows =>
      _t('远控 Windows 时的按键映射', 'Key mapping when controlling Windows');
  String get mapToWindowsHint =>
      _t('本机为 Mac 时生效', 'Applies when this device is a Mac');
  String get mapToMac =>
      _t('远控 Mac 时的按键映射', 'Key mapping when controlling a Mac');
  String get mapToMacHint =>
      _t('本机为 Windows 时生效', 'Applies when this device is Windows');
  String get restoreKeyMap => _t('还原默认按键映射', 'Restore default key mapping');
  String get fnDelete => _t('Fn+Delete', 'Fn+Delete');
  String get macCapsLock => _t('中／英（Caps Lock）', 'Caps Lock / Input Source');
  String get exceptionsTitle => _t('配置快捷键', 'Configure shortcuts');
  String get exceptionsHint => _t(
    '开启「发送系统快捷键到被控端」后，勾选的组合键仍由本机处理。',
    'With system shortcuts sent to the remote, the checked combinations still act on this device.',
  );
  String get addCombo => _t('添加组合键', 'Add combination');
  String get remove => _t('移除', 'Remove');
  String get keyboardPermissionTitle =>
      _t('需要辅助功能权限', 'Accessibility permission needed');
  String get keyboardPermissionBody => _t(
    '要把 ⌘Space、⌘Tab 等系统快捷键发给被控端，请在「系统设置 › 隐私与安全性 › 辅助功能」中允许开源远控。授权后回到远控窗口即可生效。',
    'To send system shortcuts such as ⌘Space and ⌘Tab to the remote, allow Open Remote in System Settings › Privacy & Security › Accessibility, then return to the session window.',
  );
  String get openSystemSettings => _t('打开系统设置', 'Open System Settings');
  String get sasNeedsService => _t(
    '被控端需安装系统助手（设置 › 安全）',
    'The remote needs the system helper (Settings › Security)',
  );

  // Remote assist & favorite devices
  String get tempAndFixed => _t('临时验证码 + 固定密码', 'Temporary + fixed password');
  String get allowNoCode =>
      _t('允许免验证码申请（需确认）', 'Allow without code (ask here)');
  String get refreshDaily => _t('每天自动刷新', 'Refreshes daily');
  String get refreshManual => _t('仅手动刷新', 'Manual refresh only');
  String get refreshCode => _t('刷新验证码', 'Refresh code');
  String get copied => _t('已复制', 'Copied');
  String assistShareBody(String id, String code) => _t(
    '我正在使用开源远控协助，设备 ID：$id，设备验证码：$code',
    'Connect to me on Open Remote — Device ID: $id, Code: $code',
  );
  String get partnerCodeOptional =>
      _t('设备验证码（可选）', 'Verification code (optional)');
  String get enterPartnerCode => _t('请输入设备验证码', 'Enter verification code');
  String get assistHostUnsupported => _t(
    '当前平台暂不支持被他人远程协助，仍可作为主控端连接伙伴设备。',
    'This platform can only connect to partner devices; hosting requires desktop.',
  );
  String get assistConfigureTitle => _t('协助验证设置', 'Assistance verification');
  String get refreshPolicyLabel => _t('临时验证码刷新频率', 'Temporary code refresh');
  String get fixedPasswordHint => _t(
    '6–18 位固定访问密码（留空可清除）',
    '6–18 character fixed password (empty to clear)',
  );
  String get fixedPasswordPlaceholder =>
      _t('输入新固定密码', 'Enter new fixed password');
  String get fixedPasswordSet => _t('已设置', 'Set');
  String get fixedPasswordConfigured =>
      _t('固定访问密码已设置', 'Fixed password set');
  String get fixedPasswordUnset => _t('未设置', 'Not set');
  String get clearFixedPassword => _t('清除固定密码', 'Clear fixed password');
  String get fixedPasswordSetTitle =>
      _t('设置固定访问密码', 'Set fixed access password');
  String get fixedPasswordInvalid =>
      _t('密码需为 6–18 位字符', 'Password must be 6–18 characters');
  String get addFavorite => _t('添加收藏设备', 'Add favorite device');
  String get favoriteAdded => _t('已添加到收藏设备', 'Device added to favorites');
  String get favoriteAliasOptional => _t('备注名称（可选）', 'Alias (optional)');
  String get enterAlias => _t('请输入名称', 'Enter alias');
  String get emptyFavoritesTitle => _t('还没有收藏设备', 'No favorite devices yet');
  String get emptyFavoritesHint => _t(
    '添加伙伴的 9 位设备 ID 后，可随时查看在线状态并快速连接。',
    'Bookmark a partner\'s 9-digit device ID to see availability and connect quickly.',
  );
  String get editFavorite => _t('编辑收藏设备', 'Edit favorite device');
  String get savedCodeHint =>
      _t('已加密保存验证码（留空保持不变）', 'Code saved (leave blank to keep)');
  String get clearSavedCode => _t('清除已保存验证码', 'Clear saved code');
  String get updateSavedCode =>
      _t('同时更新收藏中的验证码', 'Also save this code to favorites');
  String get connectFavorite => _t('连接收藏设备', 'Connect to favorite');
  String get connectWithCode => _t('输入验证码连接', 'Connect with code');
  String get savedAssistCodeExpired => _t(
    '收藏的设备验证码已失效，请重新输入。',
    'The saved verification code has expired. Enter a new code.',
  );
  String get assistCodeInvalid =>
      _t('设备验证码错误。', 'Incorrect verification code.');
  String get assistCodeRequired =>
      _t('该设备要求输入验证码。', 'This device requires a verification code.');
  String get assistViewerUnsupported => _t(
    '当前平台暂不支持发起远程协助。',
    'Remote assistance is unavailable on this platform.',
  );
  String get removeFavoriteConfirm => _t('移除收藏？', 'Remove favorite?');
  String get removeFavoriteHint =>
      _t('移除后仅从收藏列表删除，不会影响对方设备。', 'Removes it from your favorites list only.');
  String get assistNotEnabled => _t('未开启协助', 'Assist off');
  String get savedCodeBadge => _t('已存验证码', 'Code saved');
  String get partnerIdLabel => _t('对方设备 ID', 'Partner device ID');
  String get partnerIdPlaceholder => _t('9 位数字', '9 digits');
  String get partnerCodeShort => _t('验证码（可选）', 'Code (optional)');
  String get favoriteShort => _t('收藏', 'Favorite');
  String get pasteFromClipboard => _t('粘贴', 'Paste');
  String get clipboardNoAssistId =>
      _t('剪贴板里没有 9 位设备 ID', 'No 9-digit device ID on the clipboard');
  String get showCode => _t('显示验证码', 'Show code');
  String get hideCode => _t('隐藏验证码', 'Hide code');
  String get clearInput => _t('清除', 'Clear');
  String get phoneAssistHostNote => _t(
    '手机只能控制别的电脑，暂不能被远程协助。',
    'Phones can control other computers but can\'t be assisted yet.',
  );
  String get emptyFavoritesPhoneHint => _t(
    '连接时点「收藏」，下次就能在这里一键连接。',
    'Tap Favorite when connecting to reconnect from here next time.',
  );
  String get externalAssist => _t('远程协助', 'Remote assist');
  String incomingAssistControl(String name) => _t(
    '“$name”请求远程协助控制本机',
    '"$name" wants to assist & control this computer',
  );
  String incomingAssistView(String name) =>
      _t('“$name”请求远程协助查看屏幕', '"$name" wants to assist & view this screen');
  String get incomingAssistVerifiedHint => _t(
    '对方已通过设备验证码验证。接受后可查看屏幕或操作键鼠。',
    'Verified by code. Once accepted they can see your screen or use input.',
  );
  String get incomingAssistUnverifiedHint => _t(
    '对方未提供设备验证码，请确认是否认识对方并允许协助。',
    'No verification code was provided. Confirm you trust this partner before accepting.',
  );
  String get cliTool => _t('命令行工具', 'Command-line tool');
  String get cliInstall => _t('安装到 PATH', 'Install to PATH');
  String get cliUpdatePath => _t('更新路径', 'Update path');
  String get cliRemove => _t('移除', 'Remove');
  String get cliCopyPath => _t('复制完整路径', 'Copy full path');
  String get cliPathCopied => _t('已复制命令行路径', 'CLI path copied');
  String cliInstalledSubtitle(String target) =>
      _t('已安装（$target），可在终端直接运行 open-remote', 'Installed ($target); run open-remote in terminal');
  String get cliInstalledWindowsSubtitle =>
      _t('已添加到用户 PATH，重新打开终端即可运行 open-remote', 'Added to user PATH; reopen terminal to run open-remote');
  String get cliNotInstalledSubtitle =>
      _t('将 open-remote 添加到 PATH，或复制完整路径使用', 'Add open-remote to PATH, or copy the full path');
  String get cliOutdatedSubtitle =>
      _t('已安装但指向旧的应用位置，可一键更新', 'Installed link points to an older app location');
  String cliConflictSubtitle(String target) =>
      _t('$target 已被其他程序占用，未自动覆盖', '$target is owned by another program');
  String get cliUnavailableSubtitle =>
      _t('当前构建未包含 open-remote 组件', 'open-remote binary is not bundled in this build');
  String get cliInstalledToast =>
      _t('已安装 open-remote 到 PATH', 'Installed open-remote to PATH');
  String get cliRemovedToast =>
      _t('已从 PATH 移除 open-remote', 'Removed open-remote from PATH');
  String get cliFailedToast =>
      _t('命令行工具操作失败，请检查权限后重试', 'Failed to update PATH; check permissions and retry');

  // Mobile external keyboard & mouse (peripherals).
  String get noKeyboardConnected => _t('未检测到外接键盘', 'No external keyboard');
  String get noKeyboardConnectedHint => _t(
    '连接蓝牙或有线键盘后会自动识别并应用映射设置。',
    'Connect a Bluetooth or USB keyboard to use hardware input and key mapping.',
  );
  String get noMouseConnected => _t('未检测到外接鼠标', 'No external mouse');
  String get noMouseConnectedHint => _t(
    '连接蓝牙或有线鼠标后即可锁定到远控画面内操作。',
    'Connect a Bluetooth or USB mouse to lock the pointer inside the remote screen.',
  );
  String get externalMouseSettings => _t('鼠标设置', 'Mouse settings');
  String get externalKeyboardSettings => _t('键盘设置', 'Keyboard settings');
  String get immersiveMouse => _t('沉浸式鼠标', 'Immersive mouse');
  String get immersiveMouseHint => _t(
    '隐藏手机系统指针，将光标锁定在远控画面内并本地零延迟绘制。按 Ctrl + Alt + Enter 快速切换。',
    'Hide the mobile system pointer, lock movement inside the remote screen with zero-latency local cursor. Press Ctrl + Alt + Enter to toggle.',
  );
  String get immersiveMouseLocked => _t('已锁定到画面', 'Locked to screen');
  String get immersiveMousePaused => _t('已暂停锁定', 'Lock paused');
  String get immersiveMouseOnToast =>
      _t('沉浸式鼠标已开启，Ctrl+Alt+Enter 切换', 'Immersive mouse on (Ctrl+Alt+Enter to toggle)');
  String get immersiveMouseOffToast =>
      _t('沉浸式鼠标已暂停，Ctrl+Alt+Enter 恢复', 'Immersive mouse paused (Ctrl+Alt+Enter to resume)');
  String get mouseSensitivity => _t('指针灵敏度', 'Pointer sensitivity');
  String get showMicInQuickBar => _t('在操作区快捷栏显示麦克风', 'Show microphone in quick bar');
  String get showMicInQuickBarHint => _t(
    '开启后可在操作面板顶部快捷栏直接开关麦克风。',
    'Adds a quick microphone toggle to the top of the Controls panel.',
  );
  String get externalKeyboardLayout => _t('外接键盘布局', 'External keyboard layout');
  String get externalKeyboardLayoutHint => _t(
    '按外接键盘的按键布局复用对应的跨系统按键映射。',
    'Chooses which cross-platform key map applies to your external keyboard.',
  );
  String get layoutAuto => _t('自动', 'Auto');
  String get layoutPc => _t('PC 布局', 'PC');
  String get layoutMac => _t('Mac 布局', 'Mac');
  String get keyMappingSettings => _t('按键映射', 'Key mapping');
  String get keyMappingSettingsHint => _t(
    '自定义 Ctrl / Alt / Win / Cmd 等跨系统映射（与本设备键盘设置共用）。',
    'Customize cross-OS modifier mapping (shared with Keyboard settings).',
  );
  String get androidKeySubstitutions => _t('按键替代', 'Key substitution');
  String get androidKeySubstitutionsHint => _t(
    '弥补 Android 系统拦截的硬件按键，按远端系统自动适配。',
    'Substitute hardware keys intercepted by Android.',
  );
  String rightCtrlSubstitute(bool remoteIsMac) => remoteIsMac
      ? _t('右 Ctrl → Cmd', 'Right Ctrl → Cmd')
      : _t('右 Ctrl → Win', 'Right Ctrl → Win');
  String get rightAltAsEscape => _t('右 Alt → Esc', 'Right Alt → Esc');
  String get fullKeyboardControl => _t('全键盘控制', 'Full keyboard control');
  String get fullKeyboardControlHint => _t(
    '通过系统无障碍服务接管被 Android 占用的组合键（如 Alt+Tab、Win/Cmd），仅在远控会话前台生效。',
    'Forward Android-reserved shortcuts (such as Alt+Tab and Meta) to the remote host via an accessibility service active only during foreground sessions.',
  );
  String get accessibilityStatusLabel => _t('无障碍服务', 'Accessibility service');
  String get accessibilityDisclosureTitle =>
      _t('开启全键盘控制说明', 'About Full Keyboard Control');
  String get accessibilityDisclosureBody => _t(
    '开启系统无障碍服务“Open Remote 键盘外设”后，可将 Android 系统默认拦截的外接键盘快捷键（如 Alt+Tab、Win/Cmd 等）转发到远端电脑。\n\n隐私与权限说明：\n• 仅在远控会话处于前台时处理硬件键盘按键事件；\n• 不读取任何屏幕内容、通知或输入框文本；\n• 不收集或上传任何本地数据。',
    'Enabling the "Open Remote Keyboard Peripheral" accessibility service lets Open Remote forward Android-reserved external keyboard shortcuts (such as Alt+Tab and Meta) to the remote computer.\n\nPrivacy & scope:\n• Processes hardware key events only while a remote session is in the foreground;\n• Never reads screen content, notifications, or text fields;\n• Never collects or uploads any data.',
  );
  String get hardwareKeyboardTip => _t(
    '支持蓝牙与有线外接键盘，长按重复、组合键、方向键与功能键直接发送，不弹出软键盘。',
    'Supports Bluetooth and USB keyboards. Combos, arrows, function keys, and key repeat are sent directly without opening the on-screen keyboard.',
  );
}
