import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shipbook_flutter/log_manager.dart';
import 'package:shipbook_flutter/models/appenders/sbcloud_appender.dart';
import 'package:shipbook_flutter/models/exception.dart';
import 'package:shipbook_flutter/models/login.dart';
import 'package:shipbook_flutter/models/message.dart';
import 'package:shipbook_flutter/models/severity.dart';
import 'package:shipbook_flutter/networking/connection_client.dart';
import 'package:shipbook_flutter/networking/session_manager.dart';
import 'package:shipbook_flutter/shipbook_flutter.dart';
import 'package:shipbook_flutter/storage.dart';

import 'helpers/test_appender.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const customConfig = '''
    {
      "appenders": [ { "type": "ConsoleAppender", "name": "cachedConsole" } ],
      "loggers": [ { "name": "", "severity": "Verbose", "appenderRef": "cachedConsole" } ]
    }
  ''';

  const packageInfoChannel = MethodChannel('dev.fluttercommunity.plus/package_info');
  const sessionUrl = 'https://console.shipbook.io/session';
  final cloudConfig = jsonDecode(defaultConfig);
  final requests = <http.Request>[];
  final printed = <String>[];
  final cloudAppenders = <SBCloudAppender>[];

  setUpAll(() {
    Shipbook.registerAppender('SBCloudAppender', (name, config) {
      final appender = SBCloudAppender(name, config);
      cloudAppenders.add(appender);
      return appender;
    });
  });

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      packageInfoChannel,
      (call) async => call.method == 'getAll'
          ? <String, dynamic>{'appName': 'test', 'packageName': 'com.test', 'version': '1.0.0', 'buildNumber': '1', 'buildSignature': '', 'installerStore': ''}
          : null,
    );
    LogManager().clear();
    SessionManager().loginObj = null;
    SessionManager().sessionLink = null;
    SessionManager().appId = null;
    SessionManager().token = null;
    SessionManager().pausedUntil = null;
    SessionManager().backoffUntil = null;
    SessionManager().isInLoginRequest = false;
    SharedPreferences.setMockInitialValues({});
    await Storage().initialized;
    for (final key in ['config', 'pause', SESSION_DATA]) {
      Storage().remove(key);
    }
    requests.clear();
    printed.clear();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(packageInfoChannel, null);
    Shipbook.enableInnerLog(false);
    for (final appender in cloudAppenders) {
      appender.timer?.cancel();
    }
    cloudAppenders.clear();
  });

  Future<void> seedConfig(String? value) async {
    SharedPreferences.setMockInitialValues(value == null ? {} : {'config': value});
    await Storage().initialized;
    if (value == null) {
      Storage().remove('config');
    } else {
      Storage().setString('config', value);
    }
  }

  test('corrupt cached config is discarded and login still happens', () async {
    await seedConfig('\u{FFFD}\u{FFFD}not json');

    await SessionManager().login('appId', 'appKey');

    expect(SessionManager().loginObj, isNotNull, reason: 'login must be set up even when the cached config is unreadable');
    expect(Storage().getString('config'), isNull, reason: 'corrupt cache must be deleted');
    expect(LogManager().appenders.keys, contains('cloud'), reason: 'default config must be loaded as the fallback');
  });

  test('valid cached config is used', () async {
    await seedConfig(customConfig);

    await SessionManager().login('appId', 'appKey');

    expect(SessionManager().loginObj, isNotNull);
    expect(Storage().getString('config'), customConfig);
    expect(LogManager().appenders.keys, contains('cachedConsole'));
    expect(LogManager().appenders.keys, isNot(contains('cloud')));
  });

  test('missing cached config falls back to the default config', () async {
    await seedConfig(null);

    await SessionManager().login('appId', 'appKey');

    expect(SessionManager().loginObj, isNotNull);
    expect(LogManager().appenders.keys, contains('cloud'));
  });

  Future<void> loginWithResponse(Map<String, dynamic> body) async {
    await seedConfig(null);
    await http.runWithClient(
      () => SessionManager().login('appId', 'appKey'),
      () => MockClient((request) async => http.Response(jsonEncode(body), 200)),
    );
  }

  final configJson = jsonDecode(customConfig);

  test('session headers carry the session link from login', () async {
    await loginWithResponse({
      'token': 'token',
      'sessionUrl': 'https://console.shipbook.io/session',
      'sessionLink': '1:698ad6e6595b3f6a7590b24f:66f1c2a9e4b0d3f8a1b2c3d4',
      'config': configJson,
    });

    expect(Shipbook.getSessionHeaders(), {'x-shipbook-session': '1:698ad6e6595b3f6a7590b24f:66f1c2a9e4b0d3f8a1b2c3d4'});
  });

  test('session headers are empty before login completes', () {
    expect(Shipbook.getSessionHeaders(), isEmpty);
  });

  test('a new login without a session link clears the previous one', () async {
    SessionManager().sessionLink = '1:698ad6e6595b3f6a7590b24f:66f1c2a9e4b0d3f8a1b2c3d4';

    await loginWithResponse({'token': 'token', 'sessionUrl': 'https://console.shipbook.io/session', 'config': configJson});

    expect(Shipbook.getSessionHeaders(), isEmpty, reason: 'a silenced login carries no link, and the old session is gone');
  });

  Future<T> withServer<T>(FutureOr<http.Response> Function(http.Request request) respond, Future<T> Function() body) => http.runWithClient(
        body,
        () => MockClient((request) async {
          requests.add(request);
          return respond(request);
        }),
        zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) => printed.add(line)),
      );

  http.Response loginOk([String url = sessionUrl, String token = 'token']) => http.Response(jsonEncode({'token': token, 'sessionUrl': url, 'config': cloudConfig}), 200);

  http.Response numberedLogin(http.Request request) => loginOk('$sessionUrl/${requests.length}');

  void log(Severity severity, [String message = 'message']) => LogManager().push(Message(message, severity, 'test', null, null, null, 'function', 'file.dart', 1));

  int savedLogs() => Storage().getList(SESSION_DATA)?.where((item) => item['type'] == 'log').length ?? 0;

  Iterable<String> paths() => requests.map((request) => request.url.path);

  // An uploaded session as its token or its login's app, its user's id and the messages of its logs.
  List<Map<String, dynamic>> sessionsOf(http.Request request) => [
        for (final session in jsonDecode(request.body) as List)
          {
            ...session as Map<String, dynamic>,
            if (session['login'] != null) 'login': session['login']['appId'],
            if (session['user'] != null) 'user': session['user']['userId'],
            'logs': [for (final log in session['logs']) log['message'] as String],
          },
      ];

  List<Map<String, dynamic>> uploadedSessions() => requests.where((request) => request.url.path.endsWith('sessions/uploadSavedData')).expand(sessionsOf).toList();

  List<String> storedTypes() => [...?Storage().getList(SESSION_DATA)?.map((row) => row['type'] as String)];

  List<String> storedMessages() => [...?Storage().getList(SESSION_DATA)?.where((row) => row['type'] == 'log').map((row) => row['data']['message'] as String)];

  void crash() => LogManager().push(SBException.fromError(StateError('crash'), StackTrace.current));

  int? secondsUntil(DateTime? time) => time?.difference(DateTime.now()).inSeconds;


  Future<http.Response> answered(int status, {String? pause, String? retryAfter}) {
    SessionManager().appId = 'appId';
    SessionManager().token = 'token';
    return withServer(
      (request) => http.Response('', status, headers: {if (pause != null) 'x-shipbook-pause': pause, if (retryAfter != null) 'retry-after': retryAfter}),
      () => ConnectionClient.request('sessions/uploadSavedData', '[]', HttpMethod.post),
    );
  }

  test('login and upload identify the app and the SDK in headers', () async {
    await withServer((request) => loginOk(), () async {
      await Shipbook.start('appId', 'appKey');
      log(Severity.Error);
      Shipbook.flush();
      await pumpEventQueue();
    });

    expect(paths(), ['/v2/auth/loginSdk', '/v2/sessions/uploadSavedData']);
    final sdkVersion = jsonDecode(requests.first.body)['sdkVersion'];
    expect(sdkVersion, matches(RegExp(r'^\d+\.\d+\.\d+$')));
    for (final request in requests) {
      expect(request.headers['x-shipbook-app-id'], 'appId');
      expect(request.headers['x-shipbook-sdk'], 'flutter/$sdkVersion', reason: 'the header carries the version the login body reports');
    }
  });

  group('pause signal', () {
    const cap = 30 * 24 * 60 * 60;

    for (final (status, pause, seconds) in [
      (401, '120', 120),
      (429, '120', 120),
      (503, '120', 120),
      (401, '5184000', cap),
      (401, '9223372036854775807', cap),
    ]) {
      test('$status with x-shipbook-pause $pause pauses for $seconds seconds', () async {
        await answered(status, pause: pause, retryAfter: '60');

        expect(secondsUntil(SessionManager().pausedUntil), closeTo(seconds, 2));
        expect(SessionManager().backoffUntil, isNull, reason: 'a refusal is a pause, not a back-off');
        expect(requests, hasLength(1));
      });
    }

    for (final (status, pause) in [
      (401, null),
      (401, 'soon'),
      (401, '1.5'),
      (401, '0x10'),
      (401, '0'),
      (401, '-30'),
      (500, null),
      (200, '120'),
    ]) {
      test('$status with Retry-After 120 and x-shipbook-pause $pause changes nothing', () async {
        await answered(status, pause: pause, retryAfter: '120');

        expect(SessionManager().stopped, isFalse);
        expect(SessionManager().pausedUntil, isNull);
        expect(SessionManager().backoffUntil, isNull);
        expect(SessionManager().token, 'token');
        expect(Storage().getString('pause'), isNull);
      });
    }

    test('a pause clears the token and session link, is saved, and is reported in the inner log', () async {
      Shipbook.enableInnerLog(true);
      SessionManager().sessionLink = '1:698ad6e6595b3f6a7590b24f:66f1c2a9e4b0d3f8a1b2c3d4';

      await answered(401, pause: '5184000', retryAfter: '5184000');

      final until = SessionManager().pausedUntil!;
      expect(SessionManager().token, isNull);
      expect(Shipbook.getSessionHeaders(), isEmpty);
      expect(jsonDecode(Storage().getString('pause')!), {'appId': 'appId', 'sdkVersion': Login.currentSdkVersion, 'until': until.millisecondsSinceEpoch});
      expect(printed, contains('Shipbook [WARNING]: paused until ${until.toUtc().toIso8601String()}: the server answered 401 with x-shipbook-pause 5184000 '));
    });

    test('a pause answered for the app started before is ignored', () async {
      SessionManager().appId = 'appId';
      SessionManager().token = 'token';
      await withServer(
        (request) {
          SessionManager().appId = 'otherApp'; // what a start() with another appId does while the request is out
          return http.Response('', 401, headers: {'x-shipbook-pause': '120'});
        },
        () => ConnectionClient.request('sessions/uploadSavedData', '[]', HttpMethod.post),
      );

      expect(requests.single.headers['x-shipbook-app-id'], 'appId');
      expect(SessionManager().pausedUntil, isNull);
      expect(Storage().getString('pause'), isNull);
    });

    test('an expired token answered with a pause is not refreshed', () async {
      SessionManager().loginObj = Login('appId', 'appKey');
      SessionManager().token = 'token';

      final response = await withServer(
        (request) => requests.length == 1 ? http.Response('', 401, reasonPhrase: 'TokenExpired', headers: {'x-shipbook-pause': '120'}) : loginOk(),
        () => ConnectionClient.request('sessions/uploadSavedData', '[]', HttpMethod.post),
      );

      expect(response.statusCode, 401);
      expect(paths(), ['/v2/sessions/uploadSavedData']);
    });
  });

  group('back-off signal', () {
    for (final (status, retryAfter, seconds) in [
      (429, null, 300),
      (503, null, 300),
      (429, '120', 120),
      (503, '120', 120),
      (429, 'soon', 300),
      (503, 'Wed, 21 Oct 2026 07:28:00 GMT', 300),
      (429, '0', 300),
      (429, '-5', 300),
      (429, '7200', 3600),
      (503, '9223372036854775807', 3600),
    ]) {
      test('$status with Retry-After $retryAfter backs off for $seconds seconds', () async {
        await answered(status, retryAfter: retryAfter);

        expect(secondsUntil(SessionManager().backoffUntil), closeTo(seconds, 2));
        expect(SessionManager().pausedUntil, isNull);
        expect(SessionManager().token, 'token', reason: 'busy is not a refusal, the session stays');
        expect(Storage().getString('pause'), isNull, reason: 'a back-off is never saved');
      });
    }

    test('a 429 whose x-shipbook-pause is unusable backs off', () async {
      await answered(429, pause: 'soon', retryAfter: '120');

      expect(secondsUntil(SessionManager().backoffUntil), closeTo(120, 2));
      expect(SessionManager().pausedUntil, isNull);
    });

    test('a back-off is reported in the inner log', () async {
      Shipbook.enableInnerLog(true);

      await answered(503, retryAfter: '120');

      expect(printed, contains('Shipbook [WARNING]: backing off until ${SessionManager().backoffUntil!.toUtc().toIso8601String()}: the server answered 503 '));
    });
  });

  group('while paused', () {
    test('nothing is sent, logs and crashes are dropped, local appenders keep working', () async {
      await withServer(
        (request) => request.url.path.endsWith('auth/loginSdk') ? loginOk() : http.Response('', 429, headers: {'x-shipbook-pause': '120', 'retry-after': '120'}),
        () async {
          await Shipbook.start('appId', 'appKey');
          final local = TestAppender('local');
          LogManager().add(local, 'local');
          LogManager().loggers.add(Logger('', Severity.Verbose, Severity.Off, local));
          log(Severity.Error);
          Shipbook.flush();
          await pumpEventQueue();
          expect(SessionManager().paused, isTrue, reason: 'the upload was answered with a pause');
          requests.clear();

          log(Severity.Error);
          log(Severity.Debug);
          crash();
          Shipbook.screen('home');
          Shipbook.registerUser('user');
          Shipbook.flush();
          Shipbook.logout();
          await pumpEventQueue();
          final response = await ConnectionClient.request('sessions/uploadSavedData', '[]', HttpMethod.post);

          expect(response.statusCode, 429);
          expect(await SessionManager().innerLogin(), isNull);
          expect(await SessionManager().refreshToken(), isFalse);
          expect(requests, isEmpty);
          expect(Storage().getListSize(SESSION_DATA), 2, reason: 'the refused batch (its session and its log) stays, nothing from during the pause is added');
          expect(local.messages, hasLength(3));
          expect(local.exceptions, hasLength(1));
        },
      );
    });

    test('an unknown app is asked once, however often start is called', () async {
      await withServer((request) => http.Response('', 401, headers: {'x-shipbook-pause': '2592000', 'retry-after': '2592000'}), () async {
        for (var i = 0; i < 3; i++) {
          expect(await Shipbook.start('appId', 'appKey'), isNull);
        }
        expect(await Shipbook.start('appId', 'otherKey'), isNull);
      });

      expect(paths(), ['/v2/auth/loginSdk']);
      expect(SessionManager().pausedUntil!.difference(DateTime.now()).inDays, closeTo(30, 1));
    });

    test('a batch whose upload was refused goes out after the pause', () async {
      var refuse = true;
      await withServer(
        (request) => refuse && !request.url.path.endsWith('auth/loginSdk') ? http.Response('', 429, headers: {'x-shipbook-pause': '120', 'retry-after': '120'}) : loginOk(),
        () async {
          await Shipbook.start('appId', 'appKey');
          log(Severity.Error);
          Shipbook.flush();
          await pumpEventQueue();
          log(Severity.Error);

          refuse = false;
          SessionManager().pausedUntil = DateTime.now().subtract(const Duration(seconds: 1));
          log(Severity.Error);
          await pumpEventQueue();
          Shipbook.flush();
          await pumpEventQueue();
        },
      );

      expect(paths(), ['/v2/auth/loginSdk', '/v2/sessions/uploadSavedData', '/v2/auth/loginSdk', '/v2/sessions/uploadSavedData']);
      final sent = (jsonDecode(requests.last.body) as List).expand((session) => session['logs'] as List);
      expect(sent, hasLength(2), reason: 'the refused batch and the log after the pause, not the one from during it');
    });

    test('when the pause ends, the next log logs in once and logs are kept again', () async {
      await withServer((request) => loginOk(), () async {
        await Shipbook.start('appId', 'appKey');
        SessionManager().pause(SessionManager().appId, 3600, 429);
        log(Severity.Error);
        log(Severity.Debug);
        Shipbook.screen('home');
        await pumpEventQueue();
        expect(paths(), ['/v2/auth/loginSdk']);

        SessionManager().pausedUntil = DateTime.now().subtract(const Duration(seconds: 1));
        log(Severity.Error);
        log(Severity.Error);
        await pumpEventQueue();
      });

      expect(paths(), ['/v2/auth/loginSdk', '/v2/auth/loginSdk']);
      expect(SessionManager().token, 'token');
      expect(SessionManager().pausedUntil, isNull);
      expect(savedLogs(), 2, reason: 'only the logs after the pause, nothing from during it');
    });
  });

  group('while backing off', () {
    test('nothing is sent, logs and crashes are kept and go out afterwards on the same session', () async {
      Shipbook.enableInnerLog(true);
      var busy = true;
      await withServer(
        (request) => busy && !request.url.path.endsWith('auth/loginSdk') ? http.Response('', 503, headers: {'retry-after': '120'}) : loginOk(),
        () async {
          await Shipbook.start('appId', 'appKey');
          log(Severity.Error);
          Shipbook.flush();
          log(Severity.Error);
          await pumpEventQueue();
          expect(SessionManager().stopped, isTrue, reason: 'the upload was answered with a 503');
          requests.clear();

          log(Severity.Error);
          crash();
          Shipbook.registerUser('user');
          Shipbook.flush();
          await pumpEventQueue();
          final response = await ConnectionClient.request('sessions/uploadSavedData', '[]', HttpMethod.post);

          expect(response.statusCode, 429);
          expect(await SessionManager().innerLogin(), isNull);
          expect(requests, isEmpty);
          expect(savedLogs(), 4, reason: 'the batch that was answered busy, the log saved while it was in flight, and the two since');
          expect(SessionManager().token, 'token');
          expect(Storage().getString('pause'), isNull);

          busy = false;
          SessionManager().backoffUntil = DateTime.now().subtract(const Duration(seconds: 1));
          log(Severity.Error);
          Shipbook.flush();
          await pumpEventQueue();
        },
      );

      expect(paths(), ['/v2/sessions/uploadSavedData'], reason: 'the token is still there, so no new login');
      final sessions = jsonDecode(requests.single.body) as List;
      final orderIds = sessions.expand((session) => session['logs'] as List).map((log) => log['orderId'] as int).toList();
      expect(sessions.map((session) => session['token']), ['token', 'token'], reason: 'the busy batch, then one batch that no flush during the back-off touched');
      expect(orderIds, hasLength(5));
      expect(orderIds, [...orderIds]..sort(), reason: 'the batch that was answered busy goes back in front');
      expect(printed, isNot(contains(contains('failed upload'))));
    });

    test('a login answered busy is tried again by the first log afterwards', () async {
      var busy = true;
      await withServer((request) => busy ? http.Response('', 503) : loginOk(), () async {
        expect(await Shipbook.start('appId', 'appKey'), isNull);
        log(Severity.Error);
        expect(await Shipbook.start('appId', 'appKey'), isNull);
        Shipbook.logout();
        Shipbook.flush();
        await pumpEventQueue();
        expect(paths(), ['/v2/auth/loginSdk']);
        expect(secondsUntil(SessionManager().backoffUntil), closeTo(300, 2));

        busy = false;
        SessionManager().backoffUntil = DateTime.now().subtract(const Duration(seconds: 1));
        log(Severity.Error);
        log(Severity.Error);
        await pumpEventQueue();
      });

      expect(paths(), ['/v2/auth/loginSdk', '/v2/auth/loginSdk']);
      expect(SessionManager().token, 'token');
      expect(SessionManager().backoffUntil, isNull);
      expect(savedLogs(), 3, reason: 'the log from during the back-off is still there');
      expect(Storage().getString('pause'), isNull);
    });
  });

  group('the login error line', () {
    for (final (name, status, headers) in [
      ('a pause', 401, {'x-shipbook-pause': '120', 'retry-after': '120'}),
      ('a busy 429', 429, <String, String>{}),
      ('a busy 503', 503, <String, String>{}),
    ]) {
      test('is not printed when the answer was $name', () async {
        Shipbook.enableInnerLog(true);

        await withServer((request) => http.Response('', status, headers: headers), () => Shipbook.start('appId', 'appKey'));

        expect(SessionManager().stopped, isTrue);
        expect(printed, isNot(contains(contains('loginSdk rejected'))));
        expect(printed, isNot(contains(contains("didn't succeed to log"))));
      });
    }

    test('is printed for a 4xx with neither signal', () async {
      Shipbook.enableInnerLog(true);

      await withServer((request) => http.Response('', 401, headers: {'retry-after': '120'}), () => Shipbook.start('appId', 'appKey'));

      expect(printed, contains(contains('loginSdk rejected with 401')));
    });
  });

  group('saved pause', () {
    String saved({String appId = 'appId', String sdkVersion = Login.currentSdkVersion, Duration remaining = const Duration(hours: 1)}) =>
        jsonEncode({'appId': appId, 'sdkVersion': sdkVersion, 'until': DateTime.now().add(remaining).millisecondsSinceEpoch});

    test('a valid one keeps the SDK silent from the start', () async {
      Shipbook.enableInnerLog(true);
      final pause = saved();
      Storage().setString('pause', pause);

      final url = await withServer((request) => loginOk(), () async {
        final url = await Shipbook.start('appId', 'appKey');
        log(Severity.Error);
        Shipbook.flush();
        await pumpEventQueue();
        return url;
      });

      final until = DateTime.fromMillisecondsSinceEpoch(jsonDecode(pause)['until']);
      expect(url, isNull);
      expect(requests, isEmpty);
      expect(SessionManager().paused, isTrue);
      expect(Storage().getString('pause'), pause);
      expect(Storage().getListSize(SESSION_DATA), 0);
      expect(LogManager().appenders.keys, containsAll(['console', 'cloud']), reason: 'local logging is still configured');
      expect(printed, contains('Shipbook [WARNING]: paused until ${until.toUtc().toIso8601String()} (from an earlier run); nothing will be sent '));
      expect(printed, isNot(contains(contains('loginObjData'))), reason: 'login must not even be attempted');
    });

    for (final (name, pause) in [
      ('for another appId', saved(appId: 'otherApp')),
      ('for another SDK version', saved(sdkVersion: '0.0.1')),
      ('already in the past', saved(remaining: const Duration(seconds: -1))),
      ('more than 30 days ahead', saved(remaining: const Duration(days: 31))),
      ('that is not JSON', '\u{FFFD}\u{FFFD}not json'),
      ('with the wrong shape', '[1, 2]'),
      ('without a usable time', jsonEncode({'appId': 'appId', 'sdkVersion': Login.currentSdkVersion, 'until': 'tomorrow'})),
    ]) {
      test('one $name is removed and login happens', () async {
        Storage().setString('pause', pause);

        final url = await withServer((request) => loginOk(), () => Shipbook.start('appId', 'appKey'));

        expect(url, sessionUrl);
        expect(paths(), ['/v2/auth/loginSdk']);
        expect(SessionManager().paused, isFalse);
        expect(Storage().getString('pause'), isNull);
      });
    }
  });

  group('start', () {
    test('a second start with the same credentials does not log in again', () async {
      await withServer(numberedLogin, () async {
        final first = Shipbook.start('appId', 'appKey');
        final second = Shipbook.start('appId', 'appKey');

        expect(second, same(first));
        expect(await first, '$sessionUrl/1');
        expect(await Shipbook.start('appId', 'appKey'), '$sessionUrl/1');
      });

      expect(paths(), ['/v2/auth/loginSdk']);
    });

    test('a second start with the same credentials does not retry a failed login', () async {
      await withServer((request) => http.Response('', 500), () async {
        expect(await Shipbook.start('appId', 'appKey'), isNull);
        expect(await Shipbook.start('appId', 'appKey'), isNull);
      });

      expect(paths(), ['/v2/auth/loginSdk']);
    });

    test('other credentials log in again', () async {
      await withServer(numberedLogin, () async {
        expect(await Shipbook.start('appId', 'appKey'), '$sessionUrl/1');
        expect(await Shipbook.start('appId', 'otherKey'), '$sessionUrl/2');
        expect(await Shipbook.start('otherApp', 'otherKey'), '$sessionUrl/3');
      });

      expect(requests.map((request) => jsonDecode(request.body)['appKey']), ['appKey', 'otherKey', 'otherKey']);
      expect(requests.map((request) => request.headers['x-shipbook-app-id']), ['appId', 'appId', 'otherApp']);
    });

    test('logout creates a new session, except while paused or backing off', () async {
      await withServer(numberedLogin, () async {
        await Shipbook.start('appId', 'appKey');
        Shipbook.logout();
        await pumpEventQueue();
        expect(paths(), ['/v2/auth/loginSdk', '/v2/auth/loginSdk']);

        SessionManager().backOff(120, 503);
        Shipbook.logout();
        await pumpEventQueue();
        expect(requests, hasLength(2));

        SessionManager().pause(SessionManager().appId, 3600, 429);
        Shipbook.logout();
        await pumpEventQueue();
        expect(requests, hasLength(2));

        SessionManager().pausedUntil = DateTime.now().subtract(const Duration(seconds: 1));
        SessionManager().backoffUntil = DateTime.now().subtract(const Duration(seconds: 1));
        Shipbook.logout();
        log(Severity.Error);
        await pumpEventQueue();
        expect(requests, hasLength(3), reason: 'the logout login settles the ended pause, the log does not log in again');
      });
    });
  });

  group('an upload the server did not take', () {
    // Stands in for the server: each upload gets the next answer, a 200 once they run out, and only a 200 keeps the rows.
    Future<void> withUploads(List<http.Response Function()> answers, Future<void> Function(List<String> arrived) body) {
      final arrived = <String>[];
      return withServer((request) {
        if (!request.url.path.endsWith('sessions/uploadSavedData')) return loginOk();
        final response = answers.isEmpty ? http.Response('', 200) : answers.removeAt(0)();
        if (response.statusCode == 200) arrived.addAll(sessionsOf(request).expand((session) => session['logs'] as List<String>));
        return response;
      }, () => body(arrived));
    }

    for (final (name, answer) in <(String, http.Response Function())>[
      ('answered 500', () => http.Response('', 500)),
      ('answered 502 with Retry-After', () => http.Response('', 502, headers: {'retry-after': '120'})),
      ('that got no answer', () => throw http.ClientException('Connection failed')),
    ]) {
      test('an upload $name stays on the device, is sent again and arrives once', () async {
        await withUploads([answer], (arrived) async {
          await Shipbook.start('appId', 'appKey');
          log(Severity.Error, 'in the failed upload');
          Shipbook.flush();
          await pumpEventQueue();

          expect(arrived, isEmpty);
          expect(storedTypes(), ['token', 'log']);
          expect(storedMessages(), ['in the failed upload']);
          expect(SessionManager().stopped, isFalse);

          log(Severity.Error, 'next');
          Shipbook.flush();
          await pumpEventQueue();
          Shipbook.flush();
          await pumpEventQueue();

          expect(arrived, ['in the failed upload', 'next']);
        });

        expect(paths(), ['/v2/auth/loginSdk', '/v2/sessions/uploadSavedData', '/v2/sessions/uploadSavedData']);
        expect(uploadedSessions().last, {'token': 'token', 'logs': ['in the failed upload', 'next']});
        expect(Storage().getListSize(SESSION_DATA), 0);
        expect(SessionManager().token, 'token');
      });
    }

    for (final status in [403, 404]) {
      test('an upload answered $status is dropped, as before: it would be refused again', () async {
        await withUploads([() => http.Response('', status)], (arrived) async {
          await Shipbook.start('appId', 'appKey');
          log(Severity.Error, 'in the refused upload');
          Shipbook.flush();
          await pumpEventQueue();

          expect(Storage().getListSize(SESSION_DATA), 0);

          log(Severity.Error, 'next');
          Shipbook.flush();
          await pumpEventQueue();

          expect(arrived, ['next']);
        });
      });
    }

    test('an upload whose token expired and could not be refreshed stays on the device', () async {
      await withServer(
        (request) => switch (request.url.pathSegments.last) {
          'loginSdk' => loginOk(),
          'uploadSavedData' => http.Response('', 401, reasonPhrase: 'TokenExpired'),
          _ => http.Response('', 500),
        },
        () async {
          await Shipbook.start('appId', 'appKey');
          log(Severity.Error, 'kept');
          Shipbook.flush();
          await pumpEventQueue();
        },
      );

      expect(paths(), ['/v2/auth/loginSdk', '/v2/sessions/uploadSavedData', '/v2/auth/refreshSdkToken']);
      expect(SessionManager().token, isNull);
      expect(storedTypes(), ['token', 'log']);
      expect(storedMessages(), ['kept']);
    });

    test('a failed upload is tried again by the timer after a wait that doubles up to 300 seconds, and an OK answer resets the wait', () async {
      await withServer((request) => loginOk(), () => Shipbook.start('appId', 'appKey'));

      fakeAsync((async) {
        var connected = false;
        final tries = <int>[];
        final arrived = <String>[];
        void write(String message) => withServer((request) {
              tries.add(async.elapsed.inSeconds);
              if (!connected) throw http.ClientException('Connection failed');
              arrived.addAll(sessionsOf(request).expand((session) => session['logs'] as List<String>));
              return http.Response('', 200);
            }, () async => log(Severity.Error, message));

        write('kept');
        async.elapse(const Duration(seconds: 1300));

        expect(tries, [5, 15, 35, 75, 155, 315, 615, 915, 1215], reason: 'maxTime is 5: the first try, then waits of 10, 20, 40, 80, 160 and 300 seconds');
        expect(storedMessages(), ['kept']);

        connected = true;
        async.elapse(const Duration(seconds: 300));

        expect(tries.last, 1515);
        expect(arrived, ['kept']);
        expect(Storage().getListSize(SESSION_DATA), 0);

        write('next');
        async.elapse(const Duration(seconds: 5));

        expect(tries.last, 1600 + 5, reason: 'written at 1600, and sent after maxTime again');
        expect(arrived, ['kept', 'next']);
      });
    });

    test('a batch kept while the server is busy goes up on the timer once the back-off ends, with no new row to start it', () async {
      await withServer((request) => loginOk(), () => Shipbook.start('appId', 'appKey'));
      requests.clear();

      fakeAsync((async) {
        var busy = true;
        withServer((request) => busy ? http.Response('', 503, headers: {'retry-after': '120'}) : http.Response('', 200), () async => log(Severity.Error, 'kept'));
        async.elapse(const Duration(seconds: 60));

        expect(requests, hasLength(1), reason: 'while the server is busy the timer asks nothing');
        expect(storedMessages(), ['kept']);

        busy = false;
        SessionManager().backoffUntil = DateTime.now().subtract(const Duration(seconds: 1));
        async.elapse(const Duration(seconds: 10));

        expect(uploadedSessions().last, {'token': 'token', 'logs': ['kept']});
        expect(Storage().getListSize(SESSION_DATA), 0);
      });
    });

    test('storage that passed its limit is emptied, and the next row is saved with its token', () async {
      await withServer((request) => loginOk(), () async {
        await Shipbook.start('appId', 'appKey');
        log(Severity.Error, 'before the limit');
        Storage().addAllList(SESSION_DATA, List.generate(5000, (_) => {'type': 'log', 'data': {'message': 'old'}}));

        log(Severity.Error, 'after the limit');
      });

      expect(storedTypes(), ['token', 'log']);
      expect(storedMessages(), ['after the limit']);
    });
  });

  group('a row written before its token arrives', () {
    test('a log and a user written while the login is out are uploaded under the session\'s token, not as a session of their own', () async {
      final login = Completer<http.Response>();
      await withServer((request) => request.url.path.endsWith('auth/loginSdk') ? login.future : http.Response('', 200), () async {
        final started = Shipbook.start('appId', 'appKey');
        await pumpEventQueue();
        expect(paths(), ['/v2/auth/loginSdk'], reason: 'the login is out');

        log(Severity.Error, 'while the login is out');
        Shipbook.registerUser('user');
        await pumpEventQueue();
        expect(storedTypes(), ['login', 'log', 'user'], reason: 'on the device at once, where an app that ends now still finds it');

        login.complete(loginOk());
        expect(await started, sessionUrl);
        Shipbook.flush();
        await pumpEventQueue();
      });

      expect(uploadedSessions(), [
        {'token': 'token', 'user': 'user', 'logs': ['while the login is out']}
      ]);
      expect(Storage().getListSize(SESSION_DATA), 0);
    });

    test('what was written while a slow login was out goes up by itself once the login answers', () async {
      final fast = jsonDecode(defaultConfig);
      fast['appenders'][1]['config']['maxTime'] = 0;
      await seedConfig(jsonEncode(fast));
      final login = Completer<http.Response>();
      await withServer((request) => request.url.path.endsWith('auth/loginSdk') ? login.future : http.Response('', 200), () async {
        final started = Shipbook.start('appId', 'appKey');
        await pumpEventQueue();
        log(Severity.Error, 'while the login is out');
        await pumpEventQueue();
        expect(paths(), ['/v2/auth/loginSdk'], reason: 'the timer of the log has passed, and with no token nothing was sent');

        login.complete(http.Response(jsonEncode({'token': 'token', 'sessionUrl': sessionUrl, 'config': fast}), 200));
        await started;
        await pumpEventQueue();
      });

      expect(paths(), ['/v2/auth/loginSdk', '/v2/sessions/uploadSavedData']);
      expect(uploadedSessions(), [
        {'token': 'token', 'logs': ['while the login is out']}
      ]);
    });

    test('a start with no connection still saves with its login, and the next start uploads it as the session it was', () async {
      final login = Completer<http.Response>();
      await withServer((request) => login.isCompleted ? loginOk() : login.future, () async {
        final started = Shipbook.start('appId', 'appKey');
        await pumpEventQueue();
        log(Severity.Error, 'while the login is out');
        login.completeError(http.ClientException('Connection failed'));
        expect(await started, isNull);
        log(Severity.Error, 'after the login failed');

        expect(storedTypes(), ['login', 'log', 'log']);
        expect(storedMessages(), ['while the login is out', 'after the login failed']);
        expect(paths(), ['/v2/auth/loginSdk']);

        // The next run of the app: nothing of this one is left in memory.
        LogManager().clear();
        SessionManager().isInLoginRequest = false;
        await SessionManager().login('appId', 'appKey');
        Shipbook.flush();
        await pumpEventQueue();
      });

      expect(uploadedSessions(), [
        {'login': 'appId', 'logs': ['while the login is out', 'after the login failed']}
      ]);
    });

    for (final (name, answer, token, stored, uploaded) in [
      ('is uploaded under the new token', http.Response(jsonEncode({'token': 'token2'}), 200), 'token2', <String>[], [{'token': 'token2', 'logs': ['during the refresh']}]),
      ('that fails stays saved with its login, as before', http.Response('', 500), null, ['login', 'log'], <Map<String, dynamic>>[]),
    ]) {
      test('a log written during a token refresh $name', () async {
        final refresh = Completer<http.Response>();
        await withServer(
          (request) => switch (request.url.pathSegments.last) {
            'loginSdk' => loginOk(),
            'refreshSdkToken' => refresh.future,
            _ => http.Response('', 200),
          },
          () async {
            await Shipbook.start('appId', 'appKey');
            final refreshed = SessionManager().refreshToken();
            log(Severity.Error, 'during the refresh');
            expect(storedTypes(), ['login', 'log']);

            refresh.complete(answer);
            expect(await refreshed, token != null);
            Shipbook.flush();
            await pumpEventQueue();
          },
        );

        expect(SessionManager().token, token);
        expect(storedTypes(), stored);
        expect(uploadedSessions(), uploaded);
      });
    }

    test('a log written after a logout, before the new login answers, goes to the new session and not to the one before', () async {
      final second = Completer<http.Response>();
      await withServer(
        (request) => !request.url.path.endsWith('auth/loginSdk') ? http.Response('', 200) : requests.length == 1 ? loginOk(sessionUrl, 'token1') : second.future,
        () async {
          await Shipbook.start('appId', 'appKey');
          log(Severity.Error, 'before the logout');
          Shipbook.logout();
          await pumpEventQueue();
          log(Severity.Error, 'after the logout');

          second.complete(loginOk(sessionUrl, 'token2'));
          await pumpEventQueue();
          Shipbook.flush();
          await pumpEventQueue();
        },
      );

      expect(uploadedSessions(), [
        {'token': 'token1', 'logs': ['before the logout']},
        {'token': 'token2', 'logs': ['after the logout']}
      ]);
    });
  });
}
