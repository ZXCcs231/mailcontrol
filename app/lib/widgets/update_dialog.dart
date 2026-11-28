import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/theme.dart';
import '../core/update_service.dart';
import '../providers/mail_provider.dart';

Future<void> showAppUpdateDialog(BuildContext context, AppUpdateInfo info) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _AppUpdateDialog(info: info),
  );
}

class _AppUpdateDialog extends ConsumerStatefulWidget {
  final AppUpdateInfo info;
  const _AppUpdateDialog({required this.info});

  @override
  ConsumerState<_AppUpdateDialog> createState() => _AppUpdateDialogState();
}

class _AppUpdateDialogState extends ConsumerState<_AppUpdateDialog> {
  bool _downloading = false;
  double? _progress;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  String? _downloadedPath;
  String? _error;
  CancelToken? _cancelToken;

  @override
  void dispose() {
    _cancelToken?.cancel();
    super.dispose();
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 MB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _formatPublished(String raw) {
    final dt = DateTime.tryParse(raw)?.toLocal();
    if (dt == null) return '';
    return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
  }

  Future<void> _startDownload() async {
    final baseUrl = ref.read(authProvider).baseUrl;
    final token = CancelToken();
    setState(() {
      _downloading = true;
      _progress = null;
      _receivedBytes = 0;
      _totalBytes = widget.info.currentPlatformAsset?.size ?? 0;
      _error = null;
      _cancelToken = token;
    });

    try {
      final path = await ref.read(updateProvider.notifier).downloadUpdate(
            widget.info,
            baseUrl,
            cancelToken: token,
            onProgress: (received, total) {
              if (!mounted) return;
              setState(() {
                _receivedBytes = received;
                _totalBytes = total;
                _progress = total > 0 ? (received / total).clamp(0.0, 1.0) : null;
              });
            },
          );
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _downloadedPath = path;
        _progress = 1.0;
      });
      if (Platform.isAndroid) {
        await _installNow();
      }
    } on DioException catch (e) {
      if (!mounted) return;
      if (CancelToken.isCancel(e)) {
        setState(() {
          _downloading = false;
          _progress = null;
        });
        return;
      }
      setState(() {
        _downloading = false;
        _error = e.message ?? '下载失败，请稍后重试或使用浏览器下载';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _installNow() async {
    final path = _downloadedPath;
    if (path == null) return;
    try {
      await ref.read(updateProvider.notifier).installDownloadedUpdate(
            path,
            beforeWindowsExit: () {
              ref.read(localServerProvider).stop();
            },
          );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final asset = widget.info.currentPlatformAsset;
    final published = _formatPublished(widget.info.publishedAt);

    return AlertDialog(
      title: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: p.accentSoft,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(Icons.system_update_rounded, color: p.accent, size: 21),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '发现新版本 ${widget.info.tagName}',
                  style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700),
                ),
                Text(
                  published.isNotEmpty
                      ? '当前 v$kAppVersion → 最新 ${widget.info.tagName} · $published'
                      : '当前 v$kAppVersion → 最新 ${widget.info.tagName}',
                  style: TextStyle(fontSize: 12, color: p.textMuted),
                ),
              ],
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              constraints: const BoxConstraints(maxHeight: 240),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: p.surfaceElevated.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.borderSubtle),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  widget.info.notes.trim().isNotEmpty
                      ? widget.info.notes.trim()
                      : '包含功能优化与稳定性修复，建议更新至最新版本。',
                  style: TextStyle(fontSize: 13, height: 1.5, color: p.textPrimary),
                ),
              ),
            ),
            if (asset != null) ...[
              const SizedBox(height: 10),
              Text(
                '安装包：${asset.name}${asset.size > 0 ? ' (${_formatBytes(asset.size)})' : ''}',
                style: TextStyle(fontSize: 12, color: p.textMuted),
                overflow: TextOverflow.ellipsis,
              ),
            ],
            if (_downloading) ...[
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(value: _progress, minHeight: 7),
              ),
              const SizedBox(height: 6),
              Text(
                _totalBytes > 0
                    ? '正在下载：${((_progress ?? 0) * 100).toStringAsFixed(0)}%  (${_formatBytes(_receivedBytes)} / ${_formatBytes(_totalBytes)})'
                    : '正在下载更新包 (${_formatBytes(_receivedBytes)})...',
                style: TextStyle(fontSize: 12, color: p.textSecondary),
              ),
            ] else if (_downloadedPath != null) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFF10B981).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  Platform.isWindows
                      ? '安装包已下载就绪，点击「立即重启并完成更新」后将自动覆盖新版并重启客户端。'
                      : '安装包已下载完成，请在系统弹出的安装界面确认更新（若未弹出可点击下方「安装更新」）。',
                  style: const TextStyle(fontSize: 12.5, height: 1.4),
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: TextStyle(fontSize: 12.5, color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (!_downloading && _downloadedPath == null) ...[
          TextButton(
            onPressed: () async {
              await ref.read(updateProvider.notifier).ignoreVersion(widget.info.tagName);
              if (context.mounted) Navigator.of(context).pop();
            },
            child: const Text('忽略此版本'),
          ),
          if (widget.info.htmlUrl.isNotEmpty)
            TextButton(
              onPressed: () => unawaited(
                launchUrl(Uri.parse(widget.info.htmlUrl), mode: LaunchMode.externalApplication),
              ),
              child: const Text('浏览器打开'),
            ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('稍后'),
          ),
          if (asset != null)
            FilledButton.icon(
              onPressed: _startDownload,
              icon: const Icon(Icons.download_rounded, size: 18),
              label: const Text('立即下载更新'),
            ),
        ] else if (_downloading) ...[
          TextButton(
            onPressed: () => _cancelToken?.cancel(),
            child: const Text('取消下载'),
          ),
        ] else ...[
          if (Platform.isWindows)
            TextButton(
              onPressed: () => unawaited(
                ref.read(updateProvider.notifier).revealInExplorer(_downloadedPath!),
              ),
              child: const Text('打开目录'),
            ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('稍后安装'),
          ),
          FilledButton.icon(
            onPressed: _installNow,
            icon: Icon(Platform.isWindows ? Icons.restart_alt_rounded : Icons.install_mobile_rounded, size: 18),
            label: Text(Platform.isWindows ? '立即重启并完成更新' : '安装更新'),
          ),
        ],
      ],
    );
  }
}
