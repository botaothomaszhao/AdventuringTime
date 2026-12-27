import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:adventuring_time/ai_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

void main() {
  group('地图预览投影', () {
    test('经纬度与像素在多个缩放级别往返一致', () {
      for (final zoom in [3, 16, 19]) {
        final spec = MapPreviewSpec(center: const LatLng(30.2587, 120.1489), zoom: zoom, size: 1024);
        final center = spec.pixelToLatLng(512, 512);
        expect(center.latitude, closeTo(30.2587, 1e-9));
        expect(center.longitude, closeTo(120.1489, 1e-9));

        final point = spec.pixelToLatLng(612, 412);
        final back = spec.latLonToPixel(point);
        expect(back.dx, closeTo(612, 1e-5));
        expect(back.dy, closeTo(412, 1e-5));
      }
    });

    test('像素偏移方向正确', () {
      final spec = MapPreviewSpec(center: const LatLng(30.25, 120.15), zoom: 17, size: 1024);
      final center = spec.pixelToLatLng(512, 512);
      final right = spec.pixelToLatLng(612, 512);
      final down = spec.pixelToLatLng(512, 612);
      expect(right.longitude, greaterThan(center.longitude));
      expect(right.latitude, closeTo(center.latitude, 1e-12));
      expect(down.latitude, lessThan(center.latitude));
      expect(down.longitude, closeTo(center.longitude, 1e-12));
    });

    test('经度归一化与世界副本回绕', () {
      expect(normalizeLongitude(370), closeTo(10, 1e-9));
      expect(normalizeLongitude(-190), closeTo(170, 1e-9));
      expect(normalizeLongitude(180), -180);
      expect(normalizeLongitude(-180), -180);

      final spec = MapPreviewSpec(center: const LatLng(0, 179.9), zoom: 3, size: 1024);
      final tiles = previewTiles(spec);
      expect(tiles.every((t) => t.x >= 0 && t.x < 8), isTrue);
      expect(tiles.map((t) => t.x).toSet(), containsAll([6, 7, 0, 1]));
      expect(tiles.map((t) => '${t.x}/${t.y}').toSet().length, tiles.length);
    });

    test('由中心与尺寸推导的瓦片覆盖整个视口', () {
      final spec = MapPreviewSpec(center: const LatLng(30.2587, 120.1489), zoom: 16, size: 1024);
      final tiles = previewTiles(spec);
      expect(tiles, isNotEmpty);
      final minLeft = tiles.map((t) => t.left).reduce((a, b) => a < b ? a : b);
      final minTop = tiles.map((t) => t.top).reduce((a, b) => a < b ? a : b);
      final maxRight = tiles.map((t) => t.left + 256).reduce((a, b) => a > b ? a : b);
      final maxBottom = tiles.map((t) => t.top + 256).reduce((a, b) => a > b ? a : b);
      expect(minLeft, lessThanOrEqualTo(0));
      expect(minTop, lessThanOrEqualTo(0));
      expect(maxRight, greaterThanOrEqualTo(1024));
      expect(maxBottom, greaterThanOrEqualTo(1024));
    });

    test('纬度有效边界裁剪', () {
      final spec = MapPreviewSpec(center: const LatLng(84.9, 10), zoom: 3, size: 1024);
      expect(previewTiles(spec).every((t) => t.y >= 0 && t.y < 8), isTrue);
      final bottom = spec.pixelToLatLng(512, 1024);
      expect(bottom.latitude, greaterThanOrEqualTo(-90));
      final top = MapPreviewSpec(center: const LatLng(84.9, 10), zoom: 3, size: 1024).pixelToLatLng(512, 0);
      expect(top.latitude, lessThanOrEqualTo(maxMercatorLat + 1e-9));
    });
  });

  testWidgets('地图预览渲染输出带中心标记的 PNG', (tester) async {
    await tester.runAsync(() async {
      final tile = await _solidPng(0x22, 0x88, 0x44);
      final spec = MapPreviewSpec(center: const LatLng(30.25, 120.15), zoom: 16, size: 256);
      final png = await MapPreviewRenderer(loadTile: (z, x, y) async => tile).render(spec);
      expect(png.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);

      final codec = await ui.instantiateImageCodec(png);
      final frame = await codec.getNextFrame();
      final image = frame.image;
      expect(image.width, 256);
      expect(image.height, 256);
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final rgba = data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final center = (128 * 256 + 128) * 4;
      expect(rgba[center], greaterThan(150));
      expect(rgba[center + 1], lessThan(150));
      image.dispose();
    });
  });
}

Future<Uint8List> _solidPng(int r, int g, int b) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(
    const ui.Rect.fromLTWH(0, 0, 256, 256),
    ui.Paint()..color = ui.Color.fromARGB(255, r, g, b),
  );
  final image = await recorder.endRecording().toImage(256, 256);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}
