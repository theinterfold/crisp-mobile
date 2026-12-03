import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../aztec/aztec_polls.dart' show PollBlocked;
import '../aztec/engine.dart' show EngineException;
import '../crisp_server.dart';
import '../eth_rpc.dart';
import '../vote_flow.dart';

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
  if (error is VoteBlocked) {
    final lower = text.toLowerCase();
    if (lower.contains('not in the census')) {
      return UiError(
        'You are not in this census',
        'This voter key did not hold the census token when the round was requested, so it cannot vote here. '
            'Copy the voter address and ask the organiser to include it in the next round.',
        tone: ErrorTone.warning,
        detail: text,
      );
    }
    if (lower.contains('not accepting ballots') || lower.contains('no committee key') || lower.contains('no state for this round')) {
      return UiError(
        'Voting is not open yet',
        'The round is not taking ballots at the moment. Pull down to refresh and try again once it opens.',
        tone: ErrorTone.warning,
        detail: text,
      );
    }
    if (lower.contains('not voting') || lower.contains('not signing') || lower.contains('does not match')) {
      return UiError(
        'A safety check failed',
        'What the server sent does not match Sepolia, so the app stopped before sending anything. '
            'Your vote was not cast. Try again in a moment.',
        detail: text,
      );
    }
    return UiError('Cannot vote right now', text, tone: ErrorTone.warning, detail: text);
  }
  if (error is PollBlocked) {
    return UiError('Cannot continue', error.message, tone: ErrorTone.warning, detail: text);
  }
  if (error is EngineException) {
    return UiError('The Aztec engine stopped', 'The Aztec side of the app reported an error. Nothing was lost; try again.', detail: text);
  }
  if (error is SocketException || error is TimeoutException || error is http.ClientException || error is HandshakeException) {
    return UiError('Cannot reach the network', 'Check your connection and try again. Nothing was sent.', detail: text);
  }
  if (error is ServerException || error is RpcException) {
    return UiError('The server did not answer', 'The CRISP server or Sepolia returned an error. Try again in a moment.', detail: text);
  }
  return UiError('Something went wrong', 'The app could not finish. Try again.', detail: text);
}
