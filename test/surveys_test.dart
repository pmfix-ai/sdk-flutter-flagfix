import 'dart:convert';

import 'package:eloko/eloko.dart';
import 'package:test/test.dart';

const _surveys = '''
{"surveys":[
  {"distributionId":"d-event","campaignId":"c-1","surveyVersion":2,"title":"Votre avis",
   "consentRequired":true,"consentPolicyVersion":"v1",
   "questions":[
     {"id":"q-nps","type":"NPS_0_10","label":"Recommanderiez-vous ?","required":true,"scale":{"min":0,"max":10}},
     {"id":"q-why","type":"LONG_TEXT","label":"Pourquoi ?","required":false}
   ],
   "trigger":{"event":"checkout_done","pages":["/checkout*"],"delaySeconds":0},"position":"BOTTOM_SHEET"},
  {"distributionId":"d-screen","campaignId":"c-2","surveyVersion":1,"title":"Profil",
   "consentRequired":false,"questions":[{"id":"q-yes","type":"YES_NO","label":"Utile ?","required":true,
     "choices":[{"id":"yes","label":"Oui"},{"id":"no","label":"Non"}]}],
   "trigger":{"event":null,"pages":["/profile"],"delaySeconds":5},"position":"CENTER"}
]}
''';

class _Call {
  _Call(this.url, this.headers, this.body);
  final String url;
  final Map<String, String> headers;
  final Map<String, dynamic>? body;
}

class _Fake {
  final calls = <_Call>[];

  Future<HttpResult> call(String method, String url, Map<String, String> headers, List<int>? body) async {
    final decoded = body == null || body.isEmpty ? null : jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
    calls.add(_Call(url, headers, decoded));
    if (url.endsWith('/surveys/eligible')) return HttpResult(200, {}, utf8.encode(_surveys));
    if (url.endsWith('/impressions')) return HttpResult(202, {}, []);
    if (url.endsWith('/responses')) {
      return HttpResult(202, {}, utf8.encode('{"receiptId":"r-1","submittedAt":"2026-12-30T10:00:00Z"}'));
    }
    return HttpResult(200, {}, utf8.encode('{"flags":[],"configurationVersion":1}'));
  }
}

class _Manual {
  final tasks = <void Function()>[];
  Duration? lastDelay;
  void Function() schedule(Duration delay, void Function() task) {
    lastDelay = delay;
    tasks.add(task);
    return () => tasks.remove(task);
  }

  void runAll() {
    final snapshot = List.of(tasks);
    tasks.clear();
    for (final task in snapshot) {
      task();
    }
  }
}

Future<(ElokoClient, _Fake)> _client() async {
  final fake = _Fake();
  final client = ElokoClient(sdkKey: 'sdk_client', apiHost: 'https://api.eloko.test', mode: 'client', transport: fake.call);
  await client.start();
  return (client, fake);
}

void main() {
  test('page matching', () {
    expect(ElokoSurveys.pageMatches([], null), isTrue);
    expect(ElokoSurveys.pageMatches(['/checkout*'], '/Checkout/done'), isTrue);
    expect(ElokoSurveys.pageMatches(['/checkout'], '/checkout/done'), isFalse);
    expect(ElokoSurveys.pageMatches(['/a.b/*'], '/axb/c'), isFalse);
    expect(ElokoSurveys.pageMatches(['/a.b/*'], '/a.b/c'), isTrue);
  });

  test('event trigger, impression and submit with consent', () async {
    final (client, fake) = await _client();
    final surveys = ElokoSurveys(client: client, locale: 'fr', scheduler: _Manual().schedule)..start();
    final prompts = <SurveyPrompt>[];
    surveys.onSurvey(prompts.add);

    expect((await surveys.refresh()).length, 2);
    final eligible = fake.calls.firstWhere((c) => c.url.endsWith('/eligible'));
    expect(eligible.body!['platform'], 'FLUTTER');
    expect(eligible.headers['X-Eloko-Sdk-Key'], 'sdk_client');

    client.track('checkout_done');
    expect(prompts, isEmpty);
    surveys.setScreen('/checkout/done');
    client.track('checkout_done');
    expect(prompts.single.survey.distributionId, 'd-event');

    await prompts.single.shown();
    await prompts.single.shown();
    expect(fake.calls.where((c) => c.url.endsWith('/d-event/impressions')).length, 1);

    expect(() => prompts.single.submit([SurveyAnswer('q-why', 'x')]), throwsA(isA<ElokoException>()));
    final receipt = await prompts.single.submit(
      [SurveyAnswer('q-nps', 9), SurveyAnswer('q-why', '  ')],
      consentAccepted: true,
    );
    expect(receipt.receiptId, 'r-1');
    final sent = fake.calls.lastWhere((c) => c.url.endsWith('/d-event/responses')).body!;
    expect(sent['surveyVersion'], 2);
    expect((sent['answers'] as List).length, 1);
    expect(sent['consent']['accepted'], isTrue);
    expect(sent['context']['screen'], '/checkout/done');

    client.track('checkout_done');
    expect(prompts.length, 1);
    expect(surveys.surveys.map((s) => s.distributionId), ['d-screen']);
  });

  test('screen trigger waits for the delay; leaving the screen cancels it', () async {
    final (client, fake) = await _client();
    final manual = _Manual();
    final surveys = ElokoSurveys(client: client, scheduler: manual.schedule);
    final prompts = <SurveyPrompt>[];
    surveys.onSurvey(prompts.add);
    await surveys.refresh();

    surveys.setScreen('/profile');
    surveys.setScreen('/home');
    manual.runAll();
    expect(prompts, isEmpty);

    surveys.setScreen('/profile');
    expect(manual.lastDelay, const Duration(seconds: 5));
    manual.runAll();
    expect(prompts.single.survey.distributionId, 'd-screen');

    await prompts.single.dismiss();
    expect(fake.calls.lastWhere((c) => c.url.endsWith('/d-screen/impressions')).body!['kind'], 'DISMISSED');
  });
}
