import 'package:eloko/eloko.dart';
import 'package:flutter/material.dart';

/// Textes de l'interface. [ElokoSurveyStrings.forLocale] couvre fr, en et ar ; le reste retombe sur fr.
class ElokoSurveyStrings {
  const ElokoSurveyStrings({
    required this.next,
    required this.submit,
    required this.close,
    required this.thanks,
    required this.required,
    required this.consent,
    required this.placeholder,
    required this.sending,
    required this.error,
    this.rtl = false,
  });

  final String next, submit, close, thanks, required, consent, placeholder, sending, error;
  final bool rtl;

  static ElokoSurveyStrings forLocale(String? locale) {
    switch ((locale ?? 'fr').toLowerCase().split(RegExp('[-_]')).first) {
      case 'en':
        return const ElokoSurveyStrings(
          next: 'Next',
          submit: 'Send',
          close: 'Close',
          thanks: 'Thanks for your answer!',
          required: 'This question is required.',
          consent: 'I agree that my answer may be used to improve the product.',
          placeholder: 'Your answer…',
          sending: 'Sending…',
          error: 'Sending failed. Please try again.',
        );
      case 'ar':
        return const ElokoSurveyStrings(
          next: 'التالي',
          submit: 'إرسال',
          close: 'إغلاق',
          thanks: 'شكرًا على إجابتك!',
          required: 'هذا السؤال إلزامي.',
          consent: 'أوافق على استخدام إجابتي لتحسين المنتج.',
          placeholder: 'إجابتك…',
          sending: 'جارٍ الإرسال…',
          error: 'فشل الإرسال. حاول مرة أخرى.',
          rtl: true,
        );
      default:
        return const ElokoSurveyStrings(
          next: 'Suivant',
          submit: 'Envoyer',
          close: 'Fermer',
          thanks: 'Merci pour votre réponse !',
          required: 'Cette question est obligatoire.',
          consent: "J'accepte que ma réponse soit utilisée pour améliorer le produit.",
          placeholder: 'Votre réponse…',
          sending: 'Envoi…',
          error: "L'envoi a échoué. Réessayez.",
        );
    }
  }
}

/// Affiche un questionnaire Eloko : feuille du bas, ou dialogue si la diffusion demande `CENTER`.
/// Une fermeture sans réponse est signalée au serveur (`dismiss`).
Future<void> showElokoSurvey(BuildContext context, SurveyPrompt prompt, {String? locale}) async {
  final strings = ElokoSurveyStrings.forLocale(locale ?? Localizations.maybeLocaleOf(context)?.languageCode);
  var answered = false;
  Widget build(BuildContext _) => ElokoSurveyView(
        prompt: prompt,
        strings: strings,
        onAnswered: () => answered = true,
      );
  if (prompt.survey.position == 'CENTER') {
    await showDialog<void>(context: context, builder: (c) => Dialog(child: build(c)));
  } else {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (c) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(c).viewInsets.bottom),
        child: build(c),
      ),
    );
  }
  if (!answered) await prompt.dismiss();
}

/// Contenu d'un questionnaire : une question par étape, consentement à la dernière étape si demandé.
class ElokoSurveyView extends StatefulWidget {
  const ElokoSurveyView({super.key, required this.prompt, required this.strings, this.onAnswered});

  final SurveyPrompt prompt;
  final ElokoSurveyStrings strings;
  final VoidCallback? onAnswered;

  @override
  State<ElokoSurveyView> createState() => _ElokoSurveyViewState();
}

class _ElokoSurveyViewState extends State<ElokoSurveyView> {
  final Map<String, Object> _answers = {};
  int _step = 0;
  bool _consent = false;
  bool _sending = false;
  bool _failed = false;
  bool _missing = false;
  bool _done = false;

  InAppSurvey get _survey => widget.prompt.survey;
  bool get _isLast => _step >= _survey.questions.length - 1;

  @override
  void initState() {
    super.initState();
    widget.prompt.shown();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final theme = Theme.of(context);
    return Directionality(
      textDirection: s.rtl ? TextDirection.rtl : TextDirection.ltr,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(children: [
                Expanded(child: Text(_survey.title, style: theme.textTheme.titleMedium)),
                IconButton(
                  tooltip: s.close,
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).maybePop(),
                ),
              ]),
              if (_survey.description != null)
                Text(_survey.description!, style: theme.textTheme.bodySmall),
              const SizedBox(height: 12),
              if (_done) ...[
                Padding(padding: const EdgeInsets.symmetric(vertical: 16), child: Text(s.thanks)),
                FilledButton(onPressed: () => Navigator.of(context).maybePop(), child: Text(s.close)),
              ] else if (_survey.questions.isNotEmpty) ...[
                _question(_survey.questions[_step]),
                if (_missing) Text(s.required, style: TextStyle(color: theme.colorScheme.error)),
                if (_failed) Text(s.error, style: TextStyle(color: theme.colorScheme.error)),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: _sending ? null : _next,
                  child: Text(_sending ? s.sending : (_isLast ? s.submit : s.next)),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _question(SurveyQuestion q) {
    final current = _answers[q.id];
    final children = <Widget>[
      Text(q.required ? '${q.label} *' : q.label, style: Theme.of(context).textTheme.bodyLarge),
      const SizedBox(height: 8),
    ];
    final scale = q.scale;
    if (scale != null) {
      children.add(Wrap(spacing: 4, runSpacing: 4, children: [
        for (var n = scale.min; n <= scale.max; n++)
          ChoiceChip(
            label: Text('$n'),
            selected: current == n,
            onSelected: (_) => setState(() => _answers[q.id] = n),
          ),
      ]));
      if (scale.minLabel != null || scale.maxLabel != null) {
        children.add(Row(children: [
          Expanded(child: Text(scale.minLabel ?? '', style: Theme.of(context).textTheme.bodySmall)),
          Text(scale.maxLabel ?? '', style: Theme.of(context).textTheme.bodySmall),
        ]));
      }
    } else if (q.choices.isNotEmpty) {
      final multi = q.type == 'MULTIPLE_CHOICE';
      final selected = current is List ? current.cast<String>().toSet() : {if (current is String) current};
      children.add(Wrap(spacing: 6, runSpacing: 6, children: [
        for (final choice in q.choices)
          ChoiceChip(
            label: Text(choice.label),
            selected: selected.contains(choice.id),
            onSelected: (_) => setState(() {
              if (!multi) {
                _answers[q.id] = choice.id;
                return;
              }
              final next = Set<String>.of(selected);
              if (!next.add(choice.id)) next.remove(choice.id);
              if (next.isEmpty) {
                _answers.remove(q.id);
              } else {
                _answers[q.id] = next.toList();
              }
            }),
          ),
      ]));
    } else {
      final long = q.type == 'LONG_TEXT';
      children.add(TextField(
        key: ValueKey('eloko-text-${q.id}'),
        maxLength: long ? 2000 : 300,
        minLines: long ? 3 : 1,
        maxLines: long ? 6 : 1,
        decoration: InputDecoration(hintText: widget.strings.placeholder, border: const OutlineInputBorder()),
        onChanged: (value) => _answers[q.id] = value,
      ));
    }
    if (_isLast && _survey.consentRequired) {
      children.add(CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        value: _consent,
        title: Text(widget.strings.consent, style: Theme.of(context).textTheme.bodySmall),
        onChanged: (value) => setState(() => _consent = value ?? false),
      ));
    }
    return Column(
      key: ValueKey('eloko-question-${q.id}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  Future<void> _next() async {
    final q = _survey.questions[_step];
    if (q.required && ElokoSurveys.isEmptyAnswer(_answers[q.id])) {
      setState(() => _missing = true);
      return;
    }
    if (!_isLast) {
      setState(() {
        _missing = false;
        _step++;
      });
      return;
    }
    setState(() {
      _missing = false;
      _failed = false;
      _sending = true;
    });
    try {
      await widget.prompt.submit(
        [for (final e in _answers.entries) SurveyAnswer(e.key, e.value)],
        consentAccepted: _consent,
      );
      widget.onAnswered?.call();
      if (mounted) setState(() => _done = true);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }
}
