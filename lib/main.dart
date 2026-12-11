import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';

const photos = MethodChannel('png_lossless/photos');

void main() => runApp(const PngLosslessApp());

class PngLosslessApp extends StatelessWidget {
  const PngLosslessApp({super.key});

  @override
  Widget build(BuildContext context) => const CupertinoApp(
        title: 'PNG 无损压缩',
        debugShowCheckedModeBanner: false,
        home: PngHome(),
      );
}

enum Preset {
  fast('快速'),
  balanced('均衡'),
  max('最高');

  const Preset(this.label);
  final String label;
}

enum JobMode {
  files('存到文件'),
  photos('保存到照片'),
  replace('保留压缩版，删除原图');

  const JobMode(this.label);
  final String label;
}

class PhotoItem {
  PhotoItem(Map<dynamic, dynamic> item)
      : id = item['id'] as String,
        name = item['name'] as String,
        date = item['date'] as int? ?? 0,
        replaceable = item['replaceable'] == true;

  final String id, name;
  final int date;
  final bool replaceable;

  String get dateLabel {
    if (date == 0) return '无拍摄日期';
    return DateTime.fromMillisecondsSinceEpoch(
      date,
    ).toString().substring(0, 16);
  }
}

class PngHome extends StatefulWidget {
  const PngHome({super.key});

  @override
  State<PngHome> createState() => _PngHomeState();
}

class _PngHomeState extends State<PngHome> with WidgetsBindingObserver {
  var _items = <PhotoItem>[];
  final _selected = <String>{};
  var _preset = Preset.max;
  var _mode = JobMode.files;
  var _authorization = 'notDetermined';
  var _ready = <String>[];
  var _warnings = <String>[];
  var _status = '';
  String? _pending;
  var _phase = '';
  var _done = 0, _total = 0;
  var _scanning = false, _busy = false, _cancelRequested = false;
  var _icloud = false, _canExport = false;

  bool get _locked => _busy || _scanning || _pending != null;
  bool get _allowed =>
      _authorization == 'authorized' || _authorization == 'limited';
  bool get _canReplace => _authorization == 'authorized';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    photos.setMethodCallHandler((call) async {
      if (!mounted || call.method != 'progress') return;
      final args = call.arguments as Map<dynamic, dynamic>;
      setState(() {
        _phase = args['label'] as String;
        _done = args['done'] as int;
        _total = args['total'] as int;
      });
    });
    _scan();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    photos.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_locked) _scan();
  }

  Future<Map<dynamic, dynamic>> _call(
    String method, [
    Map<String, Object?>? args,
  ]) async =>
      (await photos.invokeMethod<Map<dynamic, dynamic>>(method, args)) ?? {};

  Future<void> _scan({bool request = false}) async {
    if (_locked) return;
    setState(() => _scanning = true);
    try {
      final response = await _call('scan', {'request': request});
      final results = response['items'] as List<dynamic>? ?? [];
      final loaded =
          results.map((e) => PhotoItem(e as Map<dynamic, dynamic>)).toList();
      if (!mounted) return;
      setState(() {
        _authorization = response['authorization'] as String? ?? 'unavailable';
        if (!_canReplace && _mode == JobMode.replace) {
          _mode = JobMode.files;
          _selected.clear();
        }
        _items = loaded;
        _selected.retainAll(
          loaded.where(_selectable).map((item) => item.id).toSet(),
        );
      });
    } catch (e) {
      _showError(e);
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  bool _selectable(PhotoItem item) =>
      _mode != JobMode.replace || item.replaceable;

  void _changeMode(JobMode value) {
    if (_locked ||
        value == _mode ||
        (value == JobMode.replace && !_canReplace)) {
      return;
    }
    setState(() {
      if (value == JobMode.replace || _mode == JobMode.replace) {
        _selected.clear();
      }
      _mode = value;
    });
  }

  void _showError(Object error) {
    if (!mounted) return;
    setState(
      () => _status = error is PlatformException
          ? (error.message ?? '操作失败。')
          : '无法与 iOS 照片服务通信。',
    );
  }

  void _markBusy(String phase, int total) {
    setState(() {
      _busy = true;
      _cancelRequested = false;
      _phase = phase;
      _done = 0;
      _total = total;
    });
  }

  List<String> _strings(Map<dynamic, dynamic> result, String key) =>
      List<String>.from(result[key] as List<dynamic>? ?? []);

  Future<void> _start() async {
    if (_locked ||
        !_allowed ||
        _selected.isEmpty ||
        (_mode == JobMode.replace && !_canReplace)) {
      return;
    }
    final ids = _items
        .where((item) => _selectable(item) && _selected.contains(item.id))
        .map((item) => item.id)
        .toList();
    if (ids.isEmpty) return;
    _markBusy('正在准备', ids.length);
    try {
      final result = await _call('run', {
        'ids': ids,
        'mode': _mode.name,
        'preset': _preset.name,
        'network': _icloud,
      });
      if (!mounted) return;
      final saved = result['saved'] as int? ?? 0;
      final failed = result['failed'] as int? ?? 0;
      final unchanged = result['unchanged'] as int? ?? 0;
      final bytes = _formatBytes(result['savedBytes'] as int? ?? 0);
      final outcome = result['cancelled'] == true ? '已取消' : '完成';
      setState(() {
        _pending = result['token'] as String?;
        _ready = _strings(result, 'ready');
        _warnings = _strings(result, 'warnings');
        if (_mode == JobMode.files) _canExport = saved > 0;
        _status = '$outcome：保存 $saved 项，未缩小或不支持 $unchanged 项，失败 $failed 项。'
            '压缩阶段共减少 $bytes。此步骤未删除原图。';
      });
    } catch (e) {
      _showError(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _formatBytes(int size) {
    if (size >= 1024 * 1024) {
      final mb = (size / (1024 * 1024)).toStringAsFixed(2);
      return '$mb MiB';
    }
    if (size >= 1024) {
      final kb = (size / 1024).toStringAsFixed(1);
      return '$kb KiB';
    }
    return '$size B';
  }

  Future<void> _cancel() async {
    if (!_busy || _cancelRequested || _phase == '等待系统确认删除') return;
    setState(() => _cancelRequested = true);
    await _iosAction('cancel');
  }

  Future<void> _keepBoth() async {
    final token = _pending;
    if (token == null || _busy) return;
    _markBusy('保留原图', 0);
    try {
      await photos.invokeMethod<void>('abandon', {'token': token});
      if (!mounted) return;
      setState(() {
        _pending = null;
        _ready = [];
        _status = '已保留原图和已经保存的压缩版。';
      });
    } catch (e) {
      _showError(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmDeletion() async {
    final token = _pending;
    final length = _ready.length;
    if (token == null || _busy || length == 0) return;
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (context) => CupertinoAlertDialog(
        title: Text('删除 $length 张原图？'),
        content: const Text(
          '请先在「照片」中确认这些原图都来自个人图库，不在 iCloud 共享照片图库。'
          'iOS 不保证 App 能辨认共享图库。继续后会复查文件，再显示 iOS 的删除确认。'
          '压缩版有新的照片 ID，不能继承编辑历史、共享关联与手动顺序。',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('不删除'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('已确认都是个人图库，继续'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || _pending != token || _busy) return;
    _markBusy('删除前重新校验', length);
    var shouldRefresh = false;
    try {
      final report = await _call('deleteVerified', {
        'token': token,
        'personalLibraryConfirmed': true,
      });
      if (!mounted) return;
      final deleted = report['deleted'] as int? ?? 0;
      final skipped = report['skipped'] as int? ?? 0;
      setState(() {
        _pending = null;
        _ready = [];
        _selected.clear();
        _warnings = _strings(report, 'warnings');
        _status = '已移除 $deleted 张原图，保留 $skipped 张未通过复查或未移除的原图。'
            'App 不会清理「最近删除」。';
      });
      shouldRefresh = true;
    } catch (e) {
      _showError(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (shouldRefresh) await _scan();
  }

  Future<void> _iosAction(String action) async {
    try {
      await photos.invokeMethod<void>(action);
    } catch (e) {
      _showError(e);
    }
  }

  Widget _option(BuildContext context, JobMode mode, String caption) {
    final current = _mode == mode;
    final allowed = mode != JobMode.replace || _canReplace;
    final color = !allowed
        ? CupertinoColors.inactiveGray
        : current
            ? CupertinoColors.activeBlue
            : CupertinoColors.label.resolveFrom(context);
    return CupertinoButton(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
      onPressed: !_locked && allowed ? () => _changeMode(mode) : null,
      child: Row(
        children: [
          Icon(
            current
                ? CupertinoIcons.check_mark_circled_solid
                : CupertinoIcons.circle,
            size: 19,
            color: color,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              mode.label,
              style: TextStyle(color: color, fontSize: 15),
            ),
          ),
          Text(
            caption,
            style: TextStyle(
              color: CupertinoColors.secondaryLabel.resolveFrom(context),
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }

  void _showReady() {
    showCupertinoModalPopup<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Container(
          height: 360,
          color: CupertinoColors.systemBackground.resolveFrom(context),
          child: Column(
            children: [
              CupertinoButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('关闭清单'),
              ),
              Expanded(
                child: ListView.builder(
                  itemCount: _ready.length,
                  itemBuilder: (_, index) => Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 6,
                    ),
                    child: Text(_ready[index]),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final muted = CupertinoColors.secondaryLabel.resolveFrom(context);
    final selected = _selected.length;
    final count = _items.length;
    final verified = _ready.length;
    final position = _total == 0 ? '' : ' $_done/$_total';
    const header = TextStyle(fontSize: 17, fontWeight: FontWeight.w600);
    final subtitle = TextStyle(color: muted, fontSize: 13, height: 1.4);
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        middle: const Text('PNG 无损压缩'),
        trailing: _scanning
            ? const CupertinoActivityIndicator()
            : CupertinoButton(
                padding: EdgeInsets.zero,
                onPressed: _locked ? null : () => _scan(),
                child: const Icon(
                  CupertinoIcons.refresh,
                  semanticLabel: '刷新照片',
                ),
              ),
      ),
      child: SafeArea(
        child: CustomScrollView(
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(20, 15, 20, 5),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '共 $count 张可访问的 PNG',
                      style: const TextStyle(
                        fontSize: 21,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      _allowed
                          ? (_authorization == 'limited'
                              ? '当前为有限照片权限，仅显示你授权的照片；替换需要完整访问。'
                              : '打开或返回 App 会重新扫描。仅处理你勾选的 PNG 原始资源。')
                          : '需要允许访问照片，才能扫描 PNG 原始资源。',
                      style: subtitle,
                    ),
                    if (!_allowed)
                      CupertinoButton.filled(
                        onPressed: _locked
                            ? null
                            : (_authorization == 'notDetermined'
                                ? () => _scan(request: true)
                                : () => _iosAction('settings')),
                        child: Text(
                          _authorization == 'notDetermined'
                              ? '允许访问照片'
                              : '打开系统设置',
                        ),
                      ),
                    if (_authorization == 'limited')
                      CupertinoButton(
                        onPressed:
                            _locked ? null : () => _iosAction('settings'),
                        child: const Text('在系统设置中调整照片权限'),
                      ),
                    const SizedBox(height: 16),
                    const Text('压缩档位', style: header),
                    const SizedBox(height: 8),
                    CupertinoSlidingSegmentedControl<Preset>(
                      groupValue: _preset,
                      children: {
                        for (final preset in Preset.values)
                          preset: Padding(
                            padding: const EdgeInsets.all(5),
                            child: Text(preset.label),
                          ),
                      },
                      onValueChanged: (value) {
                        if (!_locked && value != null) {
                          setState(() => _preset = value);
                        }
                      },
                    ),
                    const SizedBox(height: 5),
                    Text('档位只调整耗时与文件大小，不影响画质。最高档耗时较长；不更小就跳过。', style: subtitle),
                    const SizedBox(height: 14),
                    const Text('压缩结果', style: header),
                    _option(context, JobMode.files, '仅另存'),
                    _option(context, JobMode.photos, '保留原图'),
                    _option(context, JobMode.replace, '需要逐批确认'),
                    if (_mode == JobMode.replace)
                      Text(
                        '先保存并核验压缩版，再确认删除。会尝试继承拍摄时间、位置、收藏和可编辑的普通相册。不能复制原照片 ID、完整编辑记录、标题/人物/回忆、手动排序或共享关联。编辑过、已知共享或无法复核的原图不会替换。',
                        style: subtitle,
                      ),
                    Row(
                      children: [
                        const Expanded(child: Text('允许下载仅在 iCloud 的原图')),
                        CupertinoSwitch(
                          value: _icloud,
                          onChanged: _locked
                              ? null
                              : (v) => setState(() => _icloud = v),
                        ),
                      ],
                    ),
                    if (_busy) ...[
                      Row(
                        children: [
                          const CupertinoActivityIndicator(),
                          const SizedBox(width: 8),
                          Expanded(child: Text('$_phase$position')),
                        ],
                      ),
                      if (_phase != '等待系统确认删除')
                        CupertinoButton(
                          onPressed: _cancelRequested ? null : _cancel,
                          child: Text(
                            _cancelRequested ? '正在取消，当前操作结束后停止' : '取消',
                          ),
                        ),
                    ] else
                      CupertinoButton.filled(
                        onPressed: !_locked && _allowed && selected > 0
                            ? _start
                            : null,
                        child: Text(
                          _mode == JobMode.replace
                              ? '压缩并核验 $selected 张（暂不删除）'
                              : '压缩已选 $selected 张',
                        ),
                      ),
                    if (_status.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(_status, style: subtitle),
                    ],
                    if (_warnings.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(_warnings.join('\n'), style: subtitle),
                      ),
                    if (_pending != null) ...[
                      const SizedBox(height: 10),
                      Text('$verified 张压缩版已通过核验。原图仍在。', style: header),
                      CupertinoButton(
                        onPressed: _busy ? null : _showReady,
                        child: const Text('查看待删除原图清单'),
                      ),
                      CupertinoButton(
                        onPressed: _busy ? null : _keepBoth,
                        child: const Text('保留原图和压缩版'),
                      ),
                      CupertinoButton(
                        onPressed: _busy ? null : _confirmDeletion,
                        child: const Text(
                          '审阅并确认删除原图',
                          style: TextStyle(
                            color: CupertinoColors.destructiveRed,
                          ),
                        ),
                      ),
                    ],
                    if (_canExport)
                      CupertinoButton(
                        onPressed: _locked ? null : () => _iosAction('export'),
                        child: const Text('导出最近一批到「文件」'),
                      ),
                    if (_items.isNotEmpty)
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text('选择照片', style: header),
                          if (_mode != JobMode.replace)
                            CupertinoButton(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                              onPressed: _locked
                                  ? null
                                  : () => setState(() {
                                        if (_selected.length == count) {
                                          _selected.clear();
                                        } else {
                                          _selected.addAll(
                                            _items.map((item) => item.id),
                                          );
                                        }
                                      }),
                              child: Text(selected == count ? '取消全选' : '全选'),
                            )
                          else
                            CupertinoButton(
                              onPressed: _locked || selected == 0
                                  ? null
                                  : () => setState(_selected.clear),
                              child: const Text('清空选择'),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 22),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate((context, index) {
                  final item = _items[index];
                  final active = _selected.contains(item.id);
                  final enabled = !_locked && _selectable(item);
                  final date = item.dateLabel;
                  final unavailable =
                      _mode == JobMode.replace && !item.replaceable
                          ? ' · 不可替换'
                          : '';
                  return CupertinoButton(
                    key: ValueKey(item.id),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 6,
                    ),
                    onPressed: !enabled
                        ? null
                        : () => setState(() {
                              if (active) {
                                _selected.remove(item.id);
                              } else {
                                _selected.add(item.id);
                              }
                            }),
                    child: Row(
                      children: [
                        Icon(
                          active
                              ? CupertinoIcons.check_mark_circled_solid
                              : CupertinoIcons.circle,
                          color: enabled
                              ? CupertinoColors.activeBlue
                              : CupertinoColors.inactiveGray,
                          size: 19,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.name,
                                overflow: TextOverflow.ellipsis,
                                maxLines: 1,
                                style: TextStyle(
                                  color: enabled
                                      ? CupertinoColors.label.resolveFrom(
                                          context,
                                        )
                                      : muted,
                                  fontSize: 15,
                                ),
                              ),
                              Text('$date$unavailable', style: subtitle),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                }, childCount: count),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
