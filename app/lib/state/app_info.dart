import '../l10n/l10n.dart';
import '../update/update_config.dart' show updateMirrorOrigin, updateRepo;

/// Build-time app metadata.
///
/// There is no package_info plugin in the dependency set, so the version is a
/// constant kept in sync with `pubspec.yaml` (checked by tooling tests). Release builds can
/// override it with `--dart-define=DSH_APP_VERSION=1.2.0+7`.
abstract final class AppInfo {
  static const version = String.fromEnvironment('DSH_APP_VERSION', defaultValue: '1.0.3+1');

  /// "1.0.0 (1)" for display.
  static String get displayVersion {
    final parts = version.split('+');
    return parts.length == 2 ? '${parts[0]} (${parts[1]})' : version;
  }

  /// The app's name as the phone shows it: launcher, Recents, notifications, system
  /// settings, the licence page. Matches `android:label` in AndroidManifest.xml.
  static const name = '空分助手';

  /// The in-app wordmark: the drawer's lockup, the welcome page and the brand mark's
  /// spoken label.
  static const wordmark = '空分助手';

  /// Required wording: the app is built on 空分助手 but is not an official DeepSeek product.
  /// Shown on the About and licence pages.
  static String get disclaimer => appL10n.stateAppDisclaimer;

  /// The line under the brand mark (welcome page, 关于 空分助手).
  static String get slogan => appL10n.appSlogan;

  /// The only official download channels for 空分助手.
  static const officialRepo = updateRepo;
  static const officialRepoHost = 'github.com/$officialRepo';
  static const officialRepoUrl = 'https://github.com/$officialRepo';
  static const officialWebsiteHost = 'kongfenzhushou.cn';
  static const officialWebsiteUrl = updateMirrorOrigin;

  /// The upstream project this fork is based on (attribution, AGPL notices).
  static const upstreamRepo = 'ccch1mneyyy/dsh-go';
  static const upstreamRepoHost = 'github.com/$upstreamRepo';
  static const upstreamRepoUrl = 'https://github.com/$upstreamRepo';

  /// The original 空分助手 author and their personal profiles, not project pages.
  static const author = 'ccch1mneyyy';
  static const authorWebsiteHost = 'chimneys.ai';
  static const authorWebsiteUrl = 'https://chimneys.ai';
  static const authorBilibiliName = 'ccchimneyyy';
  static const authorBilibiliUrl = 'https://b23.tv/9WBns6Y';
  static const authorXHandle = '@cccch1mneyyyy';
  static const authorXUrl = 'https://x.com/cccch1mneyyyy';
  static const authorGithubUrl = 'https://github.com/ccch1mneyyy';

  /// This distribution is a modified version of the upstream project: the date
  /// the modifications were made, shown beside the licence (AGPL-3.0 §5a).
  static const modifiedAt = '2026-12-14';

  /// Corresponding Source of this modified version (AGPL-3.0 §6/§13).
  static const modifiedSourceUrl = 'https://github.com/xdd123xdd-sys/kfzs';

  /// Prominent notice that this is a modified version (AGPL-3.0 §5a).
  static const modifiedNotice = '本版本为上游项目的修改版';

  static const deepseekPlatform = 'https://platform.deepseek.com/api_keys';
  static const remoteConsole = 'https://dsh.r2049.cn/app';

  /// 空分助手 Remote's upstream, credited under the 空分助手 Remote card as its GitHub
  /// handle and name.
  static const remoteProject = 'liguobao/ds-harness-remote';
  static const remoteProjectUrl = 'https://github.com/$remoteProject';
}
