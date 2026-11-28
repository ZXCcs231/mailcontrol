import 'package:flutter_test/flutter_test.dart';
import 'package:mailcontrol_app/core/update_service.dart';

void main() {
  test('normalizeVersion and isVersionNewer compare semver numerically', () {
    expect(normalizeVersion('v1.2.0+4'), '1.2.0');
    expect(normalizeVersion('V1.10.2-beta'), '1.10.2');

    expect(isVersionNewer('v1.2.1', '1.2.0'), isTrue);
    expect(isVersionNewer('v1.10.0', '1.2.0'), isTrue);
    expect(isVersionNewer('v2.0', '1.9.9'), isTrue);
    expect(isVersionNewer('v1.2', '1.2.0'), isFalse);
    expect(isVersionNewer('v1.1.9', '1.2.0'), isFalse);
  });

  test('AppUpdateInfo parses both backend proxy JSON and raw GitHub JSON', () {
    final backendJson = {
      'tag_name': 'v1.3.0',
      'version': '1.3.0',
      'name': 'MailControl v1.3',
      'notes': '支持自动更新',
      'published_at': '2026-11-29T00:00:00Z',
      'html_url': 'https://github.com/ZXCcs231/mailcontrol/releases/tag/v1.3.0',
      'assets': {
        'android': {
          'name': 'MailControl-v1.3.0-android.apk',
          'size': 63000000,
          'download_url': 'https://github.com/ZXCcs231/mailcontrol/releases/download/v1.3.0/app.apk',
          'proxy_path': '/api/app-update/download?platform=android',
        },
        'windows': {
          'name': 'MailControl-v1.3.0-windows-x64.zip',
          'size': 25000000,
          'download_url': 'https://github.com/ZXCcs231/mailcontrol/releases/download/v1.3.0/win.zip',
          'proxy_path': '/api/app-update/download?platform=windows',
        },
      },
    };
    final fromBackend = AppUpdateInfo.fromBackendJson(backendJson);
    expect(fromBackend.version, '1.3.0');
    expect(fromBackend.androidAsset?.proxyPath, '/api/app-update/download?platform=android');
    expect(fromBackend.windowsAsset?.name, 'MailControl-v1.3.0-windows-x64.zip');

    final ghJson = {
      'tag_name': 'v1.3.0',
      'name': 'MailControl v1.3',
      'body': 'notes',
      'published_at': '2026-11-29T00:00:00Z',
      'html_url': 'https://github.com/ZXCcs231/mailcontrol/releases/tag/v1.3.0',
      'assets': [
        {
          'name': 'MailControl-v1.3.0-android.apk',
          'size': 100,
          'browser_download_url': 'https://github.com/example/app.apk',
        },
        {
          'name': 'MailControl-v1.3.0-windows-x64.zip',
          'size': 200,
          'browser_download_url': 'https://github.com/example/win.zip',
        },
      ],
    };
    final fromGh = AppUpdateInfo.fromGitHubJson(ghJson);
    expect(fromGh.androidAsset?.downloadUrl, 'https://github.com/example/app.apk');
    expect(fromGh.windowsAsset?.downloadUrl, 'https://github.com/example/win.zip');
  });
}
