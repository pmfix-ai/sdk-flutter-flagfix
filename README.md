# Eloko pour Flutter

Client Dart des **feature flags** et de l’**analytics** Eloko, pour Flutter et Dart (iOS, Android, desktop, web). Les appels réseau sont asynchrones. SDK Dart `>=3.3 <4`. Dépendance : `http`.

Paquet `eloko` `0.1.0`.

## Installer

```yaml
dependencies:
  eloko:
    git:
      url: https://github.com/pmfix-ai/sdk-flutter-flagfix.git
```

```dart
import 'package:eloko/eloko.dart';
```

## Choisir la clé

| Fabrique | Clé | Évaluation |
| --- | --- | --- |
| `ElokoClient.server(serverKey, apiHost)` | server | `POST /api/v1/runtime/evaluate-all` |
| `ElokoClient.client(clientKey, apiHost)` | client | `POST /api/v1/runtime/evaluate-public` |

En-tête : `X-Eloko-Sdk-Key`. `apiHost` et la clé sont obligatoires. Le port `18080` envoie l’ingest vers `18081`.

Sur une application mobile, utiliser une clé **client**.

## Démarrage

```dart
final client = ElokoClient.client(
  'ff_development_client-sdk.xxxx',
  'https://api.eloko.app',
  defaultFlags: const {'beta_banner': false},
);
await client.start();
await client.identify('user_123', {'plan': 'pro'});
if (client.hasFeature('new_checkout')) {
  client.track('checkout_started', {'productId': 'p1'});
}
final view = client.getExperimentFlag('checkout_color');
await client.flush();
await client.shutdown();
```

`start`, `identify`, `refreshFlags`, `flush` et `shutdown` sont asynchrones. `track` retourne tout de suite : l’événement est seulement mis en file.

Il n’y a pas de timer. Appeler `flush()` quand l’écran se ferme ou que l’application passe en arrière-plan (`AppLifecycleListener`, `WidgetsBindingObserver`).

## Flags

L’évaluation est faite par la gateway.

- `hasFeature(key, {fallback})` lit `enabled`.
- `getValue(key, {fallback, hasFallback})`. Valeur absente sur un flag présent : `enabled`.
- `getFlag(key)` retourne la fiche ou `null`.
- `refreshFlags()` envoie `If-None-Match`. Un `304` garde le snapshot.
- `defaultFlags` comble les clés absentes.

`hasFeature` et `getValue` n’envoient pas d’exposition.

`identify` oublie l’ETag, revient aux flags par défaut et ignore une évaluation encore en vol pour l’ancienne identité.

## Expériences

`getExperimentFlag(key)` envoie `$exposure` seulement si `experiment.inExperiment` et `experiment.id` sont présents. Sinon `NOT_IN_EXPERIMENT`.

`trackExperimentExposure(key, details)` a la même condition. `trackExposure(key, details)` expose un flag sans exiger une expérience.

Déduplication jusqu’au prochain `identify`. Clé `{sujet}:exp:{experimentId}` ou `{identité}:{flagKey}`. Propriétés : `featureKey`, `variant`, `configurationVersion`, `experimentId`, `subjectType` (défaut `USER`), `subjectKey`.

## Analytics

- `track(name, properties)` synchrone, met l’événement en file
- `identify(id, traits)` envoie `$identify`, ou `IDENTIFY_UNCHANGED`
- anonyme initial : `$device:{uuid}`
- ciblage : `userId` s’il existe, sinon `anonymousId`

## File et réseau

Lot de 20, 256 KiB, plafond 1000 (`QUEUE_FULL`). La file est en mémoire du processus.

| Situation | Effet |
| --- | --- |
| 202 ou 2xx | retire les événements acceptés |
| 401 ou 403 | suspend jusqu’à `resume()` |
| 5xx ou erreur réseau | remet le lot en file |
| `track` avant `start` | `NOT_STARTED` |
| nom vide | `INVALID_EVENT` |
| après `shutdown` | `SHUTTING_DOWN` |

`diagnostics()` : `started`, `queueSize`, `accepted`, `exportSuspended`, `lastError`, `configurationVersion`.

## Transport

Le constructeur accepte un `Exchange` :

```dart
Future<HttpResult> exchange(
  String method,
  String url,
  Map<String, String> headers,
  List<int>? body,
);
```

Par défaut, le paquet `http`.

## Ce que cette version ne fait pas

Pas de fichier, pas de détection de connexion, pas de timer, pas de SSE. Pas de `bindUser`, `setTraits` ni `reset` : pour changer d’utilisateur, rappeler `identify`. `shutdown` vide la file puis marque le client arrêté.

Les plugins natifs [iOS](https://github.com/pmfix-ai/sdk-ios-flagfix) et [Android](https://github.com/pmfix-ai/sdk-android-flagfix) couvrent disque et réseau pour Swift et Kotlin, pas pour ce client Dart.

## Questionnaires in-app

Le moteur `ElokoSurveys` est en Dart pur (dans `package:eloko`). L’interface Flutter est dans le paquet voisin `flutter/` (`eloko_flutter`), pour que le SDK reste utilisable côté serveur sans Flutter.

```yaml
dependencies:
  eloko_flutter:
    git:
      url: https://github.com/pmfix-ai/sdk-flutter-flagfix.git
      path: flutter
```

```dart
final eloko = ElokoClient.client('<CLIENT_SDK_KEY>', 'https://api.eloko.app');
await eloko.start();
final surveys = ElokoSurveys(client: eloko, platform: 'FLUTTER', locale: 'fr')..start();
surveys.onSurvey((prompt) => showElokoSurvey(navigatorKey.currentContext!, prompt));
await surveys.refresh();

// À chaque changement de route (par exemple dans un NavigatorObserver) :
surveys.setScreen('/checkout');
```

- Le serveur applique le ciblage (segments, plateforme, échantillon) et la pression (plafond, délai de grâce, déjà répondu ou fermé). Le SDK choisit seulement le moment : écran, événement `track`, délai.
- `showElokoSurvey` ouvre une feuille du bas (ou un dialogue si la diffusion demande `CENTER`) : une question par étape, consentement à la fin si la campagne le demande, fr / en / ar (RTL). Fermer sans répondre est signalé au serveur.
- Rendu maison : utiliser `prompt.shown()`, `prompt.submit(...)` et `prompt.dismiss()`.
