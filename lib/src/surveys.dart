import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'client.dart';

// Questionnaires in-app Eloko, contrat `/api/v1/runtime/surveys` (le même pour tous les SDK).
// Le serveur décide du ciblage et de la pression ; le SDK choisit le moment : écran, `track`, délai.

class SurveyChoice {
  SurveyChoice(this.id, this.label);
  final String id;
  final String label;
}

class SurveyScale {
  SurveyScale(this.min, this.max, this.minLabel, this.maxLabel);
  final int min;
  final int max;
  final String? minLabel;
  final String? maxLabel;
}

class SurveyQuestion {
  SurveyQuestion({
    required this.id,
    required this.type,
    required this.label,
    required this.required,
    this.choices = const [],
    this.scale,
  });
  final String id;
  final String type;
  final String label;
  final bool required;
  final List<SurveyChoice> choices;
  final SurveyScale? scale;
}

class SurveyTrigger {
  SurveyTrigger(this.event, this.pages, this.delaySeconds);
  final String? event;
  final List<String> pages;
  final int delaySeconds;
}

class InAppSurvey {
  InAppSurvey({
    required this.distributionId,
    required this.campaignId,
    required this.surveyVersion,
    required this.title,
    required this.description,
    required this.consentRequired,
    required this.consentPolicyVersion,
    required this.questions,
    required this.trigger,
    required this.position,
  });

  final String distributionId;
  final String campaignId;
  final int surveyVersion;
  final String title;
  final String? description;
  final bool consentRequired;
  final String? consentPolicyVersion;
  final List<SurveyQuestion> questions;
  final SurveyTrigger trigger;
  final String position;

  factory InAppSurvey.fromJson(Map<String, dynamic> raw) {
    final trigger = (raw['trigger'] as Map?)?.cast<String, dynamic>() ?? const {};
    return InAppSurvey(
      distributionId: raw['distributionId'] as String,
      campaignId: raw['campaignId'] as String? ?? '',
      surveyVersion: (raw['surveyVersion'] as num?)?.toInt() ?? 1,
      title: raw['title'] as String? ?? '',
      description: raw['description'] as String?,
      consentRequired: raw['consentRequired'] as bool? ?? false,
      consentPolicyVersion: raw['consentPolicyVersion'] as String?,
      questions: ((raw['questions'] as List?) ?? const []).map((q) {
        final item = (q as Map).cast<String, dynamic>();
        final scale = (item['scale'] as Map?)?.cast<String, dynamic>();
        return SurveyQuestion(
          id: item['id'] as String,
          type: item['type'] as String? ?? '',
          label: item['label'] as String? ?? '',
          required: item['required'] as bool? ?? false,
          choices: ((item['choices'] as List?) ?? const []).map((c) {
            final choice = (c as Map).cast<String, dynamic>();
            return SurveyChoice(choice['id'] as String? ?? '', choice['label'] as String? ?? '');
          }).toList(),
          scale: scale == null
              ? null
              : SurveyScale(
                  (scale['min'] as num?)?.toInt() ?? 0,
                  (scale['max'] as num?)?.toInt() ?? 0,
                  scale['minLabel'] as String?,
                  scale['maxLabel'] as String?,
                ),
        );
      }).toList(),
      trigger: SurveyTrigger(
        trigger['event'] as String?,
        ((trigger['pages'] as List?) ?? const []).cast<String>(),
        (trigger['delaySeconds'] as num?)?.toInt() ?? 0,
      ),
      position: raw['position'] as String? ?? 'BOTTOM_SHEET',
    );
  }
}

/// `value` : String, int, bool ou List<String> (choix multiples).
class SurveyAnswer {
  SurveyAnswer(this.questionId, this.value);
  final String questionId;
  final Object value;
}

class SurveyReceipt {
  SurveyReceipt(this.receiptId, this.submittedAt);
  final String receiptId;
  final String submittedAt;
}

/// Questionnaire à afficher, remis au rendu (`showElokoSurvey` ou interface de l'application).
class SurveyPrompt {
  SurveyPrompt._(this.survey, this._engine) : _submissionId = _randomId();

  final InAppSurvey survey;
  final ElokoSurveys _engine;
  final String _submissionId;
  bool _shownSent = false;
  bool _closed = false;

  /// À appeler quand le questionnaire est réellement visible (compte un affichage).
  Future<void> shown() async {
    if (_shownSent || _closed) return;
    _shownSent = true;
    await _engine._impression(this, 'SHOWN');
  }

  Future<void> dismiss() async {
    if (_closed) return;
    _closed = true;
    _engine._finish(this);
    await _engine._impression(this, 'DISMISSED');
  }

  Future<SurveyReceipt> submit(List<SurveyAnswer> answers, {bool consentAccepted = false}) async {
    final receipt = await _engine._submit(this, answers, consentAccepted, _submissionId);
    _closed = true;
    _engine._finish(this);
    return receipt;
  }
}

typedef SurveyScheduler = void Function() Function(Duration delay, void Function() task);

void Function() _timerScheduler(Duration delay, void Function() task) {
  final timer = Timer(delay, task);
  return timer.cancel;
}

/// Moteur headless : un seul questionnaire à la fois, chacun au plus une fois par session.
class ElokoSurveys {
  ElokoSurveys({
    required this.client,
    this.platform = 'FLUTTER',
    this.locale,
    SurveyScheduler? scheduler,
    this.onError,
  }) : _scheduler = scheduler ?? _timerScheduler;

  final ElokoClient client;
  final String platform;
  final String? locale;
  final void Function(Object error)? onError;
  final SurveyScheduler _scheduler;

  List<InAppSurvey> _surveys = [];
  String? _screen;
  SurveyPrompt? _active;
  void Function()? _pending;
  final Set<String> _presented = {};
  final List<void Function(SurveyPrompt)> _listeners = [];
  void Function()? _stopTracking;

  /// Écoute les `track` du client.
  void start() {
    _stopTracking ??= client.addTrackListener(onEvent);
  }

  void stop() {
    _stopTracking?.call();
    _stopTracking = null;
    _pending?.call();
    _pending = null;
  }

  Future<List<InAppSurvey>> refresh() async {
    try {
      final response = await client.runtimePost('/api/v1/runtime/surveys/eligible', {
        'targetingKey': client.targetingKey,
        'traits': client.traits,
        'platform': platform,
        if (locale != null) 'locale': locale,
      });
      if (response.status < 200 || response.status >= 300) {
        throw ElokoException('Surveys HTTP ${response.status}');
      }
      final root = jsonDecode(utf8.decode(response.body)) as Map<String, dynamic>;
      _surveys = ((root['surveys'] as List?) ?? const [])
          .map((s) => InAppSurvey.fromJson((s as Map).cast<String, dynamic>()))
          .toList();
    } catch (error) {
      onError?.call(error);
    }
    _evaluate(null);
    return surveys;
  }

  List<InAppSurvey> get surveys => List.unmodifiable(_surveys);

  /// Écran courant (nom de route), comparé aux motifs `pages`.
  void setScreen(String? name) {
    if (name == _screen) return;
    _screen = name;
    _evaluate(null);
  }

  void onEvent(String name) => _evaluate(name);

  void Function() onSurvey(void Function(SurveyPrompt prompt) listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  /// Affiche tout de suite un questionnaire éligible (id de campagne ou de diffusion).
  bool show(String id) {
    if (_active != null) return false;
    final matches = _surveys.where((s) => s.campaignId == id || s.distributionId == id);
    if (matches.isEmpty) return false;
    _present(matches.first);
    return true;
  }

  void _evaluate(String? event) {
    if (_active != null || _pending != null) return;
    final screen = _screen;
    final candidates = _surveys.where(
      (s) => !_presented.contains(s.distributionId) && shouldTrigger(s, event: event, page: screen),
    );
    if (candidates.isEmpty) return;
    final survey = candidates.first;
    final delay = max(0, survey.trigger.delaySeconds);
    if (delay == 0) {
      _present(survey);
      return;
    }
    _pending = _scheduler(Duration(seconds: delay), () {
      _pending = null;
      if (_screen != screen && survey.trigger.pages.isNotEmpty) {
        _evaluate(null);
      } else {
        _present(survey);
      }
    });
  }

  void _present(InAppSurvey survey) {
    if (_presented.contains(survey.distributionId) || _active != null || _listeners.isEmpty) return;
    _presented.add(survey.distributionId);
    final prompt = SurveyPrompt._(survey, this);
    _active = prompt;
    for (final listener in List.of(_listeners)) {
      try {
        listener(prompt);
      } catch (error) {
        onError?.call(error);
      }
    }
  }

  void _finish(SurveyPrompt prompt) {
    if (identical(_active, prompt)) _active = null;
    _surveys = _surveys.where((s) => s.distributionId != prompt.survey.distributionId).toList();
  }

  Future<void> _impression(SurveyPrompt prompt, String kind) async {
    try {
      final response = await client.runtimePost(
        '/api/v1/runtime/surveys/${prompt.survey.distributionId}/impressions',
        {'targetingKey': client.targetingKey, 'kind': kind},
      );
      if (response.status < 200 || response.status >= 300) {
        throw ElokoException('Survey impression HTTP ${response.status}');
      }
    } catch (error) {
      onError?.call(error);
    }
  }

  Future<SurveyReceipt> _submit(
    SurveyPrompt prompt,
    List<SurveyAnswer> answers,
    bool consentAccepted,
    String submissionId,
  ) async {
    final survey = prompt.survey;
    final missing = missingRequired(survey, answers);
    if (missing.isNotEmpty) throw ElokoException('Required answers missing: $missing');
    final response = await client.runtimePost('/api/v1/runtime/surveys/${survey.distributionId}/responses', {
      'targetingKey': client.targetingKey,
      'surveyVersion': survey.surveyVersion,
      'answers': [
        for (final answer in answers)
          if (!isEmptyAnswer(answer.value)) {'questionId': answer.questionId, 'value': answer.value},
      ],
      'clientSubmissionId': submissionId,
      if (survey.consentRequired)
        'consent': {
          'accepted': consentAccepted,
          if (survey.consentPolicyVersion != null) 'policyVersion': survey.consentPolicyVersion,
        },
      'context': {
        'platform': platform,
        if (_screen != null) 'screen': _screen,
        if (locale != null) 'locale': locale,
        'sdk': '$sdkName/$sdkVersion',
      },
    });
    if (response.status < 200 || response.status >= 300) {
      throw ElokoException('Survey submit HTTP ${response.status}: ${utf8.decode(response.body)}');
    }
    final root = jsonDecode(utf8.decode(response.body)) as Map<String, dynamic>;
    return SurveyReceipt(root['receiptId'] as String? ?? '', root['submittedAt'] as String? ?? '');
  }

  /// Motif avec joker `*` (ex. `/checkout*`), sans casse. Liste vide = partout.
  static bool pageMatches(List<String> patterns, String? page) {
    if (patterns.isEmpty) return true;
    if (page == null) return false;
    final target = page.toLowerCase();
    return patterns.any((raw) {
      final pattern = raw.trim().toLowerCase();
      if (pattern.isEmpty) return false;
      if (!pattern.contains('*')) return target == pattern;
      final regex = pattern.split('*').map(RegExp.escape).join('.*');
      return RegExp('^$regex\$').hasMatch(target);
    });
  }

  static bool shouldTrigger(InAppSurvey survey, {String? event, String? page}) {
    if (!pageMatches(survey.trigger.pages, page)) return false;
    final wanted = survey.trigger.event;
    if (wanted == null) return event == null;
    return event == wanted;
  }

  static bool isEmptyAnswer(Object? value) {
    if (value == null) return true;
    if (value is String) return value.trim().isEmpty;
    if (value is Iterable) return value.isEmpty;
    return false;
  }

  static List<String> missingRequired(InAppSurvey survey, List<SurveyAnswer> answers) {
    final byId = {for (final a in answers) a.questionId: a.value};
    return [
      for (final q in survey.questions)
        if (q.required && isEmptyAnswer(byId[q.id])) q.id,
    ];
  }
}

String _randomId() {
  final random = Random.secure();
  return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}
