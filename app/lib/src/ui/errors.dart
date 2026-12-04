import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../aztec/aztec_polls.dart' show PollBlocked;
import '../aztec/engine.dart' show EngineException;
import '../crisp_server.dart';

/// How bad a [UiError] is: a rule of the round (`warning`) or something that broke (`negative`).
enum ErrorTone { warning, negative }

/// An error in words for the voter. `detail` keeps the raw message for the curious.
class UiError {
  const UiError(this.title, this.message, {this.tone = ErrorTone.negative, this.detail, this.report});
  final String title;
  final String message;
  final ErrorTone tone;
  final String? detail;

  /// Everything worth pasting into a bug report: what [Notice]'s "Copy details" copies. The screen shows the shorter [detail].
  final String? report;
}

UiError describeError(Object error) {
  final text = error.toString();
  if (error is PollBlocked) {
    return UiError('Cannot continue', error.message, tone: ErrorTone.warning, detail: text);
  }
  if (error is EngineException) {
    return UiError('The Aztec engine stopped', 'The Aztec side of the app reported an error. Nothing was lost; try again.', detail: text);
  }
  if (error is SocketException || error is TimeoutException || error is http.ClientException || error is HandshakeException) {
    return UiError('Cannot reach the network', 'Check your connection and try again. Nothing was sent.', detail: text);
  }
  if (error is ServerException) {
    return UiError('The server did not answer', 'The CRISP server returned an error. Try again in a moment.', detail: text);
  }
  return UiError('Something went wrong', 'The app could not finish. Try again.', detail: text);
}
