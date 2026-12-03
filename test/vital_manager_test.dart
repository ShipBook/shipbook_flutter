import 'dart:convert';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shipbook_flutter/event_manager.dart';
import 'package:shipbook_flutter/log_manager.dart';
import 'package:shipbook_flutter/models/appenders/sbcloud_appender.dart';
import 'package:shipbook_flutter/models/base_log.dart';
import 'package:shipbook_flutter/models/common_types.dart';
import 'package:shipbook_flutter/models/message.dart';
import 'package:shipbook_flutter/models/response/config_response.dart';
import 'package:shipbook_flutter/models/severity.dart';
import 'package:shipbook_flutter/models/vital_event.dart';
import 'package:shipbook_flutter/networking/session_manager.dart';
import 'package:shipbook_flutter/shipbook_flutter.dart';
import 'package:shipbook_flutter/storage.dart';
import 'package:shipbook_flutter/vital_manager.dart';

import 'helpers/test_appender.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final display = binding.platformDispatcher.implicitView!.display;
  late TestAppender appender;

  // What the engine reports for frames that each took this many microseconds from their vsync to the end of their raster.
  void draw(List<int> micros) => binding.platformDispatcher.onReportTimings!([
        for (final span in micros)
          FrameTiming(vsyncStart: 5000, buildStart: 5100, buildFinish: 5200, rasterStart: 5300, rasterFinish: 5000 + span, rasterFinishWallTime: 0),
      ]);

  Future<void> lifecycle(AppLifecycleState state) async {
    await binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/lifecycle', const StringCodec().encodeMessage(state.toString()), (_) {});
  }

  // The rows in the order they were pushed, without the time and order id every row carries.
  List<Json> rows() => [for (final event in appender.events) event.toJson()..remove('time')..remove('orderId')];

  Json frames(int value, int slow, int frozen) => {'type': 'vitalEvent', 'name': 'frames', 'value': value, 'slow': slow, 'frozen': frozen};
  Json screen(String name) => {'type': 'screenEvent', 'name': name};

  void listen() {
    appender = TestAppender('test');
    LogManager().add(appender, 'test');
  }

  setUp(() async {
    await lifecycle(AppLifecycleState.resumed);
    display.refreshRate = 60;
    listen();
  });

  tearDown(() {
    VitalManager().countFrames(false);
    EventManager().removeAppState();
    LogManager().clear();
    display.resetRefreshRate();
  });

  group('counting frames', () {
    test('a frame over the frame time of the display is slow, and one over 700 ms is frozen too', () {
      VitalManager().countFrames(true);

      draw([4000, 16666, 16667, 700000, 700001]);
      Shipbook.screen('Home');

      expect(rows(), [frames(5, 3, 1), screen('Home')]);
    });

    test('the frame time is the one of the display the app starts on', () {
      display.refreshRate = 120;
      VitalManager().countFrames(true);

      draw([8333, 8334, 16000]);
      Shipbook.screen('Home');

      expect(rows(), [frames(3, 2, 0), screen('Home')]);
    });

    test('the frame time follows a display that changes its refresh rate', () {
      VitalManager().countFrames(true);

      draw([9000, 16000]);
      display.refreshRate = 120;
      draw([9000, 16000]);
      display.refreshRate = 60;
      draw([9000, 16000]);
      Shipbook.screen('Home');

      expect(rows(), [frames(6, 2, 0), screen('Home')]);
    });

    test('a display that does not tell its refresh rate is taken as 60 Hz', () {
      display.refreshRate = 0;
      VitalManager().countFrames(true);

      draw([16666, 16667]);
      Shipbook.screen('Home');

      expect(rows(), [frames(2, 1, 0), screen('Home')]);
    });
  });

  group('the frames row', () {
    setUp(() => VitalManager().countFrames(true));

    test('screen() sends it before its own screen row', () {
      draw([5000, 20000]);
      Shipbook.screen('Checkout');

      expect(rows(), [frames(2, 1, 0), screen('Checkout')]);
      expect(appender.events.first.orderId, lessThan(appender.events.last.orderId));
      expect(appender.events.first.time.isAfter(appender.events.last.time), isFalse);
    });

    test('each row holds the frames since the row before it, and none is sent when no frame was drawn', () {
      Shipbook.screen('Home');
      draw([5000, 20000, 800000]);
      Shipbook.screen('Cart');
      Shipbook.screen('Checkout');
      draw([5000]);
      draw([30000]);
      Shipbook.screen('Paid');

      expect(rows(), [screen('Home'), frames(3, 2, 1), screen('Cart'), screen('Checkout'), frames(2, 1, 0), screen('Paid')]);
    });

    test('leaving the front sends it once', () async {
      draw([5000, 20000]);
      await lifecycle(AppLifecycleState.paused);
      await lifecycle(AppLifecycleState.detached);

      expect(rows(), [frames(2, 1, 0)]);
    });

    test('an app that is only inactive is still drawing, so its frames wait for the next row', () async {
      draw([5000]);
      await lifecycle(AppLifecycleState.inactive);
      draw([20000]);
      await lifecycle(AppLifecycleState.resumed);
      expect(rows(), isEmpty);

      await lifecycle(AppLifecycleState.hidden);
      expect(rows(), [frames(2, 1, 0)]);
    });

    test('frames the engine reports after the app left the front are sent on its way back, which passes hidden', () async {
      draw([5000]);
      await lifecycle(AppLifecycleState.paused);
      draw([20000]);
      expect(rows(), [frames(1, 0, 0)]);

      await lifecycle(AppLifecycleState.resumed);
      draw([5000]);
      Shipbook.screen('Home');

      expect(rows(), [frames(1, 0, 0), frames(1, 1, 0), frames(1, 0, 0), screen('Home')]);
    });
  });

  group('the vitalEvent row', () {
    test('a frames row carries its name, the frames and how many were slow and frozen', () {
      final event = VitalEvent('frames', 1800, 30, 2);

      expect(jsonDecode(jsonEncode(event.toJson())), {
        'time': event.time.toUtc().toIso8601String(),
        'orderId': event.orderId,
        'type': 'vitalEvent',
        'name': 'frames',
        'value': 1800,
        'slow': 30,
        'frozen': 2,
      });
    });

    test('a vital that is one number has no slow and frozen keys', () {
      final json = VitalEvent('screenLoad', 812.5).toJson();

      expect(json.keys, unorderedEquals(['time', 'orderId', 'type', 'name', 'value']));
      expect(json['value'], 812.5);
    });

    test('a row read back from storage is the row that was saved', () {
      final stored = {'time': '2026-12-03T10:00:00.000Z', 'orderId': 7, 'type': 'vitalEvent', 'name': 'frames', 'value': 1800, 'slow': 30, 'frozen': 2};

      final event = BaseLog.fromJson(stored) as VitalEvent;

      expect(event.toJson(), stored);
      expect([event.name, event.value, event.slow, event.frozen], ['frames', 1800, 30, 2]);
    });

    test('the cloud appender saves it with the logs of its session, in the order it happened', () async {
      SharedPreferences.setMockInitialValues({});
      await Storage().initialized;
      Storage().remove(SESSION_DATA);
      SessionManager().token = 'token';
      final cloud = SBCloudAppender('cloud', {'flushSeverity': 'Error'});
      addTearDown(() {
        cloud.timer?.cancel();
        cloud.dispose();
        SessionManager().token = null;
        Storage().remove(SESSION_DATA);
      });

      cloud.push(VitalEvent('frames', 1800, 30, 2));
      expect(Storage().getList(SESSION_DATA), isNull, reason: 'an event waits for a log that is flushed, as a screen event does');
      cloud.push(Message('payment failed', Severity.Error, 'test', null, null, null, 'function', 'file.dart', 1));

      final saved = Storage().getList(SESSION_DATA)!.where((row) => row['type'] == 'log').map((row) => BaseLog.fromJson(row['data'])).toList();
      expect(saved.map((log) => log.type), [LogType.vitalEvent, LogType.message]);
      expect((saved.first as VitalEvent).toJson(), containsPair('slow', 30));
    });
  });

  group('the config', () {
    final base = {
      'exceptionReportDisabled': true,
      'appenders': [
        {'type': 'ConsoleAppender', 'name': 'console'}
      ],
      'loggers': [
        {'name': '', 'severity': 'Verbose', 'appenderRef': 'console'}
      ],
    };

    test('monitoring.chosen is read as the server sent it', () {
      expect(ConfigResponse.fromJson({...base, 'monitoring': {'chosen': true, 'rate': 0.25}}).monitoring!.chosen, isTrue);
      expect(ConfigResponse.fromJson({...base, 'monitoring': {'chosen': false}}).monitoring!.chosen, isFalse);
    });

    test('a config from before monitoring has no answer', () {
      expect(ConfigResponse.fromJson(base).monitoring, isNull);
    });

    test('keys and values this SDK does not know are ignored', () {
      final config = ConfigResponse.fromJson({
        ...base,
        'events': {'screen': 'on', 'action': 'closed'},
        'monitoring': {'chosen': 'later', 'rate': 0.25, 'vitals': ['frames']},
        'somethingNew': {'a': 1},
      });

      expect(config.monitoring!.chosen, isFalse);
      expect(config.appenders.single.name, 'console');
      expect(config.loggers.single.appenderRef, 'console');
      expect(config.exceptionReportDisabled, isTrue);
    });

    group('decides whether frames are counted:', () {
      void read(Json config) {
        SessionManager().readConfig(ConfigResponse.fromJson({...base, ...config}));
        listen();
      }

      test('not before an answer said chosen', () {
        read({});
        draw([5000, 20000]);
        Shipbook.screen('Home');
        read({'monitoring': {'chosen': false}});
        draw([5000, 20000]);
        Shipbook.screen('Cart');

        expect(rows(), [screen('Cart')]);
      });

      test('from the answer that said chosen, without the frames drawn before it', () {
        draw([5000, 20000]);
        read({'monitoring': {'chosen': true, 'rate': 0.25}});
        draw([20000]);
        Shipbook.screen('Home');

        expect(rows(), [frames(1, 1, 0), screen('Home')]);
      });

      test('an answer that says not chosen stops the count and drops what was counted', () {
        read({'monitoring': {'chosen': true}});
        draw([5000, 20000]);
        read({'monitoring': {'chosen': false}});
        draw([5000]);
        read({'monitoring': {'chosen': true}});
        Shipbook.screen('Home');

        expect(rows(), [screen('Home')]);
      });

      test('the same answer again keeps the count', () {
        read({'monitoring': {'chosen': true}});
        draw([5000, 20000]);
        read({'monitoring': {'chosen': true}});
        draw([5000]);
        Shipbook.screen('Home');

        expect(rows(), [frames(3, 1, 0), screen('Home')]);
      });

      test('with the app-state events turned off, leaving the front still sends the frames', () async {
        read({'eventLoggingDisabled': true, 'monitoring': {'chosen': true}});
        draw([5000, 20000]);
        await lifecycle(AppLifecycleState.paused);

        expect(rows(), [frames(2, 1, 0)]);
      });
    });

    group('is kept for the next launch:', () {
      const packageInfoChannel = MethodChannel('dev.fluttercommunity.plus/package_info');
      http.Response answer(Json monitoring) =>
          http.Response(jsonEncode({'token': 'token', 'sessionUrl': 'https://console.shipbook.io/session', 'config': {...base, 'monitoring': monitoring}}), 200);

      // A launch: nothing is counted until a config is read, and the login gets this answer from the server.
      Future<void> launch(http.Response answer) async {
        VitalManager().countFrames(false);
        await http.runWithClient(() => SessionManager().login('appId', 'appKey'), () => MockClient((request) async => answer));
        listen();
      }

      setUp(() async {
        binding.defaultBinaryMessenger.setMockMethodCallHandler(
          packageInfoChannel,
          (call) async => call.method == 'getAll'
              ? <String, dynamic>{'appName': 'test', 'packageName': 'com.test', 'version': '1.0.0', 'buildNumber': '1', 'buildSignature': '', 'installerStore': ''}
              : null,
        );
        SharedPreferences.setMockInitialValues({});
        await Storage().initialized;
        for (final key in ['config', 'pause', SESSION_DATA]) {
          Storage().remove(key);
        }
      });

      tearDown(() {
        binding.defaultBinaryMessenger.setMockMethodCallHandler(packageInfoChannel, null);
        SessionManager().loginObj = null;
        SessionManager().token = null;
        SessionManager().isInLoginRequest = false;
        Storage().remove('config');
      });

      test('the answer is saved with the config', () async {
        await launch(answer({'chosen': true, 'rate': 0.25}));

        expect(jsonDecode(Storage().getString('config')!)['monitoring'], {'chosen': true, 'rate': 0.25});
      });

      test('a launch the server does not answer counts frames when the last answer said chosen', () async {
        await launch(answer({'chosen': true, 'rate': 0.25}));
        await launch(http.Response('', 500));
        draw([5000, 20000]);
        Shipbook.screen('Home');

        expect(rows(), [frames(2, 1, 0), screen('Home')]);
      });

      test('a launch the server does not answer counts nothing when the last answer said not chosen', () async {
        await launch(answer({'chosen': false}));
        await launch(http.Response('', 500));
        draw([5000, 20000]);
        Shipbook.screen('Home');

        expect(rows(), [screen('Home')]);
      });

      test('a first launch the server does not answer counts nothing', () async {
        await launch(http.Response('', 500));
        draw([5000, 20000]);
        Shipbook.screen('Home');

        expect(rows(), [screen('Home')]);
      });

      test('the answer of this launch replaces the saved one', () async {
        await launch(answer({'chosen': true}));
        await launch(answer({'chosen': false}));
        draw([5000, 20000]);
        Shipbook.screen('Home');

        expect(rows(), [screen('Home')]);
        expect(jsonDecode(Storage().getString('config')!)['monitoring'], {'chosen': false});
      });
    });
  });
}
