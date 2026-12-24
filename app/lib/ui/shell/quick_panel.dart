// 快捷入口: the panel a left swipe over the chat pulls in from the right, the
// sessions drawer's mirror. It lists destinations the drawer already has and
// opens them the way the drawer does; what each page requires stays with the
// page. Which ones and in what order: 设置 › 界面 (quick_panel_items_sheet.dart).

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/l10n.dart';
import '../../state/chat_reveal.dart';
// ignore: unused_import
import '../../state/quick_panel_state.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/pressable.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'drawer/drawer_destination.dart';

/// A destination as 快捷入口 and its settings show it, by the name and the
/// glyph its other ways in use.
extension DrawerDestinationLook on DrawerDestination {
  IconData get icon => switch (this) {
    DrawerDestination.web => AppIcons.webApp,
    DrawerDestination.remote => AppIcons.remoteHosts,
    DrawerDestination.plugins => AppIcons.plugin,
    DrawerDestination.engine => AppIcons.engine,
    DrawerDestination.settings => AppIcons.settings,
    DrawerDestination.settingsSearch => AppIcons.search,
    DrawerDestination.features => AppIcons.allFeatures,
  };

  String label(L10n l10n) => switch (this) {
    DrawerDestination.web => l10n.commonWeb,
    DrawerDestination.remote => l10n.commonRemoteHost,
    DrawerDestination.plugins => l10n.hubPlugins,
    DrawerDestination.engine => l10n.hubSettingsEngine,
    DrawerDestination.settings => l10n.commonSettings,
    DrawerDestination.settingsSearch => l10n.searchSettingsHint,
    DrawerDestination.features => l10n.hubSettingsAllFeatures,
  };
}

class QuickPanel extends ConsumerWidget {
  const QuickPanel({super.key, required this.motion, required this.onOpen, this.onClose, this.sessionId});

  /// The conversation open behind it: used for chat-reveal dismissal.
  final String? sessionId;

  /// The panel's 0 → 1 animation, for its glass ([SlidingGlass]).
  final Animation<double> motion;
  final ValueChanged<DrawerDestination> onOpen;

  /// Slides the panel away (it moves out of the way of what it opened in the window).
  final VoidCallback? onClose;

  /// Short labels need less than the drawer's 320.
  static const width = 260.0;

  static const _radius = BorderRadius.only(
    topLeft: Radius.circular(AppShape.xl),
    bottomLeft: Radius.circular(AppShape.xl),
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // A turn picked in its trajectory (here, or on the page opened over it):
    // the chat is where it is read.
    ref.listen(chatRevealProvider, (_, reveal) {
      if (reveal != null && reveal.toTurn && reveal.sessionId == sessionId) onClose?.call();
    });
    final content = Material(
      type: MaterialType.transparency,
      child: SafeArea(
        left: false,
        child: const _ShortcutListPage(),
      ),
    );
    return SlidingGlass(motion: motion, tier: GlassTier.sheet, borderRadius: _radius, child: content);
  }
}

/// A row on the drawer's grid: the highlight's edge at 10, the glyph at 20.
// ignore: unused_element
class _Row extends StatelessWidget {
  const _Row({required this.destination, required this.onTap});

  final DrawerDestination destination;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = destination.label(context.l10n);
    return Semantics(
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: Pressable(
        scale: 0.985,
        behavior: HitTestBehavior.translucent,
        child: InkWell(
          key: ValueKey('quick-panel-${destination.name}'),
          onTap: onTap,
          splashFactory: rowSplash(context),
          customBorder: Squircle.border(AppShape.md),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                children: [
                  Icon(destination.icon, size: 20, color: theme.colorScheme.onSurfaceVariant),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, height: 1.4),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const _appShortcutChannel = MethodChannel('dsh/app');
final Map<String, Future<Uint8List?>> _appIconCache = {};

Future<Uint8List?> _loadAppIcon(String packageName) => _appIconCache.putIfAbsent(packageName, () async {
  try {
    return await _appShortcutChannel.invokeMethod<Uint8List>('appIcon', {'package': packageName});
  } catch (_) {
    return null;
  }
});

class _AppShortcut {
  const _AppShortcut({required this.packageName, required this.label});

  final String packageName;
  final String label;

  Map<String, Object?> toJson() => {'package': packageName, 'label': label};

  static _AppShortcut? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final pkg = raw['package'];
    final label = raw['label'];
    if (pkg is! String || pkg.trim().isEmpty) return null;
    final name = label is String ? label.trim() : '';
    return _AppShortcut(packageName: pkg.trim(), label: name.isEmpty ? pkg.trim() : name);
  }
}

class _InstalledApp {
  const _InstalledApp({required this.packageName, required this.label});

  final String packageName;
  final String label;
}

const _defaultAppShortcuts = <_AppShortcut>[
  _AppShortcut(packageName: 'com.ss.android.ugc.aweme', label: '抖音'),
  _AppShortcut(packageName: 'com.tencent.mobileqq', label: 'QQ'),
  _AppShortcut(packageName: 'com.tencent.mm', label: '微信'),
  _AppShortcut(packageName: 'com.xingin.xhs', label: '小红书'),
  _AppShortcut(packageName: 'com.smile.gifmaker', label: '快手'),
  _AppShortcut(packageName: 'com.phoenix.read', label: '红果短剧'),
  _AppShortcut(packageName: 'com.deepseek.chat', label: 'DeepSeek'),
  _AppShortcut(packageName: 'com.larus.nova', label: '豆包'),
  _AppShortcut(packageName: 'com.taobao.taobao', label: '淘宝'),
];

class _ShortcutListPage extends StatefulWidget {
  const _ShortcutListPage();

  @override
  State<_ShortcutListPage> createState() => _ShortcutListPageState();
}

class _ShortcutListPageState extends State<_ShortcutListPage> {
  static const _prefsKey = 'quick_panel_app_shortcuts_v1';

  final List<_AppShortcut> _items = [..._defaultAppShortcuts];
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw != null) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final stored = [for (final item in decoded) ?_AppShortcut.fromJson(item)];
          if (mounted) {
            setState(() {
              _items
                ..clear()
                ..addAll(stored);
              _loaded = true;
            });
          }
          return;
        }
      }
    } catch (_) {}
    if (mounted) setState(() => _loaded = true);
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, jsonEncode([for (final item in _items) item.toJson()]));
    } catch (_) {}
  }

  Future<void> _addApp() async {
    List<_InstalledApp> apps;
    try {
      final raw = await _appShortcutChannel.invokeListMethod<Object?>('installedApps') ?? const <Object?>[];
      apps = [
        for (final item in raw)
          if (item is Map && item['package'] is String && item['label'] is String)
            _InstalledApp(packageName: item['package'] as String, label: item['label'] as String),
      ];
    } catch (_) {
      apps = const [];
    }
    if (!mounted) return;
    if (apps.isEmpty) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('没有读取到可添加的应用'), duration: Duration(seconds: 2)),
      );
      return;
    }
    final picked = await showAppSheet<_InstalledApp>(
      context,
      isScrollControlled: true,
      builder: (_) => _AppPickerSheet(apps: apps, added: {for (final item in _items) item.packageName}),
    );
    if (picked == null || !mounted) return;
    if (_items.any((item) => item.packageName == picked.packageName)) return;
    setState(() => _items.add(_AppShortcut(packageName: picked.packageName, label: picked.label)));
    await _persist();
  }

  Future<void> _removeApp(_AppShortcut app) async {
    if (!mounted) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showAppDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text('移除「${app.label}」？'),
          content: const Text('移除后可点右上角 + 重新添加。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(context.l10n.commonCancel)),
            FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(context.l10n.commonDelete)),
          ],
        ),
      ).then((ok) {
        if (ok == true && mounted) {
          setState(() => _items.removeWhere((item) => item.packageName == app.packageName));
          _persist();
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 8, 10),
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    '思考久了 放松放松',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleLarge,
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('quick-panel-add-app'),
                tooltip: '添加应用',
                onPressed: _addApp,
                icon: const Icon(AppIcons.add, size: 20),
                color: theme.colorScheme.primary,
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        ),
        Expanded(
          child: !_loaded
              ? const Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)))
              : ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  children: [
                    if (_items.isEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 16, 10, 16),
                        child: Text(
                          '点右上角 + 添加常用应用',
                          style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                        ),
                      )
                    else
                      for (final app in _items)
                        _AppShortcutRow(app: app, onLongPress: () => _removeApp(app)),
                  ],
                ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 13),
          child: Text(
            '点击右上角添加 长按删除',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
          ),
        ),
      ],
    );
  }
}

Future<void> _launchApp(BuildContext context, _AppShortcut app) async {
  var launched = false;
  try {
    launched = await _appShortcutChannel.invokeMethod<bool>('openApp', {'package': app.packageName}) == true;
  } catch (_) {}
  if (launched || !context.mounted) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    SnackBar(content: Text('未安装${app.label}'), duration: const Duration(seconds: 2)),
  );
}

class _AppShortcutRow extends StatelessWidget {
  const _AppShortcutRow({required this.app, required this.onLongPress});

  final _AppShortcut app;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      label: app.label,
      onTap: () => _launchApp(context, app),
      onLongPress: onLongPress,
      excludeSemantics: true,
      child: Pressable(
        scale: 0.985,
        behavior: HitTestBehavior.translucent,
        child: InkWell(
          key: ValueKey('quick-panel-app-${app.packageName}'),
          onTap: () => _launchApp(context, app),
          onLongPress: onLongPress,
          splashFactory: rowSplash(context),
          customBorder: Squircle.border(AppShape.md),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                children: [
                  _AppIcon(packageName: app.packageName, size: 20),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      app.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, height: 1.4),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AppIcon extends StatelessWidget {
  const _AppIcon({required this.packageName, this.size = 20});

  final String packageName;
  final double size;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: _loadAppIcon(packageName),
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        if (bytes != null && bytes.isNotEmpty) {
          return ClipRRect(
            borderRadius: BorderRadius.circular(size * 0.2),
            child: Image.memory(
              bytes,
              width: size,
              height: size,
              gaplessPlayback: true,
              filterQuality: FilterQuality.medium,
            ),
          );
        }
        if (snapshot.connectionState == ConnectionState.waiting) {
          return SizedBox(width: size, height: size, child: const CircularProgressIndicator(strokeWidth: 1.6));
        }
        return Icon(AppIcons.openWith, size: size, color: Theme.of(context).colorScheme.onSurfaceVariant);
      },
    );
  }
}

class _AppPickerSheet extends StatefulWidget {
  const _AppPickerSheet({required this.apps, required this.added});

  final List<_InstalledApp> apps;
  final Set<String> added;

  @override
  State<_AppPickerSheet> createState() => _AppPickerSheetState();
}

class _AppPickerSheetState extends State<_AppPickerSheet> {
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final query = _query.trim().toLowerCase();
    final items = widget.apps
        .where(
          (app) =>
              query.isEmpty ||
              app.label.toLowerCase().contains(query) ||
              app.packageName.toLowerCase().contains(query),
        )
        .toList(growable: false);
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.72,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 10, 8),
            child: Row(
              children: [
                Expanded(child: Text('添加应用到快捷入口', style: theme.textTheme.titleLarge)),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(AppIcons.close, size: 20),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: TextField(
              controller: _search,
              onChanged: (value) => setState(() => _query = value),
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: '搜索应用名称或包名',
                prefixIcon: Icon(AppIcons.search, size: 18, color: dsh.textTertiary),
                isDense: true,
                filled: true,
                fillColor: colors.onSurface.withValues(alpha: 0.05),
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          Expanded(
            child: items.isEmpty
                ? Center(
                    child: Text(
                      '没有找到匹配的应用',
                      style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
                    itemCount: items.length,
                    itemBuilder: (context, index) {
                      final app = items[index];
                      final added = widget.added.contains(app.packageName);
                      return ListTile(
                        key: ValueKey('app-picker-${app.packageName}'),
                        dense: true,
                        leading: _AppIcon(packageName: app.packageName, size: 28),
                        title: Text(app.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                          app.packageName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                        ),
                        trailing: added
                            ? Text('已添加', style: theme.textTheme.labelSmall?.copyWith(color: colors.primary))
                            : null,
                        onTap: added ? null : () => Navigator.of(context).pop(app),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
