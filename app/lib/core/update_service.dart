import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String kAppVersion = '1.3.0';
const String kDefaultGitHubRepo = 'ZXCcs231/mailcontrol';

/// 规范化版本号（去除 `v`/`V` 前缀及构建/预发布后缀）。
String normalizeVersion(String raw) {
  var s = raw.trim();
  if (s.startsWith('v') || s.startsWith('V')) {
    s = s.substring(1);
  }
  final plusIdx = s.indexOf('+');
  if (plusIdx >= 0) {
    s = s.substring(0, plusIdx);
  }
  final dashIdx = s.indexOf('-');
  if (dashIdx >= 0) {
    s = s.substring(0, dashIdx);
  }
  return s.trim();
}

/// 按语义化数字比较远端版本是否高于当前版本。
bool isVersionNewer(String remote, String current) {
  final rParts = normalizeVersion(remote).split('.').map((e) => int.tryParse(e) ?? 0).toList();
  final cParts = normalizeVersion(current).split('.').map((e) => int.tryParse(e) ?? 0).toList();
  final maxLen = rParts.length > cParts.length ? rParts.length : cParts.length;
  for (var i = 0; i < maxLen; i++) {
    final rv = i < rParts.length ? rParts[i] : 0;
    final cv = i < cParts.length ? cParts[i] : 0;
    if (rv > cv) return true;
    if (rv < cv) return false;
  }
  return false;
}

class AppUpdateAsset {
  final String name;
  final int size;
  final String downloadUrl;
  final String proxyPath;

  const AppUpdateAsset({
    required this.name,
    this.size = 0,
    required this.downloadUrl,
    this.proxyPath = '',
  });

  factory AppUpdateAsset.fromBackendJson(Map<String, dynamic> j) => AppUpdateAsset(
        name: (j['name'] ?? '').toString(),
        size: (j['size'] as num?)?.toInt() ?? 0,
        downloadUrl: (j['download_url'] ?? '').toString(),
        proxyPath: (j['proxy_path'] ?? '').toString(),
      );
}

class AppUpdateInfo {
  final String tagName;
  final String version;
  final String name;
  final String notes;
  final String publishedAt;
  final String htmlUrl;
  final AppUpdateAsset? androidAsset;
  final AppUpdateAsset? windowsAsset;

  const AppUpdateInfo({
    required this.tagName,
    required this.version,
    required this.name,
    this.notes = '',
    this.publishedAt = '',
    this.htmlUrl = '',
    this.androidAsset,
    this.windowsAsset,
  });

  AppUpdateAsset? get currentPlatformAsset {
    if (Platform.isAndroid) return androidAsset;
    if (Platform.isWindows) return windowsAsset;
    return null;
  }

  factory AppUpdateInfo.fromBackendJson(Map<String, dynamic> j) {
    final assets = j['assets'] is Map ? Map<String, dynamic>.from(j['assets']) : const <String, dynamic>{};
    final rawTag = (j['tag_name'] ?? '').toString();
    final rawVer = (j['version'] ?? '').toString();
    return AppUpdateInfo(
      tagName: rawTag,
      version: rawVer.isNotEmpty ? normalizeVersion(rawVer) : normalizeVersion(rawTag),
      name: (j['name'] ?? rawTag).toString(),
      notes: (j['notes'] ?? '').toString(),
      publishedAt: (j['published_at'] ?? '').toString(),
      htmlUrl: (j['html_url'] ?? '').toString(),
      androidAsset: assets['android'] is Map
          ? AppUpdateAsset.fromBackendJson(Map<String, dynamic>.from(assets['android']))
          : null,
      windowsAsset: assets['windows'] is Map
          ? AppUpdateAsset.fromBackendJson(Map<String, dynamic>.from(assets['windows']))
          : null,
    );
  }

  factory AppUpdateInfo.fromGitHubJson(Map<String, dynamic> j) {
    final rawTag = (j['tag_name'] ?? '').toString();
    AppUpdateAsset? android;
    AppUpdateAsset? windows;
    AppUpdateAsset? fallbackZip;

    for (final item in (j['assets'] as List?) ?? const []) {
      final a = Map<String, dynamic>.from(item);
      final name = (a['name'] ?? '').toString();
      final lower = name.toLowerCase();
      final size = (a['size'] as num?)?.toInt() ?? 0;
      final url = (a['browser_download_url'] ?? '').toString();
      if (android == null && lower.endsWith('.apk')) {
        android = AppUpdateAsset(name: name, size: size, downloadUrl: url);
      } else if (lower.endsWith('.zip')) {
        final candidate = AppUpdateAsset(name: name, size: size, downloadUrl: url);
        if (windows == null && lower.contains('windows')) {
          windows = candidate;
        } else {
          fallbackZip ??= candidate;
        }
      }
    }

    return AppUpdateInfo(
      tagName: rawTag,
      version: normalizeVersion(rawTag),
      name: ((j['name'] ?? '').toString().trim().isNotEmpty ? j['name'] : rawTag).toString(),
      notes: (j['body'] ?? '').toString(),
      publishedAt: (j['published_at'] ?? '').toString(),
      htmlUrl: (j['html_url'] ?? '').toString(),
      androidAsset: android,
      windowsAsset: windows ?? fallbackZip,
    );
  }
}

class UpdateState {
  final bool checking;
  final AppUpdateInfo? availableUpdate;
  final String? ignoredTag;
  final String? lastError;

  const UpdateState({
    this.checking = false,
    this.availableUpdate,
    this.ignoredTag,
    this.lastError,
  });

  bool get hasAvailableUpdate => availableUpdate != null;

  bool get shouldAutoPrompt =>
      availableUpdate != null && availableUpdate!.tagName != ignoredTag;

  UpdateState copyWith({
    bool? checking,
    AppUpdateInfo? availableUpdate,
    bool clearAvailableUpdate = false,
    String? ignoredTag,
    String? lastError,
    bool clearError = false,
  }) =>
      UpdateState(
        checking: checking ?? this.checking,
        availableUpdate: clearAvailableUpdate ? null : (availableUpdate ?? this.availableUpdate),
        ignoredTag: ignoredTag ?? this.ignoredTag,
        lastError: clearError ? null : (lastError ?? this.lastError),
      );
}

class UpdateNotifier extends Notifier<UpdateState> {
  static const _kIgnoredTag = 'mailcontrol_ignored_update_tag';

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 15),
    ),
  );

  @override
  UpdateState build() => const UpdateState();

  /// 检查远端是否有新版本：优先走已配置的后端服务中转，失败后自动兜底直连 GitHub API。
  Future<AppUpdateInfo?> checkForUpdate(String baseUrl, {bool force = false}) async {
    if (state.checking) return state.availableUpdate;
    state = state.copyWith(checking: true, clearError: true);

    try {
      final prefs = await SharedPreferences.getInstance();
      final ignored = prefs.getString(_kIgnoredTag);

      AppUpdateInfo? info;
      final cleanBase = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
      if (cleanBase.isNotEmpty) {
        try {
          final resp = await _dio.get(
            '$cleanBase/api/app-update/latest',
            queryParameters: force ? {'force': '1'} : null,
          );
          if (resp.data is Map) {
            info = AppUpdateInfo.fromBackendJson(Map<String, dynamic>.from(resp.data));
          }
        } catch (_) {}
      }

      if (info == null) {
        final ghResp = await _dio.get(
          'https://api.github.com/repos/$kDefaultGitHubRepo/releases/latest',
          options: Options(headers: {'Accept': 'application/vnd.github+json'}),
        );
        if (ghResp.data is Map) {
          info = AppUpdateInfo.fromGitHubJson(Map<String, dynamic>.from(ghResp.data));
        }
      }

      if (info != null && isVersionNewer(info.version, kAppVersion)) {
        state = state.copyWith(
          checking: false,
          availableUpdate: info,
          ignoredTag: ignored,
        );
        return info;
      }

      state = state.copyWith(
        checking: false,
        clearAvailableUpdate: true,
        ignoredTag: ignored,
      );
      return null;
    } catch (e) {
      state = state.copyWith(checking: false, lastError: e.toString());
      if (force) rethrow;
      return null;
    }
  }

  Future<void> ignoreVersion(String tagName) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kIgnoredTag, tagName);
    state = state.copyWith(ignoredTag: tagName);
  }

  /// 下载更新包（优先走后端流式代理，失败自动回退 GitHub 原链）。
  Future<String> downloadUpdate(
    AppUpdateInfo info,
    String baseUrl, {
    required void Function(int received, int total) onProgress,
    CancelToken? cancelToken,
  }) async {
    final asset = info.currentPlatformAsset;
    if (asset == null) {
      throw Exception('当前版本暂未提供本机对应平台的安装包');
    }

    final tmpBase = await getTemporaryDirectory();
    final updateDir = Directory(p.join(tmpBase.path, 'mailcontrol_updates'));
    if (!updateDir.existsSync()) {
      updateDir.createSync(recursive: true);
    }

    final safeFileName = p.basename(asset.name.isEmpty ? 'MailControl-update' : asset.name);
    final targetFile = File(p.join(updateDir.path, '${info.version}_$safeFileName'));
    if (targetFile.existsSync() && asset.size > 0 && targetFile.lengthSync() == asset.size) {
      onProgress(asset.size, asset.size);
      return targetFile.path;
    }

    final partFile = File('${targetFile.path}.part');
    if (partFile.existsSync()) {
      partFile.deleteSync();
    }

    final candidates = <String>[];
    final cleanBase = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (cleanBase.isNotEmpty && asset.proxyPath.isNotEmpty) {
      candidates.add('$cleanBase${asset.proxyPath}');
    }
    if (asset.downloadUrl.isNotEmpty) {
      candidates.add(asset.downloadUrl);
    }
    if (candidates.isEmpty) {
      throw Exception('未找到有效的下载地址');
    }

    Object? lastErr;
    for (final url in candidates) {
      try {
        await _dio.download(
          url,
          partFile.path,
          cancelToken: cancelToken,
          deleteOnError: true,
          onReceiveProgress: (received, total) {
            final effectiveTotal = total > 0 ? total : asset.size;
            onProgress(received, effectiveTotal);
          },
          options: Options(
            receiveTimeout: const Duration(minutes: 10),
            followRedirects: true,
          ),
        );
        if (targetFile.existsSync()) {
          targetFile.deleteSync();
        }
        partFile.renameSync(targetFile.path);
        return targetFile.path;
      } on DioException catch (e) {
        if (CancelToken.isCancel(e)) {
          if (partFile.existsSync()) partFile.deleteSync();
          rethrow;
        }
        lastErr = e;
      } catch (e) {
        lastErr = e;
      }
    }

    throw Exception('下载更新包失败：${lastErr ?? '未知错误'}');
  }

  /// 执行安装：Android 调起系统 APK 安装器，Windows 启动便携包自动替换重启脚本。
  Future<void> installDownloadedUpdate(
    String filePath, {
    FutureOr<void> Function()? beforeWindowsExit,
  }) async {
    if (Platform.isAndroid) {
      final res = await OpenFilex.open(
        filePath,
        type: 'application/vnd.android.package-archive',
      );
      if (res.type != ResultType.done) {
        throw Exception(
          res.message.isNotEmpty ? res.message : '无法打开安装界面，请检查「安装未知应用」权限',
        );
      }
      return;
    }

    if (Platform.isWindows) {
      final currentExe = Platform.resolvedExecutable;
      final installDir = File(currentExe).parent.path;
      final exeName = p.basename(currentExe);
      final workDir = File(filePath).parent.path;
      final scriptPath = p.join(workDir, 'apply_mailcontrol_update.ps1');

      String psQuote(String v) => "'${v.replaceAll("'", "''")}'";

      final script = '''
\$ErrorActionPreference = 'Stop'
\$targetPid = $pid
\$zipPath = ${psQuote(filePath)}
\$installDir = ${psQuote(installDir)}
\$exeName = ${psQuote(exeName)}
\$extractDir = Join-Path ${psQuote(workDir)} ('extract_' + [guid]::NewGuid().ToString('N'))

for (\$i = 0; \$i -lt 60; \$i++) {
  if (-not (Get-Process -Id \$targetPid -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Milliseconds 500
}
Get-Process -Name 'mailcontrol-server' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300

New-Item -ItemType Directory -Path \$extractDir -Force | Out-Null
Expand-Archive -Path \$zipPath -DestinationPath \$extractDir -Force
\$exeFound = Get-ChildItem -Path \$extractDir -Filter \$exeName -Recurse -File | Select-Object -First 1
if (-not \$exeFound) {
  throw "Archive does not contain \$exeName"
}
\$srcDir = \$exeFound.Directory.FullName
Copy-Item -Path (Join-Path \$srcDir '*') -Destination \$installDir -Recurse -Force

\$newExe = Join-Path \$installDir \$exeName
if (Test-Path \$newExe) {
  Start-Process -FilePath \$newExe -WorkingDirectory \$installDir
}
Remove-Item -Path \$extractDir -Recurse -Force -ErrorAction SilentlyContinue
''';

      await File(scriptPath).writeAsString(script, flush: true);
      if (beforeWindowsExit != null) {
        await beforeWindowsExit();
      }
      await Process.start(
        'powershell.exe',
        ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', scriptPath],
        mode: ProcessStartMode.detached,
      );
      exit(0);
    }

    await OpenFilex.open(filePath);
  }

  Future<void> revealInExplorer(String filePath) async {
    if (!Platform.isWindows) return;
    try {
      await Process.start('explorer.exe', ['/select,', filePath], mode: ProcessStartMode.detached);
    } catch (_) {}
  }
}

final updateProvider = NotifierProvider<UpdateNotifier, UpdateState>(UpdateNotifier.new);
