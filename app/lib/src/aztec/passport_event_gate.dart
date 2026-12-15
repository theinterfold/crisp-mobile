/// Decides which ZKPassport events of the engine belong to one registration session.
///
/// The engine holds one request at a time and tags every event with its `requestId`, but a session only learns its own id when
/// `passport.start` answers, and events can arrive before that. The gate holds those back, and once the id is known hands over the ones
/// that are the session's and drops the rest (they belong to a request this session replaced or that replaced it). From then on it lets only
/// the session's own events through.
class PassportEventGate {
  PassportEventGate({this.maxBuffered = 50});

  final int maxBuffered;
  String? _requestId;
  final _early = <Map<String, dynamic>>[];

  /// The id of this session's request, once known.
  String? get requestId => _requestId;

  /// The events to handle now for [event]: none while the id is unknown (it is kept), else [event] only when it is this session's request's.
  List<Map<String, dynamic>> accept(Map<String, dynamic> event) {
    if (_requestId == null) {
      if (_early.length < maxBuffered) _early.add(event);
      return const [];
    }
    return event['requestId'] == _requestId ? [event] : const [];
  }

  /// Forgets the request id and everything held: a session that runs again (the engine restarted and the run is retried) starts clean, so
  /// events of its earlier request are not taken for the new one's.
  void reset() {
    _requestId = null;
    _early.clear();
  }

  /// The request id is known: returns the buffered events of this request, in order, and drops the others.
  List<Map<String, dynamic>> bind(String requestId) {
    _requestId = requestId;
    final own = [
      for (final event in _early)
        if (event['requestId'] == requestId) event,
    ];
    _early.clear();
    return own;
  }
}
