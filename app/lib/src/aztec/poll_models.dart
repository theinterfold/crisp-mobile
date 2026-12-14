/// ZKPassport nationality rule of a poll: any nationality, only the listed countries, or all but the listed countries.
enum NationalityMode { none, inList, notInList }

/// A poll's eligibility rules: the E3's custom parameters, which the Aztec contract enforces.
class PollRules {
  const PollRules({
    required this.minAge,
    required this.allowMockDocuments,
    required this.nationalityMode,
    required this.countries,
    required this.nationalityCommitment,
  });

  factory PollRules.fromJson(Map<String, dynamic> json) => PollRules(
        minAge: (json['minAge'] as num).toInt(),
        allowMockDocuments: json['allowMockDocuments'] as bool,
        nationalityMode: NationalityMode.values[(json['nationalityMode'] as num).toInt()],
        countries: (json['countries'] as List).cast<String>(),
        nationalityCommitment: json['nationalityCommitment'] as String,
      );

  final int minAge;
  final bool allowMockDocuments;
  final NationalityMode nationalityMode;

  /// ICAO alpha-3 codes, in the order the rule was committed to.
  final List<String> countries;

  /// With a nationality rule: ZKPassport's commitment to `countries`, a decimal string. Otherwise `0`.
  final String nationalityCommitment;

  Map<String, dynamic> toPassportJson() => {
        'minAge': minAge,
        'allowMockDocuments': allowMockDocuments,
        'nationalityMode': nationalityMode.index,
        'countries': countries,
      };

  String get ageText => minAge > 0 ? '$minAge or older' : 'Any age';

  String get nationalityText => switch (nationalityMode) {
        NationalityMode.none => 'Any nationality',
        NationalityMode.inList => 'Only ${countries.join(', ')}',
        NationalityMode.notInList => 'Not ${countries.join(', ')}',
      };

  String get documentsText => allowMockDocuments ? 'Test documents accepted' : 'Real documents only';
}

class PollMetadata {
  const PollMetadata({required this.title, required this.description, required this.organisation, required this.options});

  factory PollMetadata.fromJson(Map<String, dynamic> json) => PollMetadata(
        title: json['title'] as String,
        description: json['description'] as String,
        organisation: json['organisation'] as String,
        options: (json['options'] as List).cast<String>(),
      );

  final String title;
  final String description;
  final String organisation;
  final List<String> options;
}

/// The Interfold lifecycle stages, in contract order.
enum PollPhase { preparing, scheduled, open, tallying, decrypting, finalResult, failed, stalled, noBallots }

/// What Aztec's public logs say about a poll's round.
class AztecRoundStatus {
  const AztecRoundStatus({
    required this.opened,
    required this.keyPublished,
    required this.closed,
    required this.members,
    required this.inputs,
    required this.censusRoot,
    required this.censusLeaves,
    required this.committeeKey,
    required this.txs,
  });

  factory AztecRoundStatus.fromJson(Map<String, dynamic> json) {
    final census = json['census'] as Map<String, dynamic>;
    final txs = json['txs'] as Map<String, dynamic>;
    return AztecRoundStatus(
      opened: json['opened'] as bool,
      keyPublished: json['keyPublished'] as bool,
      closed: json['closed'] as bool,
      members: (json['members'] as List).cast<String>(),
      inputs: (json['inputs'] as num).toInt(),
      censusRoot: census['root'] as String,
      censusLeaves: (census['leaves'] as List).cast<String>(),
      committeeKey: json['committeeKey'] as String?,
      txs: RoundTxs(
        opened: txs['opened'] as String?,
        keyPublished: txs['keyPublished'] as String?,
        closed: txs['closed'] as String?,
        members: (txs['members'] as List).cast<String>(),
        inputs: (txs['inputs'] as List).cast<String>(),
      ),
    );
  }

  /// The Inbox ROUND message was consumed: the round exists on Aztec.
  final bool opened;

  /// The committee key reached Aztec: ballots can be cast.
  final bool keyPublished;
  final bool closed;

  /// Census members, in registration order: the slot addresses registered with ZKPassport proofs.
  final List<String> members;
  final int inputs;

  /// Decimal strings.
  final String censusRoot;
  final List<String> censusLeaves;

  /// The commitment the KEY message carried, `0x` + 64 hex digits.
  final String? committeeKey;
  final RoundTxs txs;

  bool isRegistered(String slot) => members.any((m) => m.toLowerCase() == slot.toLowerCase());
}

class RoundTxs {
  const RoundTxs({this.opened, this.keyPublished, this.closed, required this.members, required this.inputs});
  final String? opened;
  final String? keyPublished;
  final String? closed;
  final List<String> members;
  final List<String> inputs;
}

class Poll {
  Poll({
    required this.boardId,
    required this.e3Id,
    required this.creator,
    required this.metadata,
    required this.program,
    required this.paramSet,
    required this.stage,
    required this.opensAt,
    required this.closesAt,
    required this.committeeKeyCommitment,
    required this.numOptions,
    required this.credits,
    required this.rules,
    required this.rootSubmitted,
    required this.numInputs,
    required this.tally,
    required this.scope,
  });

  factory Poll.fromJson(Map<String, dynamic> json) => Poll(
        boardId: json['boardId'] == null ? null : BigInt.parse(json['boardId'] as String),
        e3Id: BigInt.parse(json['e3Id'] as String),
        creator: json['creator'] as String,
        metadata: json['metadata'] == null ? null : PollMetadata.fromJson(json['metadata'] as Map<String, dynamic>),
        program: json['program'] as String,
        paramSet: (json['paramSet'] as num).toInt(),
        stage: json['stage'] as String,
        opensAt: (json['opensAt'] as num).toInt(),
        closesAt: (json['closesAt'] as num).toInt(),
        committeeKeyCommitment: json['committeeKeyCommitment'] as String,
        numOptions: (json['numOptions'] as num).toInt(),
        credits: BigInt.parse(json['credits'] as String),
        rules: PollRules.fromJson(json['rules'] as Map<String, dynamic>),
        rootSubmitted: json['rootSubmitted'] as bool,
        numInputs: (json['numInputs'] as num?)?.toInt() ?? 0,
        tally: json['tally'] == null ? null : [for (final t in json['tally'] as List) BigInt.parse(t as String)],
        scope: json['scope'] as String?,
      );

  /// The poll's number on the board; `null` for a round that was requested without the board.
  final BigInt? boardId;
  final BigInt e3Id;
  final String creator;
  final PollMetadata? metadata;
  final String program;
  final int paramSet;
  final String stage;

  /// Unix seconds.
  final int opensAt;

  /// Unix seconds: Aztec refuses new ballots from here on.
  final int closesAt;
  final String committeeKeyCommitment;
  final int numOptions;
  final BigInt credits;
  final PollRules rules;

  /// The input root reached Ethereum (after the Aztec epoch proof): compute can start.
  final bool rootSubmitted;

  /// Inputs the program counted on Aztec when it delivered the root (votes, re-votes and masks); `0` until then, so read it only with
  /// [rootSubmitted].
  final int numInputs;

  /// One total per option, once the committee has decrypted the tally.
  final List<BigInt>? tally;

  /// The ZKPassport scope (`scopeOf(e3Id)` of the program); only loaded for a single poll.
  final String? scope;

  /// `38930…5429`: enough of the e3 id to tell rounds apart.
  String get shortId {
    final text = e3Id.toString();
    return text.length <= 12 ? text : '${text.substring(0, 5)}…${text.substring(text.length - 4)}';
  }

  String get title => metadata?.title ?? (boardId != null ? 'Poll $boardId' : 'Round $shortId');

  String optionLabel(int index) => metadata != null && index < metadata!.options.length ? metadata!.options[index] : 'Option ${index + 1}';

  /// Voting has closed and no ballot was cast: Ethereum says the input root was delivered with no inputs, or (before the root arrives,
  /// when the Aztec status is known) the committee key was published and Aztec says the round is closed with no inputs. Nothing is then
  /// tallied or decrypted.
  bool hasNoBallots(int now, AztecRoundStatus? aztec) {
    if (now < closesAt) return false;
    if (rootSubmitted && numInputs == 0) return true;
    // A failed E3 is only called empty when the root says so: it may have failed for another reason.
    return stage == 'KeyPublished' && aztec != null && aztec.keyPublished && aztec.closed && aztec.inputs == 0;
  }

  /// Where the poll stands. `now` is in unix seconds.
  PollPhase phase(int now, AztecRoundStatus? aztec) {
    switch (stage) {
      case 'Failed':
        // With nothing to compute the E3 times out after the compute window: that is not a failure of the poll.
        return hasNoBallots(now, aztec) ? PollPhase.noBallots : PollPhase.failed;
      case 'Complete':
        return PollPhase.finalResult;
      case 'CiphertextReady':
        return PollPhase.decrypting;
      case 'KeyPublished':
        if (now < opensAt) return PollPhase.scheduled;
        if (now >= closesAt) return hasNoBallots(now, aztec) ? PollPhase.noBallots : PollPhase.tallying;
        // Ballots need the committee key on Aztec too, which a keeper relays after Interfold publishes it.
        return aztec != null && !aztec.keyPublished ? PollPhase.preparing : PollPhase.open;
      default:
        // The committee never published a key before the window closed: no ballot can be cast.
        return now < closesAt ? PollPhase.preparing : PollPhase.stalled;
    }
  }
}
