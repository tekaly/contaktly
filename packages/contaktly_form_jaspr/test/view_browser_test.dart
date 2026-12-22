/// The form view in a browser: a page rendered on the server shows the
/// form before its island is hydrated, the visitor may type in it (or the
/// browser fill it) by then.
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:contaktly_form/contaktly_form.dart';
import 'package:contaktly_form_jaspr/contaktly_form_jaspr.dart';
import 'package:jaspr_test/client_test.dart';
import 'package:universal_web/web.dart' as web;

import 'example_form.dart';

/// Sets [value] in the field [key] as the page shows it, without an input
/// event: what typing before the hydration leaves.
void _fillWithoutEvent(String key, String value) {
  var element = web.document.querySelector('#cf-$key');
  (element as web.HTMLInputElement).value = value;
}

/// Submits the form as the send button does.
void _submit() {
  web.document
      .querySelector('form.cf-form')!
      .dispatchEvent(
        web.Event('submit', web.EventInit(bubbles: true, cancelable: true)),
      );
}

List<String> _fieldErrors() => [
  for (
    var i = 0;
    i < web.document.querySelectorAll('.cf-field-error').length;
    i++
  )
    web.document.querySelectorAll('.cf-field-error').item(i)!.textContent ?? '',
];

void main() {
  testClient('the values typed before the hydration are sent', (tester) async {
    // A page shown for a while: not a robot.
    while (web.window.performance.now() < 3500) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    var sender = ContaktlySimulatedSender(
      ContaktlyFormSimulation.closed,
      delay: const Duration(milliseconds: 100),
    );
    var changes = 0;
    tester.pumpComponent(
      ContaktlyContactFormView(
        form: exampleForm(),
        lang: 'en',
        sender: sender,
        onChanged: () => changes++,
      ),
    );
    await pumpEventQueue();
    _fillWithoutEvent(contaktlyFormFieldName, 'Ana Souza');
    _fillWithoutEvent(contaktlyFormFieldEmail, 'ana@example.com');
    _fillWithoutEvent(contaktlyFormFieldMessage, 'Hello');
    _submit();
    await pumpEventQueue();
    expect(_fieldErrors(), isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await pumpEventQueue();
    // Sent (the answer shown), not taken for a robot (the sent panel
    // without a send): the page showed long before the hydration.
    expect(sender.sent.single.email, 'ana@example.com');
    expect(web.document.querySelector('.cf-sent'), isNull);
    expect(
      web.document.querySelector('.cf-error')?.textContent,
      'This form is closed: it no longer takes messages.',
    );
    expect(changes, greaterThan(0));
  }, timeout: const Timeout(Duration(seconds: 30)));

  testClient('the files chosen are read and sent', (tester) async {
    while (web.window.performance.now() < 3500) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    var sender = ContaktlySimulatedSender(
      ContaktlyFormSimulation.sent,
      delay: const Duration(milliseconds: 50),
    );
    var form = exampleForm()
      ..attachments.v = (CvContaktlyFormAttachments()
        ..maxFiles.v = 2
        ..shownFiles.v = 3
        ..maxFileSize.v = 1000);
    tester.pumpComponent(
      ContaktlyContactFormView(form: form, lang: 'en', sender: sender),
    );
    await pumpEventQueue();
    _fillWithoutEvent(contaktlyFormFieldName, 'Ana Souza');
    _fillWithoutEvent(contaktlyFormFieldEmail, 'ana@example.com');
    _fillWithoutEvent(contaktlyFormFieldMessage, 'Hello');
    // Too big: refused before it is read.
    _choose(1, 'big.pdf', [...'%PDF-1.7 '.codeUnits, ...List.filled(1000, 32)]);
    _submit();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(_fieldErrors(), ['big.pdf: 1000 B at most']);
    expect(sender.sent, isEmpty);
    _choose(1, 'cv.pdf', '%PDF-1.7 a cv'.codeUnits);
    _choose(2, 'photo.png', [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    _submit();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await pumpEventQueue();
    var files = sender.sent.single.files;
    expect(files.map((file) => file.name), ['cv.pdf', 'photo.png']);
    expect(files.first.bytes, '%PDF-1.7 a cv'.codeUnits);
    expect(files.first.type, 'application/pdf');
    expect(web.document.querySelector('.cf-sent'), isNotNull);
  }, timeout: const Timeout(Duration(seconds: 30)));

  testClient('a file that cannot be read: said, sent once chosen again', (
    tester,
  ) async {
    while (web.window.performance.now() < 3500) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    var sender = ContaktlySimulatedSender(
      ContaktlyFormSimulation.sent,
      delay: const Duration(milliseconds: 50),
    );
    var form = exampleForm()
      ..attachments.v = (CvContaktlyFormAttachments()..maxFiles.v = 1);
    tester.pumpComponent(
      ContaktlyContactFormView(form: form, lang: 'en', sender: sender),
    );
    await pumpEventQueue();
    _fillWithoutEvent(contaktlyFormFieldName, 'Ana Souza');
    _fillWithoutEvent(contaktlyFormFieldEmail, 'ana@example.com');
    _fillWithoutEvent(contaktlyFormFieldMessage, 'Hello');
    _choose(1, 'cv.pdf', '%PDF-1.7 a cv'.codeUnits);
    // Moved or changed on the disk since it was chosen: the browser no
    // longer reads it (NotReadableError).
    var prototype = globalContext
        .getProperty<JSObject>('Blob'.toJS)
        .getProperty<JSObject>('prototype'.toJS);
    var arrayBuffer = prototype.getProperty<JSAny>('arrayBuffer'.toJS);
    prototype.setProperty(
      'arrayBuffer'.toJS,
      (() => Future<JSAny?>.error(StateError('NotReadableError')).toJS).toJS,
    );
    try {
      _submit();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(_fieldErrors(), [
        'A file was refused: check its type and its size.',
      ]);
      expect(sender.sent, isEmpty);
    } finally {
      prototype.setProperty('arrayBuffer'.toJS, arrayBuffer);
    }
    _submit();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await pumpEventQueue();
    expect(sender.sent.single.files.single.name, 'cv.pdf');
    expect(web.document.querySelector('.cf-sent'), isNotNull);
  }, timeout: const Timeout(Duration(seconds: 30)));
}

/// Chooses the file [name] of [bytes] in the file input [index] (from 1),
/// as a visitor does.
void _choose(int index, String name, List<int> bytes) {
  var input =
      web.document.querySelector('#cf-file$index') as web.HTMLInputElement;
  var transfer = web.DataTransfer();
  transfer.items.add(
    web.File(
      [Uint8List.fromList(bytes).toJS].toJS,
      name,
      web.FilePropertyBag(
        type: name.endsWith('.pdf') ? 'application/pdf' : 'image/png',
      ),
    ),
  );
  input.files = transfer.files;
}
