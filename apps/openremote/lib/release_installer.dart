// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum LinuxInstallOutcome { installed, pkexecMissing, authCanceled, failed }

class ReleaseInstaller {
  const ReleaseInstaller(
    this.platform, {
    this.runProcess,
    this.startDetachedProcess,
    this.findExecutable,
    this.resolveExecutablePath,
    this.helperExecutable,
    this.exitProcess,
    this.linuxArchitectureOverride,
    this.linuxDebInstalledOverride,
  });

  static const _android = MethodChannel('openremote/app_update');
  static const _macOS = MethodChannel('openremote/macos_app');
  static const _prefix = 'openremote-update-';
  static const _cacheDirName = '${_prefix}cache';
  static const linuxPackageName = 'openremote-desktop';
  static const linuxInstalledExecutable = '/opt/openremote/OpenRemote';
  final TargetPlatform platform;
  final Future<ProcessResult> Function(
    String executable,
    List<String> arguments,
  )?
  runProcess;
  final Future<void> Function(String executable, List<String> arguments)?
  startDetachedProcess;
  final Future<String?> Function(String name)? findExecutable;
  final Future<String> Function()? resolveExecutablePath;
  final File? helperExecutable;
  final void Function(int code)? exitProcess;
  final String? linuxArchitectureOverride;
  final bool? linuxDebInstalledOverride;

  bool get isAndroid => platform == TargetPlatform.android;
  bool get isLinux => platform == TargetPlatform.linux;

  Future<ProcessResult> _execProcess(
    String executable,
    List<String> arguments,
  ) => runProcess != null
      ? runProcess!(executable, arguments)
      : Process.run(executable, arguments);

  Future<void> _execDetached(String executable, List<String> arguments) async {
    if (startDetachedProcess != null) {
      await startDetachedProcess!(executable, arguments);
      return;
    }
    await Process.start(
      executable,
      arguments,
      mode: ProcessStartMode.detached,
    );
  }

  Future<String?> _locateExecutable(String name) => findExecutable != null
      ? findExecutable!(name)
      : _defaultFindExecutable(name);

  Future<String> _currentExecutablePath() => resolveExecutablePath != null
      ? resolveExecutablePath!()
      : File(Platform.resolvedExecutable).resolveSymbolicLinks();

  static Future<String?> _defaultFindExecutable(String name) async {
    if (name.contains(Platform.pathSeparator)) {
      return await _isExecutableFile(name) ? name : null;
    }
    final pathEnv = Platform.environment['PATH'] ?? '';
    final candidates = <String>[
      for (final dir in pathEnv.split(':'))
        if (dir.isNotEmpty) '$dir/$name',
      '/usr/bin/$name',
      '/bin/$name',
    ];
    for (final candidate in candidates) {
      if (await _isExecutableFile(candidate)) return candidate;
    }
    return null;
  }

  static Future<bool> _isExecutableFile(String path) async {
    try {
      final stat = await FileStat.stat(path);
      return stat.type == FileSystemEntityType.file && (stat.mode & 0x49) != 0;
    } on FileSystemException {
      return false;
    }
  }

  static bool isLinuxX86_64(String? architecture) {
    final normalized = architecture?.trim().toLowerCase();
    return normalized == 'x86_64' || normalized == 'amd64' || normalized == 'x64';
  }

  static String normalizeDebianUpstreamVersion(String raw) {
    var value = raw.trim();
    final colon = value.indexOf(':');
    if (colon >= 0) value = value.substring(colon + 1);
    final dash = value.indexOf('-');
    if (dash >= 0) value = value.substring(0, dash);
    final plus = value.indexOf('+');
    if (plus >= 0) value = value.substring(0, plus);
    return value;
  }

  Future<String?> linuxArchitecture() async {
    if (linuxArchitectureOverride != null) return linuxArchitectureOverride;
    try {
      final result = await _execProcess('uname', const ['-m']);
      if (result.exitCode == 0) {
        final arch = result.stdout.toString().trim();
        if (arch.isNotEmpty) return arch;
      }
    } on ProcessException {
      // Fall back to Dart runtime ABI description below.
    }
    final version = Platform.version.toLowerCase();
    if (version.contains('"linux_x64"')) return 'x86_64';
    if (version.contains('"linux_arm64"')) return 'aarch64';
    if (version.contains('"linux_arm"')) return 'armv7l';
    if (version.contains('"linux_riscv64"')) return 'riscv64';
    return null;
  }

  Future<bool> isLinuxDebInstalled() async {
    if (linuxDebInstalledOverride != null) return linuxDebInstalledOverride!;
    try {
      final executable = await _currentExecutablePath();
      if (executable != linuxInstalledExecutable) return false;
      final result = await _execProcess('dpkg', const ['-s', linuxPackageName]);
      if (result.exitCode != 0) return false;
      for (final line in const LineSplitter().convert(
        result.stdout.toString(),
      )) {
        if (line.trim() == 'Status: install ok installed') return true;
      }
      return false;
    } on ProcessException {
      return false;
    } on FileSystemException {
      return false;
    }
  }

  Future<bool> canInstallLinuxDeb() async {
    if (!isLinux) return false;
    final arch = await linuxArchitecture();
    if (!isLinuxX86_64(arch)) return false;
    return isLinuxDebInstalled();
  }

  Future<void> validateLinuxPackage(
    File archive,
    String expectedChecksum,
    String expectedVersion,
  ) async {
    final digest = (await sha256.bind(archive.openRead()).first).toString();
    if (digest.toLowerCase() != expectedChecksum.toLowerCase()) {
      throw PlatformException(
        code: 'update_download_failed',
        message: 'Linux update package checksum mismatch',
      );
    }
    final result = await _execProcess('dpkg-deb', [
      '-W',
      '--showformat=\${Package}\n\${Version}\n\${Architecture}\n',
      archive.path,
    ]);
    if (result.exitCode != 0) {
      throw PlatformException(
        code: 'update_install_failed',
        message: result.stderr.toString().trim(),
      );
    }
    final lines = const LineSplitter().convert(result.stdout.toString());
    if (lines.length < 3) {
      throw PlatformException(
        code: 'update_install_failed',
        message: 'Unexpected dpkg-deb metadata output',
      );
    }
    final package = lines[0].trim();
    final debVersion = lines[1].trim();
    final architecture = lines[2].trim();
    if (package != linuxPackageName || architecture != 'amd64') {
      throw PlatformException(
        code: 'update_package_mismatch',
        message: 'Unexpected package metadata: $package ($architecture)',
      );
    }
    if (normalizeDebianUpstreamVersion(debVersion) != expectedVersion) {
      throw PlatformException(
        code: 'update_version_mismatch',
        message:
            'Package version $debVersion does not match expected $expectedVersion',
      );
    }
  }

  /// Installs the verified `.deb` via `pkexec apt-get install -y` and restarts
  /// into the updated binary after the current process exits.
  ///
  /// `apt-get install -y --no-install-recommends` is preferred over `dpkg -i`
  /// + `apt-get -f install` because it resolves dependencies and upgrades in a
  /// single polkit authorization without leaving dpkg half-configured or
  /// removing `openremote-desktop` if a dependency cannot be fetched offline.
  Future<LinuxInstallOutcome> installLinuxDeb(
    File archive,
    Directory download,
    Future<void> Function() prepareToQuit,
  ) async {
    final pkexec = await _locateExecutable('pkexec');
    if (pkexec == null) return LinuxInstallOutcome.pkexecMissing;
    final aptGet = await _locateExecutable('apt-get');
    if (aptGet == null) return LinuxInstallOutcome.failed;

    final debPath = await archive.resolveSymbolicLinks();
    if (!debPath.startsWith('/') || !debPath.endsWith('.deb')) {
      return LinuxInstallOutcome.failed;
    }
    final executable = await _currentExecutablePath();

    final ProcessResult result;
    try {
      result = await _execProcess(pkexec, [
        aptGet,
        'install',
        '-y',
        '--no-install-recommends',
        '-o',
        'Dpkg::Use-Pty=0',
        '-o',
        'Dpkg::Options::=--force-confdef',
        '-o',
        'Dpkg::Options::=--force-confold',
        debPath,
      ]);
    } on ProcessException {
      return LinuxInstallOutcome.pkexecMissing;
    }

    // pkexec returns 126 when the user dismisses the authentication dialog and
    // 127 when polkit authorization is unavailable or denied.
    if (result.exitCode == 126 || result.exitCode == 127) {
      return LinuxInstallOutcome.authCanceled;
    }
    if (result.exitCode != 0) {
      debugPrint(
        'Linux .deb update failed (exit ${result.exitCode}): ${result.stderr}',
      );
      return LinuxInstallOutcome.failed;
    }

    final helper =
        helperExecutable ??
        File.fromUri(File(executable).parent.uri.resolve('open-remote'));
    final worker = await helper.copy(
      File.fromUri(download.uri.resolve('update-worker')).path,
    );
    final chmod = await _execProcess('/bin/chmod', ['700', worker.path]);
    if (chmod.exitCode != 0) throw const FileSystemException('chmod failed');
    await _execDetached(worker.path, [
      'app-update',
      'relaunch',
      executable,
      '$pid',
      download.path,
    ]);
    try {
      await prepareToQuit().timeout(const Duration(seconds: 3));
    } finally {
      (exitProcess ?? exit)(0);
    }
    return LinuxInstallOutcome.installed;
  }

  Future<bool> openLinuxDownloadFallback(File archive) async {
    final xdgOpen = await _locateExecutable('xdg-open');
    if (xdgOpen == null) return false;
    try {
      await _execDetached(xdgOpen, [archive.parent.path]);
      return true;
    } on ProcessException {
      return false;
    }
  }

  Future<Directory> _resolveCacheDirectory() async {
    final root = isAndroid
        ? Directory((await _android.invokeMethod<String>('directory'))!)
        : Directory.systemTemp;
    return Directory('${root.path}${Platform.pathSeparator}$_cacheDirName');
  }

  Future<Directory> downloadDirectory() async {
    final dir = await _resolveCacheDirectory();
    await dir.parent.create(recursive: true);
    if (await FileSystemEntity.type(dir.path, followLinks: false) ==
        FileSystemEntityType.link) {
      await dir.delete();
    }
    await dir.create(recursive: true);
    return dir;
  }

  Future<Directory?> existingDownloadDirectory() async {
    try {
      final dir = await _resolveCacheDirectory();
      if (await FileSystemEntity.type(dir.path, followLinks: false) ==
          FileSystemEntityType.directory) {
        return dir;
      }
    } on MissingPluginException {
      // Unit tests without platform channels registered.
    } on PlatformException {
      // Platform directory unavailable.
    } on FileSystemException {
      // Ignore filesystem inspection errors.
    }
    return null;
  }

  Future<bool> requestAndroidInstall(File archive, String version) async =>
      await _android.invokeMethod<String>('install', {
        'path': archive.path,
        'version': version,
      }) ==
      'permission';

  File get _helper {
    final name = platform == TargetPlatform.windows
        ? 'open-remote.exe'
        : 'open-remote';
    return File.fromUri(
      File(Platform.resolvedExecutable).parent.uri.resolve(name),
    );
  }

  Future<Directory> stage(File archive, String checksum, String version) async {
    final executable = await File(Platform.resolvedExecutable)
        .resolveSymbolicLinks();
    final result = await Process.run(_helper.path, [
      'app-update',
      'stage',
      executable,
      archive.path,
      checksum,
      version,
    ]);
    if (result.exitCode != 0) {
      final output = result.stderr.toString();
      throw PlatformException(
        code: const [
          'update_requires_administrator',
          'update_reinstall_required',
          'update_normal_user_required',
        ].firstWhere(output.contains, orElse: () => 'update_install_failed'),
        message: output.trim(),
      );
    }
    return Directory(jsonDecode(result.stdout.toString()) as String);
  }

  Future<void> restart(
    Directory stage,
    Directory download,
    Future<void> Function() prepareToQuit,
  ) async {
    final worker = await _helper.copy(
      File.fromUri(
        download.uri.resolve(
          platform == TargetPlatform.windows
              ? 'update-worker.exe'
              : 'update-worker',
        ),
      ).path,
    );
    if (platform == TargetPlatform.macOS) {
      // Copying via dart:io does not preserve the executable mode on macOS.
      final result = await Process.run('/bin/chmod', ['700', worker.path]);
      if (result.exitCode != 0) throw const FileSystemException('chmod failed');
    }
    await Process.start(worker.path, [
      'app-update',
      'apply',
      stage.path,
      '$pid',
      download.path,
    ], mode: ProcessStartMode.detached);
    if (platform == TargetPlatform.macOS) {
      await _macOS.invokeMethod<void>('quitForUpdate');
    } else {
      try {
        await prepareToQuit().timeout(const Duration(seconds: 3));
      } finally {
        exit(0);
      }
    }
  }

  bool get previousInstallFailed =>
      !kIsWeb && Platform.environment['OPENREMOTE_UPDATE_FAILED'] == '1';

  Future<void> cleanPreviousDownload() async {
    if (kIsWeb) return;
    final path = Platform.environment['OPENREMOTE_UPDATE_CLEANUP'];
    if (path == null) return;
    final dir = Directory(path);
    try {
      // Only accept the private temporary directories this updater creates.
      final base = await Directory.systemTemp.resolveSymbolicLinks();
      if (await dir.parent.resolveSymbolicLinks() != base ||
          !dir.uri.pathSegments
              .where((part) => part.isNotEmpty)
              .last
              .startsWith(_prefix) ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.directory) {
        return;
      }
      for (var attempt = 0; attempt < 100; attempt++) {
        try {
          await dir.delete(recursive: true);
          return;
        } on FileSystemException {
          // Windows keeps the updater executable locked until its process exits.
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
    } on FileSystemException {
      // A temporary directory is allowed to have been removed already.
    }
  }
}
