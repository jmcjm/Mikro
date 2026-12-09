import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart' show DioAdapter, Matchers;
import 'package:mikro/core/api/api_errors.dart';
import 'package:mikro/core/api/chat_completion.dart';
import 'package:mikro/core/models/provider_config.dart';

void main() {
  group('Anthropic Messages API', () {
    const url = 'https://api.anthropic.com/v1/messages';
    final config = ServiceConfig(
      baseUrl: ProviderPreset.anthropic.baseUrl,
      apiKey: 'sk-ant',
      model: 'claude-opus-5-5',
      // Stored from an earlier OpenAI-style setup: must never reach this API.
      sampling: const SamplingParams(temperature: 0.2, topP: 0.9),
    );

    Map<String, dynamic> reply(List<Map<String, dynamic>> content,
            {String stopReason = 'end_turn'}) =>
        {'type': 'message', 'role': 'assistant', 'content': content, 'stop_reason': stopReason};

    /// Dio with the mocked endpoint and a hook recording what was sent.
    (Dio, List<RequestOptions>) mocked(Object body, {int status = 200}) {
      final dio = Dio();
      final sent = <RequestOptions>[];
      dio.interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
        sent.add(o);
        h.next(o);
      }));
      DioAdapter(dio: dio).onPost(url, (server) => server.reply(status, body), data: Matchers.any);
      return (dio, sent);
    }

    Future<String> call(Dio dio, ServiceConfig config) =>
        chatCompletion(dio, config: config, system: 'instrukcja', user: 'transkrypt');

    Matcher fails(ApiErrorKind kind) =>
        throwsA(isA<MikroApiException>().having((e) => e.kind, 'kind', kind));

    test('GUARD: native request — endpoint, headers, system apart, no sampling', () async {
      final (dio, sent) = mocked(reply([
        {'type': 'text', 'text': 'ok'},
      ]));

      await call(dio, config);

      final request = sent.single;
      expect(request.uri.toString(), url);
      expect(request.headers['x-api-key'], 'sk-ant');
      expect(request.headers.containsKey('Authorization'), isFalse,
          reason: 'Anthropic takes the key in x-api-key, not as a Bearer token');
      expect(request.headers['anthropic-version'], '2026-10-21');

      final body = request.data as Map<String, dynamic>;
      expect(body['model'], 'claude-opus-5-5');
      expect(body['max_tokens'], isA<int>(), reason: 'required by the Messages API');
      expect(body['system'], 'instrukcja', reason: 'the system prompt is a top-level field');
      expect(body['messages'], [
        {'role': 'user', 'content': 'transkrypt'},
      ]);
      expect(body.containsKey('temperature'), isFalse,
          reason: 'this API version answers 400 to any sampling parameter');
      expect(body.containsKey('top_p'), isFalse);
    });

    test('a model with server-side fallbacks asks for them', () async {
      final (dio, sent) = mocked(reply([
        {'type': 'text', 'text': 'ok'},
      ]));

      await call(dio, config);

      expect(sent.single.headers['anthropic-beta'], 'server-side-fallback-2026-07-01');
      expect((sent.single.data as Map)['fallbacks'], 'default');
    });

    test('a model without them gets neither the field nor the beta header', () async {
      final (dio, sent) = mocked(reply([
        {'type': 'text', 'text': 'ok'},
      ]));

      await call(
          dio,
          ServiceConfig(
              baseUrl: ProviderPreset.anthropic.baseUrl, apiKey: 'k', model: 'claude-haiku-4-5'));

      expect(sent.single.headers.containsKey('anthropic-beta'), isFalse);
      expect((sent.single.data as Map).containsKey('fallbacks'), isFalse,
          reason: 'an older model may reject the parameter outright');
    });

    test('text blocks are joined; thinking blocks are not part of the answer', () async {
      final (dio, _) = mocked(reply([
        {'type': 'thinking', 'thinking': '', 'signature': 'sig'},
        {'type': 'text', 'text': '# Tytuł\n'},
        {'type': 'text', 'text': 'treść'},
      ]));

      expect(await call(dio, config), '# Tytuł\ntreść');
    });

    test('a refusal is an error, even with a fragment of text before it', () async {
      // A partial note or translation saved as if it were whole would be worse than an error.
      final (dio, _) = mocked(reply([
        {'type': 'text', 'text': '# Notatka\nPoczątek'},
      ], stopReason: 'refusal'));

      await expectLater(call(dio, config), fails(ApiErrorKind.noContent));
    });

    test('response shapes that break the contract', () async {
      final shapes = <String, Object>{
        'no text block': reply([
          {'type': 'thinking', 'thinking': ''},
        ]),
        'content is not a list': {'content': 'nope'},
        'missing content': {'stop_reason': 'end_turn'},
      };
      for (final entry in shapes.entries) {
        final (dio, _) = mocked(entry.value);
        await expectLater(call(dio, config), fails(ApiErrorKind.noContent), reason: entry.key);
      }

      final (dio, _) = mocked([1, 2, 3]);
      await expectLater(call(dio, config), fails(ApiErrorKind.badFormat));
    });

    test('HTTP errors map like every other provider', () async {
      final (dio, _) = mocked({'type': 'error'}, status: 401);

      await expectLater(call(dio, config), fails(ApiErrorKind.auth));
    });
  });

  test('GUARD: any other address still speaks OpenAI chat completions', () async {
    final dio = Dio();
    RequestOptions? sent;
    dio.interceptors.add(InterceptorsWrapper(onRequest: (o, h) {
      sent = o;
      h.next(o);
    }));
    DioAdapter(dio: dio).onPost(
        'https://api.groq.com/openai/v1/chat/completions',
        (server) => server.reply(200, {
              'choices': [
                {
                  'message': {'content': 'ok'},
                },
              ],
            }),
        data: Matchers.any);

    final answer = await chatCompletion(dio,
        config: ServiceConfig(baseUrl: ProviderPreset.groq.baseUrl, apiKey: 'k', model: 'm'),
        system: 's',
        user: 'u');

    expect(answer, 'ok');
    expect(sent!.headers['Authorization'], 'Bearer k');
  });
}
