import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:adventuring_time/ai_map.dart';
import 'package:adventuring_time/ai_server.dart';
import 'package:adventuring_time/geo_search.dart';
import 'package:adventuring_time/models.dart';
import 'package:adventuring_time/providers.dart';
import 'package:adventuring_time/storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:path/path.dart' as p;

void main() {
  group('行程草稿解析', () {
    Map<String, dynamic> validBody() => {
          'personId': 'p1',
          'trip': <String, dynamic>{'name': '杭州三日', 'description': '五月假期'},
          'places': [
            {'name': '西湖', 'lat': 30.242, 'lon': 120.141, 'time': '2026-05'},
            {'name': '断桥残雪', 'lat': 30.2587, 'lon': 120.1489, 'time': '2026-05-01', 'desc': '清晨'},
            {'name': '某年', 'lat': -33.8, 'lon': 179.9, 'time': '2025'},
          ],
        };

    test('时间字符串按格式归一化精度并推导起止日期', () {
      final draft = parseAiTripDraft(validBody());
      expect(draft.personId, 'p1');
      expect(draft.name, '杭州三日');
      expect(draft.description, '五月假期');
      expect(draft.places, hasLength(3));
      expect(draft.places[0].time, DateTime(2026, 5, 1));
      expect(draft.places[0].precision, TimePrecision.month);
      expect(draft.places[1].time, DateTime(2026, 5, 1));
      expect(draft.places[1].precision, TimePrecision.day);
      expect(draft.places[2].time, DateTime(2025, 1, 1));
      expect(draft.places[2].precision, TimePrecision.year);
      expect(draft.startDate, DateTime(2025, 1, 1));
      expect(draft.endDate, DateTime(2026, 5, 1));
      expect(draft.places[1].desc, '清晨');
    });

    test('提供的起止日期优先并校验顺序', () {
      final body = validBody();
      body['trip'] = {'name': '行程', 'startDate': '2024-01-02', 'endDate': '2026-06-01'};
      final draft = parseAiTripDraft(body);
      expect(draft.startDate, DateTime(2024, 1, 2));
      expect(draft.endDate, DateTime(2026, 6, 1));
      expect(draft.startEventId, isNull);
      expect(draft.endEventId, isNull);

      body['trip'] = {'name': '行程', 'startDate': '2026-06-02', 'endDate': '2024-01-01'};
      expect(() => parseAiTripDraft(body), throwsA(isA<AiApiException>()));
    });

    test('解析起点/终点长期地点引用，空白视为未选', () {
      final body = validBody();
      (body['trip'] as Map<String, dynamic>)
          .addAll(<String, dynamic>{'startEventId': 'e1', 'endEventId': ' e2 '});
      final draft = parseAiTripDraft(body);
      expect(draft.startEventId, 'e1');
      expect(draft.endEventId, 'e2');

      final blank = validBody();
      (blank['trip'] as Map<String, dynamic>)
          .addAll(<String, dynamic>{'startEventId': '', 'endEventId': null});
      final parsed = parseAiTripDraft(blank);
      expect(parsed.startEventId, isNull);
      expect(parsed.endEventId, isNull);

      final bad = validBody();
      (bad['trip'] as Map<String, dynamic>)['startEventId'] = 123;
      expect(() => parseAiTripDraft(bad), throwsA(isA<AiApiException>()));
    });

    test('非法字段返回 400', () {
      void expect400(Map<String, dynamic> body) {
        expect(
          () => parseAiTripDraft(body),
          throwsA(isA<AiApiException>().having((e) => e.status, 'status', 400)),
        );
      }

      expect400({...validBody(), 'personId': ' '});
      expect400({...validBody(), 'places': []});
      final badDate = validBody();
      (badDate['places'] as List)[0]['time'] = '2026-02-30';
      expect400(badDate);
      final badFormat = validBody();
      (badFormat['places'] as List)[1]['time'] = '2026-05-01T08:00:00';
      expect400(badFormat);
      final badLat = validBody();
      (badLat['places'] as List)[0]['lat'] = 91;
      expect400(badLat);
      final badName = validBody();
      (badName['trip'] as Map)['name'] = '';
      expect400(badName);
      final emptyDesc = validBody();
      (emptyDesc['places'] as List)[0]['desc'] = '';
      final parsed = parseAiTripDraft(emptyDesc);
      expect(parsed.places[0].desc, isNull);
    });

    test('时间输出格式与精度一致', () {
      expect(formatAiTime(DateTime(2026, 5, 1), TimePrecision.year), '2026');
      expect(formatAiTime(DateTime(2026, 5, 1), TimePrecision.month), '2026-05');
      expect(formatAiTime(DateTime(2026, 5, 1), TimePrecision.day), '2026-05-01');
    });
  });

  group('本机 AI HTTP 接口', () {
    late AiApiServer server;
    late String base;
    List<GeoResult> searchResults = const [];
    Object? searchError;
    String? searchedQuery;
    List<AiEventBrief> eventResults = const [];
    String? listedEventsPersonId;
    Object? eventsError;
    MapPreviewSpec? renderedSpec;
    Object? renderError;
    AiTripDraft? createdDraft;
    Object? createError;

    setUp(() async {
      searchResults = const [GeoResult(name: '西湖，杭州市，中国', lat: 30.242, lon: 120.141)];
      searchError = null;
      searchedQuery = null;
      eventResults = const [];
      listedEventsPersonId = null;
      eventsError = null;
      renderedSpec = null;
      renderError = null;
      createdDraft = null;
      createError = null;
      server = AiApiServer(
        requestedPort: 0,
        listPeople: () async => const [AiPersonBrief(id: 'p1', name: '张三')],
        listEvents: (personId) async {
          listedEventsPersonId = personId;
          if (eventsError != null) throw eventsError!;
          return eventResults;
        },
        searchPlaces: (q) async {
          searchedQuery = q;
          if (searchError != null) throw searchError!;
          return searchResults;
        },
        renderMap: (spec) async {
          renderedSpec = spec;
          if (renderError != null) throw renderError!;
          return Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
        },
        createTrip: (draft) async {
          createdDraft = draft;
          if (createError != null) throw createError!;
          return AiCreatedTrip(
            tripId: 't-new',
            tripName: draft.name,
            places: [
              for (var i = 0; i < draft.places.length; i++)
                AiCreatedPlace(
                  id: 'w$i',
                  name: draft.places[i].name,
                  latLng: draft.places[i].latLng,
                  time: draft.places[i].time,
                  precision: draft.places[i].precision,
                ),
            ],
          );
        },
      );
      await server.start();
      base = 'http://127.0.0.1:${server.port}';
    });

    tearDown(() async {
      await server.stop();
    });

    test('ping、people、404 与 405', () async {
      final ping = await http.get(Uri.parse('$base/api/ai/ping'));
      expect(ping.statusCode, 200);
      final pingJson = jsonDecode(utf8.decode(ping.bodyBytes)) as Map<String, dynamic>;
      expect(pingJson['ok'], isTrue);
      expect(pingJson['api'], 1);
      expect(pingJson['name'], 'AdventuringTime');

      final people = await http.get(Uri.parse('$base/api/ai/people'));
      expect(people.statusCode, 200);
      final peopleJson = jsonDecode(utf8.decode(people.bodyBytes)) as Map<String, dynamic>;
      expect(peopleJson['people'], [
        {'id': 'p1', 'name': '张三'}
      ]);

      final wrongMethod = await http.post(Uri.parse('$base/api/ai/ping'));
      expect(wrongMethod.statusCode, 405);
      final notFound = await http.get(Uri.parse('$base/api/ai/nope'));
      expect(notFound.statusCode, 404);
    });

    test('长期地点列表用于选择行程起点/终点', () async {
      eventResults = [
        AiEventBrief(
          id: 'e1',
          name: '家',
          desc: '出生地',
          latLng: const LatLng(30.25, 120.15),
          time: DateTime(2000, 1, 1),
          precision: TimePrecision.year,
        ),
        const AiEventBrief(
          id: 'e2',
          name: '学校',
          desc: null,
          latLng: LatLng(31.2, 121.4),
          time: null,
          precision: null,
        ),
      ];
      final res = await http.get(Uri.parse('$base/api/ai/events?personId=p1'));
      expect(res.statusCode, 200);
      expect(listedEventsPersonId, 'p1');
      final json = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      expect(json['events'], [
        {
          'id': 'e1',
          'name': '家',
          'desc': '出生地',
          'lat': 30.25,
          'lon': 120.15,
          'time': '2000',
          'precision': 'year',
        },
        {
          'id': 'e2',
          'name': '学校',
          'desc': null,
          'lat': 31.2,
          'lon': 121.4,
          'time': null,
          'precision': null,
        },
      ]);

      final missing = await http.get(Uri.parse('$base/api/ai/events'));
      expect(missing.statusCode, 400);

      eventsError = const AiApiException(404, '人物不存在：missing');
      final notFound = await http.get(Uri.parse('$base/api/ai/events?personId=missing'));
      expect(notFound.statusCode, 404);
      final wrongMethod = await http.post(Uri.parse('$base/api/ai/events?personId=p1'));
      expect(wrongMethod.statusCode, 405);
    });

    test('搜索透传关键词并处理空参和上游失败', () async {
      final ok = await http.get(Uri.parse('$base/api/ai/search?q=${Uri.encodeQueryComponent('西湖')}'));
      expect(ok.statusCode, 200);
      expect(searchedQuery, '西湖');
      final json = jsonDecode(utf8.decode(ok.bodyBytes)) as Map<String, dynamic>;
      expect(json['results'], [
        {'name': '西湖，杭州市，中国', 'lat': 30.242, 'lon': 120.141}
      ]);

      final empty = await http.get(Uri.parse('$base/api/ai/search?q='));
      expect(empty.statusCode, 400);

      searchError = Exception('network down');
      final failed = await http.get(Uri.parse('$base/api/ai/search?q=x'));
      expect(failed.statusCode, 502);
      expect((jsonDecode(utf8.decode(failed.bodyBytes)) as Map)['error'], contains('搜索失败'));
    });

    test('地图预览透传规格并返回 PNG，失败返回 502', () async {
      final res = await http.get(Uri.parse('$base/api/ai/map?lat=30.25&lon=120.15&zoom=17&size=512'));
      expect(res.statusCode, 200);
      expect(res.headers['content-type'], 'image/png');
      expect(res.bodyBytes, [0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
      expect(renderedSpec!.center.latitude, 30.25);
      expect(renderedSpec!.center.longitude, 120.15);
      expect(renderedSpec!.zoom, 17);
      expect(renderedSpec!.size, 512);

      final missing = await http.get(Uri.parse('$base/api/ai/map?lon=120'));
      expect(missing.statusCode, 400);
      final badZoom = await http.get(Uri.parse('$base/api/ai/map?lat=30&lon=120&zoom=20'));
      expect(badZoom.statusCode, 400);

      renderError = Exception('tile 404');
      final failed = await http.get(Uri.parse('$base/api/ai/map?lat=30&lon=120'));
      expect(failed.statusCode, 502);
    });

    test('像素转坐标：中心反算一致、偏移方向正确、参数越界 400', () async {
      Future<Map<String, dynamic>> pick(Map<String, dynamic> body) async {
        final res = await http.post(
          Uri.parse('$base/api/ai/map/pick'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode(body),
        );
        expect(res.statusCode, 200);
        return jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      }

      final center = await pick({'lat': 30.25, 'lon': 120.15, 'zoom': 17, 'size': 1024, 'x': 512, 'y': 512});
      expect(center['lat'], 30.25);
      expect(center['lon'], 120.15);

      final right = await pick({'lat': 30.25, 'lon': 120.15, 'zoom': 17, 'size': 1024, 'x': 612, 'y': 512});
      expect(right['lon'], greaterThan(120.15));
      expect(right['lat'], closeTo(30.25, 1e-7));

      Future<int> status(Object body) async {
        final res = await http.post(
          Uri.parse('$base/api/ai/map/pick'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode(body),
        );
        return res.statusCode;
      }

      expect(await status({'lat': 30, 'lon': 120, 'x': -1, 'y': 0}), 400);
      expect(await status({'lat': 90, 'lon': 120, 'x': 0, 'y': 0}), 400);
      expect(await status({'lat': 30, 'lon': 120, 'x': 'a', 'y': 0}), 400);
      final wrongMethod = await http.get(Uri.parse('$base/api/ai/map/pick'));
      expect(wrongMethod.statusCode, 405);
    });

    test('创建行程返回 201 与规范化结果', () async {
      final body = {
        'personId': 'p1',
        'trip': {
          'name': '杭州三日',
          'description': '五月假期',
          'startEventId': 'e-home',
          'endEventId': 'e-school',
        },
        'places': [
          {'name': '西湖', 'lat': 30.242, 'lon': 120.141, 'time': '2026-05'},
          {'name': '断桥残雪', 'lat': 30.2587, 'lon': 120.1489, 'time': '2026-05-01', 'desc': '清晨'},
        ],
      };
      final res = await http.post(
        Uri.parse('$base/api/ai/trips'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode(body),
      );
      expect(res.statusCode, 201);
      expect(createdDraft!.places, hasLength(2));
      expect(createdDraft!.startDate, DateTime(2026, 5, 1));
      expect(createdDraft!.startEventId, 'e-home');
      expect(createdDraft!.endEventId, 'e-school');
      final json = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      expect(json['ok'], isTrue);
      expect(json['tripId'], 't-new');
      expect(json['tripName'], '杭州三日');
      expect(json['startEventId'], 'e-home');
      expect(json['endEventId'], 'e-school');
      final places = json['places'] as List;
      expect(places[0], {
        'id': 'w0',
        'name': '西湖',
        'lat': 30.242,
        'lon': 120.141,
        'time': '2026-05',
        'precision': 'month',
      });
      expect((places[1] as Map)['time'], '2026-05-01');
      expect((places[1] as Map)['precision'], 'day');
    });

    test('创建行程：格式错误 400、人物不存在 404、无请求体 400', () async {
      Future<http.Response> post(Object? body) => http.post(
            Uri.parse('$base/api/ai/trips'),
            headers: {'content-type': 'application/json'},
            body: body is String ? body : jsonEncode(body),
          );

      expect((await post('not json')).statusCode, 400);
      expect((await post({'personId': 'p1'})).statusCode, 400);
      expect((await post([])).statusCode, 400);

      createError = const AiApiException(404, '人物不存在：missing');
      final notFound = await post({
        'personId': 'missing',
        'trip': {'name': '行程'},
        'places': [
          {'name': '地点', 'lat': 30, 'lon': 120, 'time': '2026-05-01'}
        ],
      });
      expect(notFound.statusCode, 404);
      expect((jsonDecode(utf8.decode(notFound.bodyBytes)) as Map)['error'], contains('人物不存在'));
    });
  });

  test('aiLongTermEvents 汇总生活与行程内长期地点并按 id 去重', () {
    final now = DateTime(2026, 1, 1);
    Waypoint wp(String id, String name, {required bool isEvent}) => Waypoint(
          id: id,
          name: name,
          latLng: const LatLng(30, 120),
          isEvent: isEvent,
          createdAt: now,
          updatedAt: now,
        );
    final data = PersonData(
      person: Person(id: 'p1', name: '测试', createdAt: now, updatedAt: now),
      life: GpxFile(waypoints: [
        wp('e1', '家', isEvent: true),
        wp('w1', '普通地点', isEvent: false),
      ]),
      trips: [
        TripBundle(
          meta: Trip(id: 't1', name: '行程', createdAt: now, updatedAt: now),
          gpx: GpxFile(waypoints: [
            wp('e2', '学校', isEvent: true),
            wp('e1', '重复引用', isEvent: true),
            wp('w2', '行程地点', isEvent: false),
          ]),
        ),
      ],
    );
    expect(aiLongTermEvents(data).map((w) => w.id).toList(), ['e1', 'e2']);
  });

  test('createTripWithPlaces 一次保存行程与全部地点并可重新读出', () async {
    final tmp = await Directory.systemTemp.createTemp('atrip_ai_test');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final app = AppRepository(Directory(p.join(tmp.path, 'people')));
    final person = await app.createPerson('测试人物');
    final container = ProviderContainer(overrides: [
      dataRootProvider.overrideWith((ref) async => tmp),
    ]);
    addTearDown(container.dispose);

    await container.read(personDataProvider(person.id).future);
    final now = DateTime(2026, 5, 1, 12);
    final trip = Trip(
      id: 'trip-ai-1',
      name: '杭州三日',
      description: '五月假期',
      startDate: DateTime(2026, 5, 1),
      endDate: DateTime(2026, 5, 3),
      createdAt: now,
      updatedAt: now,
    );
    final places = [
      Waypoint(
        id: 'w-ai-1',
        name: '西湖',
        latLng: const LatLng(30.242, 120.141),
        time: DateTime(2026, 5),
        timePrecision: TimePrecision.month,
        createdAt: now,
        updatedAt: now,
      ),
      Waypoint(
        id: 'w-ai-2',
        name: '断桥残雪',
        latLng: const LatLng(30.2587, 120.1489),
        time: DateTime(2026, 5, 1),
        timePrecision: TimePrecision.day,
        createdAt: now,
        updatedAt: now,
      ),
    ];

    final notifier = container.read(personDataProvider(person.id).notifier);
    await notifier.createTripWithPlaces(trip, places);

    final data = container.read(personDataProvider(person.id)).value!;
    expect(data.trips, hasLength(1));
    expect(data.trips.single.meta.id, 'trip-ai-1');
    expect(data.trips.single.gpx.waypoints, hasLength(2));

    final repo = PersonRepository.of(Directory(p.join(tmp.path, 'people')), person.id);
    final loaded = await repo.loadTrip('trip-ai-1');
    expect(loaded, isNotNull);
    expect(loaded!.meta.name, '杭州三日');
    expect(loaded.meta.startDate, DateTime(2026, 5, 1));
    expect(loaded.meta.endDate, DateTime(2026, 5, 3));
    expect(loaded.gpx.waypoints, hasLength(2));
    expect(loaded.gpx.waypoints[0].name, '西湖');
    expect(loaded.gpx.waypoints[0].timePrecision, TimePrecision.month);
    expect(loaded.gpx.waypoints[0].isEvent, isFalse);
    expect(loaded.gpx.waypoints[1].latLng.latitude, closeTo(30.2587, 1e-9));
    expect(loaded.gpx.orderIds, isEmpty);
    final gpxText = await File(p.join(repo.tripDir('trip-ai-1').path, 'trip.gpx')).readAsString();
    expect(gpxText, contains('atrip:timePrecision'));
    final jsonText = await File(p.join(repo.tripDir('trip-ai-1').path, 'trip.json')).readAsString();
    expect(jsonDecode(jsonText)['name'], '杭州三日');
  });
}
