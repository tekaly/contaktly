import 'dart:convert';

import 'package:cv/cv.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:tekartik_app_crypto/encrypt.dart';
import 'package:tekartik_app_crypto/hash.dart';
import 'package:tekartik_mail_tk/mail_contaktly.dart'
    show TkmailClientContaktly;
import 'package:tekartik_mail_tk/mail_tk_contaklty.dart'
    show
        ApiGetTimestampRequestContaktly,
        ApiSendMailQueryContaktly,
        ApiSendMailRequestContaktly,
        commandContaktlySendEmail;

import 'contaktly_constants.dart';
import 'form_files.dart';
import 'form_message.dart';
import 'form_model.dart';
import 'form_sender.dart';

/// The get timestamp command (`tekartik_mail_tk` keeps it private).
const _commandGetTimestamp = 'timestamp';

/// The send query of a form: the contaktly one, plus the form id (signed
/// when set, see [contaktlySignedPaths]) and the files (not signed).
class ContaktlyFormSendQuery extends ApiSendMailQueryContaktly {
  /// A query, the models of its files registered.
  ContaktlyFormSendQuery() {
    initContaktlyFormBuilders();
  }

  /// The form the message comes from.
  final formId = CvField<String>(contaktlyFormIdPath);

  /// The files of the message, for a form taking files.
  final files = CvModelListField<CvContaktlyFormSendFile>('files');

  /// The form token the backend gave when the form showed
  /// ([ContaktlyServiceSender.prepare]), not signed.
  final formToken = CvField<String>(contaktlyFormTokenPath);

  /// The id of the message ([ContaktlyFormValues.sendId]), not signed.
  final sendId = CvField<String>(contaktlyFormSendIdPath);

  @override
  CvFields get fields => [...super.fields, formId, files, formToken, sendId];
}

/// A form token and when it came.
class _FormToken {
  final String value;
  final DateTime receivedAt;

  _FormToken(this.value, this.receivedAt);
}

/// How long a message waits after its form token came, at least: the
/// backend's minimum plus a margin for the clocks of its instances.
const _formTokenWait = Duration(milliseconds: 3500);

/// A form token older than this is asked again before a message, well
/// before [contaktlyFormTokenMaxAge].
const _formTokenRenewAge = Duration(hours: 12);

/// A form token not renewed is still sent until this age, under
/// [contaktlyFormTokenMaxAge].
const _formTokenUseAge = Duration(hours: 23);

/// Sends the messages of a published form to the contaktly Dart backend,
/// from any runtime (JavaScript, Flutter, the VM): the server time, then
/// the message signed with the form's service.
///
/// The enc password of the published form is public by construction (it
/// is in its `form.json`): the backend protects the service (its sender and
/// recipients fixed, its limits).
class ContaktlyServiceSender implements ContaktlyFormSender {
  /// The published form: its id, app, service signature.
  final CvContaktlyFormPublished published;

  /// The command function, the Dart backend of the form's app by default.
  final Uri commandUrl;

  late final TkmailClientContaktly _client;

  final DateTime Function() _now;
  final Future<void> Function(Duration duration) _delay;
  final Duration _formTokenTimeout;
  _FormToken? _token;
  Future<_FormToken?>? _fetching;

  /// A sender of [published], [client] for tests; [now], [delay] and
  /// [formTokenTimeout] (5 s) for the tests of the form token.
  ContaktlyServiceSender({
    required this.published,
    Uri? commandUrl,
    http.Client? client,
    @visibleForTesting DateTime Function()? now,
    @visibleForTesting Future<void> Function(Duration duration)? delay,
    @visibleForTesting Duration? formTokenTimeout,
  }) : commandUrl =
           commandUrl ?? contaktlyCommandUrlDart(published.app.v ?? ''),
       _now = now ?? DateTime.now,
       _delay = delay ?? Future<void>.delayed,
       _formTokenTimeout = formTokenTimeout ?? const Duration(seconds: 5) {
    initContaktlyFormBuilders();
    _client = TkmailClientContaktly(
      uri: this.commandUrl,
      app: published.app.v!,
      client: client,
    );
  }

  ContaktlyFormMixin get _form => published.form.v!;

  /// A new query, filled then signed by [query].
  @protected
  ContaktlyFormSendQuery newQuery() => ContaktlyFormSendQuery();

  /// The signed paths of [query]: the service's, then the form id when it
  /// has one.
  @protected
  List<String> signedPaths(ContaktlyFormSendQuery query) =>
      contaktlySignedPaths(
        published.encPaths.v ?? contaktlyFormDefaultEncPaths,
        formId: query.formId.v,
      );

  /// The signed send query of [values] at the server [timestamp], with the
  /// [formToken] of the backend when there is one.
  ContaktlyFormSendQuery query(
    ContaktlyFormValues values, {
    required String timestamp,
    String? formToken,
  }) {
    var query = newQuery()
      ..timestamp.v = timestamp
      ..serviceId.v = _form.serviceId.v
      ..message.v = contaktlyFormMailMessage(_form, values);
    // Only when set: a null still goes out as a key.
    var formId = published.formId.v;
    if (formId != null) {
      query.formId.v = formId;
    }
    if (formToken != null) {
      query.formToken.v = formToken;
    }
    var sendId = values.sendId;
    if (sendId != null) {
      query.sendId.v = sendId;
    }
    if (values.files.isNotEmpty) {
      query.files.v = [
        for (var file in values.files)
          CvContaktlyFormSendFile()
            ..name.v = file.name
            ..type.v =
                contaktlyFormFileTypeOf(file.name, file.bytes) ?? file.type
            ..data.v = base64Encode(file.bytes),
      ];
    }
    var hashed = signedPaths(
      query,
    ).map((path) => query.valueAtPath(keyPartsFromString(path))).toList();
    query.enc.v = aesEncrypt(
      md5Hash(jsonEncode(hashed)),
      published.encPassword.v!,
    );
    return query;
  }

  /// Asks the backend for a form token, once: call it when the form shows
  /// (the jaspr island and the Flutter published form do). The messages
  /// then carry it, a service may require it. A message sent less than
  /// [contaktlyFormTokenMinAge] after the token came waits for the rest;
  /// an old token is asked again. No token (an older backend, an error):
  /// the message goes without. Never called: the messages go without, as
  /// before.
  void prepare() {
    _prepared = true;
    _fetch();
  }

  var _prepared = false;

  /// The token asking, one at a time; the token kept once it came.
  Future<_FormToken?> _fetch() => _fetching ??= _fetchFormToken().then((token) {
    _fetching = null;
    if (token != null) {
      _token = token;
    }
    return token;
  });

  Future<_FormToken?> _fetchFormToken() async {
    try {
      var response = asModel(
        await _client.send(commandUrl, {
          'app': published.app.v,
          'command': contaktlyCommandFormToken,
          'data': {'serviceId': _form.serviceId.v},
        }),
      );
      var result = response['result'];
      var token = result is Map ? result['token'] : null;
      if (token is String && token.isNotEmpty) {
        return _FormToken(token, _now());
      }
    } catch (_) {
      // An older backend (unknown command), the network: none.
    }
    return null;
  }

  /// The form token of a message sent now: the one asked when the form
  /// showed ([prepare]), asked again when there was none or it is old,
  /// returned once old enough for the backend; null without [prepare] or
  /// when the backend gives none within [_formTokenTimeout] (a failure, a
  /// slow network): the message goes without, never blocked by its token.
  Future<String?> _formTokenForSend() async {
    if (!_prepared) {
      return null;
    }
    var token = _token;
    if (token == null || _ageOf(token) > _formTokenRenewAge) {
      // Asked again, or still asked since the form showed: waited for a
      // while only.
      var fresh = await _fetch().timeout(
        _formTokenTimeout,
        onTimeout: () => null,
      );
      if (fresh != null) {
        token = fresh;
      } else if (token != null && _ageOf(token) > _formTokenUseAge) {
        // Not renewed and soon refused: none.
        token = null;
      }
    }
    if (token == null) {
      return null;
    }
    var wait = _formTokenWait - _ageOf(token);
    if (wait > Duration.zero) {
      await _delay(wait);
    }
    return token.value;
  }

  Duration _ageOf(_FormToken token) => _now().difference(token.receivedAt);

  /// Sends [values]: the form token, the server timestamp, then the signed
  /// message.
  @override
  Future<ContaktlyFormSendResult> send(ContaktlyFormValues values) async {
    var app = published.app.v!;
    var formToken = await _formTokenForSend();
    var timestamp = (await _client.getTimestamp(
      ApiGetTimestampRequestContaktly()
        ..app.v = app
        ..command.v = _commandGetTimestamp,
    )).timestamp.v!;
    var request = ApiSendMailRequestContaktly()
      ..app.v = app
      ..command.v = commandContaktlySendEmail
      ..query.v = query(values, timestamp: timestamp, formToken: formToken);
    var response = asModel(await _client.send(commandUrl, request.toMap()));
    var error = response['error'];
    if (error is Map) {
      throw ContaktlyFormSendException(
        code: error['code']?.toString(),
        message: error['message']?.toString(),
      );
    }
    var result = response['result'];
    var map = result is Map ? result : const <String, Object?>{};
    return ContaktlyFormSendResult(
      status: map['status']?.toString(),
      mailId: map['mailId']?.toString(),
      messageId: map['messageId']?.toString(),
    );
  }

  /// Closes the http client.
  void close() => _client.close();
}
