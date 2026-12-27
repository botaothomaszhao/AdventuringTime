import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:latlong2/latlong.dart';

import 'views/latlon_grid.dart';

/// 本机 AI 接口的地图预览：Web Mercator 投影、瓦片拼接与读图辅助叠加。
/// 纯投影函数与渲染分离，像素换算和渲染共用同一套公式。

const double maxMercatorLat = 85.0511287798066;

double normalizeLongitude(double lon) {
  var v = (lon + 180) % 360;
  if (v < 0) v += 360;
  return v - 180;
}

double lonToWorldX(double lon, double worldSize) => (lon + 180) / 360 * worldSize;

double latToWorldY(double lat, double worldSize) {
  final clamped = lat.clamp(-maxMercatorLat, maxMercatorLat).toDouble();
  final rad = clamped * math.pi / 180;
  final y = (1 - math.log(math.tan(rad) + 1 / math.cos(rad)) / math.pi) / 2;
  return y * worldSize;
}

double worldXToLon(double x, double worldSize) => x / worldSize * 360 - 180;

double worldYToLat(double y, double worldSize) {
  final v = (y / worldSize).clamp(0.0, 1.0);
  final n = math.pi * (1 - 2 * v);
  return math.atan((math.exp(n) - math.exp(-n)) / 2) * 180 / math.pi;
}

/// 一次地图预览的中心、缩放级别与正方形边长（像素）。
class MapPreviewSpec {
  final LatLng center;
  final int zoom;
  final int size;

  const MapPreviewSpec({required this.center, required this.zoom, required this.size});

  double get worldSize => 256.0 * (1 << zoom);

  double get centerWorldX => lonToWorldX(center.longitude, worldSize);

  double get centerWorldY => latToWorldY(center.latitude, worldSize);

  /// 经纬度对应的预览图像素位置（可能超出 [0, size]）。
  Offset latLonToPixel(LatLng point) {
    final world = worldSize;
    final dLon = normalizeLongitude(point.longitude - center.longitude);
    final dx = dLon / 360 * world;
    final dy = latToWorldY(point.latitude, world) - centerWorldY;
    return Offset(dx + size / 2, dy + size / 2);
  }

  /// 预览图像素位置对应的 WGS-84 坐标；与 [latLonToPixel] 互逆。
  LatLng pixelToLatLng(double px, double py) {
    final world = worldSize;
    final x = centerWorldX + (px - size / 2);
    final y = centerWorldY + (py - size / 2);
    final lat = worldYToLat(y, world).clamp(-maxMercatorLat, maxMercatorLat).toDouble();
    return LatLng(lat, normalizeLongitude(worldXToLon(x, world)));
  }
}

/// 需要拼接的一张瓦片：x 已按世界副本回绕，left/top 是它在预览图中的目标位置（可能略超出画面）。
class MapPreviewTile {
  final int z;
  final int x;
  final int y;
  final double left;
  final double top;

  const MapPreviewTile({
    required this.z,
    required this.x,
    required this.y,
    required this.left,
    required this.top,
  });
}

List<MapPreviewTile> previewTiles(MapPreviewSpec spec) {
  final left = spec.centerWorldX - spec.size / 2;
  final top = spec.centerWorldY - spec.size / 2;
  final n = 1 << spec.zoom;
  final size = spec.size.toDouble();
  final minTx = (left / 256).floor();
  final maxTx = ((left + size) / 256).ceil() - 1;
  final minTy = math.max(0, (top / 256).floor());
  final maxTy = math.min(n - 1, ((top + size) / 256).ceil() - 1);
  final out = <MapPreviewTile>[];
  for (var ty = minTy; ty <= maxTy; ty++) {
    for (var tx = minTx; tx <= maxTx; tx++) {
      var wx = tx % n;
      if (wx < 0) wx += n;
      out.add(MapPreviewTile(
        z: spec.zoom,
        x: wx,
        y: ty,
        left: tx * 256 - left,
        top: ty * 256 - top,
      ));
    }
  }
  return out;
}

typedef TileBytesLoader = Future<Uint8List> Function(int z, int x, int y);

/// 按当前瓦片源署名；未知源使用通用署名。
String tileAttributionFor(String template) {
  final lower = template.toLowerCase();
  if (lower.contains('openstreetmap')) return '© OpenStreetMap contributors';
  if (lower.contains('arcgisonline')) return 'Esri';
  return '地图数据 © 瓦片源';
}

class MapPreviewRenderer {
  final TileBytesLoader loadTile;

  const MapPreviewRenderer({required this.loadTile});

  Future<Uint8List> render(MapPreviewSpec spec, {String attribution = '© OpenStreetMap contributors'}) async {
    final tiles = previewTiles(spec);
    if (tiles.isEmpty) throw StateError('预览范围内没有有效瓦片');
    final decoded = <String, ui.Image>{};
    final images = <ui.Image>[];
    try {
      for (final t in tiles) {
        final key = '${t.z}/${t.x}/${t.y}';
        if (decoded.containsKey(key)) continue;
        final bytes = await loadTile(t.z, t.x, t.y);
        final codec = await ui.instantiateImageCodec(bytes);
        final frame = await codec.getNextFrame();
        final image = frame.image;
        decoded[key] = image;
        images.add(image);
      }

      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final size = spec.size.toDouble();
      canvas.drawRect(
        ui.Rect.fromLTWH(0, 0, size, size),
        ui.Paint()..color = const ui.Color(0xFFE9E9E9),
      );
      for (final t in tiles) {
        final image = decoded['${t.z}/${t.x}/${t.y}']!;
        canvas.drawImageRect(
          image,
          ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
          ui.Rect.fromLTWH(t.left, t.top, 256, 256),
          ui.Paint()..filterQuality = ui.FilterQuality.medium,
        );
      }
      canvas.save();
      canvas.clipRect(ui.Rect.fromLTWH(0, 0, size, size));
      _paintGrid(canvas, spec);
      _paintCenterMarker(canvas, spec);
      _paintAttribution(canvas, spec, attribution);
      canvas.restore();
      final picture = recorder.endRecording();
      final output = await picture.toImage(spec.size, spec.size);
      try {
        final data = await output.toByteData(format: ui.ImageByteFormat.png);
        if (data == null) throw StateError('PNG 编码失败');
        return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      } finally {
        output.dispose();
        picture.dispose();
      }
    } finally {
      for (final image in images) {
        image.dispose();
      }
    }
  }
}

void _paintGrid(ui.Canvas canvas, MapPreviewSpec spec) {
  final pxPerDeg = spec.worldSize / 360;
  final step = gridStepDeg(pxPerDeg);
  if (step <= 0) return;
  final size = spec.size.toDouble();
  final north = spec.pixelToLatLng(size / 2, 0).latitude;
  final south = spec.pixelToLatLng(size / 2, size).latitude;
  final line = ui.Paint()
    ..color = const ui.Color(0x55000000)
    ..strokeWidth = 1;
  final style = TextStyle(
    color: const ui.Color(0xCC000000),
    fontSize: 11,
    shadows: const [ui.Shadow(color: ui.Color(0xE6FFFFFF), blurRadius: 2)],
  );

  void label(String text, double x, double y) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: ui.TextDirection.ltr,
    )..layout();
    if (x + tp.width < 0 || x > size || y + tp.height < 0 || y > size) return;
    canvas.drawRect(
      ui.Rect.fromLTWH(x, y, tp.width, tp.height).inflate(1),
      ui.Paint()..color = const ui.Color(0x88FFFFFF),
    );
    tp.paint(canvas, ui.Offset(x, y));
  }

  // 纬线：标注贴在左缘
  for (var lat = (south / step).ceilToDouble() * step; lat <= north + step * 1e-6; lat += step) {
    final y = spec.latLonToPixel(LatLng(lat, spec.center.longitude)).dy;
    if (y < 0 || y > size) continue;
    canvas.drawLine(ui.Offset(0, y), ui.Offset(size, y), line);
    label(gridLabel(lat, step, 'N', 'S'), 2, y + 1);
  }

  // 经线：标注贴顶缘，跨 ±180 时沿用连续世界经度
  final halfSpan = size / 2 / pxPerDeg;
  final meridians = gridMeridians(spec.center.longitude, halfSpan + step, step);
  for (final lng in meridians) {
    final x = (lng - spec.center.longitude) * pxPerDeg + size / 2;
    if (x < 0 || x > size) continue;
    canvas.drawLine(ui.Offset(x, 0), ui.Offset(x, size), line);
    label(gridLabel(normalizeLongitude(lng), step, 'E', 'W'), x + 2, 2);
  }
}

void _paintCenterMarker(ui.Canvas canvas, MapPreviewSpec spec) {
  final c = ui.Offset(spec.size / 2, spec.size / 2);
  final halo = ui.Paint()
    ..color = const ui.Color(0xFFFFFFFF)
    ..style = ui.PaintingStyle.stroke
    ..strokeWidth = 4;
  final core = ui.Paint()
    ..color = const ui.Color(0xFFD32F2F)
    ..style = ui.PaintingStyle.stroke
    ..strokeWidth = 2;
  for (final paint in [halo, core]) {
    canvas.drawCircle(c, 9, paint);
    canvas.drawLine(c - const ui.Offset(17, 0), c + const ui.Offset(17, 0), paint);
    canvas.drawLine(c - const ui.Offset(0, 17), c + const ui.Offset(0, 17), paint);
  }
}

void _paintAttribution(ui.Canvas canvas, MapPreviewSpec spec, String attribution) {
  if (attribution.trim().isEmpty) return;
  final tp = TextPainter(
    text: TextSpan(
      text: attribution,
      style: const TextStyle(color: ui.Color(0xDD000000), fontSize: 11),
    ),
    textDirection: ui.TextDirection.ltr,
  )..layout();
  final x = 4.0;
  final y = spec.size - tp.height - 4;
  canvas.drawRect(
    ui.Rect.fromLTWH(x - 2, y - 1, tp.width + 4, tp.height + 2),
    ui.Paint()..color = const ui.Color(0xB3FFFFFF),
  );
  tp.paint(canvas, ui.Offset(x, y));
}
