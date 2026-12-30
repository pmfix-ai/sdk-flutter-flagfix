import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

const sdkName = 'eloko-flutter';
const sdkVersion = '0.1.0';
const _header = 'X-Eloko-Sdk-Key';

class HttpResult {
  HttpResult(this.status, this.headers, this.body);
  final int status;
  final Map<String, String> headers;
  final List<int> body;
}

typedef Exchange = Future<HttpResult> Function(
  String method,
  String url,
  Map<String, String> headers,
  List<int>? body,
);

class TrackReceipt {
  TrackReceipt(this.eventId, this.queued, [this.reason]);
  final String eventId;
  final bool queued;
  final String? reason;
}

class ElokoException implements Exception {
  ElokoException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Client Flutter / Dart. Les appels réseau sont asynchrones.
/// `mode` vaut `server` (evaluate-all) ou `client` (evaluate-public).
class ElokoClient {
  ElokoClient({
    required this.sdkKey,
    required String apiHost,
    this.mode = 'server',
    String? ingestHost,
    int? flushIntervalMs,
    int? pollIntervalMs,
    this.maxEvents = 20,
    Map<String, Object?>? defaultFlags,
    Exchange? transport,
  }) : apiHost = _strip(apiHost) {
    if (sdkKey.isEmpty) throw ArgumentError('sdkKey is required');
    if (apiHost.isEmpty) throw ArgumentError('apiHost is required');
    if (mode != 'server' && mode != 'client') {
      throw ArgumentError("mode must be server or client");
    }
    _ingest = resolveIngestHost(apiHost, ingestHost);
    _defaults = Map<String, Object?>.of(defaultFlags ?? {});
    _transport = transport ?? _httpExchange;
    _flags.addAll(_defaultFlags());
  }

  final String sdkKey;
  final String apiHost;
  final String mode;
  final int maxEvents;
  late final String _ingest;
  late final Exchange _transport;
  late final Map<String, Object?> _defaults;

  String anonymousId = '\$device:${_uuid()}';
  String? userId;
  final Map<String, Object?> traits = {};
  final Map<String, Map<String, Object?>> _flags = {};
  final List<Map<String, Object?>> _queue = [];
  final Set<String> _exposureSeen = {};
  int _version = 0;
  String? _etag;
  int _sequence = 0;
  final String _sourceId = 'src_${_uuid().replaceAll('-', '').substring(0, 12)}';
  bool _started = false;
  bool _shuttingDown = false;
  bool _suspended = false;
  int _generation = 0;
  int _accepted = 0;
  String? _lastError;
  final List<void Function(String)> _trackListeners = [];

  static ElokoClient server(String serverKey, String apiHost) =>
      ElokoClient(sdkKey: serverKey, apiHost: apiHost, mode: 'server');

  static ElokoClient client(String clientKey, String apiHost) =>
      ElokoClient(sdkKey: clientKey, apiHost: apiHost, mode: 'client');

  Future<void> start() async {
    if (_shuttingDown) throw ElokoException('SHUTTING_DOWN');
    if (_started) return;
    await refreshFlags();
    _started = true;
  }

  Future<void> shutdown() async {
    _shuttingDown = true;
    await flush();
    _started = false;
  }

  Future<TrackReceipt> identify(String id, [Map<String, Object?> traits = const {}]) async {
    final next = {...this.traits, ...traits};
    if (userId == id && jsonEncode(this.traits) == jsonEncode(next)) {
      return TrackReceipt('', false, 'IDENTIFY_UNCHANGED');
    }
    userId = id;
    this.traits
      ..clear()
      ..addAll(next);
    _exposureSeen.clear();
    _applyDefaults();
    _generation++;
    await refreshFlags();
    return _capture('identify', '\$identify', traits, null);
  }

  TrackReceipt track(String name, [Map<String, Object?> properties = const {}]) {
    final receipt = _capture('track', name, properties, null);
    if (receipt.queued) {
      for (final listener in List.of(_trackListeners)) {
        try {
          listener(name);
        } catch (_) {}
      }
    }
    return receipt;
  }

  /// Clé de ciblage courante : l'utilisateur identifié, sinon l'appareil anonyme.
  String get targetingKey => userId ?? anonymousId;

  /// Appelé après chaque `track` accepté (utilisé par `ElokoSurveys`). Retourne le désabonnement.
  void Function() addTrackListener(void Function(String name) listener) {
    _trackListeners.add(listener);
    return () => _trackListeners.remove(listener);
  }

  /// POST JSON vers l'API runtime avec la clé SDK (questionnaires in-app).
  Future<HttpResult> runtimePost(String path, Map<String, Object?> body) => _transport(
        'POST',
        '$apiHost$path',
        {_header: sdkKey, 'Content-Type': 'application/json'},
        utf8.encode(jsonEncode(body)),
      );

  TrackReceipt trackExposure(String key, [Map<String, Object?> details = const {}]) =>
      _emitExposure(key, details, false);

  TrackReceipt trackExperimentExposure(String key, [Map<String, Object?> details = const {}]) {
    final experiment = _flags[key]?['experiment'];
    if (experiment is! Map || experiment['inExperiment'] != true || experiment['id'] == null) {
      return TrackReceipt('', false, 'NOT_IN_EXPERIMENT');
    }
    return _emitExposure(key, details, true);
  }

  Map<String, Object?> getExperimentFlag(String key) {
    final flag = getFlag(key) ?? {'key': key, 'enabled': false, 'variant': null, 'experiment': null};
    final experiment = flag['experiment'];
    final exposure = experiment is Map && experiment['inExperiment'] == true && experiment['id'] != null
        ? _emitExposure(key, {}, true)
        : TrackReceipt('', false, 'NOT_IN_EXPERIMENT');
    final variant = (flag['variant'] ?? (experiment is Map ? experiment['variant'] : null)) as String?;
    return {
      'value': getValue(key),
      'enabled': flag['enabled'] == true,
      'variant': variant,
      'experiment': experiment,
      'exposure': exposure,
    };
  }

  bool hasFeature(String key, {bool? fallback}) {
    final flag = _flags[key];
    if (flag != null) return flag['enabled'] == true;
    if (fallback != null) return fallback;
    if (!_defaults.containsKey(key)) return false;
    final value = _defaults[key];
    return value is bool ? value : value != null;
  }

  Object? getValue(String key, {Object? fallback, bool hasFallback = false}) {
    final flag = _flags[key];
    if (flag != null) return flag['value'] ?? flag['enabled'];
    if (hasFallback) return fallback;
    return _defaults[key];
  }

  Map<String, Object?>? getFlag(String key) => _flags[key];

  Future<void> refreshFlags() async {
    final generation = _generation;
    final context = <String, Object?>{'anonymousId': anonymousId};
    if (userId != null) context['userId'] = userId;
    context.addAll(traits);
    final path = mode == 'server' ? '/api/v1/runtime/evaluate-all' : '/api/v1/runtime/evaluate-public';
    final headers = {_header: sdkKey, 'Content-Type': 'application/json'};
    if (_etag != null) headers['If-None-Match'] = _etag!;
    final HttpResult response;
    try {
      response = await _transport(
        'POST',
        '$apiHost$path',
        headers,
        utf8.encode(jsonEncode({'targetingKey': userId ?? anonymousId, 'context': context})),
      );
    } catch (error) {
      _lastError = '$error';
      return;
    }
    if (response.status == 304) {
      if (generation == _generation) _lastError = null;
      return;
    }
    if (response.status < 200 || response.status >= 300) {
      _lastError = 'Flags HTTP ${response.status}';
      return;
    }
    if (generation != _generation) return;
    final body = jsonDecode(utf8.decode(response.body)) as Map<String, dynamic>;
    final flags = <String, Map<String, Object?>>{};
    for (final raw in (body['flags'] as List? ?? [])) {
      final flag = Map<String, Object?>.from(raw as Map);
      flags['${flag['key']}'] = flag;
    }
    for (final entry in _defaultFlags().entries) {
      flags.putIfAbsent(entry.key, () => entry.value);
    }
    _flags
      ..clear()
      ..addAll(flags);
    _version = (body['configurationVersion'] as num?)?.toInt() ?? _version;
    _etag = _headerValue(response.headers, 'etag') ?? _etag;
    _lastError = null;
  }

  Future<Map<String, Object>> flush() async {
    var flushed = 0;
    while (true) {
      if (_suspended || _queue.isEmpty) {
        return {'flushed': flushed, 'remaining': _queue.length};
      }
      final batch = _takeBatch();
      final HttpResult response;
      try {
        response = await _transport(
          'POST',
          '$_ingest/api/v1/ingest/events',
          {_header: sdkKey, 'Content-Type': 'application/json'},
          utf8.encode(jsonEncode({'events': batch})),
        );
      } catch (error) {
        _queue.insertAll(0, batch);
        _lastError = '$error';
        return {'flushed': flushed, 'remaining': _queue.length};
      }
      if (response.status == 401 || response.status == 403) {
        _queue.insertAll(0, batch);
        _suspended = true;
        _lastError = 'Ingest HTTP ${response.status}';
        return {'flushed': flushed, 'remaining': _queue.length};
      }
      if (response.status == 202 || (response.status >= 200 && response.status < 300)) {
        final body = response.body.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(utf8.decode(response.body)) as Map<String, dynamic>;
        final kept = _reconcile(batch, body);
        _accepted += (body['acceptedIds'] as List?)?.length ?? 0;
        _queue.insertAll(0, kept);
        flushed += batch.length - kept.length;
        _lastError = null;
        if (kept.isNotEmpty) return {'flushed': flushed, 'remaining': _queue.length};
        continue;
      }
      _queue.insertAll(0, batch);
      _lastError = 'Ingest HTTP ${response.status}';
      return {'flushed': flushed, 'remaining': _queue.length};
    }
  }

  void resume() => _suspended = false;

  Map<String, Object?> diagnostics() => {
        'started': _started,
        'queueSize': _queue.length,
        'accepted': _accepted,
        'exportSuspended': _suspended,
        'lastError': _lastError,
        'configurationVersion': _version,
      };

  static String resolveIngestHost(String apiHost, String? ingestHost) {
    if (ingestHost != null && ingestHost.trim().isNotEmpty) return _strip(ingestHost);
    final uri = Uri.parse(_strip(apiHost));
    if (uri.hasPort && uri.port == 18080) {
      return uri.replace(port: 18081).origin;
    }
    return _strip(apiHost);
  }

  TrackReceipt _capture(String kind, String name, Map<String, Object?> properties, String? eventId) {
    final id = eventId ?? 'evt_${_uuid().replaceAll('-', '')}';
    if (name.isEmpty) return TrackReceipt(id, false, 'INVALID_EVENT');
    if (_shuttingDown) return TrackReceipt(id, false, 'SHUTTING_DOWN');
    if (!_started) return TrackReceipt(id, false, 'NOT_STARTED');
    _sequence++;
    final event = <String, Object?>{
      'schemaVersion': 1,
      'eventId': id,
      'kind': kind,
      'name': name,
      'occurredAt': DateTime.now().toUtc().toIso8601String(),
      'anonymousId': anonymousId,
      'properties': properties,
      'context': {
        'library': {'name': sdkName, 'version': sdkVersion},
      },
      'sdk': {'name': sdkName, 'version': sdkVersion},
      'sourceInstanceId': _sourceId,
      'sequence': _sequence,
      if (userId != null) 'userId': userId,
    };
    _queue.add(event);
    return TrackReceipt(id, true);
  }

  TrackReceipt _emitExposure(String key, Map<String, Object?> details, bool requireExperiment) {
    final flag = _flags[key];
    final experiment = flag?['experiment'];
    final enrolled = experiment is Map && experiment['inExperiment'] == true && experiment['id'] != null;
    if (requireExperiment && !enrolled) return TrackReceipt('', false, 'NOT_IN_EXPERIMENT');
    final identity = userId ?? anonymousId;
    final experimentId = experiment is Map ? experiment['id']?.toString() ?? '' : '';
    final dedupe = experimentId.isEmpty ? '$identity:$key' : '$identity:exp:$experimentId';
    if (_exposureSeen.contains(dedupe)) return TrackReceipt('', false, 'DUPLICATE_EXPOSURE');
    _exposureSeen.add(dedupe);
    final variant = (experiment is Map ? experiment['variant'] : null) ?? flag?['variant'] ?? ((flag?['enabled'] == true) ? 'on' : 'off');
    final properties = <String, Object?>{
      'featureKey': key,
      'variant': variant,
      'configurationVersion': _version != 0 ? _version : (flag?['configurationVersion'] ?? 0),
      ...details,
      if (experimentId.isNotEmpty) 'experimentId': experimentId,
      if (experimentId.isNotEmpty) 'subjectType': (experiment is Map ? experiment['subjectType'] : null) ?? 'USER',
      if (experimentId.isNotEmpty)
        'subjectKey': _subjectKey(
          (experiment is Map ? experiment['subjectType'] : null)?.toString() ?? 'USER',
          traits,
          userId,
          anonymousId,
        ),
    };
    final receipt = _capture('exposure', '\$exposure', properties, _uuid());
    if (!receipt.queued) _exposureSeen.remove(dedupe);
    return receipt;
  }

  List<Map<String, Object?>> _takeBatch() {
    final batch = _queue.take(maxEvents).toList();
    _queue.removeRange(0, batch.length);
    return batch;
  }

  void _applyDefaults() {
    _flags
      ..clear()
      ..addAll(_defaultFlags());
    _etag = null;
  }

  Map<String, Map<String, Object?>> _defaultFlags() {
    final flags = <String, Map<String, Object?>>{};
    for (final entry in _defaults.entries) {
      if (entry.value is bool) {
        flags[entry.key] = {'key': entry.key, 'enabled': entry.value, 'value': null};
      } else {
        flags[entry.key] = {'key': entry.key, 'enabled': true, 'value': entry.value};
      }
    }
    return flags;
  }

  static List<Map<String, Object?>> _reconcile(List<Map<String, Object?>> batch, Map<String, dynamic> body) {
    final confirmed = <String>{
      ...((body['acceptedIds'] as List?) ?? []).map((id) => '$id'),
      ...((body['duplicateIds'] as List?) ?? []).map((id) => '$id'),
    };
    for (final item in (body['rejected'] as List?) ?? []) {
      if (item is Map && item['retryable'] != true && item['eventId'] != null) {
        confirmed.add('${item['eventId']}');
      }
    }
    return batch.where((event) => !confirmed.contains('${event['eventId']}')).toList();
  }

  static String _subjectKey(String subjectType, Map<String, Object?> traits, String? userId, String anonymousId) {
    String? pick(List<String> keys) {
      for (final key in keys) {
        final value = traits[key];
        if (value is String && value.trim().isNotEmpty && value.trim() != 'null') return value.trim();
      }
      return null;
    }
    final picked = switch (subjectType.toUpperCase()) {
      'ACCOUNT' => pick(['accountId', 'account_id']),
      'ORGANIZATION' => pick(['organizationId', 'organization_id', 'orgId']),
      'DEVICE' => pick(['deviceId', 'device_id']) ?? anonymousId.replaceFirst('\$device:', ''),
      _ => pick(['userId', 'user_id', 'anonymousId', 'anonymous_id']),
    };
    return picked ?? userId ?? anonymousId;
  }

  static String? _headerValue(Map<String, String> headers, String name) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name) return entry.value;
    }
    return null;
  }

  static String _strip(String value) => value.endsWith('/') ? value.substring(0, value.length - 1) : value;

  static String _uuid() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }
}

final http.Client _sharedHttp = http.Client();

Future<HttpResult> _httpExchange(String method, String url, Map<String, String> headers, List<int>? body) async {
  final request = http.Request(method, Uri.parse(url))
    ..headers.addAll(headers)
    ..bodyBytes = body ?? const [];
  final response = await _sharedHttp.send(request);
  return HttpResult(response.statusCode, response.headers, await response.stream.toBytes());
}
