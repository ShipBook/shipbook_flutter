import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart';

import '../../event_emitter.dart';
import '../base_event.dart';
import '../base_log.dart';
import '../exception.dart';
import '../message.dart';
import '../severity.dart';
import '../../networking/session_manager.dart';
import '/storage.dart';

import '../../networking/connection_client.dart';
import '../common_types.dart';
import '../login.dart';

import '../../inner_log.dart';
import '../user.dart';
import 'base_appender.dart';


enum DataType {
  token,
  login,
  user,
  log
}

class StorageData implements JsonEncodable {
  final DataType type;
  final dynamic data;

  StorageData({required this.type, required this.data});

  @override
  Json toJson() {
    return {
      'type': type.name,
      'data': data,
    };
  }
}

class SessionData implements JsonEncodable {
  String? token;
  Login? login;
  List<BaseLog> logs = [];
  User? user;

  SessionData({this.token, this.login, this.user, List<BaseLog>? logs}) {
    if (logs != null) this.logs = logs;
  }

  @override
  Json toJson() {
    final json = <String, dynamic>{};
    if (token != null) json['token'] = token;
    if (login != null) json['login'] = login!.toJson();
    if (user != null) json['user'] = user!.toJson();
    json['logs'] = logs.map((e) => e.toJson()).toList();
    return json;
  }
}



// ignore: constant_identifier_names
const SESSION_DATA = 'session_data';
class SBCloudAppender implements BaseAppender {
  // After a failed upload the timer's wait doubles from maxTime up to this, as in the JS SDKs.
  static const _failureMaxSeconds = 300;

  var maxTime = 4;
  var _flushSeverity = Severity.Verbose;
  var _flushSize = 1000;
  final _maxLogSize = 5000;

  var _flushQueue = <BaseLog>[];
  Timer? timer;
  var _failures = 0;
  // appstatesubsicription
  // var appStateSubscription;
  // eventlistener

  static var started = false;
  @override
  final String name;
  SBCloudAppender(this.name, Json? config){
    update(config);
    started = true;
    
    // add event listener for user change
    EventEmitter().on(EventType.userChange, _userChangeController);
    // What an earlier run, or the appender of the login before this one, left in storage goes up on the timer.
    if (Storage().getListSize(SESSION_DATA) > 0) _createTimer();

    InnerLog().i('SBCloudAppender created');
  }  

  @override
  void dispose() {
    EventEmitter().off(EventType.userChange, _userChangeController);
  }

  void _userChangeController(dynamic data) {
    InnerLog().d('user change event');
    if (SessionManager().paused) return;
    if (data is User) { 
      saveToStorage(data);
      _createTimer();
    }
  }

  @override
  void update(Json? config) {
    maxTime = config?['maxTime'] ?? maxTime;
    _flushSeverity = (config?['flushSeverity'] != null) ? stringToSeverity(config!['flushSeverity']) : _flushSeverity;
    _flushSize = config?['flushSize'] ?? _flushSize;
  }

  @override
  Future<void> push(log) async {
    if (SessionManager().paused) return;
    SessionManager().loginAfterStop();

    if (log.type == LogType.message) {
      await _pushMessage(log as Message);
    } else if (log.type == LogType.exception) {
      await _pushException(log as SBException);
    } else if (log is BaseEvent) {
      await _pushEvent(log);
    } else {
      InnerLog().e('Invalid log type: ${log.type}');
    }
  }

   Future<void> _pushMessage(Message log) async {
    // send message to server
    final Message message = log;
    _flushQueue.add(message);
    if (_flushSeverity.index < message.severity.index) {
      InnerLog().d('entered flush queue');
      if (_flushQueue.length > _flushSize) _flushQueue.removeAt(0);
    }
    else { // the info must be flushed and saved 
      InnerLog().d('entered save ');
      final flushQueueTemp = [..._flushQueue];
      _flushQueue = [];
      saveToStorage(flushQueueTemp);
      _createTimer();
    }
  }

  Future<void> _pushException(SBException exception) async {
    InnerLog().d('entered push exception');
    _flushQueue.add(exception);
    final flushQueueTemp = [..._flushQueue];
    _flushQueue = [];
    saveToStorage(flushQueueTemp);
    _createTimer();
  }

  Future<void> _pushEvent(BaseEvent event) async {
    InnerLog().d('entered push event');
    _flushQueue.add(event);
    if (_flushQueue.length > _flushSize) _flushQueue.removeAt(0);
  }

  @override
  void flush() {
    InnerLog().d('flushed logs');
    _send();
  }

  Future<void> _send() async {
    InnerLog().d('entered send');
    if (timer != null) {
      timer!.cancel();
      timer = null;
    }

    // while nothing can be sent the saved logs stay untouched
    final token = SessionManager().token;
    if (token == null) return;
    if (SessionManager().stopped) {
      // What a failed upload left in storage is tried again once the server takes requests.
      if (_failures > 0) _createTimer();
      return;
    }

    final batch = Storage().getList(SESSION_DATA) ?? [];
    Storage().remove(SESSION_DATA);
    final loginTime = SessionManager().loginObj?.toJson()['time'];
    for (final row in batch) {
      // Saved before its token came, a row is under this session's login, and uploaded with it would become a session of its own.
      if (row['type'] != DataType.login.name || row['data']['time'] != loginTime) continue;
      row['type'] = DataType.token.name;
      row['data'] = token;
    }
    final sessionsData = loadSessionData(batch);

    if (sessionsData.isEmpty) return;

    final json = sessionsData.map((e) => e.toJson()).toList();
    final data = jsonEncode(json);

    Response? resp;
    try {
      resp = await ConnectionClient.request('sessions/uploadSavedData', data, HttpMethod.post);
    } catch (e) {
      InnerLog().e('no answer to the upload: $e');
    }

    if (resp != null && ConnectionClient.isOk(resp)) {
      _failures = 0;
      InnerLog().d('got ok of upload ${resp.body}');
      return;
    }
    // the pause or back-off line already says what the server answered
    if (resp != null && !SessionManager().stopped) InnerLog().e('failed upload ${resp.statusCode} ${resp.body}');
    // Any other refusal would be the same the next time, so the batch is dropped, as before.
    if (resp != null && resp.statusCode < 500 && resp.statusCode != 429 && !SessionManager().stopped && SessionManager().token != null) return;

    // No answer, a busy or failing server, a pause or a lost token: the batch was not taken, so it goes back in front of what was saved since.
    _failures++;
    Storage().setList(SESSION_DATA, [...batch, ...?Storage().getList(SESSION_DATA)]);
    _createTimer();
  }

  List<SessionData> loadSessionData(List<Json> storageData) { // should be private but for testing it is public
    InnerLog().d('entered load session data');
    final List<SessionData> sessionsData = [];
    SessionData? sessionData;
    InnerLog().d('dataType values: ${DataType.values}');
    for (var data in storageData) {
      DataType type = DataType.values.byName(data['type']);
      switch(type) {
        case DataType.token:
          if (sessionData != null) sessionsData.add(sessionData);
          sessionData = SessionData(token: data['data']);
          break;
        case DataType.login:
          if (sessionData != null) sessionsData.add(sessionData);
          sessionData = SessionData(login: Login.fromJson(data['data']));
          break;
        case DataType.user:
          sessionData!.user = User.fromJson(data['data']);
          InnerLog().d('user: ${sessionData.user}');
          break;
        case DataType.log: 
          if (sessionData == null) {
            InnerLog().e('session data is null $storageData');
          } else {
            final logs = BaseLog.fromJson(data['data']);
            sessionData.logs.add(logs);
          }
          break;
      }
    }

    if (sessionData != null) sessionsData.add(sessionData);

    return sessionsData;
  }


  void saveToStorage(dynamic data) { // should be private but for testing it is public
    InnerLog().d('entered save to storage');
    var storageData = Storage().getList(SESSION_DATA) ?? [];

    // first delete all if there are more than maxLogSize
    if (storageData.length > _maxLogSize) storageData = [];

    // Storage is shared by the appender of every login, so what its last rows are under is read from it, not remembered.
    final last = storageData.lastWhere((row) => row['type'] == DataType.token.name || row['type'] == DataType.login.name, orElse: () => {});
    final token = SessionManager().token;
    final login = SessionManager().loginObj?.toJson();
    if (token != null) {
      if (last['data'] != token) storageData.add(StorageData(type: DataType.token, data: token).toJson());
    } else if (login != null) {
      if (last['type'] != DataType.login.name || last['data']['time'] != login['time']) storageData.add(StorageData(type: DataType.login, data: login).toJson());
    }

    if (data is List<BaseLog>) {
      for (var log in data) {
        storageData.add(StorageData(type: DataType.log, data: log.toJson()).toJson());
      }
    } else if (data is User) {
      storageData.add(StorageData(type: DataType.user, data: data.toJson()).toJson());
    } else {
      throw ArgumentError('Invalid data type. Expected List<BaseLog> or User.');
    }

    Storage().setList(SESSION_DATA, storageData);
  }

  void _createTimer() {
    if (timer != null) return;
    final seconds = _failures == 0 ? maxTime : min(max(maxTime, 1) << min(_failures, 9), _failureMaxSeconds);
    timer = Timer(Duration(seconds: seconds), () {
      timer = null;
      _send();
    });

    InnerLog().i('Timer created');
  }
  
}