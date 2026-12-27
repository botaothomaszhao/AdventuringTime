import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_map.dart';
import 'geo_search.dart';
import 'models.dart';
import 'providers.dart';
import 'storage.dart';
import 'tile_cache.dart';
import 'version.dart';

/// 本机 AI 行程录入接口：只监听 127.0.0.1，HTTP 层与业务依赖分离，便于测试。

class AiApiException implements Exception {
  final int status;
  final String message;

  const AiApiException(this.status, this.message);

  @override
  String toString() => message;
}

class AiPersonBrief {
  final String id;
  final String name;

  const AiPersonBrief({required this.id, required this.name});
}

class AiTripPlace {
  final String name;
  final String? desc;
  final LatLng latLng;
  final DateTime time;
  final TimePrecision precision;

  const AiTripPlace({
    required this.name,
    required this.desc,
    required this.latLng,
    required this.time,
    required this.precision,
  });
}

class AiTripDraft {
  final String personId;
  final String name;
  final String? description;
  final DateTime? startDate;
  final DateTime? endDate;
  final String? startEventId;
  final String? endEventId;
  final List<AiTripPlace> places;

  const AiTripDraft({
    required this.personId,
    required this.name,
    required this.description,
    required this.startDate,
    required this.endDate,
    required this.startEventId,
    required this.endEventId,
    required this.places,
  });
}

/// 长期地点（行程可选作起/终点）。
class AiEventBrief {
  final String id;
  final String name;
  final String? desc;
  final LatLng latLng;
  final DateTime? time;
  final TimePrecision? precision;

  const AiEventBrief({
    required this.id,
    required this.name,
    required this.desc,
    required this.latLng,
    required this.time,
    required this.precision,
  });
}

class AiCreatedPlace {
  final String id;
  final String name;
  final LatLng latLng;
  final DateTime time;
  final TimePrecision precision;

  const AiCreatedPlace({
    required this.id,
    required this.name,
    required this.latLng,
    required this.time,
    required this.precision,
  });
}

class AiCreatedTrip {
  final String tripId;
  final String tripName;
  final List<AiCreatedPlace> places;

  const AiCreatedTrip({required this.tripId, required this.tripName, required this.places});
}

typedef AiPeopleLoader = Future<List<AiPersonBrief>> Function();
typedef AiEventsLoader = Future<List<AiEventBrief>> Function(String personId);
typedef AiPlaceSearcher = Future<List<GeoResult>> Function(String query);
typedef AiMapPreviewer = Future<Uint8List> Function(MapPreviewSpec spec);
typedef AiTripCreator = Future<AiCreatedTrip> Function(AiTripDraft draft);

const int _maxBodyBytes = 64 * 1024;
const int _maxPlaces = 200;

final RegExp _dayPattern = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final RegExp _monthPattern = RegExp(r'^(\d{4})-(\d{2})$');
final RegExp _yearPattern = RegExp(r'^(\d{4})$');

String _trimmedText(Object? value, String field, {bool required = false}) {
  if (value == null) {
    if (required) throw AiApiException(400, '$field 必须是非空字符串');
    return '';
  }
  if (value is! String) throw AiApiException(400, '$field 必须是字符串');
  final text = value.trim();
  if (required && text.isEmpty) throw AiApiException(400, '$field 必须是非空字符串');
  return text;
}

String? _optionalText(Object? value, String field) {
  final text = _trimmedText(value, field);
  return text.isEmpty ? null : text;
}

double _requireNumber(Object? value, String field) {
  if (value is! num || !value.isFinite) {
    throw AiApiException(400, '$field 必须是数字');
  }
  return value.toDouble();
}

double? _optionalNumber(Object? value, String field) {
  if (value == null) return null;
  if (value is String) {
    final text = value.trim();
    if (text.isEmpty) return null;
    final parsed = double.tryParse(text);
    if (parsed == null || !parsed.isFinite) throw AiApiException(400, '$field 必须是数字');
    return parsed;
  }
  if (value is! num || !value.isFinite) throw AiApiException(400, '$field 必须是数字');
  return value.toDouble();
}

int? _optionalInt(Object? value, String field) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) {
    if (!value.isFinite || value != value.roundToDouble()) {
      throw AiApiException(400, '$field 必须是整数');
    }
    return value.toInt();
  }
  if (value is String) {
    final text = value.trim();
    if (text.isEmpty) return null;
    final parsed = int.tryParse(text);
    if (parsed == null) throw AiApiException(400, '$field 必须是整数');
    return parsed;
  }
  throw AiApiException(400, '$field 必须是整数');
}

DateTime _checkedDate(int year, int month, int day, String field) {
  if (year < 1 || year > 9999) throw AiApiException(400, '$field 年份超出范围');
  final dt = DateTime(year, month, day);
  if (dt.year != year || dt.month != month || dt.day != day) {
    throw AiApiException(400, '$field 不是合法日期');
  }
  return dt;
}

DateTime _parseFullDate(Object? value, String field) {
  if (value is! String) throw AiApiException(400, '$field 必须是 YYYY-MM-DD 日期字符串');
  final m = _dayPattern.firstMatch(value.trim());
  if (m == null) throw AiApiException(400, '$field 必须是 YYYY-MM-DD 日期字符串');
  return _checkedDate(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!), field);
}

DateTime? _parseOptionalFullDate(Object? value, String field) {
  if (value == null) return null;
  return _parseFullDate(value, field);
}

(DateTime, TimePrecision) _parsePlaceTime(Object? value, String field) {
  if (value is! String) throw AiApiException(400, '$field 必须是 YYYY、YYYY-MM 或 YYYY-MM-DD 字符串');
  final text = value.trim();
  final day = _dayPattern.firstMatch(text);
  if (day != null) {
    return (_checkedDate(int.parse(day[1]!), int.parse(day[2]!), int.parse(day[3]!), field), TimePrecision.day);
  }
  final month = _monthPattern.firstMatch(text);
  if (month != null) {
    return (_checkedDate(int.parse(month[1]!), int.parse(month[2]!), 1, field), TimePrecision.month);
  }
  final year = _yearPattern.firstMatch(text);
  if (year != null) {
    return (_checkedDate(int.parse(year[1]!), 1, 1, field), TimePrecision.year);
  }
  throw AiApiException(400, '$field 必须是 YYYY、YYYY-MM 或 YYYY-MM-DD 字符串');
}

String _two(int v) => v.toString().padLeft(2, '0');

/// 行程/地点时间对外输出格式，与输入精度一致。
String formatAiTime(DateTime time, TimePrecision precision) {
  final year = '${time.year}'.padLeft(4, '0');
  switch (precision) {
    case TimePrecision.year:
      return year;
    case TimePrecision.month:
      return '$year-${_two(time.month)}';
    case TimePrecision.day:
      return '$year-${_two(time.month)}-${_two(time.day)}';
  }
}

/// 校验并解析 POST /api/ai/trips 请求体。
AiTripDraft parseAiTripDraft(Object? raw) {
  if (raw is! Map<String, dynamic>) throw const AiApiException(400, '请求体必须是 JSON 对象');
  final personId = _trimmedText(raw['personId'], 'personId', required: true);

  final tripRaw = raw['trip'];
  if (tripRaw is! Map<String, dynamic>) throw const AiApiException(400, 'trip 必须是对象');
  final name = _trimmedText(tripRaw['name'], 'trip.name', required: true);
  final description = _optionalText(tripRaw['description'], 'trip.description');
  final providedStart = _parseOptionalFullDate(tripRaw['startDate'], 'trip.startDate');
  final providedEnd = _parseOptionalFullDate(tripRaw['endDate'], 'trip.endDate');
  final startEventId = _optionalText(tripRaw['startEventId'], 'trip.startEventId');
  final endEventId = _optionalText(tripRaw['endEventId'], 'trip.endEventId');

  final placesRaw = raw['places'];
  if (placesRaw is! List) throw const AiApiException(400, 'places 必须是数组');
  if (placesRaw.isEmpty) throw const AiApiException(400, 'places 不能为空');
  if (placesRaw.length > _maxPlaces) {
    throw const AiApiException(400, 'places 最多 $_maxPlaces 项');
  }
  final places = <AiTripPlace>[];
  for (var i = 0; i < placesRaw.length; i++) {
    final item = placesRaw[i];
    final prefix = 'places[$i]';
    if (item is! Map<String, dynamic>) throw AiApiException(400, '$prefix 必须是对象');
    final placeName = _trimmedText(item['name'], '$prefix.name', required: true);
    final lat = _requireNumber(item['lat'], '$prefix.lat');
    final lon = _requireNumber(item['lon'], '$prefix.lon');
    if (lat < -90 || lat > 90) throw AiApiException(400, '$prefix.lat 超出范围 [-90, 90]');
    if (lon < -180 || lon > 180) throw AiApiException(400, '$prefix.lon 超出范围 [-180, 180]');
    final (time, precision) = _parsePlaceTime(item['time'], '$prefix.time');
    final desc = _optionalText(item['desc'], '$prefix.desc');
    places.add(AiTripPlace(
      name: placeName,
      desc: desc,
      latLng: LatLng(lat, lon),
      time: time,
      precision: precision,
    ));
  }

  var startDate = providedStart;
  var endDate = providedEnd;
  if (startDate == null || endDate == null) {
    var first = places.first.time;
    var last = places.first.time;
    for (final place in places.skip(1)) {
      if (place.time.isBefore(first)) first = place.time;
      if (place.time.isAfter(last)) last = place.time;
    }
    startDate ??= first;
    endDate ??= last;
  }
  if (startDate.isAfter(endDate)) {
    throw const AiApiException(400, 'trip.startDate 不能晚于 trip.endDate');
  }

  return AiTripDraft(
    personId: personId,
    name: name,
    description: description,
    startDate: startDate,
    endDate: endDate,
    startEventId: startEventId,
    endEventId: endEventId,
    places: places,
  );
}

/// 该人物全部长期地点（life.gpx + 各行程内 isEvent），按 id 去重；与手动行程选择器一致。
List<Waypoint> aiLongTermEvents(PersonData data) {
  final seen = <String>{};
  final out = <Waypoint>[];
  void addAll(Iterable<Waypoint> waypoints) {
    for (final w in waypoints) {
      if (w.isEvent && seen.add(w.id)) out.add(w);
    }
  }

  addAll(data.life.waypoints);
  for (final trip in data.trips) {
    addAll(trip.gpx.waypoints);
  }
  return out;
}

/// 校验地图预览参数（GET 查询参数与 POST JSON 数字通用）。
MapPreviewSpec parsePreviewSpec({Object? lat, Object? lon, Object? zoom, Object? size}) {
  final latValue = _optionalNumber(lat, 'lat');
  final lonValue = _optionalNumber(lon, 'lon');
  if (latValue == null) throw const AiApiException(400, 'lat 必须是数字');
  if (lonValue == null) throw const AiApiException(400, 'lon 必须是数字');
  if (latValue < -maxMercatorLat || latValue > maxMercatorLat) {
    throw const AiApiException(400, 'lat 超出地图有效范围');
  }
  if (lonValue < -180 || lonValue > 180) throw const AiApiException(400, 'lon 超出范围 [-180, 180]');
  final z = _optionalInt(zoom, 'zoom') ?? 16;
  if (z < 3 || z > 19) throw const AiApiException(400, 'zoom 超出范围 [3, 19]');
  final s = _optionalInt(size, 'size') ?? 1024;
  if (s < 256 || s > 1280) throw const AiApiException(400, 'size 超出范围 [256, 1280]');
  return MapPreviewSpec(center: LatLng(latValue, lonValue), zoom: z, size: s);
}

double _round7(double v) => (v * 1e7).roundToDouble() / 1e7;

class AiApiServer {
  final int requestedPort;
  final AiPeopleLoader listPeople;
  final AiEventsLoader listEvents;
  final AiPlaceSearcher searchPlaces;
  final AiMapPreviewer renderMap;
  final AiTripCreator createTrip;
  HttpServer? _server;

  AiApiServer({
    required this.requestedPort,
    required this.listPeople,
    required this.listEvents,
    required this.searchPlaces,
    required this.renderMap,
    required this.createTrip,
  });

  bool get running => _server != null;

  int get port => _server?.port ?? requestedPort;

  Future<void> start() async {
    if (_server != null) return;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, requestedPort);
    _server = server;
    server.listen(_handle);
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      await _route(req, res);
    } on AiApiException catch (e) {
      _writeError(res, e.status, e.message);
    } catch (e) {
      _writeError(res, 500, '服务器内部错误：$e');
    } finally {
      try {
        await res.close();
      } catch (_) {
        // 客户端提前断开时忽略关闭异常。
      }
    }
  }

  Future<void> _route(HttpRequest req, HttpResponse res) async {
    final segs = req.uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segs.length == 3 && segs[0] == 'api' && segs[1] == 'ai') {
      switch (segs[2]) {
        case 'ping':
          _requireMethod(req, 'GET');
          _json(res, 200, {'ok': true, 'name': 'AdventuringTime', 'version': appVersion, 'api': 1});
          return;
        case 'people':
          _requireMethod(req, 'GET');
          final people = await listPeople();
          _json(res, 200, {
            'people': [
              for (final person in people) {'id': person.id, 'name': person.name},
            ],
          });
          return;
        case 'events':
          _requireMethod(req, 'GET');
          final personId = (req.uri.queryParameters['personId'] ?? '').trim();
          if (personId.isEmpty) throw const AiApiException(400, 'personId 不能为空');
          List<AiEventBrief> events;
          try {
            events = await listEvents(personId);
          } on AiApiException {
            rethrow;
          } catch (e) {
            throw AiApiException(500, '读取长期地点失败：$e');
          }
          _json(res, 200, {
            'events': [
              for (final event in events)
                {
                  'id': event.id,
                  'name': event.name,
                  'desc': event.desc,
                  'lat': event.latLng.latitude,
                  'lon': event.latLng.longitude,
                  'time': event.time == null || event.precision == null
                      ? null
                      : formatAiTime(event.time!, event.precision!),
                  'precision': event.precision?.wire,
                },
            ],
          });
          return;
        case 'search':
          _requireMethod(req, 'GET');
          final q = (req.uri.queryParameters['q'] ?? '').trim();
          if (q.isEmpty) throw const AiApiException(400, 'q 不能为空');
          List<GeoResult> results;
          try {
            results = await searchPlaces(q);
          } catch (e) {
            throw AiApiException(502, '搜索失败：$e');
          }
          _json(res, 200, {
            'results': [
              for (final r in results) {'name': r.name, 'lat': r.lat, 'lon': r.lon},
            ],
          });
          return;
        case 'map':
          _requireMethod(req, 'GET');
          final qp = req.uri.queryParameters;
          final spec = parsePreviewSpec(
            lat: qp['lat'],
            lon: qp['lon'],
            zoom: qp['zoom'],
            size: qp['size'],
          );
          Uint8List png;
          try {
            png = await renderMap(spec);
          } catch (e) {
            throw AiApiException(502, '地图预览失败：$e');
          }
          res.statusCode = 200;
          res.headers.set(HttpHeaders.contentTypeHeader, 'image/png');
          res.add(png);
          return;
        case 'trips':
          _requireMethod(req, 'POST');
          final body = await _readJsonObject(req);
          final draft = parseAiTripDraft(body);
          AiCreatedTrip created;
          try {
            created = await createTrip(draft);
          } on AiApiException {
            rethrow;
          } catch (e) {
            throw AiApiException(500, '保存失败：$e');
          }
          _json(res, 201, {
            'ok': true,
            'tripId': created.tripId,
            'tripName': created.tripName,
            'startEventId': draft.startEventId,
            'endEventId': draft.endEventId,
            'places': [
              for (final place in created.places)
                {
                  'id': place.id,
                  'name': place.name,
                  'lat': place.latLng.latitude,
                  'lon': place.latLng.longitude,
                  'time': formatAiTime(place.time, place.precision),
                  'precision': place.precision.wire,
                },
            ],
          });
          return;
      }
    }
    if (segs.length == 4 && segs[0] == 'api' && segs[1] == 'ai' && segs[2] == 'map' && segs[3] == 'pick') {
      _requireMethod(req, 'POST');
      final body = await _readJsonObject(req);
      final spec = parsePreviewSpec(
        lat: body['lat'],
        lon: body['lon'],
        zoom: body['zoom'],
        size: body['size'],
      );
      final x = _requireNumber(body['x'], 'x');
      final y = _requireNumber(body['y'], 'y');
      if (x < 0 || x > spec.size || y < 0 || y > spec.size) {
        throw AiApiException(400, 'x/y 超出图片范围 [0, ${spec.size}]');
      }
      final point = spec.pixelToLatLng(x, y);
      _json(res, 200, {
        'lat': _round7(point.latitude),
        'lon': _round7(normalizeLongitude(point.longitude)),
      });
      return;
    }
    throw const AiApiException(404, 'not found');
  }

  void _requireMethod(HttpRequest req, String method) {
    if (req.method != method) throw const AiApiException(405, 'method not allowed');
  }

  Future<Map<String, dynamic>> _readJsonObject(HttpRequest req) async {
    if (req.contentLength > _maxBodyBytes) throw const AiApiException(400, '请求体过大');
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in req) {
      total += chunk.length;
      if (total > _maxBodyBytes) throw const AiApiException(400, '请求体过大');
      builder.add(chunk);
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(builder.takeBytes()));
    } catch (_) {
      throw const AiApiException(400, 'JSON 格式错误');
    }
    if (decoded is! Map<String, dynamic>) throw const AiApiException(400, '请求体必须是 JSON 对象');
    return decoded;
  }
}

void _json(HttpResponse res, int status, Object body) {
  res.statusCode = status;
  res.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
  res.write(jsonEncode(body));
}

void _writeError(HttpResponse res, int status, String message) {
  try {
    _json(res, status, {'error': message});
  } catch (_) {
    // 响应已开始写出时忽略，避免吞掉原始异常。
  }
}

/// 本机 AI 接口的运行状态。
class AiServerState {
  final bool running;
  final bool busy;
  final int port;
  final String? error;

  const AiServerState({this.running = false, this.busy = false, this.port = 8025, this.error});
}

final aiServerProvider = NotifierProvider<AiServerNotifier, AiServerState>(AiServerNotifier.new);

/// 应用级服务控制器：常驻应用生命周期，设置页只负责开关与端口。
class AiServerNotifier extends Notifier<AiServerState> {
  AiApiServer? _server;
  Future<void> _writeQueue = Future<void>.value();

  @override
  AiServerState build() => const AiServerState();

  /// 启动应用时按偏好恢复运行。
  Future<void> initFromPrefs() async {
    if (!Platform.isWindows || _server != null) return;
    final prefs = await SharedPreferences.getInstance();
    final port = prefs.getInt('aiApiPort') ?? 8025;
    state = AiServerState(port: port);
    if (prefs.getBool('aiApiEnabled') ?? false) {
      await _start(port);
    }
  }

  Future<void> setEnabled(bool enabled, {int? port}) async {
    if (!Platform.isWindows) return;
    final prefs = await SharedPreferences.getInstance();
    if (!enabled) {
      await _stop();
      await prefs.setBool('aiApiEnabled', false);
      return;
    }
    final p = port ?? state.port;
    if (p < 1 || p > 65535) {
      state = AiServerState(port: state.port, error: '端口无效：请输入 1-65535');
      return;
    }
    final ok = await _start(p);
    if (ok) {
      await prefs.setInt('aiApiPort', p);
      await prefs.setBool('aiApiEnabled', true);
    }
  }

  Future<bool> _start(int port) async {
    if (_server != null) return true;
    state = AiServerState(port: port, busy: true);
    try {
      final server = AiApiServer(
        requestedPort: port,
        listPeople: _loadPeople,
        listEvents: _loadEvents,
        searchPlaces: searchAddress,
        renderMap: _renderMapPreview,
        createTrip: _createTrip,
      );
      await server.start();
      _server = server;
      state = AiServerState(port: server.port, running: true);
      return true;
    } catch (e) {
      state = AiServerState(port: port, error: '启动失败：$e');
      return false;
    }
  }

  Future<void> _stop() async {
    final server = _server;
    _server = null;
    try {
      await server?.stop();
    } catch (_) {
      // 关闭异常不影响状态复位。
    }
    state = AiServerState(port: state.port);
  }

  Future<List<AiPersonBrief>> _loadPeople() async {
    final root = await ref.read(dataRootProvider.future);
    final repo = AppRepository(Directory(p.join(root.path, 'people')));
    final people = await repo.listPeople();
    return [for (final person in people) AiPersonBrief(id: person.id, name: person.name)];
  }

  Future<PersonData> _loadPersonData(String personId) async {
    final root = await ref.read(dataRootProvider.future);
    final app = AppRepository(Directory(p.join(root.path, 'people')));
    final people = await app.listPeople();
    if (!people.any((person) => person.id == personId)) {
      throw AiApiException(404, '人物不存在：$personId');
    }
    return ref.read(personDataProvider(personId).future);
  }

  Future<List<AiEventBrief>> _loadEvents(String personId) async {
    final data = await _loadPersonData(personId);
    return [
      for (final event in aiLongTermEvents(data))
        AiEventBrief(
          id: event.id,
          name: event.name,
          desc: event.desc,
          latLng: event.latLng,
          time: event.time,
          precision: event.timePrecision,
        ),
    ];
  }

  Future<Uint8List> _renderMapPreview(MapPreviewSpec spec) async {
    final template = await ref.read(tileUrlProvider.future);
    final overwrite = await ref.read(tileCacheOverwriteProvider.future);
    final support = await getApplicationSupportDirectory();
    final cacheDir = Directory(p.join(support.path, 'tiles'));
    final renderer = MapPreviewRenderer(
      loadTile: (z, x, y) {
        final url = expandTileUrl(template, z, x, y, subdomains: const ['a', 'b', 'c']);
        return loadCachedTileBytes(
          url: url,
          source: template,
          cacheFile: cachedTileFile(cacheDir, z, x, y),
          sourceFile: cachedTileSourceFile(cacheDir, z, x, y),
          overwriteMismatched: overwrite,
        );
      },
    );
    return renderer.render(spec, attribution: tileAttributionFor(template));
  }

  Future<AiCreatedTrip> _createTrip(AiTripDraft draft) {
    return _serialize(() async {
      final data = await _loadPersonData(draft.personId);
      final eventIds = {for (final event in aiLongTermEvents(data)) event.id};
      if (draft.startEventId != null && !eventIds.contains(draft.startEventId)) {
        throw AiApiException(400, 'trip.startEventId 不是该人物的长期地点：${draft.startEventId}');
      }
      if (draft.endEventId != null && !eventIds.contains(draft.endEventId)) {
        throw AiApiException(400, 'trip.endEventId 不是该人物的长期地点：${draft.endEventId}');
      }
      final provider = personDataProvider(draft.personId);
      final notifier = ref.read(provider.notifier);
      final now = DateTime.now();
      final trip = Trip(
        id: newId(),
        name: draft.name,
        description: draft.description,
        startDate: draft.startDate,
        endDate: draft.endDate,
        startEventId: draft.startEventId,
        endEventId: draft.endEventId,
        createdAt: now,
        updatedAt: now,
      );
      final places = <Waypoint>[
        for (final place in draft.places)
          Waypoint(
            id: newId(),
            name: place.name,
            desc: place.desc,
            latLng: place.latLng,
            time: place.time,
            timePrecision: place.precision,
            isEvent: false,
            createdAt: now,
            updatedAt: now,
          ),
      ];
      await notifier.createTripWithPlaces(trip, places);
      return AiCreatedTrip(
        tripId: trip.id,
        tripName: trip.name,
        places: [
          for (final waypoint in places)
            AiCreatedPlace(
              id: waypoint.id,
              name: waypoint.name,
              latLng: waypoint.latLng,
              time: waypoint.time!,
              precision: waypoint.timePrecision!,
            ),
        ],
      );
    });
  }

  /// 写请求串行执行，避免两个并发请求交错 copy -> commit。
  Future<T> _serialize<T>(Future<T> Function() action) async {
    final previous = _writeQueue;
    final done = Completer<void>();
    _writeQueue = done.future;
    await previous;
    try {
      return await action();
    } finally {
      done.complete();
    }
  }
}
