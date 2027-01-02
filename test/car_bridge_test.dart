import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:rideatlas/repositories/route_repository.dart';
import 'package:rideatlas/services/car_bridge.dart';
import 'package:rideatlas/services/gps_recorder.dart';

const _car = MethodChannel('com.rideatlas.app/car');
const _rec = MethodChannel('com.rideatlas.app/recording');
const _events = MethodChannel('com.rideatlas.app/recording_events');
const _geo = MethodChannel('flutter.baseflow.com/geolocator');
const _geoApple = MethodChannel('flutter.baseflow.com/geolocator_apple');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory dir;
  late GpsRecorder recorder;
  late RouteRepository repo;
  late CarBridge bridge;
  late List<Map<Object?, Object?>> states;
  late int permission;
  late bool interrupted;
  late List<Map<String, Object>> points;

  Future<Object?> send(String method) async {
    final codec = _car.codec;
    Object? result;
    await messenger.handlePlatformMessage(
      _car.name,
      codec.encodeMethodCall(MethodCall(method)),
      (reply) => result = codec.decodeEnvelope(reply!),
    );
    return result;
  }

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    dir = await Directory.systemTemp.createTemp('car_bridge');
    Hive.init(dir.path);
    states = [];
    permission = 3; // always
    interrupted = false;
    final t0 = DateTime(2027, 1, 2, 10).millisecondsSinceEpoch;
    points = [
      for (var i = 0; i < 10; i++)
        {
          'latitude': 41.0 + i * 0.001,
          'longitude': 29.0,
          'altitude': 50.0,
          'speed': 11.0,
          'bearing': 0.0,
          'timeMs': t0 + i * 10000,
          'accuracy': 5.0,
        },
    ];
    messenger.setMockMethodCallHandler(_car, (call) async {
      states.add(call.arguments as Map<Object?, Object?>);
      return null;
    });
    messenger.setMockMethodCallHandler(_events, (call) async => null);
    for (final c in [_geo, _geoApple]) {
      messenger.setMockMethodCallHandler(c, (call) async {
        switch (call.method) {
          case 'isLocationServiceEnabled':
            return true;
          case 'checkPermission':
            return permission;
        }
        return null;
      });
    }
    messenger.setMockMethodCallHandler(_rec, (call) async {
      switch (call.method) {
        case 'hasInterruptedSession':
          return interrupted;
        case 'isRunning':
          return false;
        case 'getSession':
          return interrupted ? {'startedAtMs': t0} : null;
        case 'getPoints':
        case 'getOrphanedPoints':
          return interrupted ? points : <Object>[];
        case 'getPointsSince':
          return <Object>[];
        case 'stop':
          return points;
      }
      return null;
    });
    recorder = GpsRecorder();
    repo = RouteRepository();
    bridge = CarBridge(recorder: recorder, routeRepository: repo);
  });

  tearDown(() async {
    bridge.dispose();
    if (!recorder.isIdle) await recorder.stop();
    await Hive.deleteFromDisk();
    await Hive.close();
    debugDefaultTargetPlatformOverride = null;
  });

  test('records, pauses, resumes and saves from CarPlay', () async {
    expect(states.first['state'], 'idle');
    expect(states.first['languageCode'], isNotNull);

    expect(await send('start'), 'ok');
    expect(recorder.isRecording, isTrue);
    expect(CarBridge.ownsActiveRide(recorder), isTrue);
    expect(await send('pause'), 'ok');
    expect(states.last['state'], 'paused');
    expect(await send('resume'), 'ok');
    expect(states.last['state'], 'recording');

    // No UI was built and the repository was never loaded (cold launch).
    expect(await send('finish'), 'saved');
    expect(recorder.isIdle, isTrue);
    expect(repo.routes, hasLength(1));
    expect(states.last['state'], 'idle');
  });

  test('refuses to start without Always location access', () async {
    permission = 2; // while in use
    expect(await send('start'), 'permission');
    expect(recorder.isIdle, isTrue);
  });

  test('restores an interrupted ride instead of starting over', () async {
    interrupted = true;
    expect(await send('sync'), 'ok');
    expect(recorder.isRecording, isTrue);
    expect(recorder.points, isNotEmpty);
    expect(CarBridge.ownsActiveRide(recorder), isTrue);
  });
}
