import 'dart:async';
import 'dart:convert';

import 'package:contaktly_form/contaktly_form.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'example_form.dart';

const _values = ContaktlyFormValues(
  name: 'Ana',
  email: 'ana@example.com',
  message: 'Hello',
);

/// A fake backend: the commands asked, the send data received.
class _Backend {
  /// The token command answers an error, as an older backend.
  final bool oldBackend;
  final commands = <String>[];
  final sent = <Map<String, Object?>>[];
  var tokens = 0;

  /// The next token requests failing (a server error, the network).
  var failTokens = 0;

  /// When set, the token requests wait for it (a slow network).
  Completer<void>? tokenGate;

  _Backend({this.oldBackend = false});

  late final client = MockClient((request) async {
    var body = jsonDecode(request.body) as Map<String, Object?>;
    var command = body['command'] as String;
    commands.add(command);
    Object? answer;
    if (command == contaktlyCommandFormToken) {
      await tokenGate?.future;
      if (failTokens > 0) {
        failTokens--;
        return http.Response('Server error', 500);
      }
      answer = oldBackend
          ? {
              'error': {'code': 'not-found', 'message': 'unknown command'},
            }
          : {
              'result': {'token': 'token${++tokens}'},
            };
    } else if (command == 'timestamp') {
      answer = {
        'result': {'timestamp': '2026-12-08T12:00:00Z'},
      };
    } else {
      sent.add((body['data'] as Map).cast<String, Object?>());
      answer = {
        'result': {'status': 'sent', 'mailId': 'm1', 'messageId': 'm1'},
      };
    }
    return http.Response(
      jsonEncode(answer),
      200,
      headers: {'content-type': 'application/json'},
    );
  });
}

void main() {
  var now = DateTime.utc(2026, 12, 8, 12);
  final delays = <Duration>[];
  late _Backend backend;
  late ContaktlyServiceSender sender;

  ContaktlyServiceSender newSender() => ContaktlyServiceSender(
    published: exampleFormPublished(),
    client: backend.client,
    now: () => now,
    delay: (duration) async {
      delays.add(duration);
      now = now.add(duration);
    },
    // Real time: short in tests.
    formTokenTimeout: const Duration(milliseconds: 100),
  );

  setUp(() {
    delays.clear();
    backend = _Backend();
    sender = newSender();
  });
  tearDown(() {
    sender.close();
  });

  test('without prepare: no token, no wait, as before', () async {
    await sender.send(_values);
    expect(backend.commands, isNot(contains(contaktlyCommandFormToken)));
    expect(backend.sent.single.containsKey(contaktlyFormTokenPath), isFalse);
    expect(delays, isEmpty);
  });

  test('the id of the message goes with it, not signed', () async {
    await sender.send(_values.withSendId('abcdefghijklmnopqrstuvwx'));
    var sent = backend.sent.single;
    expect(sent[contaktlyFormSendIdPath], 'abcdefghijklmnopqrstuvwx');
    await sender.send(_values);
    expect(backend.sent.last.containsKey(contaktlyFormSendIdPath), isFalse);
    expect(backend.sent.last['enc'], isNotNull);
  });

  test('prepared: the token goes with the message', () async {
    sender.prepare();
    // The token comes.
    await pumpEventQueue();
    // A person typing.
    now = now.add(const Duration(seconds: 30));
    await sender.send(_values);
    expect(backend.sent.single[contaktlyFormTokenPath], 'token1');
    expect(delays, isEmpty);
    expect(backend.commands.first, contaktlyCommandFormToken);
  });

  test('prepared: a fast message waits for the token age', () async {
    sender.prepare();
    // The token comes.
    await pumpEventQueue();
    now = now.add(const Duration(seconds: 1));
    await sender.send(_values);
    expect(backend.sent.single[contaktlyFormTokenPath], 'token1');
    // 3.5 s after the token came.
    expect(delays, [const Duration(milliseconds: 2500)]);
  });

  test('prepared: the token is kept, asked again when old', () async {
    sender.prepare();
    // The token comes.
    await pumpEventQueue();
    now = now.add(const Duration(minutes: 1));
    await sender.send(_values);
    now = now.add(const Duration(minutes: 1));
    await sender.send(_values);
    expect(backend.tokens, 1);
    now = now.add(const Duration(hours: 13));
    await sender.send(_values);
    expect(backend.tokens, 2);
    expect(backend.sent.map((data) => data[contaktlyFormTokenPath]), [
      'token1',
      'token1',
      'token2',
    ]);
    // The new token, just asked: waited for.
    expect(delays, [const Duration(milliseconds: 3500)]);
  });

  test('an older backend: the message goes without a token', () async {
    sender.close();
    backend = _Backend(oldBackend: true);
    sender = newSender()..prepare();
    await pumpEventQueue();
    now = now.add(const Duration(seconds: 30));
    var result = await sender.send(_values);
    expect(result.status, 'sent');
    expect(backend.sent.single.containsKey(contaktlyFormTokenPath), isFalse);
    expect(delays, isEmpty);
  });

  test('a slow token: the message goes without, the next takes it', () async {
    backend.tokenGate = Completer<void>();
    sender.prepare();
    now = now.add(const Duration(seconds: 30));
    // Waits for the token a while only (100 ms here, 5 s for real).
    var result = await sender.send(_values);
    expect(result.status, 'sent');
    expect(backend.sent.single.containsKey(contaktlyFormTokenPath), isFalse);
    // The token comes late: kept for the next message, no new request.
    backend.tokenGate!.complete();
    await pumpEventQueue();
    now = now.add(const Duration(seconds: 30));
    await sender.send(_values);
    expect(backend.sent.last[contaktlyFormTokenPath], 'token1');
    expect(
      backend.commands.where((command) => command == contaktlyCommandFormToken),
      hasLength(1),
    );
    expect(delays, isEmpty);
  });

  test('a failed token: without, then asked again', () async {
    backend.failTokens = 2;
    sender.prepare();
    await pumpEventQueue();
    now = now.add(const Duration(seconds: 30));
    // The one of the form failed, asked again at the send: failed too.
    var result = await sender.send(_values);
    expect(result.status, 'sent');
    expect(backend.sent.single.containsKey(contaktlyFormTokenPath), isFalse);
    // The next message (a person pressing Send again): a token, waited for.
    await sender.send(_values);
    expect(backend.sent.last[contaktlyFormTokenPath], 'token1');
    expect(delays, [const Duration(milliseconds: 3500)]);
  });

  test('a renewal failing: the old token while still taken', () async {
    sender.prepare();
    await pumpEventQueue();
    backend.failTokens = 2;
    now = now.add(const Duration(hours: 13));
    await sender.send(_values);
    expect(backend.sent.last[contaktlyFormTokenPath], 'token1');
    now = now.add(const Duration(hours: 11));
    await sender.send(_values);
    // 24 h: refused by the backend, not sent.
    expect(backend.sent.last.containsKey(contaktlyFormTokenPath), isFalse);
  });

  test('the token is not signed', () {
    var withToken = sender.query(
      _values,
      timestamp: '2026-12-08T12:00:00Z',
      formToken: 'token1',
    );
    var without = sender.query(_values, timestamp: '2026-12-08T12:00:00Z');
    expect(withToken.formToken.v, 'token1');
    expect(without.toMap().containsKey(contaktlyFormTokenPath), isFalse);
    // Same signature: an older backend checks it as before.
    expect(withToken.enc.v, isNotNull);
    expect(
      contaktlySignedPaths(
        contaktlyFormDefaultEncPaths,
        formId: withToken.formId.v,
      ),
      isNot(contains(contaktlyFormTokenPath)),
    );
  });
}
