import 'dart:convert';

import 'package:eloko_flutter/eloko_flutter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _surveys = '''
{"surveys":[{"distributionId":"d-1","campaignId":"c-1","surveyVersion":1,"title":"Votre avis",
 "consentRequired":true,"consentPolicyVersion":"v1",
 "questions":[
   {"id":"q-nps","type":"NPS_0_10","label":"Recommanderiez-vous ?","required":true,"scale":{"min":0,"max":10}},
   {"id":"q-why","type":"SHORT_TEXT","label":"Pourquoi ?","required":false}
 ],
 "trigger":{"event":null,"pages":[],"delaySeconds":0},"position":"BOTTOM_SHEET"}]}
''';

void main() {
  testWidgets('answers step by step, asks consent and submits', (tester) async {
    final sent = <Map<String, dynamic>>[];
    Future<HttpResult> transport(String method, String url, Map<String, String> headers, List<int>? body) async {
      final decoded = body == null || body.isEmpty ? <String, dynamic>{} : jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      if (url.endsWith('/eligible')) return HttpResult(200, {}, utf8.encode(_surveys));
      if (url.endsWith('/responses')) {
        sent.add(decoded);
        return HttpResult(202, {}, utf8.encode('{"receiptId":"r-1","submittedAt":"now"}'));
      }
      if (url.endsWith('/impressions')) return HttpResult(202, {}, []);
      return HttpResult(200, {}, utf8.encode('{"flags":[]}'));
    }

    final client = ElokoClient(sdkKey: 'k', apiHost: 'https://api.test', mode: 'client', transport: transport);
    await tester.runAsync(client.start);
    final surveys = ElokoSurveys(client: client);
    late BuildContext appContext;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      appContext = c;
      return const Scaffold();
    })));
    surveys.onSurvey((prompt) => showElokoSurvey(appContext, prompt, locale: 'fr'));
    await tester.runAsync(surveys.refresh);
    await tester.pumpAndSettle();

    expect(find.text('Votre avis'), findsOneWidget);
    await tester.tap(find.text('Suivant'));
    await tester.pump();
    expect(find.text('Cette question est obligatoire.'), findsOneWidget);

    await tester.tap(find.text('9'));
    await tester.tap(find.text('Suivant'));
    await tester.pump();
    expect(find.text('Pourquoi ?'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Rapide');
    await tester.tap(find.byType(Checkbox));
    await tester.pump();
    await tester.tap(find.text('Envoyer'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    expect(find.text('Merci pour votre réponse !'), findsOneWidget);
    expect(sent.single['answers'], [
      {'questionId': 'q-nps', 'value': 9},
      {'questionId': 'q-why', 'value': 'Rapide'},
    ]);
    expect(sent.single['consent']['accepted'], isTrue);
  });
}
