import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

/// 展开瓦片模板 URL，规则与 flutter_map 的 TileLayer 保持一致。
String expandTileUrl(String template, int z, int x, int y, {List<String> subdomains = const []}) {
  var url = template
      .replaceAll('{z}', z.toString())
      .replaceAll('{x}', x.toString())
      .replaceAll('{y}', y.toString());
  if (subdomains.isNotEmpty && url.contains('{s}')) {
    final s = subdomains[(x + y + z) % subdomains.length];
    url = url.replaceAll('{s}', s);
  }
  if (url.contains('{r}')) url = url.replaceAll('{r}', '@2x');
  return url;
}

/// 磁盘缓存文件路径：tiles/<z>/<x>/<y>.png。
File cachedTileFile(Directory cacheDir, int z, int x, int y) =>
    File(p.join(cacheDir.path, '$z', '$x', '$y.png'));

/// 瓦片来源标记文件路径：同目录 .src。
File cachedTileSourceFile(Directory cacheDir, int z, int x, int y) =>
    File(p.join(cacheDir.path, '$z', '$x', '$y.src'));

bool _isOtherSource(String source, File sourceFile) {
  if (!sourceFile.existsSync()) return true;
  return sourceFile.readAsStringSync().trim() != source.trim();
}

/// 读取或下载单张瓦片字节，并按现有规则写磁盘缓存：
/// 异源缓存仅在 overwriteMismatched 开启时重下覆盖，覆盖失败回退旧缓存。
Future<Uint8List> loadCachedTileBytes({
  required String url,
  required String source,
  required File cacheFile,
  required File sourceFile,
  bool overwriteMismatched = false,
  Map<String, String> headers = const {},
}) async {
  final cached = cacheFile.existsSync();
  final stale = cached && overwriteMismatched && _isOtherSource(source, sourceFile);
  if (cached && !stale) {
    return cacheFile.readAsBytes();
  }
  try {
    final resp = await http.get(Uri.parse(url), headers: headers);
    if (resp.statusCode != 200) {
      throw Exception('tile http ${resp.statusCode}: $url');
    }
    final bytes = resp.bodyBytes;
    await cacheFile.parent.create(recursive: true);
    await cacheFile.writeAsBytes(bytes, flush: true);
    await sourceFile.writeAsString(source, flush: true);
    return bytes;
  } catch (_) {
    // 覆盖失败（如离线）时仍用旧缓存，保证已缓存区域可看。
    if (!cached) rethrow;
    return cacheFile.readAsBytes();
  }
}

/// 通知地图重载瓦片（清除缓存后调用）。
final StreamController<void> tileReset = StreamController<void>.broadcast();

/// 删除瓦片磁盘缓存，并清空 Flutter 内存图像缓存、通知地图重载。
/// 只删磁盘不清内存缓存的话，已解码的旧瓦片仍会按 URL 命中，看起来像没清。
Future<void> clearTileCache(Directory cacheDir) async {
  if (await cacheDir.exists()) {
    await cacheDir.delete(recursive: true);
  }
  PaintingBinding.instance.imageCache
    ..clear()
    ..clearLiveImages();
  tileReset.add(null);
}

/// 瓦片磁盘缓存 TileProvider：命中磁盘直接读，未命中下载后写入缓存。
/// 离线时命中缓存可正常显示。
class DiskCachedTileProvider extends TileProvider {
  final Directory cacheDir;

  /// 开启后，缓存瓦片若来自其他瓦片源（[TileCoordinates] 旁的 `.src` 标记不符），
  /// 浏览到时重新下载并覆盖；关闭时缓存瓦片始终优先。
  bool overwriteMismatched = false;

  DiskCachedTileProvider({required this.cacheDir});

  @override
  bool get supportsCancelLoading => false;

  File _fileFor(TileCoordinates c) => cachedTileFile(cacheDir, c.z, c.x, c.y);

  /// 记录瓦片下载时所用瓦片源（URL 模板）的标记文件。
  File _sourceFileFor(TileCoordinates c) => cachedTileSourceFile(cacheDir, c.z, c.x, c.y);

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    return _CachedTileImage(
      url: expandTileUrl(options.urlTemplate ?? '', coordinates.z, coordinates.x, coordinates.y,
          subdomains: options.subdomains),
      source: options.urlTemplate ?? '',
      cacheFile: _fileFor(coordinates),
      sourceFile: _sourceFileFor(coordinates),
      overwriteMismatched: overwriteMismatched,
      headers: headers,
    );
  }
}

class _CachedTileImage extends ImageProvider<_CachedTileImage> {
  final String url;
  final String source;
  final File cacheFile;
  final File sourceFile;
  final bool overwriteMismatched;
  final Map<String, String> headers;

  _CachedTileImage({
    required this.url,
    required this.source,
    required this.cacheFile,
    required this.sourceFile,
    required this.overwriteMismatched,
    this.headers = const {},
  });

  @override
  Future<_CachedTileImage> obtainKey(ImageConfiguration configuration) async => this;

  @override
  ImageStreamCompleter loadImage(_CachedTileImage key, ImageDecoderCallback decode) {
    return OneFrameImageStreamCompleter(_load(decode));
  }

  Future<ImageInfo> _load(ImageDecoderCallback decode) async {
    final bytes = await loadCachedTileBytes(
      url: url,
      source: source,
      cacheFile: cacheFile,
      sourceFile: sourceFile,
      overwriteMismatched: overwriteMismatched,
      headers: headers,
    );
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    final codec = await decode(buffer);
    final frame = await codec.getNextFrame();
    return ImageInfo(image: frame.image);
  }

  @override
  bool operator ==(Object other) => other is _CachedTileImage && other.url == url;

  @override
  int get hashCode => url.hashCode;
}
