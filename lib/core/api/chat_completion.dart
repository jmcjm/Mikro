import 'package:dio/dio.dart';

import '../models/provider_config.dart';
import 'api_errors.dart';

/// Single round trip shared by every LLM feature (title and tags, notes, translation): a system
/// prompt and one user message in, the model's text out; parsing it is the caller's business.
/// The wire format is picked from the address, like transcription does: the Anthropic preset
/// speaks its native Messages API, anything else OpenAI's `/chat/completions`.
Future<String> chatCompletion(
  Dio dio, {
  required ServiceConfig config,
  required String system,
  required String user,
}) async {
  try {
    return switch (ProviderPreset.of(config.baseUrl).chatProtocol) {
      ChatProtocol.openai => await _openai(dio, config, system, user),
      ChatProtocol.anthropic => await _anthropic(dio, config, system, user),
    };
  } on DioException catch (e) {
    throw mapDioError(e);
  }
}

Future<String> _openai(Dio dio, ServiceConfig config, String system, String user) async {
  final sampling = config.sampling;
  final response = await dio.post<dynamic>(
    '${config.baseUrl}/chat/completions',
    data: {
      'model': config.model,
      if (sampling != null) ...{
        'temperature': sampling.temperature,
        'top_p': sampling.topP,
      },
      'messages': [
        {'role': 'system', 'content': system},
        {'role': 'user', 'content': user},
      ],
    },
    options: Options(headers: {'Authorization': 'Bearer ${config.apiKey}'}),
  );
  // Type casting and descending the structure is done step by step explicitly. The chain
  // data?['choices']?[0]?['message']?['content'] produced raw runtime errors:
  // RangeError on empty choices list and _TypeError on any unexpected shape,
  // while the generic post<Map<String, dynamic>> turned non-map bodies into false network errors.
  final content = _extractContent(_object(response.data));
  if (content is! String) {
    throw MikroApiException(ApiErrorKind.noContent, 'no message content in response');
  }
  return content;
}

/// Navigates `choices[0].message.content` without assuming anything about the response structure.
/// Returns null for any structure not conforming to the contract.
Object? _extractContent(Map<String, dynamic> data) {
  final choices = data['choices'];
  if (choices is! List || choices.isEmpty) return null;
  final choice = choices.first;
  if (choice is! Map) return null;
  final message = choice['message'];
  if (message is! Map) return null;
  return message['content'];
}

/// API version sent with every Anthropic request. From this version on the API answers HTTP 400
/// to temperature, top_p and top_k on every model, so sampling is never sent there (the
/// settings screen does not offer it for this provider either).
const anthropicVersion = '2026-10-21';

/// Room for the answer AND the model's thinking, which counts against the same limit: a
/// translation of a long transcript is about as long as the transcript itself. Without
/// streaming the whole answer has to arrive within dio's receive timeout anyway.
const anthropicMaxTokens = 32000;

/// Models that take `fallbacks: "default"`: when a safety classifier declines a request (a
/// lecture on chemistry or security can trip one), the API re-runs it on another model instead
/// of returning an empty refusal. A list, not a pattern: an older model may reject the parameter
/// with HTTP 400, and a refusal handled as an error is better than every request failing.
const anthropicFallbackModels = {
  'claude-opus-5',
  'claude-opus-5-5',
  'claude-sonnet-5-5',
  'claude-fable-5-1',
  'claude-fable-5-2',
  'claude-mythos-5-1',
  'claude-mythos-5-2',
};

/// Anthropic's native Messages API. Current models always think; their thinking comes back as
/// separate content blocks, and only the `text` blocks are the answer.
Future<String> _anthropic(Dio dio, ServiceConfig config, String system, String user) async {
  final fallbacks = anthropicFallbackModels.contains(config.model);
  final response = await dio.post<dynamic>(
    '${config.baseUrl}/messages',
    data: {
      'model': config.model,
      'max_tokens': anthropicMaxTokens,
      'system': system,
      'messages': [
        {'role': 'user', 'content': user},
      ],
      if (fallbacks) 'fallbacks': 'default',
    },
    options: Options(headers: {
      'x-api-key': config.apiKey,
      'anthropic-version': anthropicVersion,
      if (fallbacks) 'anthropic-beta': 'server-side-fallback-2026-07-01',
    }),
  );
  final data = _object(response.data);
  // Checked before the content: a declined request is HTTP 200 with no usable answer.
  if (data['stop_reason'] == 'refusal') {
    throw MikroApiException(ApiErrorKind.noContent, 'refusal');
  }
  final content = data['content'];
  final texts = content is List
      ? [
          for (final block in content)
            if (block is Map && block['type'] == 'text' && block['text'] is String)
              block['text'] as String,
        ]
      : const <String>[];
  if (texts.isEmpty) {
    throw MikroApiException(ApiErrorKind.noContent, 'no text block in response');
  }
  return texts.join();
}

Map<String, dynamic> _object(Object? data) {
  if (data is! Map<String, dynamic>) {
    throw MikroApiException(ApiErrorKind.badFormat, 'response body is not an object');
  }
  return data;
}
