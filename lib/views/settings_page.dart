import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../ai_server.dart';
import '../geo_search.dart';
import '../providers.dart';
import '../storage.dart';
import '../sync.dart';
import '../sync_server.dart';
import '../tile_cache.dart';
import '../version.dart';

/// 设置：瓦片源、搜索服务、局域网同步、数据目录、关于。
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  late final TextEditingController _tileUrl;
  late final TextEditingController _portCtrl;
  late final TextEditingController _addrCtrl;
  late final TextEditingController _aiPortCtrl;
  bool _saved = false;
  String? _service;
  SyncServer? _server;
  bool _serverBusy = false;
  bool _syncing = false;
  String _syncStatus = '';
  List<String> _ips = const [];

  static const _presets = {
    'OSM 镜像 openstreetmap.de（墙内可用，推荐）': defaultTileUrl,
    'Esri 街道图（墙内可用，中国高缩放无数据）':
        'https://server.arcgisonline.com/ArcGIS/rest/services/World_Street_Map/MapServer/tile/{z}/{y}/{x}',
    'Esri 卫星图（墙内可用）':
        'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}',
    'OpenStreetMap 官方（需墙外）':
        'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
  };

  @override
  void initState() {
    super.initState();
    _tileUrl = TextEditingController();
    _portCtrl = TextEditingController();
    _addrCtrl = TextEditingController();
    _aiPortCtrl = TextEditingController();
    _loadPrefs();
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final port = prefs.getInt('syncPort') ?? 8024;
    _portCtrl.text = '$port';
    _addrCtrl.text = prefs.getString('syncAddress') ?? '';
    _aiPortCtrl.text = '${prefs.getInt('aiApiPort') ?? 8025}';
    if (Platform.isWindows) {
      _ips = await _lanIps();
    }
    if (mounted) setState(() {});
  }

  Future<List<String>> _lanIps() async {
    final out = <String>[];
    for (final i in await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false)) {
      for (final a in i.addresses) {
        if (!a.isLoopback) out.add(a.address);
      }
    }
    return out;
  }

  Future<void> _startServer(int port) async {
    setState(() => _serverBusy = true);
    try {
      final s = SyncServer(port, onChange: _onSyncDataChanged);
      await s.start();
      _server = s;
      setState(() {});
    } finally {
      setState(() => _serverBusy = false);
    }
  }

  /// 服务器收到推送并写盘后：使人物/数据缓存失效，回到主界面即显示新数据。
  void _onSyncDataChanged(String? personId) {
    ref.invalidate(peopleProvider);
    if (personId != null) {
      ref.invalidate(personDataProvider(personId));
      ref.invalidate(mediaListProvider(personId));
      ref.invalidate(referencedMediaIdsProvider(personId));
    }
  }

  Future<void> _stopServer() async {
    setState(() => _serverBusy = true);
    try {
      await _server?.stop();
      _server = null;
      setState(() {});
    } finally {
      setState(() => _serverBusy = false);
    }
  }

  Future<void> _doSync() async {
    final addr = _addrCtrl.text.trim();
    if (addr.isEmpty) {
      setState(() => _syncStatus = '请输入服务器地址（IP:端口）');
      return;
    }
    setState(() {
      _syncing = true;
      _syncStatus = '同步中…';
    });
    try {
      final base = addr.startsWith('http://') ? addr : 'http://$addr';
      final remote = HttpSyncRemote(base);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('syncAddress', addr);
      final root = await resolveDataRoot();
      final app = AppRepository(Directory(p.join(root.path, 'people')));
      final result = await syncAll(app, remote);
      var pulled = 0, pushed = 0, deleted = 0;
      for (final s in result.values) {
        pulled += s.pulled;
        pushed += s.pushed;
        deleted += s.deleted;
      }
      // 使受影响人物的数据与媒体缓存全部失效（含非当前人物），回到主界面即时生效。
      ref.invalidate(peopleProvider);
      for (final pid in result.keys) {
        ref.invalidate(personDataProvider(pid));
        ref.invalidate(mediaListProvider(pid));
        ref.invalidate(referencedMediaIdsProvider(pid));
      }
      if (!mounted) return;
      setState(() => _syncStatus = '同步完成：拉取 $pulled / 推送 $pushed / 删除 $deleted');
    } catch (e) {
      if (!mounted) return;
      setState(() => _syncStatus = '同步失败：$e');
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  @override
  void dispose() {
    _tileUrl.dispose();
    _portCtrl.dispose();
    _addrCtrl.dispose();
    _aiPortCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tile = ref.watch(tileUrlProvider).maybeWhen(data: (u) => u, orElse: () => '');
    if (!_saved && _tileUrl.text.isEmpty) {
      _tileUrl.text = tile;
    }
    final root = ref.watch(dataRootProvider).maybeWhen(data: (d) => d.path, orElse: () => '');
    final currentService = _service ?? ref.watch(geocodeServiceProvider).maybeWhen(data: (s) => s, orElse: () => 'photon');
    final aiState = ref.watch(aiServerProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('地图瓦片源', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          Text('如遇部分地区放大后不可用，可尝试更换瓦片源。自定义模板须为 WGS-84 Web Mercator。',
              style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (final e in _presets.entries)
                ActionChip(
                  avatar: _tileUrl.text == e.value
                      ? const Icon(Icons.check, size: 16)
                      : null,
                  label: Text(e.key),
                  onPressed: () {
                    setState(() {
                      _tileUrl.text = e.value;
                      _saved = false;
                    });
                  },
                ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _tileUrl,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: '瓦片模板 URL',
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: () async {
                    await setTileUrl(_tileUrl.text.trim());
                    ref.invalidate(tileUrlProvider);
                    setState(() => _saved = true);
                    if (!mounted) return;
                    ScaffoldMessenger.of(context)
                        .showSnackBar(const SnackBar(content: Text('已保存并生效')));
                  },
                  child: const Text('保存瓦片源'),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: () async {
                  final dir = await getApplicationSupportDirectory();
                  await clearTileCache(Directory(p.join(dir.path, 'tiles')));
                  if (!mounted) return;
                  ScaffoldMessenger.of(context)
                      .showSnackBar(const SnackBar(content: Text('瓦片缓存已清除')));
                },
                child: const Text('清除瓦片缓存'),
              ),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('瓦片缓存自动更新'),
            subtitle: const Text('开启后，浏览到来自其他瓦片源的缓存瓦片时重新下载并覆盖；关闭则缓存瓦片始终优先',
                style: TextStyle(fontSize: 12)),
            value: ref
                .watch(tileCacheOverwriteProvider)
                .maybeWhen(data: (v) => v, orElse: () => false),
            onChanged: (v) async {
              await setTileCacheOverwrite(v);
              ref.invalidate(tileCacheOverwriteProvider);
            },
          ),
          const Divider(height: 32),
          const Text('地图叠加', style: TextStyle(fontWeight: FontWeight.bold)),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('显示经纬度网格'),
            subtitle: const Text('步长随缩放自动切换（30° 至 0.001°），并标注度数',
                style: TextStyle(fontSize: 12)),
            value: ref.watch(latLonGridProvider).maybeWhen(data: (v) => v, orElse: () => false),
            onChanged: (v) async {
              await setLatLonGrid(v);
              ref.invalidate(latLonGridProvider);
            },
          ),
          const Divider(height: 32),
          const Text('地址搜索服务', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          Text('Photon（默认，墙内可用）；Nominatim 为 OSM 官方服务，墙内可能超时。',
              style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
          const SizedBox(height: 8),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'photon', label: Text('Photon')),
              ButtonSegment(value: 'nominatim', label: Text('Nominatim')),
            ],
            selected: {currentService ?? 'photon'},
            onSelectionChanged: (s) async {
              await setGeocodeService(s.first);
              ref.invalidate(geocodeServiceProvider);
              setState(() => _service = s.first);
              if (!mounted) return;
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('搜索服务已切换')));
            },
          ),
          if (Platform.isWindows) ...[
            const Divider(height: 32),
            const Text('本机 AI 接口', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 4),
            Text('仅监听 127.0.0.1，供本机 AI 使用：AI 用现有搜索定位大致范围，读取应用渲染的地图预览确定具体地点，再提交坐标创建行程。不新增外部服务，接口说明见 docs/AI-API.md。',
                style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  aiState.running
                      ? '运行中（127.0.0.1:${aiState.port}）'
                      : aiState.busy
                          ? '正在启动…'
                          : '未运行',
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
                const Spacer(),
                Switch(
                  value: aiState.running || aiState.busy,
                  onChanged: aiState.busy
                      ? null
                      : (v) async {
                          final port = int.tryParse(_aiPortCtrl.text.trim()) ?? 0;
                          await ref.read(aiServerProvider.notifier).setEnabled(v, port: port);
                        },
                ),
              ],
            ),
            if (aiState.error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(aiState.error!, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.error)),
              ),
            TextField(
              controller: _aiPortCtrl,
              enabled: !aiState.running && !aiState.busy,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: '本机 AI 接口端口（默认 8025，运行中不可改）',
              ),
            ),
            const SizedBox(height: 4),
            Text('接口地址：http://127.0.0.1:${aiState.running ? aiState.port : _aiPortCtrl.text.trim()}',
                style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ],
          const Divider(height: 32),
          const Text('局域网同步', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          Text('Windows 端作为服务器（默认端口 8024），其他设备输入 IP:端口 后点同步。'
              '双向并集合并，冲突以较新版本为准，被覆盖版本自动进备份。',
              style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
          const SizedBox(height: 8),
          if (Platform.isWindows) ...[
            Row(
              children: [
                Text(_server != null ? '服务器运行中（端口 ${_portCtrl.text}）' : '服务器未运行',
                    style: const TextStyle(fontWeight: FontWeight.w500)),
                const Spacer(),
                FilledButton(
                  onPressed: _serverBusy
                      ? null
                      : () async {
                          if (_server != null) {
                            await _stopServer();
                          } else {
                            await _startServer(int.tryParse(_portCtrl.text.trim()) ?? 8024);
                          }
                        },
                  child: Text(_server != null ? '停止服务器' : '启动服务器'),
                ),
              ],
            ),
            TextField(
              controller: _portCtrl,
              enabled: _server == null,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                labelText: '端口',
              ),
            ),
            if (_ips.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text('本机 IP：${_ips.join('  /  ')}',
                  style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ],
            const SizedBox(height: 8),
          ],
          TextField(
            controller: _addrCtrl,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              labelText: '服务器地址（IP:端口）',
              hintText: '192.168.1.5:8024',
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _syncing ? null : _doSync,
                  icon: const Icon(Icons.sync),
                  label: Text(_syncing ? '同步中…' : '立即同步'),
                ),
              ),
            ],
          ),
          if (_syncStatus.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(_syncStatus,
                style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ],
          const Divider(height: 32),
          const Text('数据目录', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text('当前：$root'),
          const SizedBox(height: 8),
          TextField(
            onSubmitted: (v) async {
              await setDataRoot(v.trim().isEmpty ? null : v.trim());
              ref.invalidate(dataRootProvider);
            },
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              labelText: '修改数据目录（留空恢复默认）',
            ),
          ),
          const Divider(height: 32),
          const Text('关于', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text('探索的时光 Adventuring Time v$appVersion\n'
              '纯本地足迹地图：轨迹、长期地点、行程合集。\n'
              '数据格式：GPX + atrip 扩展。'),
          const SizedBox(height: 8),
          InkWell(
            onTap: () => launchUrl(Uri.parse('https://github.com/botaothomaszhao/AdventuringTime')),
            child: const Text('项目主页：https://github.com/botaothomaszhao/AdventuringTime',
                style: TextStyle(color: Colors.blue, decoration: TextDecoration.underline)),
          ),
        ],
      ),
    );
  }
}
